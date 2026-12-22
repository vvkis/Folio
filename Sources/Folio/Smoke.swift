#if DEBUG
    import AppKit
    import Quartz

    extension Browser {
        func smokeTest() async {
            func pause(_ duration: UInt64 = 350) async { try? await Task.sleep(nanoseconds: duration * 1_000_000) }
            func check(_ condition: Bool, _ name: String) {
                FileHandle.standardError.write(Data("\(condition ? "PASS" : "FAIL") \(name)\n".utf8))
                if !condition { exit(1) }
            }
            func snapshot(_ view: NSView, _ name: String) {
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: ".build/\(name).png"))
            }
            await pause(900)
            snapshot(canvas, "window")
            let p = current
            check(p.online && p.list.numberOfRows > 0, "local listing")
            if CommandLine.arguments.contains("--check-search") {
                focus(2)
                let folder = current.here
                let sample = folder.child("finder-design.md")
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: scratch) }
                searchIndex = SearchIndex(file: scratch.appendingPathComponent("test.sqlite"))
                do { try await searchIndex.replace(folder, Local.list(folder)) }
                catch { check(false, error.localizedDescription) }
                beginSearch(all: false)
                search.stringValue = "DESIGN"
                applySearch()
                await pause()
                let cell = current.list.view(atColumn: 0, row: 0, makeIfNecessary: true) as? FileCell
                let label = cell?.text.attributedStringValue
                check(current.visible.count == 2 && label?.attribute(.backgroundColor, at: 7, effectiveRange: nil) != nil,
                      "local filter highlights matched characters")
                snapshot(canvas, "filter-highlight")
                globalSearch()
                search.stringValue = "finder-design ext:md"
                applySearch()
                for _ in 0..<40 where global?.results.isEmpty == true { await pause(100) }
                check(global?.results.filter { $0.path == sample.path }.count == 1, "merged search shows one sample")
                snapshot(canvas, "global-highlight")
                endSearch()
                settings()
                await pause()
                if let body = settingsWindow?.contentView {
                    let point = NSPoint(x: body.bounds.midX, y: body.isFlipped ? 66 : body.bounds.height - 66)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = NSEvent.mouseEvent(with: type, location: body.convert(point, to: nil), modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settingsWindow!.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                        NSApp.postEvent(event, atStart: false)
                    }
                    await pause()
                    snapshot(body, "index-settings")
                }
                closeSettings()
                NSApp.terminate(nil)
                return
            }
            if CommandLine.arguments.contains("--check-space") {
                focus(2)
                let docs = current
                guard let doc = docs.visible.first(where: { $0.entry.name.hasSuffix(".md") }) else { exit(1) }
                docs.list.selectRowIndexes([docs.list.row(forItem: doc)], byExtendingSelection: false)
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                await pause(200)
                let panel = QLPreviewPanel.shared()!
                func post(_ type: NSEvent.EventType, _ target: NSWindow, code: UInt16 = 49,
                          repeated: Bool = false) {
                    let text = code == 49 ? " " : ""
                    let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                        context: nil, characters: text, charactersIgnoringModifiers: text,
                        isARepeat: repeated, keyCode: code)!
                    NSApp.postEvent(event, atStart: false)
                }
                post(.keyDown, window)
                post(.keyUp, window)
                await pause(650)
                check(preview.visible && panel.dataSource === preview, "tap keeps Quick Look open")
                post(.keyDown, panel)
                post(.keyUp, window)
                await pause()
                check(!preview.visible, "second tap dismisses")
                post(.keyDown, window)
                await pause(450)
                post(.keyDown, panel, repeated: true)
                post(.keyDown, panel, repeated: true)
                await pause(120)
                check(preview.visible, "auto-repeat cannot toggle")
                post(.keyDown, panel, code: 126)
                await pause(250)
                check(preview.currentURL?.pathExtension == "html", "arrows while holding")
                post(.keyUp, panel)
                await pause()
                check(!preview.visible, "release in Quick Look closes held preview")
                post(.keyDown, window)
                await pause(400)
                post(.keyDown, panel, code: 53)
                await pause()
                post(.keyDown, window, repeated: true)
                post(.keyUp, window)
                await pause(150)
                check(!preview.visible, "Esc cancels hold without repeat reopening")
                quick()
                await pause(400)
                post(.keyUp, panel)
                await pause(100)
                check(preview.visible, "unrelated release leaves toolbar preview open")
                preview.dismiss()
                NSApp.terminate(nil)
                return
            }
            if CommandLine.arguments.contains("--check-eject") {
                let path = ProcessInfo.processInfo.environment["FOLIO_EJECT_FIXTURE"] ?? ""
                guard path.hasPrefix("/Volumes/FolioTest-"),
                      let volume = sideState.volumes.first(where: { $0.target.path == path && $0.ejectDevice != nil })
                else { check(false, "missing disposable image"); return }
                check(sideState.volumes.contains { $0.target.path == "/" && $0.ejectDevice == nil }, "no system eject")
                let left = current.here
                focus(1)
                current.navigate(volume.target)
                await pause()
                check(current.online && current.here == volume.target, "browse mounted installer")
                FileHandle.standardError.write(Data("window id \(window.windowNumber)\n".utf8))
                await pause(700)
                ejectFocusedVolume()
                check(sideState.ejecting.contains(volume.id), "eject command started")
                for _ in 0..<80 {
                    if !sideState.volumes.contains(volume) && sideState.ejecting.isEmpty { break }
                    await pause(100)
                }
                check(!sideState.volumes.contains(volume) && !FileManager.default.fileExists(atPath: path), "eject removes volume")
                check(!current.online && panes[0].here == left && panes[0].online, "only affected pane goes offline")
                NSApp.terminate(nil)
                return
            }
            if CommandLine.arguments.contains("--check-layout") {
                func fits(_ n: Int) -> Bool {
                    let frames = shown.map { panes[$0].convert(panes[$0].bounds, to: host) }
                    return frames.count == n && frames.enumerated().allSatisfy { i, frame in
                        frame.width >= 220 && frame.height >= 139 && host.bounds.contains(frame)
                            && !frames.prefix(i).contains(where: { $0.intersects(frame) })
                    }
                }
                for n in [1, 2, 3, 4, 1, 2, 4, 2] {
                    preferences.layout = n
                    arrange()
                    await pause(100)
                    check(fits(n), "visible, non-overlapping panes x\(n)")
                }
                let originalFrame = window.frame
                splits["main"]!.setPosition(405, ofDividerAt: 0)
                await pause(150)
                check(abs(panes[0].frame.width - 405) <= 1, "divider adjustment")
                window.setContentSize(window.minSize)
                await pause()
                check(fits(2), "minimum width")
                window.setFrame(originalFrame, display: true)
                await pause()
                check(fits(2) && abs(panes[0].frame.width - 405) < 2, "restore divider")
                focus(1)
                check(abs(panes[0].frame.width - 405) <= 1, "focus retains temporary size")
                let originalTab = book.tab.id
                newTab()
                selectTab(book.space.tabs.firstIndex { $0.id == originalTab }!)
                await pause()
                check(fits(2) && abs(panes[0].frame.width - 405) <= 1, "directory tabs keep the split")
                splits["main"]!.setPosition(405, ofDividerAt: 0)
                let first = panes[0].here
                let second = current.here
                let other = panes[2].here
                setWorkspaceFolder(other, pinned: true)
                selectTab(book.space.pinIndex(for: other)!)
                await pause()
                check(current.here == other && panes[0].here == first && fits(2), "pin opens in focused pane")
                check(abs(panes[0].frame.width - 405) <= 1, "folder changes keep temporary size")

                current.navigate(second)
                await pause()
                check(!book.tab.pinned && current.index == 1 && panes[0].here == first && current.here == second
                      && book.space.pinIndex(for: other) != nil && fits(2), "leave pinned pane without losing split")
                preferences.layout = 4
                arrange()
                focus(3)
                zoom()
                zoom()
                check(fits(4) && current.index == 3, "restore four panes after zoom")
                check(abs(panes[0].frame.width - panes[1].frame.width) <= 1 &&
                      abs(panes[1].frame.height - panes[3].frame.height) <= 1, "four equal panes")
                let unchanged = Array(panes.prefix(3).map(\.here))
                let pinIndex = book.space.pinIndex(for: other)!
                selectTab(pinIndex)
                await pause()
                check(current.index == 3 && current.here == other && fits(4) &&
                      Array(panes.prefix(3).map(\.here)) == unchanged, "fourth pane opens directory without layout change")
                focus(0)
                selectTab(pinIndex)
                await pause()
                check(current.here == other && panes[3].here == other && fits(4), "repeat same pin in another pane")
                preferences.layout = 2
                arrange()
                focus(0)
                check(shown == [0, 1] && fits(2), "focus keeps visible slots stable")
                let green = window.standardWindowButton(.zoomButton)!
                check(green.superview!.bounds.contains(green.frame) && green.isEnabled &&
                      window.collectionBehavior.contains([.fullScreenPrimary, .fullScreenAllowsTiling]), "native green button")
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                await pause(300)
                FileHandle.standardError.write(Data("window id \(window.windowNumber)\n".utf8))
                await pause(850)
                func doubleClickTitle() async {
                    let event = NSEvent.mouseEvent(with: .leftMouseDown,
                        location: title.convert(NSPoint(x: 6, y: 8), to: nil), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 2, clickCount: 2, pressure: 1)!
                    NSApp.postEvent(event, atStart: false)
                    await pause(1300)
                }
                let beforeZoom = window.frame
                let desktop = window.screen!.visibleFrame
                let windowID = window.windowNumber
                await doubleClickTitle()
                check(!window.styleMask.contains(.fullScreen) && window.windowNumber == windowID &&
                      window.frame.equalTo(desktop) && fits(2), "double-click fills same desktop")
                await doubleClickTitle()
                check(!window.styleMask.contains(.fullScreen) && window.windowNumber == windowID &&
                      window.frame.equalTo(beforeZoom) && fits(2), "double-click restores original frame")
                NSApp.terminate(nil)
                return
            }
            if CommandLine.arguments.contains("--check-settings") {
                func click(_ view: NSView, _ point: NSPoint? = nil) async {
                    let target = view.window!
                    let location = view.convert(point ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                        NSApp.postEvent(event, atStart: false)
                    }
                    await pause(240)
                }
                let original = current.here
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                await pause(200)
                await click(tools.buttons[1])
                for _ in 0..<10 where settingsWindow?.isVisible != true { await pause(100) }
                check(settingsWindow?.isVisible == true && window.attachedSheet == nil, "nonmodal settings")
                await click(history.buttons[0])
                check(settingsWindow == nil && current.here == original, "back without navigating")
                settings()
                await click(tools.buttons[1])
                check(settingsWindow == nil, "gear dismisses without reopening")
                settings()
                await click(panes[1], NSPoint(x: panes[1].bounds.maxX - 50, y: panes[1].bounds.midY))
                check(settingsWindow == nil && current === panes[1], "outside click also activates pane")
                settings()
                let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: settingsWindow!.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
                NSApp.postEvent(escape, atStart: false)
                await pause(200)
                check(settingsWindow == nil, "escape closes settings")
                check(window.firstResponder === current.grid && (!NSApp.isActive || window.isKeyWindow), "escape restores focus")
                settings()
                settingsWindow?.performClose(nil)
                check(settingsWindow == nil, "native close")
                settings()
                await pause(180)
                let body = settingsWindow!.contentView!
                await click(body, NSPoint(x: 54, y: body.isFlipped ? 31 : body.bounds.height - 31))
                check(settingsWindow == nil, "return button")
                settings()
                let editor = NSWindow()
                settingsWindow!.beginSheet(editor) { _ in }
                await pause()
                await click(panes[0])
                check(settingsWindow?.attachedSheet === editor && current === panes[1], "protect editor")
                settingsWindow!.endSheet(editor)
                await pause()
                newTab(at: original)
                check(settingsWindow == nil && book.space.tabs.count == 2, "new tab detaches old settings")
                NSApp.terminate(nil)
                return
            }
            if CommandLine.arguments.contains("--check-toolbar") {
                check(!actions.buttons[0].isEnabled && !showHidden, "initial controls")
                p.list.selectRowIndexes([0], byExtendingSelection: false)
                let selected = p.selected
                tools.buttons[0].performClick(nil)
                await pause()
                check(actions.buttons[0].isEnabled && selected != nil, "preview available")
                check(showHidden && p.visible.contains { $0.entry.hidden } && hiddenItem.state == .on, "show hidden")
                hint.present(for: tools.buttons[0])
                await pause(450)
                check(!hint.isHidden, "toolbar hover hint")
                FileHandle.standardError.write(Data("window id \(window.windowNumber)\n".utf8))
                await pause(800)
                hint.dismiss()
                tools.buttons[0].performClick(nil)
                check(!showHidden && !p.visible.contains { $0.entry.hidden } && p.selected === selected, "hide and retain selection")
                editBook { $0.setPin(true, at: 0) }
                let pinned = book.tab.id
                newTab(at: p.here.child("crates"))
                createSpace("临时", copy: false)
                newTab(at: Location(path: FileManager.default.currentDirectoryPath))
                selectSpace(0)
                check(book.space.tabs.count == 1 && book.tab.id == pinned, "only pinned survives")
                selectSpace(1)
                check(book.space.tabs.count == 1 && book.tab.location.path == Preferences.home.path, "empty fallback")
                NSApp.terminate(nil)
                return
            }
            check(p.list.visibleRect.minY <= 0, "first row below header")
            check(p.root.contains { $0.entry.folder && ($0.entry.bytes ?? 0) > 0 }, "visible folder sizes")
            guard let crates = p.root.first(where: { $0.entry.name == "crates" }) else { exit(1) }
            p.list.expandItem(crates)
            await pause()
            check(crates.children != nil, "lazy expansion")
            guard let core = crates.displayed.first(where: { $0.entry.name == "core" }) else { exit(1) }
            p.list.expandItem(core)
            await pause()
            guard let cargo = core.displayed.first(where: { $0.entry.name == "Cargo.toml" }) else { exit(1) }
            p.list.selectRowIndexes([p.list.row(forItem: cargo)], byExtendingSelection: false)
            var o = p.options
            o.field = .size
            o.descending = true
            p.change(o)
            check(p.selected === cargo && p.list.isItemExpanded(core), "sorted tree selection")
            snapshot(canvas, "expanded")
            let project = Location(path: FileManager.default.currentDirectoryPath)
            editBook { book in
                book.space.name = "项目开发"
                book.favorites = [project]
                for location in [project.child("Sources"), project.child("Tests"), project.child("docs")] {
                    book.space.tabs.append(BrowserTab(at: location, defaults: Options()))
                }
            }
            await pause()
            check(
                sideState.data.tabs.count == 4 && sideState.data.favorites.first?.target == project,
                "sidebar tabs and favorite")
            check(!sideState.data.tabs[0].pinned, "favorite parent does not pin child")
            let pinnedFolder = p.here
            let context = NSMenu()
            p.populateMenu(context, clicked: nil, directory: pinnedFolder)
            check(context.items.prefix(2).map(\.title) == ["固定到当前工作区", "加入个人收藏"], "separate pin and favorite actions")
            context.performActionForItem(at: 1)
            setFavorite(true, pinnedFolder)
            check(!sideState.data.tabs[0].pinned && book.favorites.count == 2, "favorite alone does not pin")
            context.performActionForItem(at: 0)
            check(sideState.data.tabs[0].pinned, "workspace action pins active tab")
            focus(1)
            check(sideState.data.tabs[0].pinned, "workspace pin survives focus change")
            check(sideState.data.location == panes[1].here && sideState.data.location != pinnedFolder,
                  "sidebar selection follows pane focus")
            focus(0)
            editBook { $0.space.tabs[0].title = "Example" }
            await pause()
            check(sideState.data.location == pinnedFolder, "sidebar selection returns to favorite")
            if CommandLine.arguments.contains("--check-pins") {
                newTab()
                await pause(450)
                check(sideState.data.tabs[0].pinned && !sideState.data.tabs[1].pinned &&
                      sideState.data.tabs[0].location == sideState.data.tabs[1].location, "new same-path tab remains unpinned")
                hint.present(for: tools.buttons[0])
                await pause(450)
                check(!hint.isHidden, "toolbar hover hint")
                FileHandle.standardError.write(Data("window id \(window.windowNumber)\n".utf8))
                await pause(500)
                setFavorite(false, pinnedFolder)
                check(book.space.tabs[0].pinned && !book.favorites.contains(pinnedFolder), "unfavorite keeps pin")
                selectTab(0)
                await pause(300)
                current.navigate(project)
                await pause(400)
                check(!book.tab.pinned && current.here == project && book.space.tabs[0].pinnedLocation == pinnedFolder,
                      "navigation leaves pinned folder intact")
                NSApp.terminate(nil)
                return
            }
            snapshot(canvas, "sidebar")
            editBook { $0.space.tabs[0].title = "Very long title for a pinned directory in the sidebar" }
            await pause(200)
            snapshot(canvas, "long-pin")
            editBook { $0.space.tabs[0].title = nil }
            p.populateMenu(context, clicked: nil, directory: pinnedFolder)
            check(context.items.prefix(2).map(\.title) == ["取消工作区固定", "从个人收藏移除"], "independent removal actions")
            context.performActionForItem(at: 1)
            check(sideState.data.tabs[0].pinned, "unfavorite leaves tab pinned")
            context.performActionForItem(at: 0)
            p.populateMenu(context, clicked: core, directory: pinnedFolder)
            let favoriteIndex = context.indexOfItem(withTitle: "加入个人收藏")
            check(favoriteIndex >= 0, "folder favorite action")
            context.performActionForItem(at: favoriteIndex)
            check(book.favorites.last == core.entry.location && !book.favorites.contains(pinnedFolder),
                  "favorite uses clicked child")
            setFavorite(false, core.entry.location)
            p.populateMenu(context, clicked: cargo, directory: pinnedFolder)
            check(!context.items.contains { $0.title.contains("收藏") }, "file has no folder favorite action")
            check(!sideState.data.tabs[0].pinned, "unpin clears badge")
            func dateCell() -> DetailCell? {
                p.list.view(atColumn: p.list.column(withIdentifier: .init(Field.date.rawValue)),
                            row: p.list.row(forItem: cargo), makeIfNecessary: true) as? DetailCell
            }
            let labels = fileDates.labels(cargo.entry.modified)
            check(dateCell()?.detail.stringValue == labels.compact && dateCell()?.toolTip == labels.precise,
                  "compact date with precise tooltip")
            preferences.fullDates = true
            refreshFileDates()
            await pause(200)
            check(dateCell()?.detail.stringValue == labels.full && p.list.tableColumns[1].width == 146
                  && p.selected === cargo && p.list.isItemExpanded(core), "live full dates preserve tree")
            preferences.fullDates = false
            refreshFileDates()
            let picked = ListLayout(order: [.name, .size, .date], widths: [Field.date.rawValue: 166])
            p.saveLayout(picked)
            moveTab(3, by: -3)
            await pause()
            check(p.list.tableColumns[1].identifier.rawValue == Field.size.rawValue && p.selected === cargo
                && book.space.selected == 1, "column and tab reorder preserve selection")
            check(panes[1].fileLayout == picked && preferences.folderLayouts?.count == 1, "child inherits columns")
            preferences.fullDates = true
            refreshFileDates()
            await pause(100)
            check(p.list.tableColumns[2].width == 166 && dateCell()?.detail.stringValue == labels.full,
                  "custom date width after reorder and date toggle")
            preferences.fullDates = false
            refreshFileDates()
            snapshot(canvas, "columns-reordered")
            let savedFrame = window.frame
            window.setContentSize(NSSize(width: 870, height: 630))
            await pause()
            check(p.list.tableColumns[2].isHidden && !p.list.tableColumns[1].isHidden,
                  "narrow pane hides date by field")
            window.setFrame(savedFrame, display: true)
            await pause()
            check(!p.list.tableColumns[2].isHidden && p.list.tableColumns[2].width == 166
                  && preferences.folderLayouts?.count == 1, "resize restores columns without writing")
            moveTab(0, by: 3)
            focus(p.index)
            searchButton.performClick(nil)
            check(current.searching && search.currentEditor() != nil, "toolbar search takes focus")
            search.stringValue = "finder-design"
            applySearch()
            check(p.fileLayout == ListLayout(), "search ignores folder columns")
            p.saveLayout(ListLayout(order: [.date, .name, .size]))
            check(preferences.columns(at: p.here) == picked, "search leaves folder columns unchanged")
            scope.selectedSegment = 1
            changeScope()
            check(p.selected === cargo && p.list.isItemExpanded(core), "filter preserves original selection")
            endSearch()
            p.saveLayout(nil)
            editBook { $0.moveSection(.locations, to: .workspace) }
            await pause()
            check(sideState.data.sections == [.locations, .workspace, .favorites], "sidebar group order")
            snapshot(canvas, "reordered")
            editBook { $0.moveSection(.locations, to: .favorites) }
            editBook { book in
                book.space.name = "默认工作区"
                book.favorites = []
                book.space.tabs.removeLast(3)
            }
            for mode in [Mode.icons, .columns, .gallery, .list] {
                o.mode = mode
                p.change(o)
                await pause(100)
                snapshot(canvas, mode.rawValue)
            }
            check(p.selected === cargo && p.list.isItemExpanded(core), "round-trip tree")
            p.enter(core)
            await pause()
            check(p.here == core.entry.location, "enter folder")
            travel(-1)
            await pause(700)
            check(p.selected?.entry.name == "Cargo.toml", "back with expanded selection")
            preferences.layout = 4
            arrange()
            focus(3)
            zoom()
            zoom()
            preferences.layout = 2
            arrange()
            check(shown == [0, 1] && preferences.active == 1, "layout focus")
            preferences.layout = 4
            arrange()
            await pause()
            snapshot(canvas, "four")
            settings()
            await pause(650)
            if let body = settingsWindow?.contentView { snapshot(body, "settings") }
            closeSettings()
            await pause()
            check(panes.allSatisfy(\.online), "four live panes")
            focus(2)
            let docs = current
            let doc = docs.visible.first { $0.entry.name.hasSuffix(".md") }!
            docs.list.selectRowIndexes([docs.list.row(forItem: doc)], byExtendingSelection: false)
            let origin = docs.listScroll.contentView.bounds.origin
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            await pause(300)
            quick()
            await pause(1200)
            let panel = QLPreviewPanel.shared()!
            check(
                preview.visible && panel.dataSource === preview
                    && panel.currentPreviewItem?.previewItemURL?.path == doc.entry.location.path,
                "native Quick Look")
            func key(_ code: UInt16) -> NSEvent {
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            }
            _ = preview.handles(key(126))
            await pause(350)
            check(
                preview.currentURL?.pathExtension == "html" && docs.selected?.entry.ext == "html",
                "Quick Look follows arrow")
            _ = preview.handles(key(49))
            await pause(500)
            check(
                !preview.visible && docs.listScroll.contentView.bounds.origin == origin, "space restores position")
            preferences.layout = 1
            preferences.active = 0
            arrange()
            for i in 0...2 {
                let source = current
                openNext(from: source)
                await pause()
                check(
                    current.index == i + 1 && current.here == source.here && shown.contains(i + 1),
                    "open next from \(i+1)")
            }
            openNext(from: current)
            await pause()
            check(window.attachedSheet != nil && current.index == 3, "pane four shows alert")
            if let alert = window.attachedSheet { window.endSheet(alert) }
            await pause()
            let base = FileManager.default.currentDirectoryPath
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                let index = SearchIndex(file: scratch.appendingPathComponent("test.sqlite"))
                let dir = Location(path: base + "/docs")
                try await index.replace(dir, Local.list(dir))
                let result = try await index.search("finder-design ext:md")
                let docPath = dir.child("finder-design.md").path
                check(result.items.filter { $0.path == docPath }.count == 1, "merged global search")
                if let item = result.items.first(where: { $0.path == docPath }) {
                    current.navigate(dir, reveal: item.path)
                    await pause()
                    check(current.selected?.entry.location.path == docPath, "locate search result")
                }
                let (spotlight, _) = try await SearchIndex.systemHits(
                    SearchQuery("finder-design ext:md"), fuzzy: false)
                print("Spotlight indexed design:", spotlight.contains { $0.path == docPath })
            } catch { check(false, error.localizedDescription) }
            do {
                let folder = scratch.appendingPathComponent("watch")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("replace.txt")
                try Data([1]).write(to: file)
                current.navigate(Location(path: folder.path), reveal: file.path)
                await pause(350)
                check(current.selected != nil, "select file before replacement")
                try Data([1, 2, 3]).write(to: file, options: .atomic)
                await pause(1100)
                check(
                    current.selected == nil && current.visible.first?.entry.bytes == 3,
                    "watcher invalidates replaced selection")
                travel(-1)
                await pause()
            } catch { check(false, error.localizedDescription) }
            try? FileManager.default.removeItem(at: scratch)
            let originalFrame = host.frame
            beginSearch(all: false)
            search.stringValue = "finder-design"
            applySearch()
            check(current.visible.count == 2 && host.frame == originalFrame, "toolbar filters in place")
            globalSearch()
            await pause(550)
            check(global?.text == "finder-design" && current.query.isEmpty && resultsPanel != nil && settingsWindow == nil,
                "global overlay keeps query")
            snapshot(canvas, "search")
            beginSearch(all: false)
            check(current.query == "finder-design" && resultsPanel == nil, "switch back to local filter")
            endSearch()
            check(!current.searching && current.query.isEmpty && host.frame == originalFrame, "dismiss toolbar search")
            await pause(400)
            editBook { $0.setPin(true, at: 0) }
            var expectedPaths = panes.map(\.here)
            // Returning to the workspace opens its pinned directory only in the focused pane.
            expectedPaths[preferences.active] = book.tab.location
            let originalID = book.tab.id
            let originalFocus = preferences.active
            let baseDir = FileManager.default.currentDirectoryPath
            newTab(at: Location(path: baseDir + "/Sources"))
            await pause(400)
            check(
                book.space.tabs.count == 2 && current.here.path == baseDir + "/Sources" && preferences.layout == 4,
                "independent tab")
            editBook { $0.tab.title = "源代码" }
            createSpace("开发", copy: true)
            await pause()
            check(book.index == 1 && book.space.tabs.count == 2 && book.tab.title == "源代码", "save workspace as")
            editBook { $0.setPin(false, at: 0) }
            closeTab(0)
            await pause(150)
            check(book.space.tabs.count == 1 && book.space.selected == 0, "close inactive tab")
            selectSpace(0)
            check(book.space.tabs.count == 1 && book.tab.pinned, "switch back to original workspace")
            await pause(600)
            check(
                book.tab.id == originalID && panes.map(\.here) == expectedPaths && preferences.layout == 4
                    && preferences.active == originalFocus, "restore pin in focused pane and preserve other paths and layout")
            toggleSidebar()
            check(sidebar.isHidden && host.frame.minX == 0, "hide navigation")
            toggleSidebar()
            newTab(at: Location(path: baseDir + "/Sources"))
            editBook { $0.tab.title = "源代码" }
            duplicateTab(1)
            await pause()
            moveTab(book.space.selected, by: 1)
            check(book.space.selected == 2 && book.tab.title == "源代码 副本", "tab duplicate and reorder")
            closeTab(2)
            selectTab(0)
            await pause(600)
            snapshot(canvas, "workspace")
            editBook { $0.setPin(false, at: 0) }
            await exerciseSizes(check)
            NSApp.terminate(nil)
        }
    }
#endif

#if DEBUG
    extension Browser {
        func exerciseSizes(_ check: (Bool, String) -> Void) async {
            let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
                ".build/" + UUID().uuidString)
            let folder = Location(path: dir.path)
            let deep = dir.appendingPathComponent("item0/one/two/three")
            let file = deep.appendingPathComponent("content")
            let store = SizeStore.shared
            func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
            do {
                defer { try? FileManager.default.removeItem(at: dir) }
                try await Task.detached {
                    try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
                    for i in 1...75 {
                        let child = dir.appendingPathComponent("item" + String(i))
                        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
                        try Data(repeating: 1, count: i).write(to: child.appendingPathComponent("file"))
                    }
                    try Data([0]).write(to: file)
                }.value
                for p in panes {
                    p.state.directories[folder.key] = DirectoryState(options: Options())
                    p.navigate(folder)
                }
                await wait(900)
                let p = current
                let before = p.measured.count
                check(before > 0 && before < 76, "viewport demand")
                p.list.scrollRowToVisible(75)
                await wait(450)
                check(p.measured.count > before, "scroll adds work")
                let n = p.visible.first { $0.entry.name == "item0" }!
                let a = store.scans
                let h = store.hits
                let j = store.joins
                var o = p.options
                o.field = .size
                o.descending = true
                for pane in panes { pane.change(o) }
                for _ in 0..<100 where panes.contains(where: { $0.root.contains(where: { $0.total == nil }) }) {
                    await wait(60)
                }
                await wait(450)
                check(
                    panes.allSatisfy {
                        $0.visible.first?.entry.bytes == 75 && $0.root.allSatisfy { $0.total != nil }
                    }, "four panes size sort")
                print(
                    "sort scans", store.scans - a, "hits", store.hits - h, "merged", store.joins - j, "peak",
                    store.peak)
                let previous = store.scans
                try await Task.detached {
                    for i in 0..<300 {
                        let temp = deep.appendingPathComponent("event" + String(i))
                        try Data([1]).write(to: temp)
                        try FileManager.default.removeItem(at: temp)
                        if i % 10 == 0 { try await Task.sleep(nanoseconds: 25_000_000) }
                    }
                    try Data(repeating: 4, count: 123).write(to: file)
                }.value
                for _ in 0..<70 where n.entry.bytes != 123 { await wait(80) }
                await wait(450)
                print("burst scans", store.scans - previous)
                check(
                    n.entry.bytes == 123 && panes.allSatisfy { $0.visible.first?.entry.bytes == 123 },
                    "deep FSEvents and resort")
                let start = store.scans
                for pane in panes { pane.navigate(folder) }
                await wait(750)
                check(
                    store.scans == start && panes.allSatisfy { $0.root.allSatisfy { $0.total != nil } },
                    "four pane warm cache")
                for _ in 0..<20 {
                    p.navigate(folder.child("item0"))
                    p.navigate(folder)
                }
                p.navigate(folder.child("item75"))
                await wait(750)
                check(p.here == folder.child("item75") && p.visible.first?.entry.bytes == 75, "rapid navigation")
                for pane in panes {
                    pane.navigate(Location(path: FileManager.default.currentDirectoryPath + "/docs"))
                }
                await wait(300)
            } catch { check(false, error.localizedDescription) }
        }
    }
#endif
