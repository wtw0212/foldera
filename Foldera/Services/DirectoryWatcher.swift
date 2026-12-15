import CoreServices
import Foundation

/// Watches direct children, or the whole tree while recursive search is active.
final class DirectoryWatcher {
    var includesDescendants = false
    /// The folder's real path with a trailing slash, the form FSEvents reports.
    private let directory: String
    /// Called with `true` when the folder itself changed, `false` when only something deeper did.
    private let onChange: (_ direct: Bool) -> Void
    private var stream: FSEventStreamRef?

    init(directory: URL, onChange: @escaping (_ direct: Bool) -> Void) {
        let path = Self.realPath(directory)
        self.directory = path.hasSuffix("/") ? path : path + "/"
        self.onChange = onChange
        start()
    }

    isolated deinit {
        stop()
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func start() {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        // Events name the folder that changed, not each file, and arrive as C strings: the stream covers the whole tree,
        // so a busy one (the home folder) sends thousands that only need a quick look.
        guard let stream = FSEventStreamCreate(
            nil,
            DirectoryWatcher.callback,
            &context,
            [directory] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            UInt32(kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// FSEvents reports real paths (e.g. /private/tmp); `resolvingSymlinksInPath` would strip /private.
    private static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func handle(_ paths: UnsafeBufferPointer<UnsafePointer<CChar>>) {
        // Under heavy load FSEvents merges events into one for a folder above, so that counts as a change here too.
        let direct = paths.contains { strncmp($0, directory, strlen($0)) == 0 }
        if direct { return onChange(true) }
        if includesDescendants, !paths.isEmpty { onChange(false) }
    }

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, _, _ in
        guard let info else { return }
        let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
        // The stream is scheduled on the main queue, so the paths are used only while the callback runs.
        nonisolated(unsafe) let paths = UnsafeBufferPointer(start: eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self), count: count)
        MainActor.assumeIsolated {
            watcher.handle(paths)
        }
    }
}
