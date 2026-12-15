import AppKit

private extension Location {
    func covers(_ location: Location) -> Bool { self == location || contains(location) }
}

extension Browser: NSMenuItemValidation {
    private var focusedVolume: Place? {
        sideState.volumes.first { $0.ejectDevice != nil && $0.target.covers(current.here) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(ejectFocusedVolume) else { return true }
        menuItem.title = focusedVolume.map { "推出“\($0.title)”" } ?? "推出"
        return focusedVolume.map { !sideState.ejecting.contains($0.id) } ?? false
    }

    @objc func ejectFocusedVolume() {
        if let volume = focusedVolume { eject(volume) }
    }

    func volumeRemoved(_ root: Location) {
        guard root.path.hasPrefix("/Volumes/") else { return }
        for pane in panes where root.covers(pane.here) && pane.online {
            if let destination = pane.pending?.0, !root.covers(destination) { continue }
            pane.offline("磁盘已推出")
        }
        SizeStore.shared.invalidate([root], subtree: true)
    }

    func eject(_ place: Place) {
        guard let device = place.ejectDevice, sideState.volumes.contains(place),
              sideState.ejecting.insert(place.id).inserted else { return }
        let root = place.target
        for pane in panes where root.covers(pane.here) {
            pane.watch = nil
            pane.cancelSizes()
            preview.invalidate(pane)
        }
        Task {
            defer {
                sideState.ejecting.remove(place.id)
                sideState.refreshVolumes()
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    // A newly mounted image may reuse the old path.
                    guard SidebarState.disks().contains(where: { $0.target == root && $0.ejectDevice == device })
                    else { throw Problem("磁盘已移除或挂载位置已改变。") }
                    try NSWorkspace.shared.unmountAndEjectDevice(at: root.url)
                }.value
                volumeRemoved(root)
            } catch {
                if testMode { FileHandle.standardError.write(Data("eject error \(error as NSError)\n".utf8)) }
                for pane in panes where root.covers(pane.here) && pane.online {
                    pane.watchDirectory()
                    pane.scheduleSizes()
                }
                let alert = NSAlert()
                alert.messageText = "无法推出“\(place.title)”"
                alert.informativeText = error.localizedDescription + "\n请关闭正在使用此磁盘的文件后再试。"
                alert.beginSheetModal(for: window) { _ in }
            }
        }
    }
}
