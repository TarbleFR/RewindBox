import Darwin
import Foundation

/// Bounded, non-blocking NDJSON journal writer with 2 MiB rotation and drop accounting.
/// Calls from hot threads only enqueue serialized data under a brief lock; disk I/O runs
/// strictly on a background utility serial queue.
internal final class RBLiveTelemetryWriter: @unchecked Sendable {
    private enum Payload {
        case data(Data)
        case object([String: Any])
    }

    private struct QueuedItem {
        let targetPaths: [String]
        let payload: Payload
    }

    private static let maxQueuedLines = 512
    private static let maxLineBytes = 64 * 1024
    private static let defaultRotationBytes: UInt64 = 2 * 1024 * 1024
    private static let flushBatchThreshold = 16
    private static let coalescedFlushDelayMs = 1000
    private static let coalescedFlushLeewayMs = 200

    private let lock = NSLock()
    private var queue: [QueuedItem] = []
    private var _droppedCount: UInt64 = 0
    private var flushScheduled = false
    private var timerArmed = false
    private let ioQueue = DispatchQueue(label: "org.rewindbox.livedebug.writer", qos: .utility)
    private let rotationBytes: UInt64

    // Only accessed on ioQueue.
    private var ensuredDirectories: Set<String> = []
    private var timer: DispatchSourceTimer?

    init(rotationBytes: UInt64 = defaultRotationBytes) {
        self.rotationBytes = rotationBytes
    }

    var droppedEvents: UInt64 {
        lock.lock()
        let val = _droppedCount
        lock.unlock()
        return val
    }

    /// Enqueues one JSON object line without blocking, serializing on ioQueue.
    @discardableResult
    func enqueue(jsonObject: [String: Any], toPath path: String) -> Bool {
        enqueueObject(jsonObject, toPaths: [path])
    }

    /// Enqueues one JSON object for one or more target paths. Serialization runs
    /// once on `ioQueue` (`.utility`) so hot/main threads avoid JSON churn.
    @discardableResult
    func enqueueObject(_ jsonObject: [String: Any], toPaths paths: [String]) -> Bool {
        let validPaths = paths.filter { !$0.isEmpty }
        guard !validPaths.isEmpty, JSONSerialization.isValidJSONObject(jsonObject) else {
            return false
        }
        return enqueueItem(QueuedItem(targetPaths: validPaths, payload: .object(jsonObject)))
    }

    @discardableResult
    func enqueue(lineData: Data, toPath path: String) -> Bool {
        guard !path.isEmpty, !lineData.isEmpty, lineData.count <= Self.maxLineBytes else {
            lock.lock()
            _droppedCount &+= 1
            lock.unlock()
            return false
        }
        return enqueueItem(QueuedItem(targetPaths: [path], payload: .data(lineData)))
    }

    private func enqueueItem(_ item: QueuedItem) -> Bool {
        lock.lock()
        if queue.count >= Self.maxQueuedLines {
            _droppedCount &+= 1
            lock.unlock()
            return false
        }
        queue.append(item)
        let shouldKick = !flushScheduled && queue.count >= Self.flushBatchThreshold
        let shouldArmTimer = !shouldKick && !timerArmed
        if shouldKick {
            flushScheduled = true
        }
        if shouldArmTimer {
            timerArmed = true
        }
        lock.unlock()

        if shouldKick {
            ioQueue.async { [weak self] in
                self?.drainOnce()
            }
        } else if shouldArmTimer {
            ioQueue.async { [weak self] in
                self?.armCoalescedTimerOnQueue()
            }
        }
        return true
    }

    func flushAsync() {
        ioQueue.async { [weak self] in
            self?.drainOnce()
        }
    }

    func flushSync(timeoutMs: Int = 250) {
        let sem = DispatchSemaphore(value: 0)
        let item = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
            self?.drainOnce()
            sem.signal()
        }
        ioQueue.async(execute: item)
        _ = sem.wait(timeout: .now() + .milliseconds(max(10, timeoutMs)))
    }

    private func armCoalescedTimerOnQueue() {
        lock.lock()
        let empty = queue.isEmpty
        if empty {
            timerArmed = false
        }
        lock.unlock()
        if empty {
            timer?.cancel()
            timer = nil
            return
        }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(
            deadline: .now() + .milliseconds(Self.coalescedFlushDelayMs),
            leeway: .milliseconds(Self.coalescedFlushLeewayMs)
        )
        t.setEventHandler { [weak self] in
            self?.drainOnce()
        }
        timer = t
        t.resume()
    }

    private func drainOnce() {
        timer?.cancel()
        timer = nil
        lock.lock()
        flushScheduled = false
        timerArmed = false
        if queue.isEmpty {
            lock.unlock()
            return
        }
        let batch = queue
        queue.removeAll(keepingCapacity: true)
        lock.unlock()

        var grouped: [String: Data] = [:]
        var encodeDropped: UInt64 = 0
        for item in batch {
            let lineData: Data
            switch item.payload {
            case .data(let raw):
                lineData = raw
            case .object(let obj):
                guard var encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                      encoded.count + 1 <= Self.maxLineBytes else {
                    encodeDropped &+= 1
                    continue
                }
                encoded.append(0x0A) // '\n'
                lineData = encoded
            }
            for targetPath in item.targetPaths {
                if grouped[targetPath] == nil {
                    grouped[targetPath] = lineData
                } else {
                    grouped[targetPath]?.append(lineData)
                }
            }
        }
        if encodeDropped > 0 {
            lock.lock()
            _droppedCount &+= encodeDropped
            lock.unlock()
        }

        for (path, payload) in grouped {
            writeChunk(payload, toPath: path)
        }
    }

    private func writeChunk(_ data: Data, toPath path: String) {
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty && !ensuredDirectories.contains(parent) {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            ensuredDirectories.insert(parent)
        }

        rotateIfNeeded(path: path, incomingBytes: UInt64(data.count))

        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else {
            lock.lock()
            _droppedCount &+= 1
            lock.unlock()
            return
        }
        defer { close(fd) }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if wrote > 0 {
                    offset += wrote
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private func rotateIfNeeded(path: String, incomingBytes: UInt64) {
        var st = stat()
        guard stat(path, &st) == 0 else { return }
        let currentSize = UInt64(max(0, st.st_size))
        if currentSize + incomingBytes <= rotationBytes {
            return
        }
        let previousPath = path + ".previous"
        _ = unlink(previousPath)
        _ = rename(path, previousPath)
    }

    /// Writes a small JSON status file atomically via `.tmp` + POSIX `rename`.
    static func writeAtomicJSON(_ object: [String: Any], toPath path: String) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return
        }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        let tmp = path + ".tmp"
        if (try? data.write(to: URL(fileURLWithPath: tmp), options: [])) != nil {
            _ = rename(tmp, path)
        }
    }
}
