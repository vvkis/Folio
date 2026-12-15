import AppKit

/// One calendar snapshot for every visible pane and the search panel.
@MainActor final class FileDates {
    struct Labels {
        let compact: String
        let full: String
        let precise: String
        func display(full: Bool) -> String { full ? self.full : compact }
    }

    private let calendar: Calendar
    private let today: Date
    private let yesterday: Date
    private let tomorrow: Date
    private let year: Int
    private var cache = [Date: Labels]()

    init(now: Date = Date(), zone: TimeZone = .current) {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        calendar = local
        today = local.startOfDay(for: now)
        yesterday = local.date(byAdding: .day, value: -1, to: today)!
        tomorrow = local.date(byAdding: .day, value: 1, to: today)!
        year = local.component(.year, from: now)
    }

    func labels(_ date: Date?) -> Labels {
        guard let date else { return Labels(compact: "—", full: "—", precise: "—") }
        if let saved = cache[date] { return saved }
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let y = parts.year, let m = parts.month, let d = parts.day,
              let hour = parts.hour, let minute = parts.minute, let second = parts.second
        else { return labels(nil) }
        let clock = String(format: "%02d:%02d", hour, minute)
        let full = String(format: "%04d/%02d/%02d ", y, m, d) + clock
        let compact: String
        if date >= yesterday && date < tomorrow {
            compact = (date >= today ? "今天 " : "昨天 ") + clock
        } else if y == year {
            compact = "\(m)月\(d)日"
        } else {
            compact = "\(y)/\(m)/\(d)"
        }
        let result = Labels(compact: compact, full: full, precise: full + String(format: ":%02d", second))
        if cache.count >= 4096 { cache.removeAll(keepingCapacity: true) }
        cache[date] = result
        return result
    }
}

extension Browser {
    var showsFullDates: Bool { preferences.fullDates == true }

    func watchFileDates() {
        for event in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(fileClockChanged(_:)), name: event, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(fileClockChanged(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func fileClockChanged(_ notification: Notification) { refreshFileDates() }

    func refreshFileDates() {
        fileDates = FileDates()
        global?.objectWillChange.send()
        for pane in panes where pane.options.mode == .list {
            pane.needsLayout = true
            let list = pane.list
            let index = list.column(withIdentifier: .init(Field.date.rawValue))
            guard index >= 0, !list.tableColumns[index].isHidden else { continue }
            let range = list.rows(in: list.visibleRect)
            guard range.length > 0 else { continue }
            list.reloadData(forRowIndexes: IndexSet(integersIn: range.location..<NSMaxRange(range)),
                            columnIndexes: IndexSet(integer: index))
        }
    }
}
