import Darwin
import Foundation

final class DirectoryWatcher: @unchecked Sendable {
    private struct NodeIdentity: Equatable {
        var dev: UInt64
        var ino: UInt64
    }

    private let targetURL: URL
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var targetSource: DispatchSourceFileSystemObject?
    private var targetIdentity: NodeIdentity?
    private var parentSource: DispatchSourceFileSystemObject?
    private var parentPath: String?
    private var parentIdentity: NodeIdentity?

    var isTargetBound: Bool {
        lock.lock()
        defer { lock.unlock() }
        return targetSource != nil
    }

    init(directory: URL, queue: DispatchQueue = DispatchQueue(label: "MeetingTape.DirectoryWatcher", qos: .utility), onChange: @escaping @Sendable () -> Void) {
        self.targetURL = directory.standardizedFileURL
        self.queue = queue
        self.onChange = onChange
        lock.lock()
        let (toCancel, _) = rebindLocked(notifyIfRebound: false)
        lock.unlock()
        for source in toCancel { source.cancel() }
    }

    func cancel() {
        lock.lock()
        let shouldCancel = !cancelled
        cancelled = true
        let target = targetSource
        let parent = parentSource
        targetSource = nil
        targetIdentity = nil
        parentSource = nil
        parentPath = nil
        parentIdentity = nil
        lock.unlock()
        if shouldCancel {
            target?.cancel()
            parent?.cancel()
        }
    }

    deinit { cancel() }

    private func handleTargetEvent(from source: DispatchSourceFileSystemObject) {
        lock.lock()
        guard !cancelled, targetSource === source else {
            lock.unlock()
            return
        }
        let flags = source.data
        let current = Self.directoryIdentity(atPath: targetURL.path)
        let invalidated = flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) || current != targetIdentity
        var toCancel: [DispatchSourceFileSystemObject] = []
        if invalidated {
            let result = rebindLocked(notifyIfRebound: false)
            toCancel = result.toCancel
        }
        lock.unlock()
        for obsolete in toCancel { obsolete.cancel() }
        onChange()
    }

    private func handleParentEvent(from source: DispatchSourceFileSystemObject) {
        lock.lock()
        guard !cancelled, parentSource === source else {
            lock.unlock()
            return
        }
        let result = rebindLocked(notifyIfRebound: true)
        lock.unlock()
        for obsolete in result.toCancel { obsolete.cancel() }
        if result.shouldNotify {
            onChange()
        }
    }

    private func rebindLocked(notifyIfRebound: Bool) -> (toCancel: [DispatchSourceFileSystemObject], shouldNotify: Bool) {
        guard !cancelled else { return ([], false) }
        var toCancel: [DispatchSourceFileSystemObject] = []
        var shouldNotify = false

        // 1. Bind or rebind target directory if present.
        let targetFD = open(targetURL.path, O_EVTONLY)
        if targetFD >= 0 {
            var info = stat()
            if fstat(targetFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                let id = NodeIdentity(dev: UInt64(info.st_dev), ino: UInt64(info.st_ino))
                if targetSource != nil && targetIdentity == id {
                    close(targetFD)
                } else {
                    if let old = targetSource { toCancel.append(old) }
                    let newSource = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: targetFD,
                        eventMask: [.write, .rename, .delete, .extend, .attrib, .revoke],
                        queue: queue
                    )
                    newSource.setEventHandler { [weak self, weak newSource] in
                        guard let self, let newSource else { return }
                        self.handleTargetEvent(from: newSource)
                    }
                    newSource.setCancelHandler { close(targetFD) }
                    targetSource = newSource
                    targetIdentity = id
                    newSource.resume()
                    if notifyIfRebound { shouldNotify = true }
                }
            } else {
                close(targetFD)
                if let old = targetSource {
                    toCancel.append(old)
                    targetSource = nil
                    targetIdentity = nil
                    if notifyIfRebound { shouldNotify = true }
                }
            }
        } else if let old = targetSource {
            toCancel.append(old)
            targetSource = nil
            targetIdentity = nil
            if notifyIfRebound { shouldNotify = true }
        }

        // 2. Bind or rebind nearest existing ancestor directory to detect deletion/recreation at any level.
        var candidate = targetURL.deletingLastPathComponent()
        while true {
            let parentFD = open(candidate.path, O_EVTONLY)
            if parentFD >= 0 {
                var info = stat()
                if fstat(parentFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                    let id = NodeIdentity(dev: UInt64(info.st_dev), ino: UInt64(info.st_ino))
                    if parentSource != nil && parentPath == candidate.path && parentIdentity == id {
                        close(parentFD)
                    } else {
                        if let old = parentSource { toCancel.append(old) }
                        let newParent = DispatchSource.makeFileSystemObjectSource(
                            fileDescriptor: parentFD,
                            eventMask: [.write, .rename, .delete, .revoke],
                            queue: queue
                        )
                        newParent.setEventHandler { [weak self, weak newParent] in
                            guard let self, let newParent else { return }
                            self.handleParentEvent(from: newParent)
                        }
                        newParent.setCancelHandler { close(parentFD) }
                        parentSource = newParent
                        parentPath = candidate.path
                        parentIdentity = id
                        newParent.resume()
                    }
                    break
                } else {
                    close(parentFD)
                }
            }
            let next = candidate.deletingLastPathComponent()
            if next.path == candidate.path {
                if let old = parentSource {
                    toCancel.append(old)
                    parentSource = nil
                    parentPath = nil
                    parentIdentity = nil
                }
                break
            }
            candidate = next
        }

        return (toCancel, shouldNotify)
    }

    private static func directoryIdentity(atPath path: String) -> NodeIdentity? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return NodeIdentity(dev: UInt64(info.st_dev), ino: UInt64(info.st_ino))
    }
}
