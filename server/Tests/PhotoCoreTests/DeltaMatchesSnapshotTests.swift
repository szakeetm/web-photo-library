import Foundation
import GRDB
import Testing
@testable import PhotoCore

/// A device that follows the changes must end up with what a full download gives, whatever changed. Every
/// write has to record its change by hand (ChangeLog); one that forgets shows up here.
@Suite struct DeltaMatchesSnapshotTests {
    /// A device's copy, kept up to date by deltas as the app does it.
    struct Device {
        var snap: CatalogSnapshot
        mutating func sync(_ c: CatalogService) throws {
            let d = try c.changes(since: snap.seq, catalogId: snap.catalogId, have: snap.hashes)
            #expect(!d.reset)
            var assets = Dictionary(uniqueKeysWithValues: snap.assets.map { ($0.id, $0) })
            for id in d.deleted { assets[id] = nil }
            for a in d.assets { assets[a.id] = a }
            snap.assets = Array(assets.values)
            var albums = Dictionary(uniqueKeysWithValues: snap.albums.map { ($0.id, $0) })
            for id in d.deletedAlbums ?? [] { albums[id] = nil }
            for a in d.albums ?? [] { albums[a.id] = a }
            snap.albums = Array(albums.values)
            if let f = d.folders { snap.folders = f }
            if let p = d.people { snap.people = p }
            if let p = d.places { snap.places = p }
            snap.hashes = d.hashes ?? snap.hashes
            snap.seq = d.seq
        }
    }

    @Test func afterEveryKindOfChange() async throws {
        let library = Fixtures.tempDir(), uploads = Fixtures.tempDir(), db = try AppDatabase.inMemory()
        let settings = SettingsStore(db: db), fm = FileManager.default
        func at(_ rel: String) -> URL { library.appendingPathComponent(rel) }
        Fixtures.writeJPEG(to: at("A/x.jpg"), dateTimeOriginal: "2021:07:04 15:30:00", gps: (46.2, 6.1))
        Fixtures.writeJPEG(to: at("A/y.jpg"), dateTimeOriginal: "2022:01:01 10:00:00", color: (1, 0, 0))
        Fixtures.writeJPEG(to: at("A/z.jpg"), dateTimeOriginal: "2022:01:02 10:00:00", color: (0, 1, 0))
        for dir in ["B", "C"] {
            try fm.createDirectory(at: at(dir), withIntermediateDirectories: true)
            try fm.copyItem(at: at("A/x.jpg"), to: at("\(dir)/x.jpg"))
        }
        try await Fixtures.writeVideo(to: at("V/v.mov"), width: 320, height: 240, seconds: 2)
        Fixtures.writeJPEG(to: uploads.appendingPathComponent("up.jpg"), color: (0, 0, 1))
        func scan() throws {
            for (root, name) in [(library, Roots.library), (uploads, Roots.uploads)] {
                _ = try LibraryScanner(db: db, root: root, rootName: name, serverTZ: TimeZone(identifier: "UTC")!)
                    .detectChanges(progress: { _, _ in }, isCancelled: { false })
            }
        }
        try scan()
        let catalog = CatalogService(db: db, settings: settings), albums = AlbumService(db: db, settings: settings)
        let faces = FaceService(db: db), meta = MetadataService(db: db)
        var device = Device(snap: try catalog.catalog())
        #expect(device.snap.assets.count == 5)
        func id(_ rel: String) throws -> String { try FileHasher.sha256(url: at(rel)) }
        let x = try id("A/x.jpg"), y = try id("A/y.jpg"), z = try id("A/z.jpg"), v = try id("V/v.mov")
        let up = try FileHasher.sha256(url: uploads.appendingPathComponent("up.jpg"))
        var album: Int64 = 0, person: Int64 = 0

        func step(_ what: String, _ change: () throws -> Void) throws {
            let before = try catalog.catalog()
            try change()
            try device.sync(catalog)
            let full = try catalog.catalog()
            let byId = { (l: [CatalogAsset]) in l.sorted { $0.id < $1.id } }
            #expect(byId(device.snap.assets) == byId(full.assets), "photos after: \(what)")
            #expect(device.snap.albums.sorted { $0.id < $1.id } == full.albums.sorted { $0.id < $1.id }, "albums after: \(what)")
            #expect(device.snap.folders == full.folders, "folders after: \(what)")
            #expect(device.snap.people == full.people, "people after: \(what)")
            #expect(device.snap.places == full.places, "places after: \(what)")
            // the step did something, or it tests nothing
            #expect(byId(before.assets) != byId(full.assets) || before.albums != full.albums || before.folders != full.folders
                    || before.people != full.people || before.places != full.places, "nothing changed: \(what)")
        }

        try step("places named") { _ = try PlaceService(db: db).geocodePending() }
        try step("favourite") { try albums.setFavorite(ids: [y], favorite: true) }
        try step("archive") { try albums.setArchived(ids: [z], archived: true) }
        try step("album made") { album = try albums.create(title: "Trip", assetIds: [x, y]).id }
        try step("album renamed, with a cover") { try albums.update(id: album, title: "Trip!", coverAssetId: x) }
        try step("album photos changed") { try albums.modify(id: album, add: [z], remove: [y], order: nil) }
        try step("date changed") { try meta.change(ids: [y], DateChange(shift: 3600)) }
        try step("date reverted") { try meta.revert(ids: [y]) }
        try step("video trimmed") { try VideoTrimService(db: db).set(id: v, start: 0.5, end: 1.5) }
        try step("video turned") { try VideoRotationService(db: db).set(id: v, turns: 1) }
        try step("a face found and named") {
            var e = [Float](repeating: 0, count: 512); e[0] = 1
            let blob = FaceService.blob(e)
            let face = try db.writer.write { d in
                try d.execute(sql: "INSERT INTO face (assetId, x, y, w, h, quality, embedding) VALUES (?, 0, 0, 0.1, 0.1, 0.9, ?)", arguments: [y, blob])
                return d.lastInsertedRowID
            }
            person = try faces.createPerson(name: "Anna", faceIds: [face])
        }
        try step("person hidden") { try faces.update(personId: person, name: nil, hidden: true, coverFaceId: nil) }
        try step("one of three copies deleted") { try fm.removeItem(at: at("C/x.jpg")); try scan() }
        try step("one of two copies rewritten") {
            Fixtures.writeJPEG(to: at("B/x.jpg"), color: (0.5, 0.5, 0.5))
            try AssetTablesTests.touch(at("B/x.jpg"))
            try scan()
        }
        try step("a file moved") { try fm.moveItem(at: at("A/z.jpg"), to: at("B/z.jpg")); try scan() }
        try step("a photo's only file deleted") { try fm.removeItem(at: at("B/z.jpg")); try scan() }
        try step("a library photo and an upload deleted") { _ = try PhotoTrash.trash(ids: [y, up], db: db, uploadsRoot: uploads) }
        try step("both restored") { _ = try PhotoTrash.restore(ids: [y, up], db: db, uploadsRoot: uploads) }
        try step("an upload deleted for good") {
            _ = try PhotoTrash.trash(ids: [up], db: db, uploadsRoot: uploads)
            _ = try PhotoTrash.deleteForever(ids: nil, db: db, uploadsRoot: uploads)
        }
        try step("album deleted") { try albums.delete(id: album) }
    }
}
