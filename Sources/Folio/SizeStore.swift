import AppKit
import CoreServices

@MainActor final class SizeStore {
    static let shared = SizeStore()
    struct Cached {
        let total: Total
        let time: TimeInterval
        let identity: String
        var stale = false
    }
    final class Job {
        let entry: Entry
        let remote: SFTP?
        let manual: Bool
        var priority: Int
        var listeners = [ObjectIdentifier: (Total?) -> Void]()
        var task: Task<Void, Never>?
        init(_ entry: Entry, _ remote: SFTP?, _ manual: Bool, _ priority: Int) {
            self.entry = entry
            self.remote = remote
            self.manual = manual
            self.priority = priority
        }
    }
    private var cache = [Location: Cached]()
    // FIFO slots keep the limit strict even when one walk seeds thousands of paths.
    private var slots = [Location]()
    private var cursor = 0
    private func put(_ value: Cached, for key: Location) {
        if cache[key] == nil {
            if slots.count < limit {
                slots.append(key)
            } else {
                cache[slots[cursor]] = nil
                slots[cursor] = key
                cursor = (cursor + 1) % limit
            }
        }
        cache[key] = value
    }
    private var jobs = [Location: Job]()
    private var waiting = [[Job](), [Job](), [Job]()]
    private var active = 0
    private var pumping = false
    private var stream: FSEventStreamRef?
    private(set) var scans = 0, hits = 0, joins = 0, peak = 0
    let panes = NSHashTable<Pane>.weakObjects()
    func recordHit() { hits += 1 }
    var lifetime: TimeInterval = 600
    var limit = 100_000

    func cached(_ entry: Entry) -> Cached? {
        guard var value = cache[entry.location] else { return nil }
        if value.identity != entry.identity { return nil }
        if ProcessInfo.processInfo.systemUptime - value.time >= lifetime { value.stale = true }
        return value
    }

    // Search results must never schedule walks, even for visible rows.
    func knownSize(_ hit: SearchHit) -> Total? {
        guard hit.folder, let identity = hit.folderIdentity,
              let value = cache[Location(path: hit.path)],
              value.identity == identity,
              !value.stale, value.total.failure == nil,
              ProcessInfo.processInfo.systemUptime - value.time < lifetime else { return nil }
        return value.total
    }

    func request(
        _ e: Entry, owner: ObjectIdentifier, priority: Int, remote: SFTP?, manual: Bool,
        done: @escaping (Total?) -> Void
    ) {
        let key = e.location
        if let old = cached(e), !old.stale {
            hits += 1
            done(old.total)
            return
        }
        if let job = jobs[key] {
            if job.listeners[owner] == nil { joins += 1 }
            job.listeners[owner] = done
            if priority > job.priority && job.task == nil {
                job.priority = priority
                waiting[priority].append(job)
            }
            return
        }
        if key.server == nil && self === Self.shared {
            EventScopes.shared.include(key.path)
            startEvents()
        }
        let job = Job(e, remote, manual, priority)
        jobs[key] = job
        job.listeners[owner] = done
        waiting[priority].append(job)
        if !pumping {
            pumping = true
            DispatchQueue.main.async {
                self.pumping = false
                self.pump()
            }
        }
    }

    func detach(_ key: Location, owner: ObjectIdentifier) {
        guard let job = jobs[key] else { return }
        job.listeners[owner] = nil
        if job.listeners.isEmpty {
            jobs[key] = nil
            job.task?.cancel()
        }
    }
    private func pump() {
        while active < 2 {
            guard let p = waiting.lastIndex(where: { !$0.isEmpty }), let job = waiting[p].popLast() else { return }
            let key = job.entry.location
            guard jobs[key] === job, job.task == nil else { continue }
            if let old = cached(job.entry), !old.stale {
                jobs[key] = nil
                hits += 1
                job.listeners.values.forEach { $0(old.total) }
                continue
            }
            active += 1
            scans += 1
            peak = max(peak, active)
            let remote = job.remote
            let manual = job.manual
            job.task = Task.detached(priority: .background) {
                var seeds = [String: (total: Total, identity: String)]()
                let total: Total?
                do {
                    if let remote {
                        total = try await remote.measure(key)
                    } else if key.server != nil {
                        total = Total(failure: "已断开")
                    } else {
                        total = try Walk.scan(key.path, manual: manual, stopped: { Task.isCancelled }) {
                            if seeds.count < 100_000 { seeds[$0] = ($1, $2) }
                        }
                    }
                } catch { total = nil }
                await self.finish(job, total, seeds)
            }
        }
    }

    private func finish(_ job: Job, _ result: Total?, _ seeds: [String: (total: Total, identity: String)]) async {
        defer {
            active -= 1
            pump()
        }
        let key = job.entry.location
        guard jobs[key] === job else { return }
        if let result {
            let now = ProcessInfo.processInfo.systemUptime
            for (i, pair) in seeds.prefix(limit - 1).enumerated() {
                if i % 512 == 511 {
                    await Task.yield()
                    guard jobs[key] === job else { return }
                }
                let child = Location(path: pair.key)
                if let known = cache[child], known.identity == pair.value.identity, !known.stale, now - known.time < lifetime { continue }
                put(Cached(total: pair.value.total, time: now, identity: pair.value.identity), for: child)
            }
            if result.failure != "手动计算" {
                put(Cached(total: result, time: now, identity: job.entry.identity), for: key)
            }
        }
        jobs[key] = nil
        job.listeners.values.forEach { $0(result) }
    }

    func invalidate(_ paths: Set<Location>, subtree: Bool = false, all: Bool = false) {
        var affected = Set<Location>()
        for var dir in paths {
            while !dir.path.isEmpty {
                if !affected.insert(dir).inserted || dir.path == "/" { break }
                dir = dir.parent
            }
        }
        if subtree || all {
            for key in Array(cache.keys) + Array(jobs.keys) {
                if all {
                    affected.insert(key)
                    continue
                }
                if paths.count < 8 {
                    if paths.contains(where: { $0.contains(key) }) { affected.insert(key) }
                } else {
                    var ancestor = key
                    while ancestor.path != "/" && !ancestor.path.isEmpty {
                        ancestor = ancestor.parent
                        if paths.contains(ancestor) {
                            affected.insert(key)
                            break
                        }
                    }
                }
            }
        }
        var changed = Set<Location>()
        for key in affected {
            if cache[key] != nil {
                cache[key]?.stale = true
                changed.insert(key)
            } else if panes.allObjects.contains(where: { $0.measured[key] != nil }) {
                changed.insert(key)
            }
            if let job = jobs.removeValue(forKey: key) {
                job.task?.cancel()
                job.listeners.values.forEach { $0(nil) }
                changed.insert(key)
            }
        }
        if !changed.isEmpty { for pane in panes.allObjects { pane.expire(changed) } }
    }

    // File-level events also cover closed subtrees while their totals remain cached.
    // Share the file event stream even if automatic size calculation is off.
    private weak var directoryIndex: SearchIndex?
    func observeMoves(for index: SearchIndex) {
        directoryIndex = index
        startEvents()
    }

    private func startEvents() {
        guard stream == nil else { return }
        _ = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                for pane in self.panes.allObjects where pane.superview != nil {
                    let expired = Set(
                        pane.measured.compactMap { key, node in
                            !node.measuring && self.cached(node.entry)?.stale == true ? key : nil
                        })
                    if !expired.isEmpty { pane.expire(expired) }
                }
            }
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
        stream = FSEventStreamCreate(
            nil,
            { _, _, count, raw, flags, _ in
                let names = unsafeBitCast(raw, to: NSArray.self) as! [String]
                let scopes = EventScopes.shared.snapshot()
                var changes = Set<Location>()
                var removed = Set<Location>()
                var moved = Set<String>()
                var reset = false
                for i in 0..<count {
                    let f = Int(flags[i])
                    if f
                        & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                            | kFSEventStreamEventFlagKernelDropped) != 0
                    {
                        reset = true
                    }
                    let name = names[i]
                    if f & kFSEventStreamEventFlagItemIsDir != 0,
                       f & (kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved) != 0 {
                        moved.insert(name)
                    }
                    guard
                        scopes.contains("/") || scopes.contains(EventScopes.prefix(name))
                            || (f & kFSEventStreamEventFlagItemIsDir != 0 && name.split(separator: "/").count < 3)
                    else { continue }
                    let loc = Location(path: name)
                    changes.insert(loc.parent)
                    if f & kFSEventStreamEventFlagItemIsDir != 0 {
                        changes.insert(loc)
                        if f & (kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved) != 0 {
                            removed.insert(loc)
                        }
                    }
                }
                if !moved.isEmpty {
                    let paths = moved
                    Task { @MainActor in
                        try? await SizeStore.shared.directoryIndex?.directoryEvents(paths)
                    }
                }
                if changes.isEmpty && !reset { return }
                let batch = changes
                let gone = removed
                let dropped = reset
                DispatchQueue.main.async {
                    let s = SizeStore.shared
                    if !gone.isEmpty { s.invalidate(gone, subtree: true) }
                    s.invalidate(batch, all: dropped)
                }
            }, nil, ["/"] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35,
            FSEventStreamCreateFlags(flags))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
            FSEventStreamStart(stream)
        }
    }
}

// Restrict event processing to the trees that contributed to the cache.
// The bounded set also avoids retaining a path for every visited subdirectory.
private final class EventScopes: @unchecked Sendable {
    static let shared = EventScopes()
    private let lock = NSLock()
    private var roots = Set<String>()
    static func prefix(_ path: String) -> String {
        let parts = path.split(separator: "/", maxSplits: 4)
        return "/" + parts.prefix(3).joined(separator: "/")
    }
    func include(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        if roots.contains("/") { return }
        let scope = Self.prefix(path)
        if roots.count >= 1024 || scope.split(separator: "/").count < 3 {
            roots = ["/"]
        } else {
            roots.insert(scope)
        }
    }
    func snapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return roots
    }
}
