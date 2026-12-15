import AppKit
import SwiftUI

struct Place: Identifiable, Equatable {
    var title: String
    var icon: String
    var target: Location
    var id: String { target.key }
    var ejectDevice: dev_t?
    init(_ title: String, _ icon: String, _ target: Location) {
        self.title = title
        self.icon = icon
        self.target = target
    }
    static let standard: [Place] = [
        ("个人", "house", ""), ("桌面", "desktopcomputer", "/Desktop"), ("下载", "arrow.down.circle", "/Downloads"),
        ("文稿", "doc.text", "/Documents"), ("图片", "photo", "/Pictures"),
        ("应用程序", "square.grid.2x2", "/Applications"),
    ].map { Place($0.0, $0.1, Location(path: $0.2 == "/Applications" ? $0.2 : Preferences.home.path + $0.2)) }
}

struct SidebarData: Equatable {
    struct Tab: Equatable, Identifiable {
        let id: UUID
        let index: Int
        let title: String
        let hint: String
        let location: Location
        let pinned: Bool
    }
    var sections = SidebarSection.allCases
    var spaces = [String]()
    var space = 0
    var tabs = [Tab]()
    var selected = 0
    var favorites = [Place]()
    var servers = [Place]()
    var location = Location(path: "/")
}

@MainActor final class SidebarState: ObservableObject {
    var tabFrames = [UUID: CGRect]()
    var frames = [SidebarSection: CGRect]()
    var pickerFrame = CGRect.zero
    @Published var data = SidebarData()
    @Published var volumes = [Place("Macintosh HD", "internaldrive", Location(path: "/"))]
    func update(_ browser: Browser) {
        let book = browser.book
        let servers = browser.preferences.servers
        func title(_ loc: Location) -> String {
            if let standard = Place.standard.first(where: { $0.target == loc }) { return standard.title }
            if loc.path == "/" {
                return loc.server == nil ? "Macintosh HD" : servers.first { $0.id == loc.server }?.title ?? "/"
            }
            return (loc.path as NSString).lastPathComponent
        }
        var next = SidebarData()
        next.sections = book.sections
        next.location = browser.current.here
        next.spaces = book.spaces.map(\.name)
        next.space = book.index
        next.selected = book.space.tabs.firstIndex { $0.id == browser.current.tabID && $0.location == next.location }
            ?? book.space.tabs.firstIndex { $0.location == next.location } ?? -1
        next.tabs = book.space.tabs.enumerated().map { i, tab in
            let loc = tab.location
            let hint = servers.first { $0.id == loc.server }.map { $0.title + " · " + loc.path } ?? loc.path
            return SidebarData.Tab(
                id: tab.id, index: i, title: tab.title ?? title(loc), hint: hint,
                location: loc, pinned: tab.pinned)
        }
        next.favorites = book.favorites.map { Place(title($0), $0.server == nil ? "folder" : "network", $0) }
        next.servers = servers.map { Place($0.title, "server.rack", $0.location) }
        if data.tabs.map(\.id) != next.tabs.map(\.id) {
            let ids = Set(next.tabs.map(\.id))
            tabFrames = tabFrames.filter { ids.contains($0.key) }
        }
        if data != next { data = next }
    }
    @Published var ejecting = Set<String>()
    private var volumeRevision = 0

    nonisolated static func disks() -> [Place] {
        let keys: Set<URLResourceKey> = [.volumeLocalizedNameKey, .volumeIsEjectableKey, .volumeIsInternalKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        return urls.filter { $0.path == "/" || $0.path.hasPrefix("/Volumes/") }.map { url in
            let info = try? url.resourceValues(forKeys: keys)
            var place = Place(info?.volumeLocalizedName ?? url.lastPathComponent,
                              url.path == "/" ? "internaldrive" : "externaldrive", Location(path: url.path))
            var entry = stat()
            if url.path.hasPrefix("/Volumes/"), info?.volumeIsEjectable == true, info?.volumeIsInternal != true,
               stat(url.path, &entry) == 0 {
                place.ejectDevice = entry.st_dev
            }
            return place
        }
    }
    func refreshVolumes() {
        volumeRevision += 1
        Task { [volumeRevision] in
            let result = await Task.detached(priority: .utility) { SidebarState.disks() }.value
            if volumeRevision == self.volumeRevision { volumes = result }
        }
    }
}

extension Browser {
    func canFavorite(_ location: Location) -> Bool {
        !book.favorites.contains(location) && !(Place.standard + sideState.volumes).contains { $0.target == location }
    }

    func setFavorite(_ saved: Bool, _ location: Location) {
        guard !saved || canFavorite(location) else { return }
        editBook { book in
            if saved {
                book.favorites.append(location)
            } else {
                book.favorites.removeAll { $0 == location }
            }
        }
    }
}

@MainActor struct Sidebar: View {
    unowned let browser: Browser
    @ObservedObject var state: SidebarState
    var data: SidebarData { state.data }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(data.sections, id: \.self) { item in
                        section(item)
                            .contentShape(Rectangle())
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("sidebar")) } action: {
                                state.frames[item] = $0
                            }
                            .opacity(drag?.source == item ? 0.45 : 1)
                            .overlay {
                                if let drag, drag.source != item, destination(drag.point) == item {
                                    let above = (state.frames[item]?.midY ?? 0) < (state.frames[drag.source]?.midY ?? 0)
                                    Capsule().fill(Color.accentColor).frame(height: 3)
                                        .frame(maxHeight: .infinity, alignment: above ? .top : .bottom)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }.onChange(of: data.tabs.first(where: { $0.index == data.selected })?.id) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .task(id: tabScrollDirection) {
                let step = tabScrollDirection
                guard step != 0 else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
                    let edge = browser.sidebar.bounds.height
                    let next = step < 0
                        ? data.tabs.last { (state.tabFrames[$0.id]?.minY ?? 0) < -1 }
                        : data.tabs.first { (state.tabFrames[$0.id]?.maxY ?? 0) > edge + 1 }
                    guard let next else { return }
                    proxy.scrollTo(next.id, anchor: step < 0 ? .top : .bottom)
                }
            }
        }
        .overlay {
            if let drag = floatingLabel {
                Label(drag.title, systemImage: drag.icon)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 112)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    .position(x: max(62, min(drag.point.x, 115)), y: drag.point.y)
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: "sidebar")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 13)).buttonStyle(.plain)
        .onAppear { state.refreshVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            state.refreshVolumes()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { event in
            if let url = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                browser.volumeRemoved(Location(path: url.path))
            }
            state.refreshVolumes()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in
            state.refreshVolumes()
        }
    }

    private struct TabDrag {
        let id: UUID
        let point: CGPoint
    }
    @GestureState private var tabDrag: TabDrag?

    private var floatingLabel: (title: String, icon: String, point: CGPoint)? {
        if let tabDrag, let tab = data.tabs.first(where: { $0.id == tabDrag.id }) {
            return (tab.title, "rectangle", tabDrag.point)
        }
        if let drag { return (drag.source.title, "line.3.horizontal", drag.point) }
        return nil
    }

    private var tabScrollDirection: Int {
        guard let point = tabDrag?.point, browser.sidebar.bounds.contains(point) else { return 0 }
        if point.y < 22 { return -1 }
        return point.y > browser.sidebar.bounds.height - 22 ? 1 : 0
    }

    private func tabTarget(_ point: CGPoint, sourceID: UUID? = nil) -> Int? {
        guard browser.sidebar.bounds.contains(point), let source = data.tabs.first(where: { $0.id == (sourceID ?? tabDrag?.id) }) else { return nil }
        return data.tabs.first { tab in
            guard source.pinned == tab.pinned, let rect = state.tabFrames[tab.id] else { return false }
            let top = rect.minY - (tab.index == 0 ? 10 : 1)
            let bottom = rect.maxY + (tab.index == data.tabs.count - 1 ? 10 : 1)
            return (top...bottom).contains(point.y)
        }?.index
    }

    private struct Drag {
        let source: SidebarSection
        let point: CGPoint
    }
    @GestureState private var drag: Drag?

    private func destination(_ point: CGPoint) -> SidebarSection? {
        guard browser.sidebar.bounds.insetBy(dx: -8, dy: -8).contains(point) else { return nil }
        return data.sections.first { item in
            guard let frame = state.frames[item] else { return false }
            return (frame.minY - 8 ... frame.maxY + 8).contains(point.y)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func move(_ source: SidebarSection, to destination: SidebarSection) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            browser.book.moveSection(source, to: destination)
            state.update(browser)
            browser.saveSoon()
        }
    }

    @ViewBuilder private func section(_ item: SidebarSection) -> some View {
        switch item {
        case .workspace:
            VStack(spacing: 4) {
                heading(.workspace, help: "在当前工作区新建标签页  ⌘T") { browser.newTab() }
                VStack(spacing: 2) {
                    spacePicker
                    SwiftUI.Divider().padding(.horizontal, 9).padding(.vertical, 3)
                    ForEach(data.tabs) { tab in
                        if tab.index > 0 && !tab.pinned && data.tabs.prefix(tab.index).last?.pinned == true {
                            SwiftUI.Divider().padding(.horizontal, 9).padding(.vertical, 6)
                        }
                        tabRow(tab).id(tab.id)
                    }
                }
                .padding(5)
                .background(.background.opacity(0.46), in: RoundedRectangle(cornerRadius: 12))
            }
        case .favorites:
            VStack(spacing: 2) {
                heading(.favorites, help: "收藏当前文件夹", enabled: browser.canFavorite(data.location)) {
                    browser.setFavorite(true, data.location)
                }
                ForEach(Place.standard + data.favorites) { place in placeRow(place) }
            }
        case .locations:
            VStack(spacing: 2) {
                heading(.locations, help: "打开其他文件夹  ⌘O") { browser.openFolder() }
                ForEach(state.volumes) { place in placeRow(place) }
                ForEach(data.servers) { place in placeRow(place) }
                SwiftUI.Button {
                    browser.settings(ssh: true)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "network").frame(width: 18)
                        Text("SSH 连接…")
                        Spacer()
                    }.foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 30)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    var spacePicker: some View {
        SwiftUI.Button {
            browser.showSpaceMenu()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill").font(.system(size: 14)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(
                        Color.teal.gradient, in: RoundedRectangle(cornerRadius: 7))
                Text(data.spaces.indices.contains(data.space) ? data.spaces[data.space] : "工作区")
                    .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 22)
            }.padding(.leading, 6).padding(.trailing, 4).frame(height: 34).contentShape(Rectangle())
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("sidebar")) } action: {
            state.pickerFrame = $0
        }
        .help("切换或管理工作区")
    }

    func heading(_ item: SidebarSection, help: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let index = data.sections.firstIndex(of: item) ?? 0
        return HStack {
            HStack(spacing: 6) {
                Text(item.title).font(.system(size: 12, weight: .semibold))
                Image(systemName: "line.3.horizontal").font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .frame(height: 24).contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named("sidebar"))
                    .updating($drag) { value, drag, _ in
                        drag = Drag(source: item, point: value.location)
                    }
                    .onEnded { value in
                        if let target = destination(value.location), item != target {
                            move(item, to: target)
                        }
                    }
            )
            .help("拖动标题调整分组顺序")
            .contextMenu {
                SwiftUI.Button("上移分组") { move(item, to: data.sections[index - 1]) }.disabled(index == 0)
                SwiftUI.Button("下移分组") { move(item, to: data.sections[index + 1]) }
                    .disabled(index + 1 == data.sections.count)
            }
            SwiftUI.Button(action: action) {
                Image(systemName: "plus").font(.system(size: 11, weight: .medium)).frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }.help(help).disabled(!enabled).opacity(enabled ? 1 : 0.35)
        }.foregroundStyle(.secondary).padding(.leading, 9).padding(.trailing, 9).frame(height: 24)
    }

    func tabRow(_ tab: SidebarData.Tab) -> some View {
        let active = tab.index == data.selected
        let favorite = data.favorites.contains { $0.target == tab.location }
        return HStack(spacing: 2) {
            SwiftUI.Button {
                browser.selectTab(tab.index)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: tab.location.server == nil ? "folder" : "network")
                        .frame(width: 18).foregroundStyle(active ? Color.blue : .secondary)
                    HStack(spacing: 5) {
                        Text(tab.title).lineLimit(1).truncationMode(.middle).fontWeight(active ? .semibold : .regular)
                        if tab.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(active ? Color.accentColor : .secondary)
                                .rotationEffect(.degrees(32)).fixedSize()
                                .accessibilityLabel("已固定到当前工作区")
                        }
                    }
                    Spacer(minLength: 1)
                }.frame(height: 30).contentShape(Rectangle())
            }
            .help(tab.hint + (tab.pinned ? " · 已固定到当前工作区" : "") + " · 拖动调整标签页顺序")
            .highPriorityGesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .named("sidebar"))
                    .updating($tabDrag) { value, drag, _ in
                        drag = TabDrag(id: tab.id, point: value.location)
                    }
                    .onEnded { value in
                        guard let from = data.tabs.firstIndex(where: { $0.id == tab.id }),
                              let to = tabTarget(value.location, sourceID: tab.id), from != to else { return }
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            browser.moveTab(from, by: to - from)
                        }
                    }
            )
            if active && !tab.pinned && data.tabs.count > 1 {
                SwiftUI.Button {
                    browser.closeTab(tab.index)
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).frame(
                        width: 22, height: 24
                    ).contentShape(Rectangle())
                }.foregroundStyle(.secondary).help("关闭标签页  ⌘W")
            }
        }.padding(.leading, 9).padding(.trailing, 4)
            .background(active ? Color.blue.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("sidebar")) } action: {
                state.tabFrames[tab.id] = $0
            }
            .opacity(tabDrag?.id == tab.id ? 0.4 : 1)
            .overlay {
                if let tabDrag, let source = data.tabs.firstIndex(where: { $0.id == tabDrag.id }),
                   source != tab.index, tabTarget(tabDrag.point) == tab.index {
                    Capsule().fill(Color.accentColor).frame(height: 2)
                        .frame(maxHeight: .infinity, alignment: source > tab.index ? .top : .bottom)
                        .allowsHitTesting(false)
                }
            }
            .contextMenu {
                SwiftUI.Button {
                    browser.editBook { $0.setPin(!tab.pinned, at: tab.index) }
                } label: {
                    Label(tab.pinned ? "取消固定" : "固定到当前工作区", systemImage: tab.pinned ? "pin.slash" : "pin")
                }
                if favorite || browser.canFavorite(tab.location) {
                    SwiftUI.Button {
                        browser.setFavorite(!favorite, tab.location)
                    } label: {
                        Label(favorite ? "从个人收藏移除" : "加入个人收藏",
                              systemImage: favorite ? "star.slash" : "star")
                    }
                    SwiftUI.Divider()
                }
                SwiftUI.Button("重命名标签页…") { browser.renameTab(tab.index) }
                SwiftUI.Button("复制标签页") { browser.duplicateTab(tab.index) }
                SwiftUI.Button("上移") { browser.moveTab(tab.index, by: -1) }.disabled(data.tabs.prefix(tab.index).last?.pinned != tab.pinned)
                SwiftUI.Button("下移") { browser.moveTab(tab.index, by: 1) }.disabled(
                    data.tabs.dropFirst(tab.index + 1).first?.pinned != tab.pinned)
                SwiftUI.Divider()
                SwiftUI.Button("关闭标签页") { browser.closeTab(tab.index) }.disabled(data.tabs.count == 1 || tab.pinned)
            }
    }
    func placeRow(_ place: Place) -> some View {
        let target = place.target
        let selected = data.location == target
        let ejecting = state.ejecting.contains(place.id)
        return HStack(spacing: 0) {
            SwiftUI.Button {
                browser.current.navigate(target)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: place.icon).foregroundStyle(.blue).frame(width: 18)
                    Text(place.title).lineLimit(1).truncationMode(.middle)
                        .fontWeight(selected ? .semibold : .regular)
                    Spacer(minLength: 1)
                }.padding(.leading, 14).padding(.trailing, place.ejectDevice == nil ? 14 : 2)
                    .frame(height: 30).contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(target.path)
            if place.ejectDevice != nil {
                SwiftUI.Button { browser.eject(place) } label: {
                    if ejecting {
                        ProgressView().controlSize(.small).frame(width: 26, height: 26)
                    } else {
                        Image(systemName: "eject.fill").font(.system(size: 12))
                            .frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                }.foregroundStyle(.secondary).padding(.trailing, 5)
                    .help("推出“\(place.title)”").accessibilityLabel("推出“\(place.title)”")
            }
        }
        .disabled(ejecting)
        .background(selected ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            if place.ejectDevice != nil {
                SwiftUI.Button("推出“\(place.title)”", systemImage: "eject.fill") { browser.eject(place) }
                SwiftUI.Divider()
            }
            SwiftUI.Button("在新标签页打开") { browser.newTab(at: target) }
            SwiftUI.Button("在下一窗格打开") { browser.openNext(from: browser.current, folder: target) }
            let pinned = data.tabs.contains { $0.pinned && $0.location == target }
            SwiftUI.Button(pinned ? "取消工作区固定" : "固定到当前工作区") {
                browser.setWorkspaceFolder(target, pinned: !pinned)
            }
            if data.favorites.contains(place) {
                SwiftUI.Button("从个人收藏移除") { browser.setFavorite(false, target) }
            }
        }
    }
}
