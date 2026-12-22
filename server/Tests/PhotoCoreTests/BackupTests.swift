import Foundation
import GRDB
import Testing
@testable import PhotoCore

/// Backups with the real rclone, to a local folder standing in for the remote.
@Suite(.enabled(if: Rclone.locate() != nil, "rclone isn't installed"))
struct BackupTests {
    struct Env {
        let paths: AppPaths
        let db: AppDatabase
        let settings: SettingsStore
        let library: URL
        let uploads: URL
        let remote: String
        var service: BackupService { BackupService(db: db, settings: settings, paths: paths, serverVersion: "test") }
    }

    func env() throws -> Env {
        let library = Fixtures.tempDir()
        Fixtures.writeJPEG(to: library.appendingPathComponent("A/a.jpg"), dateTimeOriginal: "2021:07:04 15:30:00", offset: "+02:00", color: (1, 0, 0))
        Fixtures.writeJPEG(to: library.appendingPathComponent("B/b.jpg"), dateTimeOriginal: "2021:08:01 10:00:00", offset: "+02:00", color: (0, 1, 0))
        let uploads = Fixtures.tempDir()
        try Data("one".utf8).write(to: uploads.appendingPathComponent("one.jpg"))
        try FileManager.default.createDirectory(at: uploads.appendingPathComponent(".incoming"), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: uploads.appendingPathComponent(".incoming/x.part"))
        let paths = AppPaths(dataDir: Fixtures.tempDir())
        let db = try AppDatabase(path: paths.databaseURL.path)
        let settings = SettingsStore(db: db)
        try settings.set(.libraryPath, library.path)
        try settings.set(.uploadsPath, uploads.path)
        let s = LibraryScanner(db: db, root: library, serverTZ: TimeZone(identifier: "UTC")!) { try FileHasher.sha256(url: $0) }
        _ = try s.detectChanges(progress: { _, _ in }, isCancelled: { false })
        try db.writer.write { try $0.execute(sql: "INSERT INTO album (id, title, createdAt) VALUES (1, 'Trip', ?)", arguments: [Date()]) }
        return Env(paths: paths, db: db, settings: settings, library: library, uploads: uploads,
                   remote: Fixtures.tempDir().appendingPathComponent("backup").path)
    }

    @Test func backsUpTheDatabaseAndUploadsOnly() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        let r = try e.service.backup()
        #expect(r.ok && r.assets == 2 && r.albums == 1)
        #expect(r.verified == "SHA-256")   // checked against the destination's own hashes
        #expect(r.uploadsFiles == 1 && r.uploadsCopied == 1)
        let fm = FileManager.default
        // the database is compressed (about half the size); photos aren't
        #expect(fm.fileExists(atPath: e.remote + "/library.sqlite.lzfse"))
        #expect(!fm.fileExists(atPath: e.remote + "/library.sqlite"))
        #expect(fm.fileExists(atPath: e.remote + "/uploads/one.jpg"))
        #expect(!fm.fileExists(atPath: e.remote + "/uploads/.incoming"))   // hidden folders stay out
        #expect(!fm.fileExists(atPath: e.remote + "/cache"))
        let m = try BackupService.decoder.decode(BackupManifest.self, from: Data(contentsOf: URL(fileURLWithPath: e.remote + "/manifest.json")))
        #expect(m.assets == 2 && m.sources.first?.path == e.library.path && m.sources.first?.samples.count == 2)
        #expect(m.databaseFile == "library.sqlite.lzfse" && (m.databaseStoredBytes ?? 0) > 0 && m.databaseStoredBytes! < m.databaseBytes)
        // the backup's database unpacks with macOS' own tool, opens and holds the album
        let unpacked = Fixtures.tempDir().appendingPathComponent("library.sqlite")
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/compression_tool")
        tool.arguments = ["-decode", "-a", "lzfse", "-i", e.remote + "/library.sqlite.lzfse", "-o", unpacked.path]
        try tool.run(); tool.waitUntilExit()
        #expect(tool.terminationStatus == 0)
        let q = try DatabaseQueue(path: unpacked.path)
        #expect(try q.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM album") } == 1)
        // the next backup only copies what's new
        try Data("two".utf8).write(to: e.uploads.appendingPathComponent("two.jpg"))
        let r2 = try e.service.backup()
        #expect(r2.uploadsCopied == 1 && r2.uploadsFiles == 2)
        #expect(try e.settings.get(.lastBackup) == r2)
        // an upload deleted here is deleted from the backup too
        try FileManager.default.removeItem(at: e.uploads.appendingPathComponent("one.jpg"))
        let r3 = try e.service.backup()
        #expect(r3.uploadsCopied == 0 && r3.uploadsDeleted == 1)
        #expect(!fm.fileExists(atPath: e.remote + "/uploads/one.jpg") && fm.fileExists(atPath: e.remote + "/uploads/two.jpg"))
    }

    @Test func aFailedBackupIsReportedAndRetriedSooner() throws {
        let e = try env()
        try e.settings.set(.backupDestination, "nosuchremote:folder")
        try e.settings.set(.backupEnabled, true)
        #expect(throws: (any Error).self) { try e.service.backup() }
        let last = try #require(try e.settings.get(.lastBackup))
        #expect(!last.ok && last.error != nil)
        #expect(try !e.service.isDue(now: last.startedAt.addingTimeInterval(600)))
        #expect(try e.service.isDue(now: last.startedAt.addingTimeInterval(3700)))
    }

    @Test func inspectingChecksTheLibraryIsStillThere() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        let ok = try e.service.inspect(e.remote)
        #expect(ok.canRestore, "\(ok.checks)")
        #expect(ok.uploadsFiles == 1)
        // the library moved: restoring would point at a folder that isn't there
        let moved = e.library.deletingLastPathComponent().appendingPathComponent("moved-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: e.library, to: moved)
        // (a warning: a new Mac or a dead drive mustn't keep albums, edits and uploads from coming back)
        let bad = try e.service.inspect(e.remote)
        #expect(bad.canRestore && bad.sourcesAway && !ok.sourcesAway)
        #expect(bad.checks.contains { $0.title == "Library folder" && !$0.ok })
        // nothing there at all
        #expect(try !e.service.inspect(Fixtures.tempDir().path).canRestore)
    }

    /// The library's drive is gone: restoring needs a yes to that, then brings everything else back; a scan
    /// leaves the photos as they are, and once the library has a new place they are all found again.
    @Test func restoresWithoutTheLibraryOnceConfirmed() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        try e.db.writer.write { try $0.execute(sql: "DELETE FROM album") }
        let moved = e.library.deletingLastPathComponent().appendingPathComponent("moved-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: e.library, to: moved)
        #expect(throws: BackupError.self) { try e.service.restore(e.remote) }
        #expect(!FileManager.default.fileExists(atPath: BackupService.stagedURL(e.paths).path))
        _ = try e.service.restore(e.remote, withoutSources: true)
        try e.db.writer.close()

        #expect(try BackupService.applyStagedRestore(e.paths))
        let db = try AppDatabase(path: e.paths.databaseURL.path), settings = SettingsStore(db: db)
        _ = try BackupService.finishRestore(e.paths, settings: settings)
        let catalog = CatalogService(db: db, settings: settings)
        func scan(_ root: URL) throws {
            _ = try LibraryScanner(db: db, root: root, serverTZ: TimeZone(identifier: "UTC")!).detectChanges(progress: { _, _ in }, isCancelled: { false })
        }
        #expect(throws: ScanError.self) { try scan(e.library) }
        #expect(try catalog.catalog().assets.count == 2 && catalog.catalog().albums.map(\.title) == ["Trip"])
        try SourceRelocation.relocateLocal(root: Roots.library, to: moved.path, db: db, settings, dataDir: e.paths.dataDir)
        try scan(moved)
        #expect(try catalog.catalog().assets.count == 2)
    }

    /// A photo in the uploads Trash can still be put back, so it's backed up and restored like the rest.
    @Test func theUploadsTrashIsBackedUpAndRestored() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        // one.jpg goes to the Trash after the first backup
        let trashed = e.uploads.appendingPathComponent("\(UploadTrash.dirName)/abc/one.jpg")
        try FileManager.default.createDirectory(at: trashed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: e.uploads.appendingPathComponent("one.jpg"), to: trashed)
        #expect(try e.service.backup().ok)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: e.remote + "/uploads/\(UploadTrash.dirName)/abc/one.jpg"))
        #expect(!fm.fileExists(atPath: e.remote + "/uploads/.incoming"))
        // the disk is lost: restoring brings the Trash back too
        try fm.removeItem(at: e.uploads)
        try fm.createDirectory(at: e.uploads, withIntermediateDirectories: true)
        _ = try e.service.restore(e.remote)
        #expect(fm.fileExists(atPath: trashed.path))
    }

    @Test func restoreReplacesTheDatabaseAtTheNextStart() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        // after the backup: an album is added and an upload is lost
        try e.db.writer.write { try $0.execute(sql: "INSERT INTO album (id, title, createdAt) VALUES (2, 'Later', ?)", arguments: [Date()]) }
        try FileManager.default.removeItem(at: e.uploads.appendingPathComponent("one.jpg"))
        _ = try e.service.restore(e.remote)
        #expect(FileManager.default.fileExists(atPath: e.uploads.appendingPathComponent("one.jpg").path))
        try e.db.writer.close()

        // the next start
        #expect(try BackupService.applyStagedRestore(e.paths))
        let db = try AppDatabase(path: e.paths.databaseURL.path)
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM album") } == 1)
        let kept = try FileManager.default.contentsOfDirectory(atPath: e.paths.dataDir.path).filter { $0.contains(".pre-restore-") }
        #expect(kept.contains { $0.hasSuffix(".bak") })
        #expect(try BackupService.finishRestore(e.paths, settings: SettingsStore(db: db)) == e.remote)
        // numbers browsers may have cached (edit versions, face ids) aren't handed out again
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT CAST(json_extract(value, '$') AS INTEGER) FROM setting WHERE key = 'lastEditVersion'") }
                ?? 0 >= BackupService.restoreNumberGap)
        try db.writer.write { try $0.execute(sql: "INSERT INTO face (assetId, x, y, w, h, quality, embedding) VALUES ('a', 0, 0, 1, 1, 1, x'00')") }
        #expect(try db.writer.read { try Int64.fetchOne($0, sql: "SELECT MAX(id) FROM face") } ?? 0 > Int64(BackupService.restoreNumberGap))
        #expect(try SettingsStore(db: db).get(.uploadsPath) == e.uploads.path)
        // nothing staged any more
        #expect(try !BackupService.applyStagedRestore(e.paths))
    }

    @Test func aFormat1BackupWithAPlainDatabaseStillRestoresAndIsReplacedByTheNext() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        // turn it into what a format 1 server wrote: library.sqlite, no databaseFile in the manifest
        let packed = URL(fileURLWithPath: e.remote + "/library.sqlite.lzfse")
        try FileCompression.decompress(packed, to: URL(fileURLWithPath: e.remote + "/library.sqlite"))
        try FileManager.default.removeItem(at: packed)
        let url = URL(fileURLWithPath: e.remote + "/manifest.json")
        var m = try BackupService.decoder.decode(BackupManifest.self, from: Data(contentsOf: url))
        m.version = 1; m.databaseFile = nil; m.databaseStoredBytes = nil
        try BackupService.encoder.encode(m).write(to: url)
        #expect(try e.service.inspect(e.remote).canRestore)
        _ = try e.service.restore(e.remote)
        try e.db.writer.close()
        #expect(try BackupService.applyStagedRestore(e.paths))
        let db = try AppDatabase(path: e.paths.databaseURL.path)
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM album") } == 1)
        // the next backup is compressed, and the old plain copy goes
        let again = BackupService(db: db, settings: SettingsStore(db: db), paths: e.paths, serverVersion: "test")
        try again.backup()
        #expect(FileManager.default.fileExists(atPath: packed.path))
        #expect(!FileManager.default.fileExists(atPath: e.remote + "/library.sqlite"))
    }

    @Test func aBackupThatDidntArriveWholeIsCaught() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        let rclone = try #require(Rclone.locate())
        // what was sent, kept here to compare with
        let sent = Fixtures.tempDir().appendingPathComponent("library.sqlite.lzfse")
        try FileManager.default.copyItem(atPath: e.remote + "/library.sqlite.lzfse", toPath: sent.path)
        #expect(try e.service.verify(rclone, dest: e.remote, files: [(sent, "library.sqlite.lzfse")], uploads: (e.uploads.path, ["one.jpg"])) == "SHA-256")
        // the destination's copy got cut short
        let damaged = try Data(contentsOf: sent).prefix(100)
        try damaged.write(to: URL(fileURLWithPath: e.remote + "/library.sqlite.lzfse"))
        #expect(throws: BackupError.self) { try e.service.verify(rclone, dest: e.remote, files: [(sent, "library.sqlite.lzfse")], uploads: nil) }
        // an upload is missing there
        try FileManager.default.copyItem(at: sent, to: URL(fileURLWithPath: e.remote + "/library.sqlite.lzfse.ok"))
        try FileManager.default.removeItem(atPath: e.remote + "/uploads/one.jpg")
        #expect(try rclone.differences(e.uploads.path, in: e.remote + "/uploads") == 1)
        // the next backup puts both right, and says so
        let r = try e.service.backup()
        #expect(r.ok && r.verified == "SHA-256")
    }

    @Test func aPhotoUploadedDuringTheBackupDoesntFailItsCheck() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        let rclone = try #require(Rclone.locate())
        // arrived after the sync started: not at the destination yet
        try Data("late".utf8).write(to: e.uploads.appendingPathComponent("late.jpg"))
        #expect(try rclone.differences(e.uploads.path, in: e.remote + "/uploads") == 1)
        #expect(try rclone.differences(e.uploads.path, in: e.remote + "/uploads", only: ["one.jpg"]) == 0)
        // one that was there and went meanwhile (to the Trash) doesn't count either
        #expect(try rclone.differences(e.uploads.path, in: e.remote + "/uploads", only: ["one.jpg", "gone.jpg"]) == 0)
        try FileManager.default.removeItem(atPath: e.remote + "/uploads/one.jpg")
        #expect(try rclone.differences(e.uploads.path, in: e.remote + "/uploads", only: ["one.jpg"]) == 1)
    }

    @Test func aBackupFromANewerServerIsRefused() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        let url = URL(fileURLWithPath: e.remote + "/manifest.json")
        var m = try BackupService.decoder.decode(BackupManifest.self, from: Data(contentsOf: url))
        m.migrations.append("v99-from-the-future")
        try BackupService.encoder.encode(m).write(to: url)
        let i = try e.service.inspect(e.remote)
        #expect(!i.canRestore && i.checks.contains { $0.title == "Version" && !$0.ok })
        #expect(throws: BackupError.self) { try e.service.restore(e.remote) }
    }

    @Test func backupFormatsOutsideWhatThisServerRestoresAreRefused() throws {
        let e = try env()
        try e.settings.set(.backupDestination, e.remote)
        try e.service.backup()
        let url = URL(fileURLWithPath: e.remote + "/manifest.json")
        var m = try BackupService.decoder.decode(BackupManifest.self, from: Data(contentsOf: url))
        #expect(m.version == BackupFormat.current)
        m.version = BackupFormat.current + 1
        try BackupService.encoder.encode(m).write(to: url)
        let i = try e.service.inspect(e.remote)
        #expect(!i.canRestore && i.checks.contains { $0.title == "Version" && $0.detail.contains("newer") })
        #expect(!BackupFormat.check(BackupFormat.oldestRestorable - 1).ok)
        #expect(BackupFormat.check(BackupFormat.current).ok)
    }

    @Test func aReportSavedByAnEarlierVersionStillReads() throws {
        let db = try AppDatabase.inMemory()
        let settings = SettingsStore(db: db)
        // as saved before uploadsDeleted existed
        let old = #"{"uploadsFiles":2,"finishedAt":817390528.17,"uploadsCopied":2,"ok":true,"startedAt":817390522.71,"assets":619,"databaseBytes":5062656,"albums":5,"uploadsBytes":3585514,"destination":"pcloud:Photos/webLibrary_backup"}"#
        try db.writer.write { try $0.execute(sql: "INSERT INTO setting (key, value) VALUES ('lastBackup', ?)", arguments: [old]) }
        let r = try #require(try settings.get(.lastBackup))
        #expect(r.ok && r.assets == 619 && r.uploadsDeleted == 0)
    }

    @Test func browsesAndMakesFolders() throws {
        let rclone = try #require(Rclone.locate())
        let root = Fixtures.tempDir().path
        try rclone.makeFolder(root + "/New folder")
        try rclone.makeFolder(root + "/b")
        #expect(try rclone.folders(root) == ["b", "New folder"])
        #expect(Rclone.join("pcloud:", "Photos") == "pcloud:Photos")
        #expect(Rclone.join("pcloud:Photos", "x") == "pcloud:Photos/x")
    }

    @Test func stampNamesTheTimeZone() {
        let d = Date(timeIntervalSince1970: 1_720_099_800)  // 2024-07-04 13:30 UTC
        #expect(BackupService.stamp(d, in: TimeZone(secondsFromGMT: 7200)!) == "2024-07-04 15:30 UTC+2")
        #expect(BackupService.stamp(d, in: TimeZone(secondsFromGMT: -12600)!) == "2024-07-04 10:00 UTC\u{2212}3:30")
        #expect(BackupService.stamp(d, in: TimeZone(secondsFromGMT: 0)!) == "2024-07-04 13:30 UTC")
    }
}
