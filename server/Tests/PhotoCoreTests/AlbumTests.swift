import Testing
import Foundation
import GRDB
@testable import PhotoCore

@Suite struct AlbumTests {
    struct Env { let db: AppDatabase; let root: URL; let runner: JobRunner; let albums: AlbumService; let catalog: CatalogService; let ids: [String] }

    func env() throws -> Env {
        let root = Fixtures.tempDir()
        Fixtures.writeJPEG(to: root.appendingPathComponent("Paris 2008/eiffel.jpg"), dateTimeOriginal: "2008:12:20 10:00:00", offset: "+01:00", color: (1, 0, 0))
        Fixtures.writeJPEG(to: root.appendingPathComponent("Paris 2008/louvre.jpg"), dateTimeOriginal: "2008:12:21 10:00:00", offset: "+01:00", color: (0, 1, 0))
        Fixtures.writeJPEG(to: root.appendingPathComponent("Home/cat.jpg"), dateTimeOriginal: "2020:01:01 10:00:00", offset: "+01:00", color: (0, 0, 1))
        try Data(#"{"title":"Párizs 2008","description":""}"#.utf8).write(to: root.appendingPathComponent("Paris 2008/metadata.json"))
        try Data(#"{"description":"Sleepy tabby"}"#.utf8).write(to: root.appendingPathComponent("Home/cat.jpg.json"))
        let db = try AppDatabase.inMemory()
        let settings = SettingsStore(db: db)
        try settings.set(.libraryPath, root.path)
        let store = DerivativeStore(cacheDir: Fixtures.tempDir())
        let runner = JobRunner(db: db, settings: settings, derivatives: { store }, serverTZ: TimeZone(identifier: "UTC")!)
        runner.enqueue(.detectChanges)
        runner.waitUntilIdle()
        let ids = ["Paris 2008/eiffel.jpg", "Paris 2008/louvre.jpg", "Home/cat.jpg"].map { try! FileHasher.sha256(url: root.appendingPathComponent($0)) }
        return Env(db: db, root: root, runner: runner, albums: AlbumService(db: db, settings: settings),
                   catalog: CatalogService(db: db, settings: settings), ids: ids)
    }

    @Test func createAddRemoveReorder() throws {
        let e = try env()
        let a = try e.albums.create(title: "Best", assetIds: [e.ids[0], e.ids[2]])
        try e.albums.modify(id: a.id, add: [e.ids[1], e.ids[0]], remove: [], order: nil)
        #expect(try e.albums.members(id: a.id) == [e.ids[0], e.ids[2], e.ids[1]])
        try e.albums.modify(id: a.id, add: [], remove: [e.ids[2]], order: [e.ids[1], e.ids[0]])
        #expect(try e.albums.members(id: a.id) == [e.ids[1], e.ids[0]])
        try e.albums.update(id: a.id, title: "Favourites of 2008", coverAssetId: e.ids[0])
        let listed = try #require(try e.albums.list().first { $0.id == a.id })
        #expect(listed.title == "Favourites of 2008" && listed.count == 2 && listed.coverId == e.ids[0])
        try e.albums.delete(id: a.id)
        #expect(try e.albums.list().isEmpty)
    }

    @Test func membersSurviveMissingAndPurgeRemovesThem() throws {
        let e = try env()
        let a = try e.albums.create(title: "Cats", assetIds: [e.ids[2]])
        try FileManager.default.removeItem(at: e.root.appendingPathComponent("Home/cat.jpg"))
        e.runner.enqueue(.detectChanges)
        e.runner.waitUntilIdle()
        #expect(try e.albums.members(id: a.id) == [e.ids[2]])
        e.runner.enqueue(.purgeMissing)
        e.runner.waitUntilIdle()
        #expect(try e.albums.members(id: a.id).isEmpty)
    }

    @Test func takeoutImportIsIdempotent() throws {
        let e = try env()
        #expect(try e.albums.importTakeoutAlbums().created == 1)
        let again = try e.albums.importTakeoutAlbums()
        #expect(again.created == 0)
        let albums = try e.albums.list()
        #expect(albums.count == 1 && albums[0].title == "Párizs 2008" && albums[0].source == "takeout" && albums[0].count == 2)
        #expect(try e.albums.pendingTakeoutAlbums() == 0)
    }

    @Test func detectChangesHintsAtTakeoutAlbums() throws {
        let e = try env()
        #expect(e.runner.recent(limit: 1).first?.message?.contains("1 Google Takeout album") == true)
    }

    @Test func favoritesAreUserSet() throws {
        let e = try env()
        try e.albums.setFavorite(ids: [e.ids[0], e.ids[1]], favorite: true)
        let a = try #require(try e.db.writer.read { try Asset.fetchOne($0, key: e.ids[0]) })
        #expect(a.favorite && a.favoriteUserSet)
    }

    @Test func searchByNameFolderDescriptionAndAlbum() throws {
        let e = try env()
        _ = try e.albums.create(title: "Holiday picks", assetIds: [e.ids[1]])
        #expect(try e.albums.search("eiff") == [e.ids[0]])
        #expect(Set(try e.albums.search("paris")) == Set([e.ids[0], e.ids[1]]))
        #expect(try e.albums.search("tabby") == [e.ids[2]])
        #expect(try e.albums.search("holiday louvre") == [e.ids[1]])
        #expect(try e.albums.search("\"; DROP TABLE asset; --").isEmpty)
    }

    /// After the first search only changed photos are indexed again; an album change rebuilds it all.
    @Test func searchIndexFollowsChanges() throws {
        let e = try env()
        #expect(try e.albums.search("sunset").isEmpty)
        try e.db.writer.write {
            try $0.execute(sql: "UPDATE asset SET description = 'Sunset' WHERE id = ?", arguments: [e.ids[2]])
            try ChangeLog.record($0, entity: "asset", id: e.ids[2], op: "upsert")
        }
        #expect(try e.albums.search("sunset") == [e.ids[2]])
        #expect(try e.albums.search("tabby").isEmpty)              // its old description is gone
        #expect(try e.albums.search("cat") == [e.ids[2]])        // the rest of its text is still there
        let a = try e.albums.create(title: "Weekend", assetIds: [e.ids[0]])
        #expect(try e.albums.search("weekend") == [e.ids[0]])
        try e.albums.delete(id: a.id)
        #expect(try e.albums.search("weekend").isEmpty)
    }

    /// Text in photos goes to devices: all of it once, then what changed; search has it at once.
    @Test func textsForSearchingOnTheDevice() throws {
        let e = try env()
        let all = try e.catalog.texts(since: -1, catalogId: nil)
        #expect(all.reset && all.texts == [e.ids[2]: "Sleepy tabby\u{1F}"] && all.gone.isEmpty)
        _ = try e.albums.search("x")   // indexed up to here
        let texts = TextService(db: e.db)
        try texts.store(assetId: e.ids[0], text: "Pizza Napoli")
        try texts.store(assetId: e.ids[2], text: "Meow")
        #expect(try e.albums.search("pizza") == [e.ids[0]])
        let next = try e.catalog.texts(since: all.seq, catalogId: all.catalogId)
        #expect(!next.reset && next.texts == [e.ids[0]: "Pizza Napoli", e.ids[2]: "Sleepy tabby\u{1F}Meow"] && next.gone.isEmpty)
        try texts.store(assetId: e.ids[0], text: "")
        let last = try e.catalog.texts(since: next.seq, catalogId: all.catalogId)
        #expect(last.texts.isEmpty && last.gone == [e.ids[0]])
        // no text before or now: nothing to tell the devices
        try texts.store(assetId: e.ids[1], text: "")
        #expect(try e.catalog.texts(since: last.seq, catalogId: all.catalogId).seq == last.seq)
        #expect(try e.catalog.texts(since: last.seq, catalogId: "another").reset)
    }

    @Test func catalogIncludesAlbums() throws {
        let e = try env()
        let a = try e.albums.create(title: "Mix", assetIds: [e.ids[2], e.ids[0]])
        let snap = try e.catalog.catalog()
        #expect(snap.albums.first { $0.id == a.id }?.assetIds == [e.ids[2], e.ids[0]])
    }

    @Test func searchHandlesPunctuatedNames() throws {
        let e = try env()
        #expect(try e.albums.search("louvre.jpg") == [e.ids[1]])
        #expect(Set(try e.albums.search("Paris 2008/eiff")) == Set([e.ids[0]]))
    }

    @Test func contentChangeKeepsAlbumMembership() throws {
        let e = try env()
        let a = try e.albums.create(title: "Keep", assetIds: [e.ids[0], e.ids[2]])
        let path = e.root.appendingPathComponent("Home/cat.jpg")
        Fixtures.writeJPEG(to: path, width: 640, color: (0.3, 0.3, 0.3))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: path.path)
        e.runner.enqueue(.detectChanges)
        e.runner.waitUntilIdle()
        let newId = try FileHasher.sha256(url: path)
        #expect(try e.albums.members(id: a.id) == [e.ids[0], newId])
    }
}
