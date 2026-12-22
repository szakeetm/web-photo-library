import Testing
import Foundation
import GRDB
@testable import PhotoCore

@Suite struct LiveAnalysisTests {
    typealias F = LiveAnalysis.Findings

    @Test func categoryRule() {
        #expect(LiveAnalysis.category(F(), stillFaces: false) == "o")
        #expect(LiveAnalysis.category(F(), stillFaces: true) == "p")
        #expect(LiveAnalysis.category(F(faces: 1), stillFaces: false) == "p")
        #expect(LiveAnalysis.category(F(hands: 1), stillFaces: false) == "p")
        #expect(LiveAnalysis.category(F(people: 0.6), stillFaces: false) == "p")
        #expect(LiveAnalysis.category(F(people: 0.4), stillFaces: false) == "o")
        #expect(LiveAnalysis.category(F(animal: 0.9), stillFaces: false) == "p")
        #expect(LiveAnalysis.category(F(scene: 0.3), stillFaces: false) == "s")
        #expect(LiveAnalysis.category(F(scene: 0.2), stillFaces: false) == "o")
        // people win over scenery
        #expect(LiveAnalysis.category(F(people: 0.9, scene: 0.9), stillFaces: false) == "p")
    }

    /// Findings stored per photo give the catalog its category (the same rule in SQL, a face in the
    /// still included); pending and counts follow.
    @Test func storedFindingsGiveTheCatalogCategory() throws {
        let (db, _, ids) = try ExportPlanTests().setup()
        let a = ids["A/a.jpg"]!, b = ids["B/a.jpg"]!, c = ids["B/b.png"]!
        try db.writer.write { d in
            for (i, id) in [a, b, c].enumerated() {
                try d.execute(sql: "INSERT INTO motion (assetId, root, relPath, size, mtime) VALUES (?, 'library', ?, 10, 0)",
                              arguments: [id, "m\(i).mov"])
            }
        }
        #expect(Set(try LiveAnalysis.pending(db)) == [a, b, c])
        #expect(try LiveAnalysis.counts(db) == (0, 3))
        func lc(_ id: String) throws -> String? { try db.writer.read { try CatalogService.catalogAssets($0, ids: [id]) }.first?.lc }
        #expect(try lc(a) == nil)   // not analysed yet

        try db.writer.write { d in
            try LiveAnalysis.store(d, assetId: a, findings: F(scene: 0.8))
            try LiveAnalysis.store(d, assetId: b, findings: F())
            try LiveAnalysis.store(d, assetId: c, findings: nil)   // unreadable: done, not sorted
        }
        #expect(try lc(a) == "s")
        #expect(try lc(b) == "o")
        #expect(try lc(c) == nil)
        #expect(try LiveAnalysis.pending(db).isEmpty)
        #expect(try LiveAnalysis.counts(db) == (3, 3))

        // a face found in the still later makes it People & animals
        try db.writer.write { d in
            try d.execute(sql: "INSERT INTO face (assetId, x, y, w, h, quality, embedding) VALUES (?, 0, 0, 0.1, 0.1, 0.9, x'00')",
                          arguments: [b])
        }
        #expect(try lc(b) == "p")
        // a photo without a clip never has a category
        try db.writer.write { try $0.execute(sql: "DELETE FROM motion WHERE assetId = ?", arguments: [a]) }
        #expect(try lc(a) == nil)
    }

    /// A real clip: three frames read (AVFoundation's async API), and the same findings every time,
    /// labels with equal confidence included.
    @Test(.enabled(if: FFmpeg.locate() != nil, "needs ffmpeg to make a clip"))
    func aClipGivesTheSameFindingsEveryTime() throws {
        let clip = Fixtures.tempDir().appendingPathComponent("clip.mov")
        let p = Process()
        p.executableURL = FFmpeg.locate()
        p.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x480:duration=2:rate=30",
                       "-c:v", "libx264", "-pix_fmt", "yuv420p", clip.path]
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        let frames = try LiveAnalysis.frames(clip: clip)
        #expect(frames.count == 3 && frames.allSatisfy { $0.width == 640 && $0.height == 480 })
        let first = try LiveAnalysis.analyze(clip: clip)
        for _ in 0..<3 { #expect(try LiveAnalysis.analyze(clip: clip) == first) }
    }

    /// Clips whose drive isn't connected stay pending (they are not Objects); one that is there but can't
    /// be read is done.
    @Test func clipsThatAreAwayAreTriedAgainLater() throws {
        let library = Fixtures.tempDir(), db = try AppDatabase.inMemory(), settings = SettingsStore(db: db)
        try settings.set(.libraryPath, library.path)
        let bad = library.appendingPathComponent("bad.mov")
        try Data("not a movie".utf8).write(to: bad)
        let mtime = (try FileManager.default.attributesOfItem(atPath: bad.path)[.modificationDate] as! Date).timeIntervalSince1970
        try db.writer.write { d in
            func add(_ id: String, _ root: String, _ rel: String, _ size: Int, _ mtime: Double) throws {
                try Asset.placeholder(id: id).insert(d)
                try d.execute(sql: "INSERT INTO motion (assetId, root, relPath, size, mtime) VALUES (?, ?, ?, ?, ?)", arguments: [id, root, rel, size, mtime])
            }
            for i in 0..<8 { try add("away\(i)", "folder-1", "\(i).mov", 10, 0) }
            try add("bad", Roots.library, "bad.mov", 11, mtime)
        }
        let store = DerivativeStore(cacheDir: Fixtures.tempDir())
        let runner = JobRunner(db: db, settings: settings, derivatives: { store })
        for _ in 0..<2 {   // the second pass tries them again, and ends too
            let id = runner.enqueue(.liveAnalysis)
            runner.waitUntilIdle()
            #expect(runner.job(id: id)?.state == "done")
            #expect(runner.job(id: id)?.message?.contains("8 not available now") == true)
            #expect(try Set(LiveAnalysis.pending(db)) == Set((0..<8).map { "away\($0)" }))
        }
        #expect(try db.writer.read { try Bool.fetchOne($0, sql: "SELECT failed FROM live_analysis WHERE assetId = 'bad'") } == true)
    }

    @Test func unreadableClipThrows() throws {
        let f = Fixtures.tempDir().appendingPathComponent("x.mov")
        try Data("not a movie".utf8).write(to: f)
        #expect(throws: (any Error).self) { try LiveAnalysis.analyze(clip: f) }
    }
}
