import Foundation
import GRDB
import Testing
@testable import PhotoCore

/// The Trash for any photo: uploads moved, everything else only hidden.
@Suite struct PhotoTrashTests {
    struct Env {
        let db: AppDatabase
        let library: URL
        let uploads: URL
        let libId: String
        let upId: String
        func visible() throws -> Set<String> {
            Set(try db.writer.read { try CatalogService.catalogAssets($0, ids: nil, trashed: false).map(\.id) })
        }
        func rescan() throws {
            _ = try LibraryScanner(db: db, root: library, serverTZ: TimeZone(identifier: "UTC")!).detectChanges(progress: { _, _ in }, isCancelled: { false })
        }
    }

    func env() throws -> Env {
        let library = Fixtures.tempDir(), uploads = Fixtures.tempDir()
        Fixtures.writeJPEG(to: library.appendingPathComponent("Trip/a.jpg"), dateTimeOriginal: "2021:07:04 15:30:00", offset: "+02:00", color: (1, 0, 0))
        Fixtures.writeJPEG(to: uploads.appendingPathComponent("phone-uploads/b.jpg"), dateTimeOriginal: "2021:08:01 10:00:00", offset: "+02:00", color: (0, 1, 0))
        let db = try AppDatabase.inMemory()
        let tz = TimeZone(identifier: "UTC")!
        _ = try LibraryScanner(db: db, root: library, serverTZ: tz).detectChanges(progress: { _, _ in }, isCancelled: { false })
        _ = try LibraryScanner(db: db, root: uploads, rootName: Roots.uploads, serverTZ: tz).detectChanges(progress: { _, _ in }, isCancelled: { false })
        let id = { (root: String) in try db.writer.read { try String.fetchOne($0, sql: "SELECT assetId FROM file WHERE root = ?", arguments: [root])! } }
        return Env(db: db, library: library, uploads: uploads, libId: try id(Roots.library), upId: try id(Roots.uploads))
    }

    @Test func aLibraryPhotoIsHiddenAndItsFileUntouched() throws {
        let e = try env()
        let done = try PhotoTrash.trash(ids: [e.libId, e.upId], db: e.db, uploadsRoot: e.uploads)
        #expect(Set(done) == [e.libId, e.upId])
        #expect(try e.visible().isEmpty)
        // the library's file is where it was; the upload went to the uploads Trash
        #expect(FileManager.default.fileExists(atPath: e.library.appendingPathComponent("Trip/a.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: e.uploads.appendingPathComponent("phone-uploads/b.jpg").path))
        let items = try PhotoTrash.list(db: e.db)
        #expect(items.first { $0.asset.id == e.libId }?.virtual == true)
        #expect(items.first { $0.asset.id == e.upId }?.virtual == false)
        // a rescan doesn't bring it back
        try e.rescan()
        #expect(try e.visible().isEmpty)

        _ = try PhotoTrash.restore(ids: [e.libId, e.upId], db: e.db, uploadsRoot: e.uploads)
        #expect(try e.visible() == [e.libId, e.upId])
        #expect(FileManager.default.fileExists(atPath: e.uploads.appendingPathComponent("phone-uploads/b.jpg").path))
    }

    @Test func filesACrashLeftHalfMovedGoWhereTheDatabaseSays() throws {
        let e = try env()
        let fm = FileManager.default
        let placed = e.uploads.appendingPathComponent("phone-uploads/b.jpg")
        let trashed = e.uploads.appendingPathComponent("\(UploadTrash.dirName)/\(e.upId)/phone-uploads/b.jpg")
        // moved to the Trash, but the trashing was never saved
        try fm.createDirectory(at: trashed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: placed, to: trashed)
        #expect(try UploadTrash.reconcile(db: e.db, uploadsRoot: e.uploads) == 1)
        #expect(fm.fileExists(atPath: placed.path) && !fm.fileExists(atPath: trashed.path))
        // in the Trash, but restoring it was never saved
        _ = try PhotoTrash.trash(ids: [e.upId], db: e.db, uploadsRoot: e.uploads)
        try fm.moveItem(at: trashed, to: placed)
        #expect(try UploadTrash.reconcile(db: e.db, uploadsRoot: e.uploads) == 1)
        #expect(!fm.fileExists(atPath: placed.path) && fm.fileExists(atPath: trashed.path))
        // nothing half done: nothing moves
        #expect(try UploadTrash.reconcile(db: e.db, uploadsRoot: e.uploads) == 0)
        _ = try PhotoTrash.restore(ids: [e.upId], db: e.db, uploadsRoot: e.uploads)
        #expect(try e.visible().contains(e.upId) && fm.fileExists(atPath: placed.path))
    }

    @Test func onlyUploadsAreDeletedForGoodHiddenPhotosStayInTheTrash() throws {
        let e = try env()
        _ = try PhotoTrash.trash(ids: [e.libId, e.upId], db: e.db, uploadsRoot: e.uploads)
        let gone = try PhotoTrash.deleteForever(ids: nil, db: e.db, uploadsRoot: e.uploads)
        #expect(gone == [e.upId])
        #expect(try PhotoTrash.list(db: e.db).map(\.asset.id) == [e.libId])
        // still in the Trash, still restorable, its file untouched
        #expect(try PhotoTrash.list(db: e.db).map(\.asset.id) == [e.libId])
        #expect(FileManager.default.fileExists(atPath: e.library.appendingPathComponent("Trip/a.jpg").path))
        _ = try PhotoTrash.restore(ids: [e.libId], db: e.db, uploadsRoot: e.uploads)
        #expect(try e.visible() == [e.libId])
    }

    /// An upload in the Trash whose photo then turns up in the library too (say, a Takeout export).
    func trashedUploadAlsoInTheLibrary() throws -> Env {
        let e = try env()
        let upload = e.uploads.appendingPathComponent("phone-uploads/b.jpg")
        let copy = try Data(contentsOf: upload)
        _ = try PhotoTrash.trash(ids: [e.upId, e.libId], db: e.db, uploadsRoot: e.uploads)
        try copy.write(to: e.library.appendingPathComponent("Trip/b.jpg"))
        try e.rescan()
        #expect(try e.visible().isEmpty)   // still deleted
        return e
    }

    @Test func aTrashedUploadAlsoInTheLibraryCanBeRestored() throws {
        let e = try trashedUploadAlsoInTheLibrary()
        #expect(try PhotoTrash.restore(ids: [e.upId], db: e.db, uploadsRoot: e.uploads) == [e.upId])
        #expect(try e.visible() == [e.upId])
        for f in [e.uploads.appendingPathComponent("phone-uploads/b.jpg"), e.library.appendingPathComponent("Trip/b.jpg")] {
            #expect(FileManager.default.fileExists(atPath: f.path))
        }
    }

    @Test func emptyingTheTrashDeletesOnlyTheUploadsCopy() throws {
        let e = try trashedUploadAlsoInTheLibrary()
        let inLibrary = e.library.appendingPathComponent("Trip/b.jpg")
        #expect(try PhotoTrash.deleteForever(ids: nil, db: e.db, uploadsRoot: e.uploads).isEmpty)
        #expect(FileManager.default.fileExists(atPath: inLibrary.path))
        #expect(!FileManager.default.fileExists(atPath: e.uploads.appendingPathComponent(UploadTrash.dirName).path))
        // it is a library photo in the Trash now: hidden, restorable
        #expect(try PhotoTrash.list(db: e.db).first { $0.asset.id == e.upId }?.virtual == true)
        _ = try PhotoTrash.restore(ids: [e.upId], db: e.db, uploadsRoot: e.uploads)
        #expect(try e.visible() == [e.upId])
    }

    @Test func aTrashedUploadStaysDeletedWhenItsLibraryCopyIsRewritten() throws {
        let e = try trashedUploadAlsoInTheLibrary()
        let inLibrary = e.library.appendingPathComponent("Trip/b.jpg")
        Fixtures.writeJPEG(to: inLibrary, color: (0.2, 0.4, 0.6))
        try AssetTablesTests.touch(inLibrary)
        try e.rescan()
        #expect(try e.visible().isEmpty)
    }
}
