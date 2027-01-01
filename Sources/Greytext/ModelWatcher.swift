import Foundation

/// Watch both the file and its directory because installers often replace
/// weights atomically. Coalesce bursts before validating the new contents.
final class ModelWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?

    func watch(_ url: URL, changed: @escaping () -> Void) {
        stop()
        for target in [url.deletingLastPathComponent(), url] {
            let fd = open(target.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.pending?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.watch(url, changed: changed)
                    changed()
                }
                self.pending = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        sources.forEach { $0.cancel() }
        sources = []
    }
    deinit { stop() }
}
