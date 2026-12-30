import CoreServices
import Foundation

/// Reports directories whose contents change anywhere below a path, using FSEvents.
@safe nonisolated final class FolderWatcher: @unchecked Sendable {
    private final class Handler: Sendable {
        let onChange: @Sendable ([String]) -> Void

        init(_ onChange: @escaping @Sendable ([String]) -> Void) {
            self.onChange = onChange
        }
    }

    private let handler: Handler
    private var stream: FSEventStreamRef?

    init(path: String, onChange: @escaping @Sendable ([String]) -> Void) {
        handler = Handler(onChange)

        var context = unsafe FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info = unsafe info else { return }
            let handler = unsafe Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafe Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            handler.onChange(paths as? [String] ?? [])
        }

        guard let stream = unsafe FSEventStreamCreate(
            nil,
            callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            // The app's own deletions are already reflected in the results.
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagIgnoreSelf)
        ) else { return }

        unsafe FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        unsafe FSEventStreamStart(stream)
        unsafe self.stream = stream
    }

    deinit {
        guard let stream = unsafe stream else { return }
        unsafe FSEventStreamStop(stream)
        unsafe FSEventStreamInvalidate(stream)
        unsafe FSEventStreamRelease(stream)
    }
}
