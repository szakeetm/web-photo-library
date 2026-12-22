import Foundation
import GRDB

extension SettingKey where T == Bool {
    /// Back up the database and uploads to `backupDestination` every `backupIntervalHours`.
    public static let backupEnabled = SettingKey("backupEnabled", default: false)
}

extension SettingKey where T == String? {
    /// An rclone path ("remote:folder"); nil = `BackupService.defaultDestination`.
    public static let backupDestination = SettingKey("backupDestination", default: nil)
}

extension SettingKey where T == Int? {
    /// Hours between backups; nil = 24.
    public static let backupIntervalHours = SettingKey("backupIntervalHours", default: nil)
}

extension SettingKey where T == BackupReport? {
    /// How the last backup went.
    public static let lastBackup = SettingKey("lastBackup", default: nil)
}

/// A folder photos come from, as recorded in a backup: restoring checks it's still there.
public struct BackupSource: Codable, Sendable, Equatable {
    /// "library" (the folder on this Mac) or "remote-<n>" (an rclone source)
    public var root: String
    /// "local" (a folder on this Mac) or "rclone" (a remote path)
    public var kind: String
    public var path: String
    public var files: Int
    /// A few of its files (path relative to the source, size), to check they're still where they were.
    public var samples: [Sample]

    public struct Sample: Codable, Sendable, Equatable {
        public var path: String
        public var size: Int64
    }
}

/// What a backup holds: written next to it as manifest.json, after the database and uploads.
public struct BackupManifest: Codable, Sendable, Equatable {
    /// The backup format (`BackupFormat.current` when written): see docs/backup-format.md.
    public var version = BackupFormat.current
    public var createdAt: Date
    public var serverVersion: String
    /// The database's applied migrations: a server that doesn't know one of them can't open it.
    public var migrations: [String]
    public var databaseBytes: Int64
    public var assets: Int
    public var albums: Int
    public var sources: [BackupSource]
    public var uploadsPath: String?
    public var uploadsFiles: Int
    public var uploadsBytes: Int64
    /// The database's file in the backup (format 2: "library.sqlite.lzfse", compressed); nil in format 1,
    /// whose database is a plain "library.sqlite".
    public var databaseFile: String? = nil
    /// The database file's size in the backup (compressed); `databaseBytes` is its size once restored.
    public var databaseStoredBytes: Int64? = nil

    /// The database's file name in a backup with this manifest.
    public var databaseName: String { databaseFile ?? BackupService.plainDatabase }
}

/// Versions of the backup format, and the changes that broke restoring older backups. Documented in
/// docs/backup-format.md: bump `current` when the layout or the manifest changes; when a change means
/// older backups can't be restored any more, raise `oldestRestorable` and say why in `breaking`.
/// (Database changes don't need either: restored databases are migrated forward, and one from a
/// newer server is refused by its migrations.)
public enum BackupFormat {
    /// written by this server (2: the database is compressed, library.sqlite.lzfse)
    public static let current = 2
    /// the oldest this server restores
    public static let oldestRestorable = 1
    /// why backups older than a format can't be restored: format → explanation
    public static let breaking: [Int: String] = [:]

    /// Whether a backup in `format` can be restored here, and why not.
    public static func check(_ format: Int) -> (ok: Bool, detail: String) {
        if format > current {
            return (false, "Backup format \(format) is newer than this server's (\(current)): update the server first.")
        }
        if format < oldestRestorable {
            let why = breaking.filter { $0.key > format }.sorted { $0.key < $1.key }.map(\.value).joined(separator: " ")
            return (false, "Backup format \(format) can't be restored by this server (oldest: \(oldestRestorable)). \(why)")
        }
        return (true, "Format \(format)")
    }
}

/// How a backup went (kept in the settings, shown in Settings).
public struct BackupReport: Codable, Sendable, Equatable {
    public var startedAt: Date
    public var finishedAt: Date
    public var ok: Bool
    public var error: String?
    public var destination: String
    public var databaseBytes: Int64
    public var assets: Int
    public var albums: Int
    public var uploadsFiles: Int
    public var uploadsBytes: Int64
    /// uploads copied this time (new or changed since the previous backup)
    public var uploadsCopied: Int
    /// uploads removed from the backup this time (deleted here since the previous backup)
    public var uploadsDeleted: Int = 0
    /// the database's size in the backup (compressed; nil before format 2)
    public var databaseStoredBytes: Int64? = nil
    /// how the uploaded backup was checked against the destination's copy ("SHA-256", "SHA-1", "MD5",
    /// or "size" where it has no hashes); nil when it wasn't (failed, or before checking existed)
    public var verified: String? = nil

    public init(startedAt: Date, finishedAt: Date, ok: Bool, error: String? = nil, destination: String, databaseBytes: Int64,
                assets: Int, albums: Int, uploadsFiles: Int, uploadsBytes: Int64, uploadsCopied: Int, uploadsDeleted: Int = 0) {
        self.startedAt = startedAt; self.finishedAt = finishedAt; self.ok = ok; self.error = error; self.destination = destination
        self.databaseBytes = databaseBytes; self.assets = assets; self.albums = albums; self.uploadsFiles = uploadsFiles
        self.uploadsBytes = uploadsBytes; self.uploadsCopied = uploadsCopied; self.uploadsDeleted = uploadsDeleted
    }

    enum CodingKeys: String, CodingKey {
        case startedAt, finishedAt, ok, error, destination, databaseBytes, assets, albums, uploadsFiles, uploadsBytes, uploadsCopied, uploadsDeleted
        case databaseStoredBytes, verified
    }

    /// Reports saved by earlier versions lack the newer fields.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        finishedAt = try c.decode(Date.self, forKey: .finishedAt)
        ok = try c.decode(Bool.self, forKey: .ok)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        destination = try c.decode(String.self, forKey: .destination)
        databaseBytes = try c.decodeIfPresent(Int64.self, forKey: .databaseBytes) ?? 0
        assets = try c.decodeIfPresent(Int.self, forKey: .assets) ?? 0
        albums = try c.decodeIfPresent(Int.self, forKey: .albums) ?? 0
        uploadsFiles = try c.decodeIfPresent(Int.self, forKey: .uploadsFiles) ?? 0
        uploadsBytes = try c.decodeIfPresent(Int64.self, forKey: .uploadsBytes) ?? 0
        uploadsCopied = try c.decodeIfPresent(Int.self, forKey: .uploadsCopied) ?? 0
        uploadsDeleted = try c.decodeIfPresent(Int.self, forKey: .uploadsDeleted) ?? 0
        databaseStoredBytes = try c.decodeIfPresent(Int64.self, forKey: .databaseStoredBytes)
        verified = try c.decodeIfPresent(String.self, forKey: .verified)
    }
}

/// What's happening right now (a backup or a restore).
public struct BackupActivity: Codable, Sendable, Equatable {
    /// "backup" or "restore"
    public var kind: String
    public var phase: String
    public var startedAt: Date
    public var files: Int = 0
}

public enum BackupError: Error, CustomStringConvertible {
    case busy, noUploadsFolder, cannotRestore([String]), sourcesAway([String]), newerDatabase, notADatabase
    /// the uploaded backup didn't check out against the destination's own copy
    case notVerified(String)
    /// the uploads folder has no files although the catalog lists some (its disk isn't mounted)
    case uploadsFolderEmpty(String)
    public var description: String {
        switch self {
        case .uploadsFolderEmpty(let p): "The uploads folder (\(p)) is empty, but the library has uploads: is its disk connected? Nothing was changed in the backup."
        case .busy: "A backup or restore is already running."
        case .noUploadsFolder: "Choose an uploads folder first (Settings → Photo sources on server → Uploads): restored uploads go there."
        case .cannotRestore(let p): "Can't restore: " + p.joined(separator: " ")
        case .sourcesAway(let p): "Some photo sources aren't where they were: " + p.joined(separator: " ")
        case .newerDatabase: "This backup was made by a newer version of the server: update it first."
        case .notADatabase: "The backup's database can't be opened."
        case .notVerified(let why): "The backup didn't arrive whole: \(why) It is tried again in an hour."
        }
    }
}

/// The result of looking at a backup location before restoring from it.
public struct BackupInspection: Codable, Sendable, Equatable {
    public struct Check: Codable, Sendable, Equatable {
        public var title: String
        public var ok: Bool
        public var detail: String
        /// Not ok, but no obstacle: a source that isn't where it was. Its photos come back with it.
        public var warning = false
    }
    public var location: String
    public var manifest: BackupManifest?
    /// what's on the remote
    public var databaseBytes: Int64
    public var uploadsFiles: Int
    public var uploadsBytes: Int64
    /// where restored uploads go
    public var uploadsTarget: String?
    public var checks: [Check]
    /// Nothing but warnings against it.
    public var canRestore: Bool
    /// Sources that aren't where they were: restoring needs a yes to going on without them.
    public var sourcesAway: Bool { checks.contains { !$0.ok && $0.warning } }
}

extension BackupInspection {
    /// Why it can't be restored / why it needs a yes first.
    public var refusal: BackupError { .cannotRestore(checks.filter { !$0.ok && !$0.warning }.map(\.detail)) }
    public var awayRefusal: BackupError { .sourcesAway(checks.filter { !$0.ok && $0.warning }.map(\.detail)) }
}

/// Backs up what can't be rebuilt — the database (catalog, albums, edits, people…) and the uploads
/// (kept the same as the uploads folder: uploads deleted here are deleted from the backup) —
/// to an rclone destination, and restores it. Caches are left out: they're rebuilt from the
/// originals. The same file names are written each time; a remote that keeps versions (pCloud,
/// S3 with versioning…) keeps the history.
///
/// Layout: `<destination>/library.sqlite`, `<destination>/uploads/…`, `<destination>/manifest.json`
/// (written last: a backup with a manifest is complete).
public final class BackupService: @unchecked Sendable {
    public static let defaultDestination = "pcloud:Photos/webLibrary_backup"
    public static let defaultIntervalHours = 24
    /// After a failed backup, try again this much later.
    static let retryAfter: TimeInterval = 3600

    let db: AppDatabase
    let settings: SettingsStore
    let paths: AppPaths
    let serverVersion: String
    let rclone: () -> Rclone?

    private let lock = NSLock()
    private var activity: BackupActivity?

    public init(db: AppDatabase, settings: SettingsStore, paths: AppPaths, serverVersion: String,
                rclone: @escaping () -> Rclone? = { Rclone.locate() }) {
        self.db = db
        self.settings = settings
        self.paths = paths
        self.serverVersion = serverVersion
        self.rclone = rclone
    }

    public var current: BackupActivity? { lock.lock(); defer { lock.unlock() }; return activity }

    private func begin(_ kind: String) throws {
        lock.lock(); defer { lock.unlock() }
        if activity != nil { throw BackupError.busy }
        activity = BackupActivity(kind: kind, phase: "Starting", startedAt: Date())
    }

    private func phase(_ p: String, files: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        activity?.phase = p
        if let files { activity?.files = files }
    }

    private func end() { lock.lock(); activity = nil; lock.unlock() }

    public func destination() throws -> String { try settings.get(.backupDestination) ?? Self.defaultDestination }
    public func intervalHours() throws -> Int { try settings.get(.backupIntervalHours) ?? Self.defaultIntervalHours }

    // MARK: What there is to back up

    public struct LocalStats: Codable, Sendable, Equatable {
        public var databaseBytes: Int64
        public var assets: Int
        public var albums: Int
        public var uploadsFiles: Int
        public var uploadsBytes: Int64
    }

    public func localStats() throws -> LocalStats {
        let (assets, albums) = try counts()
        let dbBytes = ["", "-wal"].reduce(Int64(0)) { sum, s in
            sum + (((try? FileManager.default.attributesOfItem(atPath: paths.databaseURL.path + s))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let up = try settings.get(.uploadsPath).map { Self.folderStats(URL(fileURLWithPath: $0)) } ?? (0, 0)
        return LocalStats(databaseBytes: dbBytes, assets: assets, albums: albums, uploadsFiles: up.files, uploadsBytes: up.bytes)
    }

    func counts() throws -> (assets: Int, albums: Int) {
        try db.writer.read { d in
            (try Int.fetchOne(d, sql: """
                SELECT count(*) FROM asset a WHERE a.missingSince IS NULL AND NOT EXISTS (SELECT 1 FROM trash t WHERE t.assetId = a.id)
                """) ?? 0,
             try Int.fetchOne(d, sql: "SELECT count(*) FROM album") ?? 0)
        }
    }

    /// Files and bytes in a folder, hidden ones (.incoming, .trash) left out — as backed up.
    static func folderStats(_ url: URL) -> (files: Int, bytes: Int64) {
        let files = folderFiles(url)
        return (files.count, files.reduce(0) { $0 + $1.bytes })
    }

    /// The files in a folder (paths inside it) and their sizes, hidden ones left out as in `folderStats`.
    static func folderFiles(_ url: URL) -> [(path: String, bytes: Int64)] {
        guard let e = FileManager.default.enumerator(atPath: url.path) else { return [] }
        var out: [(path: String, bytes: Int64)] = []
        while let rel = e.nextObject() as? String {
            if (rel as NSString).lastPathComponent.hasPrefix(".") { e.skipDescendants(); continue }
            guard e.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            out.append((rel, (e.fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0))
        }
        return out
    }

    /// Where photos come from, with a few sample files each (for the restore check).
    func sources() throws -> [BackupSource] {
        var list: [(root: String, kind: String, path: String)] = []
        if let lib = try settings.get(.libraryPath) { list.append((Roots.library, "local", lib)) }
        list += try LocalFolders.all(settings).map { ($0.root, "local", $0.path) }
        list += try PhotosLibraries.all(settings).map { ($0.root, "local", $0.path) }
        list += try RemoteSources.all(settings).map { ($0.root, "rclone", $0.path) }
        return try db.writer.read { d in
            try list.map { s in
                let files = try Int.fetchOne(d, sql: "SELECT count(*) FROM file WHERE root = ?", arguments: [s.root]) ?? 0
                let samples = try Row.fetchAll(d, sql: "SELECT relPath, size FROM file WHERE root = ? ORDER BY random() LIMIT 20",
                                               arguments: [s.root]).map { BackupSource.Sample(path: $0["relPath"], size: $0["size"]) }
                return BackupSource(root: s.root, kind: s.kind, path: s.path, files: files, samples: samples)
            }
        }
    }

    static func migrations(_ d: Database) throws -> [String] {
        try String.fetchAll(d, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
    }

    // MARK: Backing up

    /// Whether a scheduled backup is due (enabled, rclone there, nothing running, interval passed).
    public func isDue(now: Date = Date()) throws -> Bool {
        guard try settings.get(.backupEnabled), current == nil, rclone() != nil else { return false }
        guard let last = try settings.get(.lastBackup) else { return true }
        let wait = last.ok ? TimeInterval(try intervalHours()) * 3600 : Self.retryAfter
        return now.timeIntervalSince(last.startedAt) >= wait
    }

    /// Checks every few minutes whether a backup is due, and runs it.
    public func startScheduler(every: TimeInterval = 600) {
        Thread.detachNewThread { [weak self] in
            Thread.sleep(forTimeInterval: 60)  // let the server settle first
            while true {
                // a detached thread's pool never drains on its own: one per round
                let alive = autoreleasepool { () -> Bool in
                    guard let s = self else { return false }
                    if (try? s.isDue()) == true { _ = try? s.backup() }
                    return true
                }
                guard alive else { return }
                Thread.sleep(forTimeInterval: every)
            }
        }
    }

    /// Backs up now (blocking; throws `busy` when one is running). The report is also saved.
    @discardableResult
    public func backup() throws -> BackupReport {
        try begin("backup")
        defer { end() }
        let started = Date()
        let dest = try destination()
        var report = BackupReport(startedAt: started, finishedAt: started, ok: false, destination: dest, databaseBytes: 0, assets: 0,
                                  albums: 0, uploadsFiles: 0, uploadsBytes: 0, uploadsCopied: 0)
        do {
            guard let rclone = rclone() else { throw RcloneError.notInstalled }
            let work = paths.dataDir.appendingPathComponent("backup-work", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }

            // a consistent copy while the server keeps running
            phase("Copying the database")
            let snapshot = work.appendingPathComponent("library.sqlite")
            try db.writer.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [snapshot.path]) }
            let dbBytes = ((try FileManager.default.attributesOfItem(atPath: snapshot.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let (assets, albums) = try counts()
            let migrations = try db.writer.read { try Self.migrations($0) }
            let sources = try sources()
            report.databaseBytes = dbBytes
            report.assets = assets
            report.albums = albums

            // about half the size to upload and to keep (photos are compressed already: uploads aren't)
            phase("Compressing the database")
            let packed = work.appendingPathComponent(Self.compressedDatabase)
            try FileCompression.compress(snapshot, to: packed)
            try? FileManager.default.removeItem(at: snapshot)
            let storedBytes = ((try FileManager.default.attributesOfItem(atPath: packed.path)[.size]) as? NSNumber)?.int64Value ?? 0
            report.databaseStoredBytes = storedBytes

            phase("Uploading the database")
            try rclone.copyFile(packed.path, to: Rclone.join(dest, Self.compressedDatabase))

            let uploadsPath = try settings.get(.uploadsPath)
            var uploadsSynced: [String] = []
            if let uploadsPath {
                // what's there now is what the check after the sync expects at the destination: a photo
                // uploaded meanwhile may or may not have been copied, and is backed up next time
                let present = Self.folderFiles(URL(fileURLWithPath: uploadsPath))
                uploadsSynced = present.map(\.path)
                report.uploadsFiles = present.count
                report.uploadsBytes = present.reduce(0) { $0 + $1.bytes }
                // An empty folder where the catalog has uploads is a disk that isn't mounted, not
                // deleted photos: syncing it would delete every upload in the backup.
                if present.isEmpty, try db.writer.read({ d in
                    try Int.fetchOne(d, sql: "SELECT count(*) FROM file WHERE root = ? AND relPath NOT LIKE ?",
                                     arguments: [Roots.uploads, UploadTrash.dirName + "/%"]) ?? 0
                }) > 0 {
                    throw BackupError.uploadsFolderEmpty(uploadsPath)
                }
                // the backup's uploads become the same as these: deleted ones go too (a destination
                // that keeps versions keeps them for a while)
                phase("Uploading new uploads", files: 0)
                let n = LockedBox(0)
                let synced = try rclone.syncFolder(uploadsPath, to: Rclone.join(dest, "uploads")) { [weak self] _ in
                    n.mutate { $0 += 1 }
                    self?.phase("Uploading new uploads", files: n.value)
                }
                report.uploadsCopied = synced.copied
                report.uploadsDeleted = synced.deleted
            }

            phase("Finishing")
            let manifest = BackupManifest(createdAt: started, serverVersion: serverVersion, migrations: migrations, databaseBytes: dbBytes,
                                          assets: assets, albums: albums, sources: sources, uploadsPath: uploadsPath,
                                          uploadsFiles: report.uploadsFiles, uploadsBytes: report.uploadsBytes,
                                          databaseFile: Self.compressedDatabase, databaseStoredBytes: storedBytes)
            let mf = work.appendingPathComponent("manifest.json")
            try Self.encoder.encode(manifest).write(to: mf)
            try rclone.copyFile(mf.path, to: Rclone.join(dest, "manifest.json"))
            // a plain database left by a format 1 backup is out of date now (a destination that keeps
            // versions keeps it for a while)
            if try rclone.stat(Rclone.join(dest, Self.plainDatabase)) != nil {
                _ = try? rclone.run(["deletefile"] + Rclone.netFlags + [Rclone.join(dest, Self.plainDatabase)])
            }

            // what arrived is what was sent: the destination's own hashes of the database and the
            // manifest against ours, and every upload compared
            phase("Verifying the backup")
            report.verified = try verify(rclone, dest: dest, files: [(packed, Self.compressedDatabase), (mf, "manifest.json")],
                                         uploads: uploadsPath.map { ($0, uploadsSynced) })
            report.ok = true
        } catch {
            report.error = String(describing: error)
        }
        report.finishedAt = Date()
        try settings.set(.lastBackup, report)
        if let e = report.error { throw RcloneError.failed(e) }
        return report
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: Restoring

    /// Looks at a backup: what it holds, and whether it can be restored here — the database is one
    /// this server can open. Folders its photos come from that aren't where they were are only warned
    /// about: on a new Mac, or after a drive died, albums, edits and uploads must still come back.
    public func inspect(_ location: String) throws -> BackupInspection {
        guard let rclone = rclone() else { throw RcloneError.notInstalled }
        var checks: [BackupInspection.Check] = []
        var manifest: BackupManifest?
        do {
            manifest = try Self.decoder.decode(BackupManifest.self, from: try rclone.read(Rclone.join(location, "manifest.json")))
            checks.append(.init(title: "Backup", ok: true, detail: "Made \(Self.stamp(manifest!.createdAt)) by server \(manifest!.serverVersion)."))
        } catch RcloneError.notFound {
            checks.append(.init(title: "Backup", ok: false, detail: "No backup here (manifest.json is missing)."))
        } catch is DecodingError {
            checks.append(.init(title: "Backup", ok: false, detail: "manifest.json can't be read."))
        }
        let dbName = manifest?.databaseName ?? Self.plainDatabase
        let dbEntry = try rclone.stat(Rclone.join(location, dbName))
        checks.append(dbEntry.map { e in
            .init(title: "Database", ok: true, detail: dbName.hasSuffix(FileCompression.suffix)
                  ? "\(Self.bytes(manifest?.databaseBytes ?? e.Size)) (\(Self.bytes(e.Size)) compressed)" : Self.bytes(e.Size))
        } ?? .init(title: "Database", ok: false, detail: "\(dbName) is missing."))
        let uploads = try rclone.size(Rclone.join(location, "uploads"))
        let uploadsTarget = try settings.get(.uploadsPath) ?? manifest?.uploadsPath

        if let manifest {
            let known = Set(try db.writer.read { try Self.migrations($0) })
            let unknown = manifest.migrations.filter { !known.contains($0) }
            let format = BackupFormat.check(manifest.version)
            let schema = manifest.migrations.max() ?? "none"
            checks.append(!format.ok
                          ? .init(title: "Version", ok: false, detail: format.detail)
                          : !unknown.isEmpty
                          ? .init(title: "Version", ok: false, detail: BackupError.newerDatabase.description)
                          : .init(title: "Version", ok: true, detail: "\(format.detail), database \(schema): this server can open it."))
            for s in manifest.sources { checks.append(check(s, rclone: rclone)) }
            if manifest.uploadsFiles > 0 || uploads.count > 0 {
                checks.append(uploadsTarget.map { .init(title: "Uploads", ok: true, detail: "\(uploads.count) files (\(Self.bytes(uploads.bytes))) go into \($0).") }
                              ?? .init(title: "Uploads", ok: false, detail: BackupError.noUploadsFolder.description))
            }
        }
        return BackupInspection(location: location, manifest: manifest, databaseBytes: dbEntry?.Size ?? 0, uploadsFiles: uploads.count,
                                uploadsBytes: uploads.bytes, uploadsTarget: uploadsTarget, checks: checks,
                                canRestore: !checks.isEmpty && checks.allSatisfy { $0.ok || $0.warning })
    }

    /// Whether a source is still where it was: there, with its sample files at the same paths and sizes.
    func check(_ s: BackupSource, rclone: Rclone) -> BackupInspection.Check {
        let title = s.root == Roots.library || LocalFolders.isLocalFolder(s.root) ? "Library folder"
            : PhotosLibraries.isPhotos(s.root) ? "Photos library" : "Source \(s.path)"
        let found: [String: Int64]
        if s.kind == "local" {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: s.path, isDirectory: &isDir), isDir.boolValue else {
                return .init(title: title, ok: false, detail: "\(s.path) isn't there (moved, renamed, or its drive isn't connected).", warning: true)
            }
            let base = URL(fileURLWithPath: s.path)
            found = Dictionary(s.samples.compactMap { sample in
                ((try? FileManager.default.attributesOfItem(atPath: base.appendingPathComponent(sample.path).path))?[.size] as? NSNumber)
                    .map { (sample.path, $0.int64Value) }
            }, uniquingKeysWith: { a, _ in a })
        } else {
            do { found = try rclone.sizes(in: s.path, files: s.samples.map(\.path)) } catch {
                return .init(title: title, ok: false, detail: "\(s.path): \(String(describing: error))", warning: true)
            }
        }
        let matching = s.samples.filter { found[$0.path] == $0.size }.count
        // a few files may have been edited or removed since; most must be where they were
        let ok = s.samples.isEmpty || matching * 10 >= s.samples.count * 8
        return .init(title: title, ok: ok, detail: ok
                     ? "\(s.path): still there (\(matching) of \(s.samples.count) sample files match)."
                     : "\(s.path): only \(matching) of \(s.samples.count) sample files are where they were. Has the folder moved?", warning: !ok)
    }

    /// Restores a backup: checks it, downloads the database and the uploads, and stages the database
    /// to replace the current one when the server restarts (the caller restarts it). The current
    /// database is kept as library.sqlite.pre-restore-<date>.bak. `withoutSources`: also when sources
    /// aren't where they were (scans leave photos of a source that can't be read as they are; it can be
    /// pointed at its new place in Settings).
    public func restore(_ location: String, withoutSources: Bool = false) throws -> BackupInspection {
        try begin("restore")
        defer { end() }
        phase("Checking the backup")
        let inspection = try inspect(location)
        guard inspection.canRestore else { throw inspection.refusal }
        guard withoutSources || !inspection.sourcesAway else { throw inspection.awayRefusal }
        guard let rclone = rclone() else { throw RcloneError.notInstalled }

        let staged = Self.stagedURL(paths)
        let download = staged.appendingPathExtension("download")
        try? FileManager.default.removeItem(at: download)
        phase("Downloading the database")
        let dbName = inspection.manifest?.databaseName ?? Self.plainDatabase
        if dbName.hasSuffix(FileCompression.suffix) {
            let packed = staged.appendingPathExtension("download" + FileCompression.suffix)
            defer { try? FileManager.default.removeItem(at: packed) }
            try rclone.copyFile(Rclone.join(location, dbName), to: packed.path)
            phase("Unpacking the database")
            do { try FileCompression.decompress(packed, to: download) } catch {
                try? FileManager.default.removeItem(at: download)
                throw BackupError.notADatabase
            }
        } else {
            try rclone.copyFile(Rclone.join(location, dbName), to: download.path)
        }
        // the database must open and be one this server knows
        do {
            let q = try DatabaseQueue(path: download.path, configuration: { var c = Configuration(); c.readonly = true; return c }())
            let applied = try q.read { try Self.migrations($0) }
            let known = Set(try db.writer.read { try Self.migrations($0) })
            if applied.contains(where: { !known.contains($0) }) { throw BackupError.newerDatabase }
            try q.close()
        } catch let e as BackupError {
            try? FileManager.default.removeItem(at: download)
            throw e
        } catch {
            try? FileManager.default.removeItem(at: download)
            throw BackupError.notADatabase
        }

        if inspection.uploadsFiles > 0, let target = inspection.uploadsTarget {
            phase("Downloading uploads", files: 0)
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
            let n = LockedBox(0)
            try rclone.copyFolder(Rclone.join(location, "uploads"), to: target, transfers: 16) { [weak self] _ in
                n.mutate { $0 += 1 }
                self?.phase("Downloading uploads", files: n.value)
            }
        }
        phase("Restarting")
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.moveItem(at: download, to: staged)
        let pending = PendingRestore(location: location, uploadsPath: inspection.uploadsTarget)
        try Self.encoder.encode(pending).write(to: Self.pendingURL(paths))
        return inspection
    }

    struct PendingRestore: Codable {
        var location: String
        var uploadsPath: String?
    }

    /// The database's name in a backup: compressed since format 2, plain in format 1.
    static let compressedDatabase = "library.sqlite" + FileCompression.suffix
    static let plainDatabase = "library.sqlite"

    static func stagedURL(_ p: AppPaths) -> URL { p.dataDir.appendingPathComponent("library.sqlite.restore") }
    static func pendingURL(_ p: AppPaths) -> URL { p.dataDir.appendingPathComponent("restore.json") }

    /// At startup, before the database is opened: puts a staged restore in place, keeping the
    /// current database next to it. Returns whether it did.
    @discardableResult
    public static func applyStagedRestore(_ p: AppPaths) throws -> Bool {
        let fm = FileManager.default
        let staged = stagedURL(p)
        guard fm.fileExists(atPath: staged.path) else { return false }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let keep = p.databaseURL.path + ".pre-restore-\(f.string(from: Date())).bak"
        for s in ["", "-wal", "-shm"] where fm.fileExists(atPath: p.databaseURL.path + s) {
            try fm.moveItem(atPath: p.databaseURL.path + s, toPath: keep + s)
        }
        try fm.moveItem(at: staged, to: p.databaseURL)
        return true
    }

    /// After the restored database is open: points it at this Mac's uploads folder, drops cached
    /// renders of edits (edit versions may be numbered again), and asks for a scan. Nil when there
    /// was no restore.
    /// How far edit versions (and ten times that for face ids) jump after a restore: more than the
    /// edits made between the backup and the restore.
    static let restoreNumberGap = 1_000_000

    @discardableResult
    public static func finishRestore(_ p: AppPaths, settings: SettingsStore) throws -> String? {
        let url = pendingURL(p)
        guard let data = try? Data(contentsOf: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        let pending = try decoder.decode(PendingRestore.self, from: data)
        if let up = pending.uploadsPath { try settings.set(.uploadsPath, up) }
        let fm = FileManager.default
        if let e = fm.enumerator(at: p.cacheDir, includingPropertiesForKeys: nil) {
            for case let f as URL in e where f.lastPathComponent.range(of: #"_e[1-9][0-9]*\."#, options: .regularExpression) != nil {
                try? fm.removeItem(at: f)
            }
        }
        try? fm.removeItem(at: p.cacheDir.appendingPathComponent("exports", isDirectory: true))
        try? fm.removeItem(at: p.cacheDir.appendingPathComponent("faces", isDirectory: true))
        // Browsers keep edit renders (`?e=<version>`) and face crops (`/faces/<id>`) as immutable: the
        // restored database must not hand out a number the newer one already used for something else.
        try settings.db.writer.write { d in
            let last = try Int.fetchOne(d, sql: "SELECT CAST(json_extract(value, '$') AS INTEGER) FROM setting WHERE key = 'lastEditVersion'") ?? 0
            let next = max(last, try Int.fetchOne(d, sql: "SELECT MAX(version) FROM edit") ?? 0) + restoreNumberGap
            try d.execute(sql: "INSERT INTO setting (key, value) VALUES ('lastEditVersion', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                          arguments: [String(next)])
            let faces = try Int64.fetchOne(d, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'face'") ?? 0
            try d.execute(sql: "DELETE FROM sqlite_sequence WHERE name = 'face'")
            try d.execute(sql: "INSERT INTO sqlite_sequence (name, seq) VALUES ('face', ?)", arguments: [faces + Int64(restoreNumberGap) * 10])
            // A new identity: a device that synced past the backup's point would otherwise be sent
            // changes on top of a catalog this database never had, once its numbering caught up.
            try d.execute(sql: """
                INSERT INTO setting (key, value) VALUES ('catalogId', '"' || lower(hex(randomblob(16))) || '"')
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """)
        }
        return pending.location
    }

    /// "2026-02-15 14:32 UTC+1" in this Mac's time zone, as the app writes times (the reader's device
    /// may be in another zone, so it's named).
    static func stamp(_ d: Date, in zone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let offset = zone.secondsFromGMT(for: d)
        guard offset != 0 else { return f.string(from: d) + " UTC" }
        let m = abs(offset) / 60
        return f.string(from: d) + " UTC" + (offset < 0 ? "\u{2212}" : "+") + "\(m / 60)" + (m % 60 == 0 ? "" : String(format: ":%02d", m % 60))
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}
