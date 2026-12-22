import Foundation
import GRDB
import Testing
@testable import PhotoCore

/// What happens to a photo's rows when its file gets new content, for every table that has some.
@Suite struct AssetTablesTests {
    /// A new table with an `assetId` must say (in AssetTables) what happens to its rows, or they would be
    /// lost when a tool rewrites the file, and left behind when the photo is purged.
    @Test func everyTableOfAPhotoIsListed() throws {
        let db = try AppDatabase.inMemory()
        let found = try db.writer.read { d in
            try String.fetchAll(d, sql: """
                SELECT m.name FROM sqlite_master m JOIN pragma_table_info(m.name) c
                WHERE m.type = 'table' AND c.name = 'assetId' AND m.name NOT GLOB 'search_index_*'
                """)
        }
        #expect(Set(found) == Set(AssetTables.all.map(\.name)))
        #expect(found.count == AssetTables.all.count)
    }

    static func scan(_ root: URL, _ db: AppDatabase) throws {
        _ = try LibraryScanner(db: db, root: root, serverTZ: TimeZone(identifier: "UTC")!).detectChanges(progress: { _, _ in }, isCancelled: { false })
    }
    static func touch(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
    }

    /// Everything the user did to a video (and what any carried table holds) is there after a tool rewrote it.
    @Test func whatTheUserDidFollowsARewrittenFile() async throws {
        let root = Fixtures.tempDir(), db = try AppDatabase.inMemory(), settings = SettingsStore(db: db)
        let file = root.appendingPathComponent("clip.mov")
        try await Fixtures.writeVideo(to: file, width: 320, height: 240, seconds: 3, creationDate: "2021-07-04T15:30:00+0200")
        try Self.scan(root, db)
        let old = try FileHasher.sha256(url: file)
        try VideoTrimService(db: db).set(id: old, start: 0.5, end: 2)
        try VideoRotationService(db: db).set(id: old, turns: 1)
        let albums = AlbumService(db: db, settings: settings)
        let album = try albums.create(title: "Trip", assetIds: [old])
        try albums.update(id: album.id, coverAssetId: old)
        try MetadataService(db: db).change(ids: [old], DateChange(shift: 3600))
        var recipe = EditRecipe()
        recipe.exposure = 0.5
        let encoded = try EditService.encode(recipe)
        try await db.writer.write { d in
            try d.execute(sql: "INSERT INTO edit (assetId, version, recipe, createdAt) VALUES (?, 1, ?, ?)", arguments: [old, encoded, Date()])
            try d.execute(sql: "UPDATE asset SET editVersion = 1 WHERE id = ?", arguments: [old])
        }
        _ = try PhotoTrash.trash(ids: [old], db: db, uploadsRoot: nil)

        try await Fixtures.writeVideo(to: file, width: 320, height: 240, seconds: 3, creationDate: "2022-07-04T15:30:00+0200")
        try Self.touch(file)
        try Self.scan(root, db)
        let new = try FileHasher.sha256(url: file)
        #expect(new != old)
        for t in AssetTables.all where t.onNewContent == .carried {
            let n = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(t.name) WHERE assetId = ?", arguments: [new]) }
            #expect(n == 1, "\(t.name)")
        }
        #expect(try VideoRotationService(db: db).turns(id: new) == 1)
        #expect(try VideoTrimService(db: db).trim(id: new)?.end == 2)
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT coverAssetId FROM album") } == new)
    }

    /// A video that was itself turned or cut doesn't get the turn or the trim once more.
    @Test func aTurnedOrCutFileLosesItsRotationOrTrim() async throws {
        let root = Fixtures.tempDir(), db = try AppDatabase.inMemory()
        let file = root.appendingPathComponent("clip.mov")
        try await Fixtures.writeVideo(to: file, width: 320, height: 240, seconds: 3)
        try Self.scan(root, db)
        let old = try FileHasher.sha256(url: file)
        try VideoTrimService(db: db).set(id: old, start: 0.5, end: 2)
        try VideoRotationService(db: db).set(id: old, turns: 1)
        try await Fixtures.writeVideo(to: file, width: 240, height: 320, seconds: 2)
        try Self.touch(file)
        try Self.scan(root, db)
        let new = try FileHasher.sha256(url: file)
        #expect(try VideoRotationService(db: db).turns(id: new) == 0)
        #expect(try VideoTrimService(db: db).trim(id: new) == nil)
    }
}
