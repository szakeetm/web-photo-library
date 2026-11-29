import Testing
import Foundation
import GRDB
@testable import PhotoCore

/// A Live Photo kept as a still: only the database changes; the catalog and exports leave the motion out.
@Suite struct StillOnlyTests {
    @Test func keptStillDropsMotionFromCatalogAndExport() throws {
        let (db, ex, ids) = try ExportPlanTests().setup()
        let id = ids["A/a.jpg"]!
        try db.writer.write { d in
            try d.execute(sql: "INSERT INTO motion (assetId, root, relPath, size, mtime) VALUES (?, 'library', 'A/a.mov', 10, 0)",
                          arguments: [id])
        }
        let settings = SettingsStore(db: db)
        let albums = AlbumService(db: db, settings: settings)
        var o = ExportOptions()
        o.ids = [id]
        o.content = .original
        func entry() throws -> CatalogAsset? {
            try db.writer.read { try CatalogService.catalogAssets($0, ids: [id]) }.first
        }
        #expect(try ex.plan(o).map(\.path) == ["a.jpg", "a.MOV"])
        #expect(try entry()?.live == true && entry()?.st == nil)

        try albums.setStillOnly(ids: [id], still: true)
        #expect(try ex.plan(o).map(\.path) == ["a.jpg"])
        #expect(try entry()?.live == nil && entry()?.st == true)
        // the motion row (and file) is untouched
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM motion WHERE assetId = ?", arguments: [id]) } == 1)

        try albums.setStillOnly(ids: [id], still: false)
        #expect(try ex.plan(o).map(\.path) == ["a.jpg", "a.MOV"])
        #expect(try entry()?.live == true && entry()?.st == nil)
    }

    /// A photo without motion never reports `st`, even if flagged.
    @Test func notLiveIsNeverStill() throws {
        let (db, _, ids) = try ExportPlanTests().setup()
        let id = ids["B/b.png"]!
        try AlbumService(db: db, settings: SettingsStore(db: db)).setStillOnly(ids: [id], still: true)
        let e = try db.writer.read { try CatalogService.catalogAssets($0, ids: [id]) }.first
        #expect(e?.live == nil && e?.st == nil)
    }
}

@Suite struct CatalogCodecTests {
    /// Videos carry their codec in the catalog (for the Videos › By codec filter); photos don't.
    @Test func videoCodecInCatalog() throws {
        let (db, _, ids) = try ExportPlanTests().setup()
        let photo = ids["A/a.jpg"]!, video = ids["B/a.jpg"]!
        try db.writer.write { try $0.execute(sql: "UPDATE asset SET kind = 'video', duration = 3, videoCodec = 'HEVC' WHERE id = ?", arguments: [video]) }
        let cat = try db.writer.read { try CatalogService.catalogAssets($0, ids: [photo, video]) }
        #expect(cat.first { $0.id == video }?.vc == "hevc")
        #expect(cat.first { $0.id == photo }?.vc == nil)
    }
}
