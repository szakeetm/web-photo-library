import Foundation
import GRDB

public enum JobKind: String, Sendable, CaseIterable {
    case detectChanges = "detect-changes"
    case reindex
    case rebuildCaches = "rebuild-caches"
    case purgeMissing = "purge-missing"
    case importTakeoutAlbums = "import-takeout-albums"
    /// Find faces in photos not scanned yet, then group them into people.
    case faces
    /// Re-group faces into people from scratch (unnamed groups only).
    case recluster
    /// Analyse photos not done yet: text in them (OCR) and duplicate fingerprints. (Named from when
    /// it also recognised objects.)
    case objects
    /// Sort Live Photos by what their clips show (Apple Vision).
    case liveAnalysis = "live-analysis"

    /// Goes through the photos one by one, for hours in a new library. Other jobs (a scan for new photos…)
    /// go first: a waiting analysis lets them past, a running one stops at its next photo when one is
    /// waiting and queues itself again. What it did is stored per photo, so it carries on from there.
    public var isAnalysis: Bool { self == .faces || self == .objects || self == .liveAnalysis }
}

/// Runs library jobs one at a time on a background queue (analysis after the others); state is persisted in the `job` table.
public final class JobRunner: @unchecked Sendable {
    let db: AppDatabase
    let settings: SettingsStore
    let derivatives: () -> DerivativeStore
    let serverTZ: TimeZone
    let excluding: [URL]
    /// Where the face model lives (<data location>/models); nil disables faces (tests).
    let dataDir: URL?
    /// The ffmpeg found at start-up, for video posters; nil when it isn't installed.
    let ffmpeg: URL?
    private var analyzer: FaceAnalyzer?
    private let queue = DispatchQueue(label: "photo.jobs", qos: .utility)
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var cancelled = Set<Int64>()
    /// Jobs queued and not started yet, oldest first.
    private var waiting: [(id: Int64, kind: JobKind)] = []
    /// Scans queued by the watcher (new files still being written wait for the next scan).
    private var watcherScans = Set<Int64>()
    /// Held by the running job (and by `whileNoJobRuns`, `pauseForTesting`).
    private let gate = DispatchSemaphore(value: 1)
    /// Called with the ids of purged assets (Purge missing), e.g. to delete their video previews.
    public var onPurge: (([String]) -> Void)?
    /// Called by Rebuild caches after thumbnails and previews are cleared, e.g. to delete video previews.
    public var onClearCaches: (() throws -> Void)?
    /// Watches the sources set to Immediate.
    public private(set) lazy var watcher = SourceWatcher(jobs: self)

    public init(db: AppDatabase, settings: SettingsStore, derivatives: @escaping () -> DerivativeStore,
                serverTZ: TimeZone = .current, excluding: [URL] = [], dataDir: URL? = nil, ffmpeg: URL? = FFmpeg.locate()) {
        self.db = db
        self.ffmpeg = ffmpeg
        self.dataDir = dataDir
        self.excluding = excluding
        self.settings = settings
        self.derivatives = derivatives
        self.serverTZ = serverTZ
        // Jobs interrupted by a restart are marked failed; resumeInterrupted() starts them again.
        try? db.writer.write { d in
            let kinds = try String.fetchAll(d, sql: "SELECT DISTINCT kind FROM job WHERE state IN ('queued','running')")
            let resumed = kinds.compactMap(JobKind.init(rawValue:)).filter(Self.resumable.contains)
                .map { $0 == .rebuildCaches ? JobKind.detectChanges : $0 }
            self.interrupted = resumed.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            try d.execute(sql: "UPDATE job SET state = 'failed', error = 'Interrupted by server restart', endedAt = ? WHERE state IN ('queued','running')",
                          arguments: [Date()])
        }
    }

    /// Jobs that pick up where they stopped when run again: files already indexed, images already
    /// rendered and photos already scanned for faces are skipped. An interrupted Rebuild caches
    /// continues as Detect changes, which renders whatever is missing (rerunning it would start over).
    static let resumable: [JobKind] = [.detectChanges, .reindex, .rebuildCaches, .faces, .objects, .liveAnalysis]
    private var interrupted: [JobKind] = []

    /// Restarts the jobs a server restart interrupted (call once the server is set up).
    public func resumeInterrupted() {
        let kinds = interrupted
        interrupted = []
        for k in kinds { enqueue(k) }
    }

    /// `target`: a Detect changes of that one source (root) only. `watched`: queued by the watcher.
    @discardableResult
    public func enqueue(_ kind: JobKind, target: String? = nil, watched: Bool = false) -> Int64 {
        var row = JobRow(id: nil, kind: kind.rawValue, state: "queued", phase: nil, progress: 0, total: 0,
                         message: nil, error: nil, startedAt: nil, endedAt: nil, target: kind == .detectChanges ? target : nil)
        try? db.writer.write { try row.insert($0) }
        let id = row.id ?? 0
        lock.lock()
        if watched { watcherScans.insert(id) }
        waiting.append((id, kind))
        lock.unlock()
        group.enter()
        queue.async { [self] in
            // held for the whole job: `whileNoJobRuns` can then keep jobs from starting
            gate.wait()
            // not necessarily the job queued here: analysis lets the others past
            if let next = takeNext() { run(id: next.id, kind: next.kind) }
            gate.signal()
            group.leave()
        }
        return id
    }

    /// The job to run now: the oldest one waiting that isn't analysis, else the oldest.
    private func takeNext() -> (id: Int64, kind: JobKind)? {
        lock.lock(); defer { lock.unlock() }
        guard !waiting.isEmpty else { return nil }
        return waiting.remove(at: waiting.firstIndex { !$0.kind.isAnalysis } ?? 0)
    }

    /// Whether the running analysis should make way. Once true it stays so until that analysis ends.
    private func othersWait() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return waiting.contains { !$0.kind.isAnalysis }
    }

    /// Queues an analysis that stopped early again, unless one is waiting already.
    private func continueLater(_ kind: JobKind) {
        lock.lock()
        let queued = waiting.contains { $0.kind == kind }
        lock.unlock()
        if !queued { enqueue(kind) }
    }

    public func cancel(id: Int64) {
        // a finished job has nothing to stop (and would stay in the set for good)
        guard let state = job(id: id)?.state, state == "queued" || state == "running" else { return }
        lock.lock(); cancelled.insert(id); lock.unlock()
    }

    /// Stops the jobs of `kind` that are running or waiting (when its analysis is turned off). The
    /// waiting ones show as cancelled right away; the running one stops at its next photo.
    public func cancelAll(_ kind: JobKind) {
        let rows = (try? db.writer.read {
            try JobRow.filter(Column("kind") == kind.rawValue && ["queued", "running"].contains(Column("state"))).fetchAll($0)
        }) ?? []
        for r in rows {
            guard let id = r.id else { continue }
            cancel(id: id)
            if r.state == "queued" { update(id) { $0.state = "cancelled"; $0.endedAt = Date() } }
        }
    }

    public func job(id: Int64) -> JobRow? { try? db.writer.read { try JobRow.fetchOne($0, key: id) } }

    public func current() -> JobRow? {
        try? db.writer.read { try JobRow.filter(Column("state") == "running").fetchOne($0) }
    }

    /// Every job waiting or running (however many finished since).
    public func active() -> [JobRow] {
        (try? db.writer.read { try JobRow.filter(["queued", "running"].contains(Column("state"))).order(Column("id")).fetchAll($0) }) ?? []
    }

    /// Whether a job of `kind` is waiting or running.
    public func isActive(_ kind: JobKind) -> Bool { active().contains { $0.kind == kind.rawValue } }

    public func recent(limit: Int = 10) -> [JobRow] {
        (try? db.writer.read { try JobRow.order(Column("id").desc).limit(limit).fetchAll($0) }) ?? []
    }

    public func waitUntilIdle() { group.wait() }

    /// Runs `work` while no job runs, and keeps queued jobs from starting until it's done (removing a
    /// source while its scan re-adds rows, relocating one mid-scan…). Nil when a job is running: the
    /// caller asks the user to wait.
    public func whileNoJobRuns<T>(_ work: () throws -> T) rethrows -> T? {
        guard gate.wait(timeout: .now() + 0.5) == .success else { return nil }
        defer { gate.signal() }
        return try work()
    }
    func pauseForTesting() { gate.wait() }
    func resumeForTesting() { gate.signal() }

    private func isCancelled(_ id: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled.contains(id)
    }

    // MARK: - Execution

    private func update(_ id: Int64, _ change: (inout JobRow) -> Void) {
        try? db.writer.write { d in
            guard var row = try JobRow.fetchOne(d, key: id) else { return }
            change(&row)
            try row.update(d)
        }
    }

    /// Finished jobs kept in the table (the newest), for the jobs list and their results.
    static let keptJobs = 200

    private func run(id: Int64, kind: JobKind) {
        defer {
            lock.lock(); cancelled.remove(id); watcherScans.remove(id); lock.unlock()
            _ = try? db.writer.write { d in
                try d.execute(sql: """
                    DELETE FROM job WHERE state NOT IN ('queued','running')
                      AND id < (SELECT id FROM job ORDER BY id DESC LIMIT 1 OFFSET ?)
                    """, arguments: [Self.keptJobs])
            }
        }
        if isCancelled(id) {
            update(id) { $0.state = "cancelled"; $0.endedAt = Date() }
            return
        }
        update(id) { $0.state = "running"; $0.startedAt = Date() }
        do {
            let message = try execute(id: id, kind: kind)
            update(id) { $0.state = "done"; $0.endedAt = Date(); $0.message = message; $0.progress = $0.total }
        } catch ScanError.cancelled {
            update(id) { $0.state = "cancelled"; $0.endedAt = Date() }
        } catch {
            let text = String(describing: error)
            update(id) { $0.state = "failed"; $0.endedAt = Date(); $0.error = text }
        }
    }

    /// Thread-safe, throttled, never moves backwards.
    private func progressReporter(_ id: Int64, phase: String) -> @Sendable (Int, Int) -> Void {
        let state = MonotonicProgress()
        let started = Date()
        update(id) { $0.phase = phase; $0.progress = 0; $0.total = 0 }
        return { [self] done, total in
            guard state.advance(to: done) else { return }
            let finished = done == total
            if finished {
                FileHandle.standardError.write(Data(String(format: "job %lld phase %@: %d items in %.2fs\n", id, phase, total, Date().timeIntervalSince(started)).utf8))
            } else if !state.shouldPublish() {
                return
            }
            update(id) { row in
                if done >= row.progress { row.progress = done; row.total = total }
            }
        }
    }

    /// Configured roots, library first; remote sources' roots are their mirrors on this Mac. Every
    /// source is optional (the uploads folder is one too), as long as there is at least one.
    func roots() throws -> [(String, URL)] {
        var out: [(String, URL)] = []
        if let lib = try settings.get(.libraryPath), !lib.isEmpty { out.append((Roots.library, URL(fileURLWithPath: lib))) }
        out += try LocalFolders.all(settings).map { ($0.root, $0.url) }
        if let up = try settings.get(.uploadsPath), !up.isEmpty { out.append((Roots.uploads, URL(fileURLWithPath: up))) }
        out += try PhotosLibraries.all(settings).map { ($0.root, $0.url) }
        out += try remoteRoots().map { ($0.root, $1) }
        if out.isEmpty { throw JobError.noLibrary }
        return out
    }

    private func remoteRoots() throws -> [(RemoteSource, URL)] {
        guard let dataDir else { return [] }
        return try RemoteSources.all(settings).map { ($0, RemoteSources.mirror($0.root, dataDir: dataDir)) }
    }

    private func execute(id: Int64, kind: JobKind) throws -> String {
        let cancelled: @Sendable () -> Bool = { [self] in isCancelled(id) }
        switch kind {
        case .detectChanges, .reindex:
            // The library must be readable (or the job fails); other sources' problems are only reported.
            var total = ScanReport()
            var notes: [String] = []
            let target = job(id: id)?.target
            // An unreadable library fails the job, once the other sources are scanned.
            var libraryError: Error?
            for (name, url) in try roots() where target == nil || name == target {
                if PhotosLibraries.isPhotos(name) {
                    // an Apple Photos library: its own photos' originals, their names and its albums
                    guard let source = try PhotosLibraries.source(root: name, settings) else { continue }
                    do {
                        let (r, n) = try PhotosLibraries.scan(source, db: db, settings: settings, serverTZ: serverTZ,
                                                              progress: progressReporter(id, phase: "photos:\(name)"), isCancelled: cancelled)
                        total.merge(r)
                        notes += n
                        try? settings.recordScan(SourceScan(root: name, report: r, note: n.last))
                    } catch ScanError.rootUnreadable(let path) {
                        let note = "The Photos library isn't readable (\(path)): is its drive connected? Its photos were left untouched."
                        notes.append(note)
                        try? settings.recordScan(SourceScan(root: name, report: nil, note: note))
                    } catch let e as PhotosLibraryError {
                        notes.append(e.description)
                        try? settings.recordScan(SourceScan(root: name, report: nil, note: e.description))
                    }
                    continue
                }
                if RemoteSources.isRemote(name) {
                    // remote sources are listed with rclone; Re-index reads what changed there too
                    guard let dataDir, let source = try RemoteSources.source(root: name, settings) else { continue }
                    guard let rclone = Rclone.locate() else {
                        notes.append("rclone isn't installed: \(source.path) was not scanned.")
                        try? settings.recordScan(SourceScan(root: name, report: nil, note: "rclone isn't installed."))
                        continue
                    }
                    let store = derivatives()
                    let scanner = RemoteScanner(db: db, source: source, dataDir: dataDir, rclone: rclone, serverTZ: serverTZ,
                                                cacheBudget: try RemoteSources.cacheBytes(settings))
                    scanner.status = { [self] text in update(id) { $0.detail = text } }
                    defer { update(id) { $0.detail = nil } }
                    do {
                        let mirror = RemoteSources.mirror(name, dataDir: dataDir)
                        let r = try scanner.detectChanges(progress: progressReporter(id, phase: "remote:\(name)"), isCancelled: cancelled) { made in
                            parallelFor(made.count, workers: self.workerCount) { i in
                                try? self.render(assetId: made[i].id, source: made[i].url, store: store)
                            }
                            self.analyzeLiveWhileHere(made.map(\.id), root: name, mirror: mirror, isCancelled: cancelled)
                        }
                        total.merge(r)
                        try? settings.recordScan(SourceScan(root: name, report: r, note: r.errors.first))
                    } catch ScanError.rootUnreadable(let why) {
                        notes.append("Could not list \(why); its photos were left untouched.")
                        try? settings.recordScan(SourceScan(root: name, report: nil, note: "Could not list \(why)"))
                    }
                    continue
                }
                let scanner = LibraryScanner(db: db, root: url, rootName: name, serverTZ: serverTZ, excluding: excluding)
                lock.lock(); scanner.waitForSettling = watcherScans.contains(id); lock.unlock()
                // folders that are sources report their progress and result as their own
                let isSource = name == Roots.library || name == Roots.uploads || LocalFolders.isLocalFolder(name)
                do {
                    let r = kind == .reindex
                        ? try scanner.reindex(progress: progressReporter(id, phase: isSource ? "metadata:\(name)" : "metadata"), isCancelled: cancelled)
                        : try scanner.detectChanges(progress: progressReporter(id, phase: isSource ? "scan:\(name)" : "scan"), isCancelled: cancelled)
                    total.merge(r)
                    if isSource { try? settings.recordScan(SourceScan(root: name, report: r, note: r.errors.first)) }
                    if r.deferred > 0 { scanAgainSoon(name) }
                    if let f = try LocalFolders.source(root: name, settings) { try scanner.nameRootFolder(f.title) }
                    if name == Roots.library { try scanner.nameRootFolder(url.lastPathComponent) }
                } catch ScanError.rootUnreadable(let path) where name == Roots.uploads {
                    let note = "Uploads folder is not readable (\(path)); its photos were left untouched."
                    notes.append(note)
                    try? settings.recordScan(SourceScan(root: name, report: nil, note: note))
                } catch ScanError.rootUnreadable(let path) where LocalFolders.isLocalFolder(name) {
                    let note = "\(path) isn't readable (moved, or its drive isn't connected); its photos were left untouched."
                    notes.append(note)
                    try? settings.recordScan(SourceScan(root: name, report: nil, note: note))
                } catch ScanError.rootUnreadable(let path) where name == Roots.library {
                    // recorded, so its auto-refresh waits its interval instead of trying again every minute
                    let e = ScanError.rootUnreadable(path)
                    try? settings.recordScan(SourceScan(root: name, report: nil, note: e.description))
                    libraryError = e
                }
            }
            // A targeted scan (the watcher's, a source's refresh) makes the images of that source only.
            let failures = kind == .detectChanges ? try generateDerivatives(id: id, root: target, isCancelled: cancelled) : []
            let placed = try PlaceService(db: db).geocodePending()
            if placed > 0 { notes.append("\(placed) photo\(placed == 1 ? "" : "s") placed on the map.") }
            if kind == .detectChanges { enqueueFacesIfNeeded(); enqueueObjectsIfNeeded(); enqueueLiveAnalysisIfNeeded() }
            if kind == .detectChanges, let pending = try? AlbumService(db: db, settings: settings, dataDir: dataDir).pendingTakeoutAlbums(), pending > 0 {
                notes.append("\(pending) Google Takeout album\(pending == 1 ? "" : "s") can be imported (Settings → Import Takeout albums).")
            }
            _ = try? db.writer.write { try ChangeLog.compact($0) }
            if let libraryError { throw libraryError }
            return ([summary(total, renderFailures: failures)] + notes).joined(separator: "\n")
        case .rebuildCaches:
            try derivatives().clear()
            try onClearCaches?()
            try db.writer.write { try $0.execute(sql: "UPDATE asset SET blurhash = NULL") }
            let failures = try generateDerivatives(id: id, isCancelled: cancelled)
            return failures.isEmpty ? "Caches rebuilt" : "Caches rebuilt\n" + renderFailureText(failures)
        case .purgeMissing:
            let ids = try db.writer.write { d -> [String] in
                let ids = try String.fetchAll(d, sql: "SELECT id FROM asset WHERE missingSince IS NOT NULL")
                try AssetPurge.purge(ids, d)
                return ids
            }
            let store = derivatives()
            for a in ids { store.remove(id: a) }
            onPurge?(ids)
            return "Purged \(ids.count) missing photos"
        case .faces:
            return try scanFaces(id: id, isCancelled: cancelled)
        case .objects:
            return try scanObjects(id: id, isCancelled: cancelled)
        case .liveAnalysis:
            return try analyzeLivePhotos(id: id, isCancelled: cancelled)
        case .recluster:
            let n = try FaceService(db: db).cluster()
            return "\(n) group\(n == 1 ? "" : "s") of faces found"
        case .importTakeoutAlbums:
            let r = try AlbumService(db: db, settings: settings, dataDir: dataDir).importTakeoutAlbums()
            return "\(r.created) albums created, \(r.updated) updated"
        }
    }

    /// Files still being written were left for later: look again once they are done.
    private func scanAgainSoon(_ root: String) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + LibraryScanner.settleTime + 5) { [weak self] in
            guard let self, self.scanState(root) == .none else { return }
            self.enqueue(.detectChanges, target: root, watched: true)
        }
    }

    /// Queues a face scan when faces are on, the model is installed and photos are waiting.
    public func enqueueFacesIfNeeded() {
        guard let dataDir, FaceAnalyzer.modelInstalled(dataDir: dataDir),
              (try? settings.get(.facesEnabled)) ?? true,
              let pending = try? FaceService(db: db).pendingAssets(limit: 1), !pending.isEmpty else { return }
        let queued = isActive(.faces)
        if !queued { enqueue(.faces) }
    }

    /// Inside a test runner: XCTest loads the tests as a bundle; Swift Testing's runner
    /// (swiftpm-testing-helper) only loads the binary and names it in its arguments.
    static let underTests = Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
        || ProcessInfo.processInfo.arguments.contains { $0.contains(".xctest") }
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Queues Analyse photos when photos are waiting for it.
    public func enqueueObjectsIfNeeded() {
        // Not inside the test runner: its many parallel job runners block enough threads that Vision's
        // own work never gets one (Vision then waits forever). Tests that need analysis run the job.
        guard !Self.underTests, (try? settings.get(.objectsEnabled)) ?? true else { return }
        guard let pending = try? Self.pendingAnalysis(db, limit: 1), !pending.isEmpty else { return }
        let queued = isActive(.objects)
        if !queued { enqueue(.objects) }
    }

    /// The Live Photos among a remote scan's batch, analysed while their clips are on this Mac, so an
    /// import doesn't fetch them twice (when Live Photo analysis is on). A clip in another batch, or
    /// one that can't be read, is left to the Live Photo analysis job.
    func analyzeLiveWhileHere(_ ids: [String], root: String, mirror: URL, isCancelled: () -> Bool) {
        guard !Self.underTests, !ids.isEmpty, (try? settings.get(.liveAnalysisEnabled)) ?? true else { return }
        let clips = (try? db.writer.read { d in
            try MotionRow.filter(ids.contains(Column("assetId")) && Column("root") == root).fetchAll(d)
                .filter { m in try Int.fetchOne(d, sql: "SELECT version FROM live_analysis WHERE assetId = ?", arguments: [m.assetId]) ?? -1 < LiveAnalysis.version }
        }) ?? []
        for m in clips {
            if isCancelled() { return }
            let url = mirror.appendingPathComponent(m.relPath)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            autoreleasepool {
                if let f = try? LiveAnalysis.analyze(clip: url) {
                    try? db.writer.write { try LiveAnalysis.store($0, assetId: m.assetId, findings: f) }
                }
            }
        }
    }

    /// Queues Live Photo analysis when it is on and clips are waiting for it.
    public func enqueueLiveAnalysisIfNeeded() {
        guard !Self.underTests, (try? settings.get(.liveAnalysisEnabled)) ?? true else { return }
        guard let pending = try? LiveAnalysis.pending(db, limit: 1), !pending.isEmpty else { return }
        let queued = isActive(.liveAnalysis)
        if !queued { enqueue(.liveAnalysis) }
    }

    /// Clips per run of the Live Photo analysis; then it queues itself again behind other jobs.
    static let liveBatch = 1200
    /// This many clips in a row that can't be had: their source is taken to be away (a drive not
    /// connected, a remote not reachable) and left out until the next time Live Photos are analysed.
    static let liveSourceAwayAfter = 5
    /// What this pass over the pending clips (one or more jobs) leaves out: clips that couldn't be had,
    /// and sources that are away. Only used by the running job.
    private var liveLeftOut = (clips: Set<String>(), roots: Set<String>())
    /// Clips fetched from remote sources in one go (like a scan's batches: 400 files, 32 transfers);
    /// the next chunk downloads while this one is analysed.
    static let liveFetchChunk = 400

    /// Analyses up to `liveBatch` Live Photo clips (one at a time, see LiveAnalysis.analyze); clips on
    /// remote sources are fetched ahead in chunks. Progress is over all Live Photos, so it reads the
    /// same across batches. What's done is stored per photo, so a stop (turned off, restart) loses nothing.
    private func analyzeLivePhotos(id: Int64, isCancelled: @escaping @Sendable () -> Bool) throws -> String {
        var passOver = true
        defer { if passOver { liveLeftOut = ([], []) } }
        guard (try? settings.get(.liveAnalysisEnabled)) ?? true else { return "Live Photo analysis is turned off." }
        let catalog = CatalogService(db: db, settings: settings)
        let rootOf = Dictionary(uniqueKeysWithValues: try db.writer.read {
            try Row.fetchAll($0, sql: "SELECT assetId, root FROM motion").map { ($0["assetId"] as String, $0["root"] as String) }
        })
        func leftOut(_ id: String) -> Bool { liveLeftOut.clips.contains(id) || rootOf[id].map(liveLeftOut.roots.contains) ?? true }
        let all = try LiveAnalysis.pending(db).filter { !leftOut($0) }
        let ids = Array(all.prefix(Self.liveBatch))
        let (done0, total) = try LiveAnalysis.counts(db)
        let report = progressReporter(id, phase: "live")
        report(done0, total)
        var done = 0, failed = 0, notHad = 0
        var missesInARow: [String: Int] = [:]
        let chunks = stride(from: 0, to: ids.count, by: Self.liveFetchChunk).map { Array(ids[$0..<min($0 + Self.liveFetchChunk, ids.count)]) }
        // clips on remote sources: a chunk fetched together (parallel transfers, skipping those already
        // here), in the background, so the next chunk downloads while this one is analysed
        let fetchQueue = DispatchQueue(label: "photo.live.fetch", qos: .utility)
        func fetch(_ chunk: [String]) -> DispatchGroup {
            let g = DispatchGroup()
            let remote = (try? db.writer.read { try MotionRow.filter(keys: chunk).fetchAll($0) })?
                .filter { RemoteSources.isRemote($0.root) && !liveLeftOut.roots.contains($0.root) }.map(\.assetId) ?? []
            guard !remote.isEmpty else { return g }
            fetchQueue.async(group: g) { [self] in
                catalog.originals.prefetch(ids: [], motionIds: remote, isCancelled: { isCancelled() || self.othersWait() })
            }
            return g
        }
        var next = chunks.first.map(fetch)
        defer { next?.wait() }   // never leave a download running behind the job
        var seen = 0   // of `all`, in order
        pass: for (i, chunk) in chunks.enumerated() {
            if isCancelled() { break }
            if let g = next, g.wait(timeout: .now()) == .timedOut {
                update(id) { $0.detail = "Fetching Live Photo clips from the remote source" }
                g.wait()
                update(id) { $0.detail = nil }
            }
            next = i + 1 < chunks.count ? fetch(chunks[i + 1]) : nil
            for assetId in chunk {
                // (checked before a missing clip counts as away: making way also stops the download)
                if isCancelled() || othersWait() { break pass }
                seen += 1
                if leftOut(assetId) { notHad += 1; continue }
                InteractiveWork.yield()
                autoreleasepool {
                    let root = rootOf[assetId] ?? ""
                    guard let clip = (try? catalog.originals.motion(id: assetId)) ?? nil else {
                        // not there now: nothing is stored, so it stays pending for a later pass
                        notHad += 1
                        liveLeftOut.clips.insert(assetId)
                        missesInARow[root, default: 0] += 1
                        if missesInARow[root]! >= Self.liveSourceAwayAfter { liveLeftOut.roots.insert(root) }
                        return
                    }
                    missesInARow[root] = 0
                    let findings = try? LiveAnalysis.analyze(clip: clip)
                    // unreadable: stored as failed (counted done) so it isn't retried forever
                    if findings == nil { failed += 1 }
                    try? db.writer.write { try LiveAnalysis.store($0, assetId: assetId, findings: findings) }
                    done += 1
                }
                report(min(total, done0 + done), total)
            }
        }
        if isCancelled() { throw ScanError.cancelled }
        let left = all.dropFirst(seen).filter { !leftOut($0) }.count
        if left > 0 {
            // the rest after whatever else is waiting (a scan, faces…)
            passOver = false
            continueLater(.liveAnalysis)
        }
        var msg = "\(done) Live Photo\(done == 1 ? "" : "s") analysed"
        if failed > 0 { msg += ", \(failed) clip\(failed == 1 ? "" : "s") couldn't be read" }
        if notHad > 0 { msg += ", \(notHad) not available now (tried again after the next scan)" }
        if left > 0 { msg += Self.toGo(left) }
        return msg
    }

    /// Photos and videos missing any analysis (text, fingerprints), newest first.
    static func pendingAnalysis(_ db: AppDatabase, limit: Int? = nil) throws -> [String] {
        try db.writer.read {
            try String.fetchAll($0, sql: """
                SELECT id FROM asset WHERE missingSince IS NULL
                  AND (textVersion < ? OR printVersion < ?)
                ORDER BY takenAt DESC \(limit.map { "LIMIT \($0)" } ?? "")
                """, arguments: [TextService.version, DuplicateService.version])
        }
    }

    /// How many photos and videos (not missing) still need analysis, out of how many.
    public static func analysisCounts(_ db: AppDatabase) throws -> (pending: Int, total: Int) {
        try db.writer.read { d in
            let row = try Row.fetchOne(d, sql: """
                SELECT COUNT(*) AS total,
                       COALESCE(SUM(textVersion < ? OR printVersion < ?), 0) AS pending
                FROM asset WHERE missingSince IS NULL
                """, arguments: [TextService.version, DuplicateService.version])
            return (row?["pending"] ?? 0, row?["total"] ?? 0)
        }
    }

    /// One pass per photo: the preview is decoded once for text (OCR) and fingerprints (duplicates).
    /// Videos are only marked done.
    private func scanObjects(id: Int64, isCancelled: @escaping @Sendable () -> Bool) throws -> String {
        guard (try? settings.get(.objectsEnabled)) ?? true else { return "Analyse photos is turned off." }
        let texts = TextService(db: db)
        let duplicates = DuplicateService(db: db)
        let catalog = CatalogService(db: db, settings: settings)
        let store = derivatives()
        let ids = try Self.pendingAnalysis(db)
        let report = progressReporter(id, phase: "analyse")
        let counter = Counter()
        let withText = Counter()
        var seen = 0
        // One at a time: Vision schedules the work on the Neural Engine itself, and calling it from
        // several worker threads at once can deadlock inside Vision.
        for assetId in ids {
            if isCancelled() || othersWait() { break }
            seen += 1
            InteractiveWork.yield()
            autoreleasepool {
                let done = (try? db.writer.read { d in
                    try Row.fetchOne(d, sql: "SELECT textVersion, printVersion, kind FROM asset WHERE id = ?", arguments: [assetId])
                }) ?? nil
                guard let done else { return }
                let isVideo = (done["kind"] as String) == "video"
                let needText = (done["textVersion"] as Int) < TextService.version
                let needPrint = (done["printVersion"] as Int) < DuplicateService.version
                do {
                    // the preview (photos) or poster (videos)
                    var preview = store.url(id: assetId, kind: .preview, format: .heic)
                    if !FileManager.default.fileExists(atPath: preview.path) {
                        guard let src = try catalog.originals.original(id: assetId) else { return }
                        if isVideo {
                            preview = try store.ensurePoster(id: assetId, source: src, format: .heic, ffmpeg: ffmpeg).preview
                        } else {
                            preview = try store.ensure(id: assetId, source: src, kind: .preview, format: .heic)
                        }
                    }
                    if needPrint {
                        if isVideo { try duplicates.store(assetId: assetId, dhash: nil, print: []) } else {
                            // fingerprints work at a few hundred pixels; text needs more
                            let small = try DerivativeStore.downscaled(source: preview, maxPixel: 512)
                            try duplicates.store(assetId: assetId, dhash: DuplicateService.dhash(small),
                                                 print: try DuplicateService.featurePrint(small))
                        }
                    }
                    if needText {
                        let text = isVideo ? "" : try TextService.recognize(try DerivativeStore.downscaled(source: preview, maxPixel: 1600))
                        if !text.isEmpty { _ = withText.increment() }
                        try texts.store(assetId: assetId, text: text)
                    }
                } catch {
                    // unreadable: mark it done so it isn't retried forever
                    if needPrint { try? duplicates.store(assetId: assetId, dhash: nil, print: []) }
                    if needText { try? texts.store(assetId: assetId, text: "") }
                }
            }
            report(counter.increment(), ids.count)
        }
        if isCancelled() { throw ScanError.cancelled }
        // search covers the text, duplicates the fingerprints: let them rebuild
        if seen > 0 || ids.isEmpty { try db.writer.write { try ChangeLog.record($0, entity: "objects", id: "*", op: "upsert") } }
        let msg = "\(seen) photos and videos looked at: text found in \(withText.current)"
        guard seen < ids.count else { return msg }
        continueLater(.objects)
        return msg + Self.toGo(ids.count - seen)
    }

    private static func toGo(_ n: Int) -> String { "; \(n) to go (continues after other jobs)" }

    /// Photos between refreshes of the people's centres during a faces scan.
    static let centroidRefresh = 250

    private func scanFaces(id: Int64, isCancelled: @escaping @Sendable () -> Bool) throws -> String {
        guard (try? settings.get(.facesEnabled)) ?? true else { return "Face recognition is turned off." }
        guard let dataDir else { throw FaceError.modelMissing("no data location") }
        if analyzer == nil { analyzer = try FaceAnalyzer(dataDir: dataDir) }
        let analyzer = analyzer!
        let faces = FaceService(db: db)
        let catalog = CatalogService(db: db, settings: settings)
        let store = derivatives()
        let ids = try faces.pendingAssets()
        let report = progressReporter(id, phase: "faces")
        var found = 0
        // People's centres drift only a little as faces join them: refreshed now and then, not per photo
        // (reading every face each time made the scan slow down with the library, holding the writer).
        var centroids = try faces.centroids()
        for (i, assetId) in ids.enumerated() {
            InteractiveWork.yield()
            if isCancelled() { throw ScanError.cancelled }
            if othersWait() {
                // new faces have joined the people they match; unnamed groups are made at the end
                continueLater(.faces)
                return "\(i) photos scanned, \(found) faces found" + Self.toGo(ids.count - i)
            }
            if i > 0 && i % Self.centroidRefresh == 0 { centroids = try faces.centroids() }
            autoreleasepool {
                do {
                    var preview = store.url(id: assetId, kind: .preview, format: .heic)
                    if !FileManager.default.fileExists(atPath: preview.path) {
                        guard let src = try catalog.originals.original(id: assetId) else { return }
                        preview = try store.ensure(id: assetId, source: src, kind: .preview, format: .heic)
                    }
                    let image = try DerivativeStore.downscaled(source: preview, maxPixel: DerivativeKind.preview.maxPixel)
                    let detected = try analyzer.analyze(image)
                    found += detected.count
                    try faces.store(assetId: assetId, faces: detected, centroids: centroids)
                } catch {
                    // unreadable photo: mark it scanned so it isn't retried forever
                    try? faces.store(assetId: assetId, faces: [])
                }
            }
            report(i + 1, ids.count)
        }
        let groups = try faces.cluster()
        return "\(ids.count) photos scanned, \(found) faces found, \(groups) unnamed group\(groups == 1 ? "" : "s")"
    }

    private func renderFailureText(_ names: [String]) -> String {
        "\(names.count) photos could not be rendered: " + names.prefix(20).joined(separator: ", ")
    }

    private func summary(_ r: ScanReport, renderFailures: [String] = []) -> String {
        var s = "\(r.added) added, \(r.updated) updated, \(r.removed) removed, \(r.unchanged) unchanged"
        if r.skipped > 0 { s += ", \(r.skipped) skipped" }
        if r.skippedOther > 0 { s += ", \(r.skippedOther) other file\(r.skippedOther == 1 ? "" : "s") skipped" }
        if r.liveMotion > 0 { s += ", \(r.liveMotion) Live Photo video\(r.liveMotion == 1 ? "" : "s") attached" }
        if r.deferred > 0 { s += ", \(r.deferred) still being written (next scan)" }
        if !renderFailures.isEmpty { s += "\n" + renderFailureText(renderFailures) }
        if !r.errors.isEmpty { s += "\n" + r.errors.prefix(50).joined(separator: "\n") }
        return s
    }

    /// Preview + thumbnail (+ BlurHash) for one asset, e.g. right after an upload.
    public func render(assetId: String, source: URL, store: DerivativeStore? = nil, needsBlurHash: Bool = true) throws {
        let store = store ?? derivatives()
        let isVideo = try db.writer.read { try String.fetchOne($0, sql: "SELECT kind FROM asset WHERE id = ?", arguments: [assetId]) } == "video"
        var made = isVideo
            ? try store.ensurePoster(id: assetId, source: source, format: .heic, ffmpeg: ffmpeg)
            : try store.ensureAll(id: assetId, source: source, format: .heic)
        // An edited photo also gets its current edit's preview + thumbnail; the placeholder follows the edit.
        // Edits never apply to videos.
        let edit = try db.writer.read { d -> (Int, EditRecipe)? in
            guard !isVideo else { return nil }
            guard let v = try Int.fetchOne(d, sql: "SELECT editVersion FROM asset WHERE id = ?", arguments: [assetId]), v > 0,
                  let r = try EditService.recipe(d, id: assetId, version: v) else { return nil }
            return (v, r)
        }
        if let (version, recipe) = edit {
            try EditService(db: db, catalog: CatalogService(db: db, settings: settings), derivatives: { store })
                .ensureRendered(id: assetId, version: version, recipe: recipe, source: source, formats: [.heic])
            made.thumb = store.url(id: assetId, kind: .thumb, editVersion: version, format: .heic)
        }
        if needsBlurHash, let img = try? DerivativeStore.downscaled(source: made.thumb, maxPixel: 64) {
            let bh = BlurHash.encode(cgImage: img)
            try db.writer.write {
                try $0.execute(sql: "UPDATE asset SET blurhash = ? WHERE id = ?", arguments: [bh, assetId])
                try ChangeLog.record($0, entity: "asset", id: assetId, op: "upsert")
            }
        }
    }

    var workerCount: Int {
        let configured = (try? settings.get(.workers)).flatMap { $0 } ?? Workers.defaultCount
        return max(1, min(configured, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// Preview + thumbnail (+ BlurHash) per photo, newest first, one decode of the original each.
    @discardableResult
    private func generateDerivatives(id: Int64, root: String? = nil, isCancelled: @escaping @Sendable () -> Bool) throws -> [String] {
        let bases = Dictionary(uniqueKeysWithValues: try roots())
        let store = derivatives()
        let rows = try db.writer.read { d in
            try Row.fetchAll(d, sql: """
                SELECT a.id, a.blurhash, a.editVersion, MIN(f.root || char(0) || f.relPath) AS loc, f.size, f.mtime
                FROM asset a JOIN file f ON f.assetId = a.id
                WHERE a.missingSince IS NULL AND (? IS NULL OR f.root = ?) GROUP BY a.id ORDER BY a.takenAt DESC
                """, arguments: [root, root])   // SQLite: the bare f.size, f.mtime come from the row MIN() picked
        }
        typealias Item = (id: String, url: URL?, rel: String, hasBH: Bool, remote: Bool, edited: Bool, size: Int64, mtime: Double)
        let items: [Item] = rows.map { r in
            let parts = (r["loc"] as String).split(separator: "\u{0}", maxSplits: 1).map(String.init)
            return (r["id"], bases[parts[0]].map { $0.appendingPathComponent(parts[1]) }, parts[1], (r["blurhash"] as String?) != nil,
                    RemoteSources.isRemote(parts[0]), (r["editVersion"] as Int) > 0, r["size"], r["mtime"])
        }
        let catalog = CatalogService(db: db, settings: settings)
        let report = progressReporter(id, phase: "images")
        let counter = Counter()
        let failures = FailedDirs()
        parallelFor(items.count, workers: workerCount) { i in
            if isCancelled() { return }
            InteractiveWork.yield()
            let item = items[i]
            do {
                // Nothing to make: skip without reading the database again (edited photos are checked in
                // full, their edit's images may have been cleared, e.g. by a restore).
                let complete = item.hasBH && !item.edited && store.exists(id: item.id, kind: .thumb, format: .heic)
                    && store.exists(id: item.id, kind: .preview, format: .heic)
                if complete { return report(counter.increment(), items.count) }
                if item.remote {
                    // a remote original is only fetched when its images are missing
                    guard let source = try catalog.originals.original(id: item.id) else { throw ScanError.rootUnreadable(item.rel) }
                    try render(assetId: item.id, source: source, store: store, needsBlurHash: !item.hasBH)
                    return report(counter.increment(), items.count)
                }
                guard let source = item.url else { throw ScanError.rootUnreadable(item.rel) }
                // Images are cached for good under the content hash: never make them from a file that
                // changed since it was hashed (the next Detect changes hashes it again).
                let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
                guard (attrs[.size] as? NSNumber)?.int64Value == item.size,
                      ((attrs[.modificationDate] as? Date)?.timeIntervalSince1970).map({ abs($0 - item.mtime) < 0.001 }) == true
                else { return report(counter.increment(), items.count) }
                try render(assetId: item.id, source: source, store: store, needsBlurHash: !item.hasBH)
            } catch {
                failures.add(item.rel)
            }
            report(counter.increment(), items.count)
        }
        if isCancelled() { throw ScanError.cancelled }
        return failures.paths.sorted()
    }
}

public enum JobError: Error, CustomStringConvertible {
    case noLibrary
    public var description: String { "No photos to show yet: choose a library folder or an uploads folder, or add another source, in Settings." }
}

/// Progress that only moves forward; publishing is throttled to ~4 updates per second.
public final class MonotonicProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var value = -1
    private var lastPublish = Date.distantPast
    public init() {}
    public func advance(to n: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard n > value else { return false }
        value = n
        return true
    }
    public func shouldPublish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastPublish) > 0.25 else { return false }
        lastPublish = now
        return true
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    @discardableResult func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
