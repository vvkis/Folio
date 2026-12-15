import Foundation

/// Watch only the displayed local directory. Work is coalesced so a batch of
/// changes results in one enumeration and one SQLite transaction.
final class DirectoryWatch {
    private let source: DispatchSourceFileSystemObject
    private var pending: DispatchWorkItem?
    init?(_ location: Location, changed: @escaping () -> Void) {
        guard location.server == nil, location.path != Preferences.support.path else { return nil }
        let fd = open(location.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke, .attrib], queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            pending?.cancel()
            let work = DispatchWorkItem(block: changed)
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        source.resume()
    }
    deinit {
        pending?.cancel()
        source.cancel()
    }
}
