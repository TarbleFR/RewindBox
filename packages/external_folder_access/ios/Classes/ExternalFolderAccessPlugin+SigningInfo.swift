import Foundation
import Flutter

extension ExternalFolderAccessPlugin {
    /// Reads `embedded.mobileprovision` from the app bundle and returns the
    /// signing profile / single-certificate expiration metadata.
    ///
    /// Compatible with Swift 5 and iOS 14.0+ (no external dependencies or
    /// iOS 15+ Foundation APIs).
    func getAppSigningInfo(result: @escaping FlutterResult) {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            result(["status": "missing"])
            return
        }

        guard let rawData = try? Data(contentsOf: url),
              let plistData = Self.extractProvisionPlist(from: rawData),
              let plist = try? PropertyListSerialization.propertyList(
                  from: plistData,
                  options: [],
                  format: nil
              ) as? [String: Any]
        else {
            result(["status": "parse_error"])
            return
        }

        let profileExpiration = plist["ExpirationDate"] as? Date
        let creationDate = plist["CreationDate"] as? Date
        let teamName = (plist["TeamName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = (plist["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Only inspect DeveloperCertificates when there is a single signing
        // certificate (typical for SideStore, AltStore, Sideloadly, and
        // Personal Team). Multi-cert profiles can list unrelated team certs.
        var certificateExpiration: Date?
        if let certs = plist["DeveloperCertificates"] as? [Data], certs.count == 1 {
            certificateExpiration = Self.parseX509NotAfter(der: certs[0])
        }

        let effectiveExpiration: Date?
        if let profileExp = profileExpiration, let certExp = certificateExpiration {
            effectiveExpiration = min(profileExp, certExp)
        } else {
            effectiveExpiration = profileExpiration ?? certificateExpiration
        }

        guard let effective = effectiveExpiration else {
            result(["status": "parse_error"])
            return
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        var payload: [String: Any] = [
            "status": "ok",
            "effectiveExpirationUtc": formatter.string(from: effective),
        ]
        if let profileExp = profileExpiration {
            payload["profileExpirationUtc"] = formatter.string(from: profileExp)
        }
        if let certExp = certificateExpiration {
            payload["certificateExpirationUtc"] = formatter.string(from: certExp)
        }
        if let created = creationDate {
            payload["creationUtc"] = formatter.string(from: created)
        }
        if let team = teamName, !team.isEmpty {
            payload["teamName"] = team
        }
        if let name = profileName, !name.isEmpty {
            payload["profileName"] = name
        }

        result(payload)
    }

    private static func extractProvisionPlist(from data: Data) -> Data? {
        let plistOpen = Data("<plist".utf8)
        let plistClose = Data("</plist>".utf8)
        let xmlOpen = Data("<?xml".utf8)

        guard let plistStartRange = data.range(of: plistOpen),
              let plistEndRange = data.range(of: plistClose, in: plistStartRange.lowerBound..<data.endIndex)
        else {
            return nil
        }

        var start = plistStartRange.lowerBound
        if let xmlRange = data.range(of: xmlOpen, options: .backwards, in: data.startIndex..<start) {
            start = xmlRange.lowerBound
        }
        return data.subdata(in: start..<plistEndRange.upperBound)
    }

    private struct Asn1Tlv {
        let tag: UInt8
        let contentStart: Int
        let contentEnd: Int
    }

    private static func readAsn1Tlv(_ bytes: [UInt8], offset: inout Int, limit: Int) -> Asn1Tlv? {
        guard offset < limit else { return nil }
        let tag = bytes[offset]
        offset += 1
        guard offset < limit else { return nil }
        let firstLen = bytes[offset]
        offset += 1

        let length: Int
        if firstLen & 0x80 == 0 {
            length = Int(firstLen)
        } else {
            let count = Int(firstLen & 0x7F)
            if count == 0 || count > 4 || offset + count > limit {
                return nil
            }
            var accum = 0
            for _ in 0..<count {
                accum = (accum << 8) | Int(bytes[offset])
                offset += 1
            }
            length = accum
        }

        guard length >= 0, offset + length <= limit else { return nil }
        let start = offset
        let end = offset + length
        offset = end
        return Asn1Tlv(tag: tag, contentStart: start, contentEnd: end)
    }

    /// Minimal bounds-checked DER X.509 parser extracting `Validity.notAfter`.
    private static func parseX509NotAfter(der: Data) -> Date? {
        let bytes = [UInt8](der)
        let total = bytes.count
        var pos = 0

        guard let outer = readAsn1Tlv(bytes, offset: &pos, limit: total), outer.tag == 0x30 else {
            return nil
        }
        pos = outer.contentStart
        guard let tbs = readAsn1Tlv(bytes, offset: &pos, limit: outer.contentEnd), tbs.tag == 0x30 else {
            return nil
        }

        var tbsPos = tbs.contentStart
        // Optional explicit version [0]
        if tbsPos < tbs.contentEnd && bytes[tbsPos] == 0xA0 {
            guard readAsn1Tlv(bytes, offset: &tbsPos, limit: tbs.contentEnd) != nil else {
                return nil
            }
        }
        // serialNumber (INTEGER)
        guard let serial = readAsn1Tlv(bytes, offset: &tbsPos, limit: tbs.contentEnd), serial.tag == 0x02 else {
            return nil
        }
        // signature (AlgorithmIdentifier SEQUENCE)
        guard let sig = readAsn1Tlv(bytes, offset: &tbsPos, limit: tbs.contentEnd), sig.tag == 0x30 else {
            return nil
        }
        // issuer (Name SEQUENCE)
        guard let issuer = readAsn1Tlv(bytes, offset: &tbsPos, limit: tbs.contentEnd), issuer.tag == 0x30 else {
            return nil
        }
        // validity (Validity SEQUENCE)
        guard let validity = readAsn1Tlv(bytes, offset: &tbsPos, limit: tbs.contentEnd), validity.tag == 0x30 else {
            return nil
        }

        var valPos = validity.contentStart
        // Skip notBefore
        guard let notBefore = readAsn1Tlv(bytes, offset: &valPos, limit: validity.contentEnd),
              notBefore.tag == 0x17 || notBefore.tag == 0x18
        else {
            return nil
        }
        // Read notAfter
        guard let notAfter = readAsn1Tlv(bytes, offset: &valPos, limit: validity.contentEnd),
              notAfter.tag == 0x17 || notAfter.tag == 0x18
        else {
            return nil
        }

        let timeBytes = Array(bytes[notAfter.contentStart..<notAfter.contentEnd])
        guard let raw = String(bytes: timeBytes, encoding: .ascii) else { return nil }
        return parseAsn1Time(raw, isUtcTime: notAfter.tag == 0x17)
    }

    private static func parseDigits(_ scalars: [UInt8], start: Int, count: Int) -> Int? {
        guard start >= 0, start + count <= scalars.count else { return nil }
        var value = 0
        for idx in start..<(start + count) {
            let b = scalars[idx]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    private static func parseAsn1Time(_ raw: String, isUtcTime: Bool) -> Date? {
        let ascii = [UInt8](raw.utf8)
        let yearDigits = isUtcTime ? 2 : 4
        let expectedMin = yearDigits + 11 // (YY|YYYY)MMDDHHMMSSZ
        guard ascii.count >= expectedMin, ascii[yearDigits + 10] == 0x5A else { // 'Z'
            return nil
        }

        guard let rawYear = parseDigits(ascii, start: 0, count: yearDigits),
              let month = parseDigits(ascii, start: yearDigits, count: 2),
              let day = parseDigits(ascii, start: yearDigits + 2, count: 2),
              let hour = parseDigits(ascii, start: yearDigits + 4, count: 2),
              let minute = parseDigits(ascii, start: yearDigits + 6, count: 2),
              let second = parseDigits(ascii, start: yearDigits + 8, count: 2)
        else {
            return nil
        }

        let year = isUtcTime ? (rawYear >= 50 ? 1900 + rawYear : 2000 + rawYear) : rawYear
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.date
    }
}
