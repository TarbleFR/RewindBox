import Darwin
import Foundation

/// Bounded, non-blocking NDJSON journal writer with 2 MiB rotation and drop accounting.
/// Calls from hot threads only enqueue serialized data under a brief lock; disk I/O runs
/// strictly on a background utility serial queue.
internal final class RBLiveTelemetryWriter: @unchecked Sendable {
    private struct QueuedItem {
        let targetPath: String
        let lineData: Data
    }

    private static let maxQueuedLines = 512
    private static let maxLineBytes = 64 * 1024
    private static let defaultRotationBytes: UInt64 = 2 * 1024 * 1024
    private static let flushBatchThreshold = 16

    private let lock = NSLock()
    private var queue: [QueuedItem] = []
    private var _droppedCount: UInt64 = 0
    private var flushScheduled = false
    private let ioQueue = DispatchQueue(label: "org.rewindbox.livedebug.writer", qos: .utility)
    private let rotationBytes: UInt64

    // Only accessed on ioQueue.
    private var ensuredDirectories: Set<String> = []
    private var timer: DispatchSourceTimer?

    init(rotationBytes: UInt64 = defaultRotationBytes) {
        self.rotationBytes = rotationBytes
        ioQueue.async { [weak self] in
            self?.startPeriodicTimer()
        }
    }

    var droppedEvents: UInt64 {
        lock.lock()
        let val = _droppedCount
        lock.unlock()
        return val
    }

    /// Enqueues one JSON object line synchronously without blocking or touching disk.
    @discardableResult
    func enqueue(jsonObject: [String: Any], toPath path: String) -> Bool {
        guard !path.isEmpty, JSONSerialization.isValidJSONObject(jsonObject) else {
            return false
        }
        guard var data = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys]) else {
            return false
        }
        if data.count + 1 > Self.maxLineBytes {
            lock.lock()
            _droppedCount &+= 1
            lock.unlock()
            return false
        }
        data.append(0x0A) // '\n'
        return enqueue(lineData: data, toPath: path)
    }

    @discardableResult
    func enqueue(lineData: Data, toPath path: String) -> Bool {
        guard !path.isEmpty, !lineData.isEmpty, lineData.count <= Self.maxLineBytes else {
            lock.lock()
            _droppedCount &+= 1
            lock.unlock()
            return false
        }
        lock.lock()
        if queue.count >= Self.maxQueuedLines {
            _droppedCount &+= 1
            lock.unlock()
            return false
        }
        queue.append(QueuedItem(targetPath: path, lineData: lineData))
        let shouldKick = !flushScheduled && queue.count >= Self.flushBatchThreshold
        if shouldKick {
            flushScheduled = true
        }
        lock.unlock()

        if shouldKick {
            ioQueue.async { [weak self] in
                self?.drainOnce()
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

    private func startPeriodicTimer() {
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            self?.drainOnce()
        }
        t.resume()
        timer = t
    }

    private func drainOnce() {
        lock.lock()
        flushScheduled = false
        if queue.isEmpty {
            lock.unlock()
            return
        }
        let batch = queue
        queue.removeAll(keepingCapacity: true)
        lock.unlock()

        var grouped: [String: Data] = [:]
        for item in batch {
            if grouped[item.targetPath] == nil {
                grouped[item.targetPath] = item.lineData
            } else {
                grouped[item.targetPath]?.append(item.lineData)
            }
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
