import Testing
import Foundation
import CoreGraphics
import CoreImage
import GRDB
@testable import PhotoCore

/// The info panel's HDR line: what kind, which gain maps, how bright.
@Suite struct HDRInfoTests {
    typealias HDR = HDRDerivativeTests

    @Test func gainMapPhoto() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("hdr.heic")
        try HDR.writeHDR(to: src)
        let info = try #require(HDRInfo.read(src))
        #expect(info.kind == .gainMap && info.gainMaps.contains("iso"))
        #expect((info.headroom ?? 0) > 3, "\(String(describing: info.headroom))")
        // the Mac's preview carries the map too (what a photo only on a remote is judged by)
        let preview = try DerivativeStore(cacheDir: dir.appendingPathComponent("cache")).ensure(id: "abcdef", source: src, kind: .preview, format: .jpeg)
        #expect(HDRInfo.read(preview)?.kind == .gainMap)
    }

    @Test func pqAndFloatPhotos() throws {
        let dir = Fixtures.tempDir()
        let gm = dir.appendingPathComponent("gm.heic"), pq = dir.appendingPathComponent("pq.heic"), tiff = dir.appendingPathComponent("f.tiff")
        try HDR.writeHDR(to: gm)
        let hdr = try #require(CIImage(contentsOf: gm, options: [.expandToHDR: true]))
        try CIContext().writeHEIF10Representation(of: hdr, to: pq, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!)
        try CIContext().writeTIFFRepresentation(of: hdr, to: tiff, format: .RGBAh, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
        let p = try #require(HDRInfo.read(pq))
        #expect(p.kind == .pq && p.gainMaps.isEmpty && (p.headroom ?? 0) > 1.5, "\(p)")
        let f = try #require(HDRInfo.read(tiff))
        #expect(f.kind == .extended && (f.headroom ?? 0) > 3, "\(f)")
    }

    @Test func sdrPhoto() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("a.jpg")
        Fixtures.writeJPEG(to: src)
        #expect(HDRInfo.read(src) == HDRInfo())
        #expect(HDRInfo.read(dir.appendingPathComponent("missing.jpg")) == nil)
    }

    @Test func scansMarkHDRAndTheBackfillMarksOlderPhotosOnce() async throws {
        let root = Fixtures.tempDir()
        try HDR.writeHDR(to: root.appendingPathComponent("hdr.heic"))
        Fixtures.writeJPEG(to: root.appendingPathComponent("sdr.jpg"))
        #expect((ImageProbe.probe(url: root.appendingPathComponent("hdr.heic"))?.mediaFlags ?? 0) & MediaFlags.hdr != 0)
        let db = try AppDatabase.inMemory()
        let settings = SettingsStore(db: db)
        try settings.set(.libraryPath, root.path)
        let s = LibraryScanner(db: db, root: root, serverTZ: TimeZone(identifier: "UTC")!) { try FileHasher.sha256(url: $0) }
        _ = try s.detectChanges(progress: { _, _ in }, isCancelled: { false })
        func flags() throws -> [String: (Int, Bool)] {
            try db.writer.read { d in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(d, sql: """
                    SELECT f.relPath, a.mediaFlags, a.hdrChecked FROM asset a JOIN file f ON f.assetId = a.id
                    """).map { ($0["relPath"] as String, ($0["mediaFlags"] as Int, $0["hdrChecked"] as Bool)) })
            }
        }
        #expect(try flags()["hdr.heic"]! == (MediaFlags.hdr, true) && flags()["sdr.jpg"]! == (0, true))
        let catalog = CatalogService(db: db, settings: settings)
        #expect(try catalog.catalog().assets.contains { $0.name == "hdr.heic" && $0.mf == MediaFlags.hdr })

        // photos indexed before HDR was looked for
        try await db.writer.write { try $0.execute(sql: "UPDATE asset SET mediaFlags = 0, hdrChecked = 0") }
        let store = DerivativeStore(cacheDir: Fixtures.tempDir())
        #expect(try HDRBackfill.run(db: db, originals: catalog.originals, derivatives: store) == 1)
        #expect(try flags()["hdr.heic"]! == (MediaFlags.hdr, true) && flags()["sdr.jpg"]! == (0, true))
        #expect(try HDRBackfill.run(db: db, originals: catalog.originals, derivatives: store) == 0)
    }
}
