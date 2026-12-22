import Foundation
import GRDB
import UniformTypeIdentifiers

public struct ScanReport: Codable, Sendable, Equatable {
    public var added = 0
    public var updated = 0
    public var removed = 0
    public var unchanged = 0
    public var skipped = 0
    public var skippedOther = 0
    /// Live Photo motion clips attached (or re-attached) to their still in this run.
    public var liveMotion = 0
    /// New files changed moments ago (probably still being copied in): left for the next scan.
    public var deferred = 0
    public var errors: [String] = []

    mutating func merge(_ o: ScanReport) {
        added += o.added; updated += o.updated; removed += o.removed; unchanged += o.unchanged
        skipped += o.skipped; skippedOther += o.skippedOther; liveMotion += o.liveMotion; deferred += o.deferred; errors += o.errors
    }
}

final class FailedDirs: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var paths: [String] = []
    func add(_ p: String) { lock.lock(); paths.append(p); lock.unlock() }
}

public enum Roots {
    public static let library = "library"
    public static let uploads = "uploads"
}

public enum ScanError: Error, Equatable, CustomStringConvertible {
    case rootUnreadable(String)
    case cancelled
    case notAnImage(String)

    public var description: String {
        switch self {
        case .rootUnreadable(let p): "Library folder is not readable: \(p). Check that it exists and that PhotoServer has Full Disk Access."
        case .cancelled: "Cancelled"
        case .notAnImage(let why): why
        }
    }
}

/// Walks the (read-only) library folder and reconciles it with the database.
public final class LibraryScanner: @unchecked Sendable {
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "hif", "png", "tif", "tiff", "webp", "gif", "bmp", "avif",
        "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "3fr", "iiq", "x3f",
    ]
    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "3gp", "avi", "mkv", "webm"]

    let db: AppDatabase
    let root: URL
    /// Which root this scanner owns rows for ("library" or "uploads").
    let rootName: String
    let serverTZ: TimeZone
    let hasher: (URL) throws -> String
    /// Directories never indexed (e.g. the app's own data folder if it sits under the library).
    let excluding: [String]

    typealias Walk = (dirs: [String], images: [Candidate], videos: [Candidate], failed: [String], others: Int)
    /// The files to look at, when they don't come from walking `root` (a remote source's listing,
    /// fetched into `root`).
    var listing: Walk?
    /// `listing` is part of the files only (a batch of a remote source): nothing is removed, and
    /// folders aren't pruned; `removeAbsent` does that once every batch is done.
    var batch = false
    /// Live Photo clips whose still the source already knows (clip relPath → still relPath), e.g. a Photos
    /// library's: they attach to it whatever their names and content ids say (an edited Live Photo's
    /// rendered still has no content id, and its clip stays the original `…_3.mov`).
    var knownMotion: [String: String] = [:]

    public init(db: AppDatabase, root: URL, rootName: String = Roots.library, serverTZ: TimeZone = .current,
                excluding: [URL] = [], hasher: @escaping (URL) throws -> String = FileHasher.sha256) {
        self.db = db
        self.root = root.standardizedFileURL
        self.rootName = rootName
        self.serverTZ = serverTZ
        self.excluding = excluding.map { PathOverlap.normalized($0.path) }
        self.hasher = hasher
    }

    struct Candidate {
        let relPath: String
        let url: URL
        let size: Int64
        let mtime: Double
    }

    // MARK: - Detect changes

    /// In scans started by the watcher (while files may still be arriving): a new file changed less
    /// than this long ago is probably still being copied in, so it waits for the next scan (which the
    /// job queues) instead of being indexed half-written. A scan asked for by hand takes everything.
    static let settleTime: TimeInterval = 10
    var waitForSettling = false

    public func detectChanges(progress: (Int, Int) -> Void, isCancelled: () -> Bool, now: Date = Date()) throws -> ScanReport {
        let (dirs, allImages, allVideos, failedDirs, others) = try listing ?? walk(isCancelled: isCancelled)
        var report = ScanReport()
        report.skippedOther = others
        let folderIds = try ensureFolders(dirs)
        var existing: [String: FileRow] = [:]
        // A batch (a remote source's, one of hundreds) needs only its own files' rows, not the whole root's.
        let batchPaths = batch ? try Self.json((allImages + allVideos).map(\.relPath)) : nil
        for row in try db.writer.read({ d in
            try batchPaths.map {
                try FileRow.fetchAll(d, sql: "SELECT * FROM file WHERE root = ? AND relPath IN (SELECT value FROM json_each(?))",
                                     arguments: [rootName, $0])
            } ?? FileRow.filter(Column("root") == rootName).fetchAll(d)
        }) { existing[row.relPath] = row }
        // A folder with nothing in it at all (no files, no folders) while the catalog has photos there is
        // most likely a network share or drive that isn't mounted (its empty mount point): leave them alone.
        // (Photos moved out of a folder that keeps its subfolders are still forgotten.)
        if listing == nil, allImages.isEmpty, allVideos.isEmpty, dirs.count <= 1, others == 0,
           existing.keys.contains(where: { !$0.hasPrefix(UploadTrash.dirName + "/") }) {
            throw ScanError.rootUnreadable("\(root.path) (it is empty: is its drive or network share connected?)")
        }
        // only files found by walking a folder here (a remote source's mirror is written by its own scan)
        let settling = { (c: Candidate) in
            self.waitForSettling && self.listing == nil && existing[c.relPath] == nil && now.timeIntervalSince1970 - c.mtime < Self.settleTime
        }
        let images = allImages.filter { !settling($0) }
        let videos = allVideos.filter { !settling($0) }
        report.deferred = allImages.count - images.count + allVideos.count - videos.count
        let probeVersions = try db.writer.read { d in
            Dictionary(try Row.fetchAll(d, sql: batchPaths == nil ? "SELECT id, probeVersion FROM asset"
                                            : "SELECT id, probeVersion FROM asset WHERE id IN (SELECT value FROM json_each(?))",
                                        arguments: batchPaths == nil ? [] : [try Self.json(existing.values.map(\.assetId))])
                .map { ($0["id"] as String, $0["probeVersion"] as Int) },
                       uniquingKeysWith: { a, _ in a })
        }
        var dirEntries: SidecarDirs = [:]
        var reprobed = Set<String>()
        let total = images.count + videos.count

        // 1. Images: new or changed files are hashed; unchanged ones probed by an older scanner are re-read.
        for (i, c) in images.enumerated() {
            if isCancelled() { throw ScanError.cancelled }
            InteractiveWork.yield()
            progress(i, total)
            let old = existing[c.relPath]
            if let old, old.size == c.size, old.mtime == c.mtime {
                let stale = (probeVersions[old.assetId] ?? Asset.currentProbeVersion) < Asset.currentProbeVersion
                if stale || sidecarChanged(old, c, dirEntries: &dirEntries), reprobed.insert(old.assetId).inserted {
                    if try refreshMetadata(old, url: c.url, mtime: c.mtime, dirEntries: &dirEntries) {
                        report.updated += 1
                    } else {
                        report.skipped += 1
                        report.errors.append("Unreadable image: \(c.relPath)")
                    }
                } else {
                    report.unchanged += 1
                }
                continue
            }
            // One file that can't be recorded is reported; it doesn't stop the scan (or the sources after it).
            let outcome: IndexOutcome
            do {
                outcome = try indexCandidate(c, old: old, folderId: folderIds[parentRel(c.relPath)]!, dirEntries: &dirEntries)
            } catch let e as DatabaseError {
                outcome = .skipped("Could not record \(c.relPath): \(e.message ?? e.description)")
            }
            switch outcome {
            case .indexed:
                if old == nil { report.added += 1 } else { report.updated += 1 }
            case .skipped(let why):
                report.skipped += 1
                report.errors.append(why)
            }
        }

        // 2. Files that disappeared — but never those under folders we failed to read.
        for d in failedDirs { report.errors.append("Could not read folder \(d.isEmpty ? "(\(rootName) root)" : d); its photos were left untouched.") }
        if !batch {
            report.removed += try removeAbsent(present: Set(allImages.map(\.relPath)).union(allVideos.map(\.relPath)),
                                               videos: Set(allVideos.map(\.relPath)), failedDirs: failedDirs, existing: existing,
                                               checkDisk: listing == nil)
        }

        // 3. Videos: Live Photo motion clips attach to their still; the rest become video assets.
        try indexVideos(videos, existing: existing, probeVersions: probeVersions, folderIds: folderIds,
                        dirEntries: &dirEntries, report: &report) { i in
            if isCancelled() { throw ScanError.cancelled }
            progress(images.count + i, total)
        }
        progress(total, total)

        try saveSidecarNotes()
        if !batch { try pruneEmptyFolders(keeping: Set(dirs).union(failedDirs)) }
        return report
    }

    /// Forgets the files of this root that aren't `present` any more (their photos become missing
    /// when no other file has them), and Live Photo clips not among `videos`. Returns how many.
    /// `checkDisk`: `present` is a walk of the folder, so a file put there after the walk (an upload, a
    /// photo put back from the Trash) isn't in it: only files really gone from the folder are forgotten.
    @discardableResult
    func removeAbsent(present: Set<String>, videos: Set<String>, failedDirs: [String] = [], existing: [String: FileRow]? = nil,
                      checkDisk: Bool = false) throws -> Int {
        // Also keeps the uploads Trash (a hidden folder scans don't list): those photos aren't gone.
        func underFailedDir(_ rel: String) -> Bool {
            rel.hasPrefix(UploadTrash.dirName + "/") || failedDirs.contains { d in d.isEmpty || rel.hasPrefix(d + "/") }
        }
        let rows = try existing.map { Array($0.values) } ?? db.writer.read { try FileRow.filter(Column("root") == rootName).fetchAll($0) }
        var listed: [String: Set<String>] = [:]
        // Compared with the folder's listing, not fileExists: on a volume that ignores case, a file
        // renamed only in case would otherwise keep its old row too.
        func onDisk(_ rel: String) -> Bool {
            guard checkDisk, !rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return false }
            let dir = parentRel(rel)
            if listed[dir] == nil {
                listed[dir] = Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path)) ?? [])
            }
            return listed[dir]!.contains((rel as NSString).lastPathComponent)
        }
        let gone = rows.filter { !present.contains($0.relPath) && !underFailedDir($0.relPath) && !onDisk($0.relPath) }
        if !gone.isEmpty {
            try db.writer.write { d in
                for row in gone {
                    try row.delete(d)
                    try self.fileRemoved(d, assetId: row.assetId)
                }
            }
        }
        try removeVanishedMotion(present: videos, keep: underFailedDir)
        return gone.count
    }

    /// For a remote source once every batch is scanned: forgets what's gone, prunes empty folders.
    func finishBatches(present: Set<String>, videos: Set<String>, dirs: [String]) throws -> Int {
        let removed = try removeAbsent(present: present, videos: videos)
        try pruneEmptyFolders(keeping: Set(dirs))
        return removed
    }

    enum IndexOutcome { case indexed(String), skipped(String) }

    /// Probes, hashes and records one file (new or changed). Shared by scans and uploads.
    /// `video` passes an already-probed video so it isn't probed twice.
    func indexCandidate(_ c: Candidate, old: FileRow?, folderId: Int64, dirEntries: inout SidecarDirs,
                        video: VideoProbeResult? = nil) throws -> IndexOutcome {
        let probe: MediaProbe
        if let video {
            probe = .video(video, ext: c.url.pathExtension.lowercased())
        } else if let p = MediaProbe.probe(url: c.url) {
            probe = p
        } else {
            return .skipped("\(MediaProbe.isVideo(c.url) ? "Unreadable video" : "Unreadable image"): \(c.relPath)")
        }
        let id: String
        do { id = try hasher(c.url) } catch {
            return .skipped("Cannot read \(c.relPath): \(error.localizedDescription)")
        }
        let sidecarRel = sidecarPath(for: c, dirRel: parentRel(c.relPath), cache: &dirEntries)
        let meta = resolve(probe, sidecarRel: sidecarRel, mtime: c.mtime)
        try db.writer.write { d in
            try self.upsertAsset(d, id: id, probe: probe, meta: meta)
            // The row as it is now, not as the caller last read it: an upload (indexFile) and a scan of
            // the same root may both be indexing this file.
            let current = old == nil
                ? try FileRow.filter(Column("root") == self.rootName && Column("relPath") == c.relPath).fetchOne(d)
                : try FileRow.fetchOne(d, key: old!.id)
            if var row = current {
                let previous = row.assetId
                row.assetId = id; row.size = c.size; row.mtime = c.mtime; row.sidecarRelPath = sidecarRel; row.folderId = folderId
                row.sidecarMtime = sidecarRel.flatMap(self.sidecarMtime)
                try row.update(d)
                if previous != id { try self.relink(d, from: previous, to: id) }
            } else {
                var row = FileRow(id: nil, assetId: id, relPath: c.relPath, folderId: folderId, size: c.size,
                                  mtime: c.mtime, sidecarRelPath: sidecarRel, root: self.rootName,
                                  sidecarMtime: sidecarRel.flatMap(self.sidecarMtime))
                try row.insert(d)
            }
            try ChangeLog.record(d, entity: "asset", id: id, op: "upsert")
        }
        return .indexed(id)
    }

    /// Indexes a single file inside this root (used right after an upload). Returns the asset id.
    public func indexFile(relPath: String) throws -> String {
        let url = root.appendingPathComponent(relPath)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let c = Candidate(relPath: relPath, url: url, size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                          mtime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        var dirs = [""]
        var acc = ""
        for part in parentRel(relPath).split(separator: "/") {
            acc = acc.isEmpty ? String(part) : acc + "/" + part
            dirs.append(acc)
        }
        var entries: SidecarDirs = [:]
        // A scan of this root running meanwhile may prune the folder just made (it was still empty
        // when the scan listed it): make it again and retry once.
        for attempt in 0..<2 {
            let folderIds = try ensureFolders(dirs)
            let old = try db.writer.read { try FileRow.filter(Column("root") == rootName && Column("relPath") == relPath).fetchOne($0) }
            do {
                switch try indexCandidate(c, old: old, folderId: folderIds[parentRel(relPath)]!, dirEntries: &entries) {
                case .indexed(let id): return id
                case .skipped(let why): throw ScanError.notAnImage(why)
                }
            } catch let e as DatabaseError where e.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY && attempt == 0 {
                continue
            }
        }
        throw ScanError.notAnImage(relPath)
    }

    // MARK: - Re-index

    /// Re-reads metadata (sidecar / EXIF / file date) for every file without rehashing.
    public func reindex(progress: (Int, Int) -> Void, isCancelled: () -> Bool) throws -> ScanReport {
        guard FileManager.default.isReadableFile(atPath: root.path) else { throw ScanError.rootUnreadable(root.path) }
        let rows = try db.writer.read { try FileRow.filter(Column("root") == rootName).order(Column("relPath")).fetchAll($0) }
        var report = ScanReport()
        var done = Set<String>()
        var dirEntries: SidecarDirs = [:]
        for (i, row) in rows.enumerated() {
            if isCancelled() { throw ScanError.cancelled }
            progress(i, rows.count)
            guard !done.contains(row.assetId) else { continue }
            let url = root.appendingPathComponent(row.relPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                report.skipped += 1
                report.errors.append("File not found: \(row.relPath)")
                continue
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? row.mtime
            guard attrs != nil, try refreshMetadata(row, url: url, mtime: mtime, dirEntries: &dirEntries) else {
                report.skipped += 1
                report.errors.append("\(MediaProbe.isVideo(url) ? "Unreadable video" : "Unreadable image"): \(row.relPath)")
                continue
            }
            done.insert(row.assetId)
            report.updated += 1
        }
        try refreshMotion(isCancelled: isCancelled)
        progress(rows.count, rows.count)
        return report
    }

    /// Re-probes one file and rewrites its machine-derived metadata, without rehashing. False when unreadable.
    func refreshMetadata(_ row: FileRow, url: URL, mtime: Double, dirEntries: inout SidecarDirs) throws -> Bool {
        guard let probe = MediaProbe.probe(url: url) else { return false }
        let c = Candidate(relPath: row.relPath, url: url, size: row.size, mtime: mtime)
        let sidecarRel = sidecarPath(for: c, dirRel: parentRel(row.relPath), cache: &dirEntries)
        let meta = resolve(probe, sidecarRel: sidecarRel, mtime: mtime)
        try db.writer.write { d in
            var r = row
            r.sidecarRelPath = sidecarRel
            r.sidecarMtime = sidecarRel.flatMap(self.sidecarMtime)
            try r.update(d)
            try self.applyMetadata(d, id: row.assetId, probe: probe, meta: meta)
            try ChangeLog.record(d, entity: "asset", id: row.assetId, op: "upsert")
        }
        return true
    }

    func resolve(_ probe: MediaProbe, sidecarRel: String?, mtime: Double) -> ResolvedMetadata {
        let sidecar = sidecarRel.flatMap { try? Data(contentsOf: root.appendingPathComponent($0)) }.flatMap(SidecarParser.parse)
        let date = Date(timeIntervalSince1970: mtime)
        switch probe {
        case .image(let p): return MetadataResolver.resolve(probe: p, sidecar: sidecar, fileMTime: date, serverTZ: serverTZ)
        case .video(let v, _): return MetadataResolver.resolve(video: v, sidecar: sidecar, fileMTime: date, serverTZ: serverTZ)
        }
    }

    // MARK: - Helpers

    func walk(isCancelled: () -> Bool = { false }) throws
        -> (dirs: [String], images: [Candidate], videos: [Candidate], failed: [String], others: Int) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
              (try? fm.contentsOfDirectory(atPath: root.path)) != nil else {
            throw ScanError.rootUnreadable(root.path)
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var failed: [String] = []
        let errorBox = FailedDirs()
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                    errorHandler: { url, _ in errorBox.add(url.standardizedFileURL.path); return true }) else {
            throw ScanError.rootUnreadable(root.path)
        }
        var dirs = [""]
        var files: [Candidate] = []
        var videos: [Candidate] = []
        var others = 0
        var visited = 0
        for case let url as URL in e {
            visited += 1
            if visited % 500 == 1, isCancelled() { throw ScanError.cancelled }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            let rel = String(path.dropFirst(prefix.count))
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isDirectory == true {
                if excluding.contains(PathOverlap.normalized(path)) {
                    e.skipDescendants()
                    continue
                }
                // A directory we can see but not list: keep its rows, report it.
                if (try? fm.contentsOfDirectory(atPath: path)) == nil {
                    failed.append(rel)
                    e.skipDescendants()
                }
                dirs.append(rel)
            } else if v.isRegularFile == true {
                let ext = url.pathExtension.lowercased()
                let c = Candidate(relPath: rel, url: url, size: Int64(v.fileSize ?? 0),
                                  mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0)
                if Self.imageExtensions.contains(ext) {
                    files.append(c)
                } else if Self.videoExtensions.contains(ext) {
                    videos.append(c)
                } else if ext != "json" {
                    others += 1
                }
            }
        }
        for p in errorBox.paths where p.hasPrefix(prefix) {
            let rel = String(p.dropFirst(prefix.count))
            if !failed.contains(rel) { failed.append(rel) }
        }
        files.sort { $0.relPath < $1.relPath }
        videos.sort { $0.relPath < $1.relPath }
        return (dirs, files, videos, failed, others)
    }

    /// A list as a JSON array, for SQL's json_each.
    static func json(_ values: [String]) throws -> String { String(decoding: try JSONEncoder().encode(values), as: UTF8.self) }

    func parentRel(_ rel: String) -> String {
        guard let slash = rel.lastIndex(of: "/") else { return "" }
        return String(rel[..<slash])
    }

    func ensureFolders(_ dirs: [String]) throws -> [String: Int64] {
        try db.writer.write { d in
            var ids: [String: Int64] = [:]
            for row in try Folder.filter(Column("root") == rootName).fetchAll(d) { ids[row.relPath] = row.id }
            for rel in dirs.sorted(by: { $0.split(separator: "/").count < $1.split(separator: "/").count || ($0.split(separator: "/").count == $1.split(separator: "/").count && $0 < $1) }) where ids[rel] == nil {
                let parent = rel.isEmpty ? nil : ids[parentRel(rel)]
                let name = rel.isEmpty ? "" : String(rel.split(separator: "/").last!)
                var f = Folder(id: nil, relPath: rel, parentId: parent, name: name, root: rootName)
                try f.insert(d)
                ids[rel] = f.id
                try ChangeLog.record(d, entity: "folder", id: String(f.id!), op: "upsert")
            }
            return ids
        }
    }

    func pruneEmptyFolders(keeping dirs: Set<String>) throws {
        try db.writer.write { d in
            let stale = try Folder.filter(Column("root") == rootName).fetchAll(d).filter { !dirs.contains($0.relPath) }
            for f in stale.sorted(by: { $0.relPath.count > $1.relPath.count }) {
                let count = try FileRow.filter(Column("folderId") == f.id!).fetchCount(d)
                if count == 0 {
                    try f.delete(d)
                    try ChangeLog.record(d, entity: "folder", id: String(f.id!), op: "delete")
                }
            }
        }
    }

    // MARK: Sidecars changed on their own

    /// Sidecar times seen for the first time (rows from before they were recorded), saved together.
    private var sidecarNotes: [(rowId: Int64, mtime: Double)] = []

    func sidecarMtime(_ rel: String) -> Double? {
        ((try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(rel).path))?[.modificationDate] as? Date)?
            .timeIntervalSince1970
    }

    /// For a file that is itself unchanged: whether its Takeout sidecar was added, removed or edited
    /// since it was read (then its metadata is read again). Only for folders walked here: a remote
    /// source's or Photos library's metadata comes with its own listing.
    func sidecarChanged(_ old: FileRow, _ c: Candidate, dirEntries: inout SidecarDirs) -> Bool {
        guard listing == nil else { return false }
        let rel = sidecarPath(for: c, dirRel: parentRel(c.relPath), cache: &dirEntries)
        if rel != old.sidecarRelPath { return true }
        guard let rel, let mtime = sidecarMtime(rel) else { return false }
        guard let seen = old.sidecarMtime else {
            if let id = old.id { sidecarNotes.append((id, mtime)) }   // just noted: read with the file before
            return false
        }
        return abs(seen - mtime) > 0.001
    }

    func saveSidecarNotes() throws {
        guard !sidecarNotes.isEmpty else { return }
        let notes = sidecarNotes
        sidecarNotes = []
        try db.writer.write { d in
            for n in notes { try d.execute(sql: "UPDATE file SET sidecarMtime = ? WHERE id = ?", arguments: [n.mtime, n.rowId]) }
        }
    }

    /// Each folder's sidecars, listed and indexed once per scan.
    typealias SidecarDirs = [String: SidecarLocator.Directory]

    func sidecarPath(for c: Candidate, dirRel: String, cache: inout SidecarDirs) -> String? {
        if cache[dirRel] == nil {
            let dirURL = dirRel.isEmpty ? root : root.appendingPathComponent(dirRel)
            cache[dirRel] = SidecarLocator.Directory(Set((try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? []))
        }
        let name = (c.relPath as NSString).lastPathComponent
        guard let hit = SidecarLocator.sidecar(for: name, in: cache[dirRel]!) else { return nil }
        return dirRel.isEmpty ? hit : dirRel + "/" + hit
    }

    func upsertAsset(_ d: Database, id: String, probe: MediaProbe, meta: ResolvedMetadata) throws {
        if var existing = try Asset.fetchOne(d, key: id) {
            if existing.missingSince != nil {
                existing.missingSince = nil
                try existing.update(d)
            }
            return
        }
        var a = Asset.placeholder(id: id)
        a.addedAt = Date()
        a.favorite = meta.favorited ?? false
        a.archived = meta.archived == true
        a.description = meta.description
        try a.insert(d)
        try applyMetadata(d, id: id, probe: probe, meta: meta)
    }

    /// Writes machine-derived fields; never touches user-set values.
    func applyMetadata(_ d: Database, id: String, probe: MediaProbe, meta: ResolvedMetadata) throws {
        guard var a = try Asset.fetchOne(d, key: id) else { return }
        switch probe {
        case .image(let p):
            a.kind = "photo"
            a.width = p.width; a.height = p.height; a.mime = p.mime
            a.cameraMake = p.make; a.cameraModel = p.model; a.lens = p.lens
            a.iso = p.iso; a.aperture = p.aperture; a.shutter = p.shutter; a.focal = p.focal
            a.contentId = p.contentId
            a.mediaFlags = p.mediaFlags
            a.hdrChecked = true
        case .video(let v, let ext):
            a.kind = "video"
            a.width = v.width; a.height = v.height
            a.mime = UTType(filenameExtension: ext)?.identifier ?? UTType.movie.identifier
            a.cameraMake = v.make; a.cameraModel = v.model; a.lens = nil
            a.iso = nil; a.aperture = nil; a.shutter = nil; a.focal = nil
            a.contentId = v.contentId
            a.duration = v.duration; a.videoCodec = v.codec; a.videoHDR = v.hdr
            a.servePlan = VideoProbe.servePlan(codec: v.codec, ext: ext, width: v.width, height: v.height)
            a.videoError = nil
        }
        a.probeVersion = Asset.currentProbeVersion
        // The same photo can be in several places (a folder and a Photos library, Takeout's album copies):
        // a copy that knows less (only the file's own date, no location) doesn't replace what another
        // copy said. A photo with one file follows that file, whatever it says now.
        let copies = try FileRow.filter(Column("assetId") == id).fetchCount(d)
        let keepDate = copies > 1 && Self.dateRank(meta.dateSource) < Self.dateRank(a.fileDateSource)
        if !keepDate {
            a.fileTakenAt = meta.takenAt; a.fileTzOffset = meta.tzOffset; a.fileDateSource = meta.dateSource
            a.takenAt = meta.takenAt; a.tzOffset = meta.tzOffset; a.dateSource = meta.dateSource
            try MetadataService.applyOverride(d, to: &a)
        }
        let keepPlace = copies > 1 && a.lat != nil && (meta.lat == nil || a.locationSource == "photos")
        if !keepPlace {
            // A new location is named again (PlaceService only looks at photos with an older placeVersion).
            if a.lat != meta.lat || a.lon != meta.lon { a.placeVersion = 0 }
            a.lat = meta.lat; a.lon = meta.lon; a.locationSource = meta.locationSource
        }
        if !a.favoriteUserSet, let f = meta.favorited { a.favorite = f }
        // A Takeout export lists a photo in several folders, not all of whose sidecars say "archived": any one archives it.
        if !a.archivedUserSet, meta.archived == true { a.archived = true }
        // descriptions only come from sidecars (they can't be edited here): an edited one replaces the
        // old, a copy without one keeps it
        if let text = meta.description { a.description = text }
        try a.update(d)
    }

    /// How much a date source knows: Apple Photos' (a date adjusted there) over a Takeout sidecar's
    /// over the camera's over the file's own (the day it was copied).
    static func dateRank(_ source: String?) -> Int {
        switch source {
        case "photos": 3
        case "sidecar": 2
        case "exif": 1
        default: 0
        }
    }

    /// Content changed at the same path: carry user data from the old asset to the new one.
    func relink(_ d: Database, from oldId: String, to newId: String) throws {
        guard let old = try Asset.fetchOne(d, key: oldId), var new = try Asset.fetchOne(d, key: newId) else { return }
        if old.favoriteUserSet || old.favorite {
            new.favorite = new.favorite || old.favorite
            new.favoriteUserSet = new.favoriteUserSet || old.favoriteUserSet
        }
        if old.archivedUserSet {
            new.archived = old.archived
            new.archivedUserSet = true
        } else if old.archived && !new.archivedUserSet {
            new.archived = true
        }
        new.stillOnly = new.stillOnly || old.stillOnly
        if new.description == nil { new.description = old.description }
        try new.update(d)
        try EditService.relink(d, from: oldId, to: newId, sizeChanged: old.width != new.width || old.height != new.height)
        try MetadataService.relink(d, from: oldId, to: newId)
        try VideoTrimService.relink(d, from: old, to: new)
        try VideoRotationService.relink(d, from: old, to: new)
        // Albums follow the photo to its new content. When another file still has the old content (an
        // identical copy elsewhere), that photo stays in its albums too.
        let oldStillShown = try FileRow.filter(Column("assetId") == oldId).fetchCount(d) > 0
        try ChangeLog.recordAlbums(d, containing: [oldId])
        try d.execute(sql: """
            INSERT OR IGNORE INTO album_asset (albumId, assetId, position)
            SELECT albumId, ?, position FROM album_asset WHERE assetId = ?
            """, arguments: [newId, oldId])
        if !oldStillShown {
            try d.execute(sql: "DELETE FROM album_asset WHERE assetId = ?", arguments: [oldId])
            try d.execute(sql: "UPDATE album SET coverAssetId = ? WHERE coverAssetId = ?", arguments: [newId, oldId])
        }
        // A photo in the Trash stays there, hidden, when its file is rewritten (an app adding XMP, a Photos
        // edit). An upload's own files there aren't scanned (they are in the hidden .trash folder), but the
        // same photo can also be in a source.
        try d.execute(sql: """
            INSERT OR IGNORE INTO trash (assetId, trashedAt, virtual, forever)
            SELECT ?, trashedAt, 1, forever FROM trash WHERE assetId = ?
            """, arguments: [newId, oldId])
        try fileRemoved(d, assetId: oldId)
    }

    /// One of the photo's files is gone (or has other content now): the photo is missing when that was
    /// the last one, else it left a folder. Devices hear of either.
    func fileRemoved(_ d: Database, assetId: String) throws {
        let remaining = try FileRow.filter(Column("assetId") == assetId).fetchCount(d)
        if remaining > 0 { return try ChangeLog.record(d, entity: "asset", id: assetId, op: "upsert") }
        guard var a = try Asset.fetchOne(d, key: assetId), a.missingSince == nil else { return }
        a.missingSince = Date()
        try a.update(d)
        try ChangeLog.record(d, entity: "asset", id: assetId, op: "delete")
    }
}
