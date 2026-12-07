import Testing
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import GRDB
@testable import PhotoCore

/// Photos saved as JPEG keep their metadata, orientation and HDR.
@Suite struct JPEGConverterTests {
    typealias HDR = HDRDerivativeTests

    func aux(_ url: URL) -> Set<String> {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        return Set(GainMap.types.filter { CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, $0) != nil }.map { $0 as String })
    }

    func type(_ url: URL) -> String? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceGetType($0) as String? }
    }

    @Test func whatIsConverted() {
        #expect(JPEGConverter.converts(type: UTType.heic.identifier))
        #expect(JPEGConverter.converts(type: UTType.png.identifier))
        #expect(JPEGConverter.converts(type: "com.adobe.raw-image"))
        #expect(!JPEGConverter.converts(type: UTType.jpeg.identifier))
        #expect(!JPEGConverter.converts(type: UTType.gif.identifier))
        #expect(!JPEGConverter.converts(type: UTType.heics.identifier))
        #expect(!JPEGConverter.converts(type: UTType.quickTimeMovie.identifier))
    }

    @Test(arguments: [1, 6])
    func gainMapPhotoStaysHDR(orientation: Int) throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("hdr.heic"), out = dir.appendingPathComponent("hdr.jpg")
        try HDR.writeHDR(to: src, orientation: orientation)
        try JPEGConverter.convert(source: src, to: out)
        #expect(type(out) == UTType.jpeg.identifier)
        #expect(aux(src).isSubset(of: aux(out)) && aux(out).contains(kCGImageAuxiliaryDataTypeISOGainMap as String))
        let a = try HDR.quadrants(src, hdr: true), b = try HDR.quadrants(out, hdr: true)
        #expect(b[a.firstIndex(of: a.max()!)!] > 2, "highlights above SDR white: \(a) vs \(b)")
        let sa = try HDR.quadrants(src, hdr: false), sb = try HDR.quadrants(out, hdr: false)
        for i in 0..<4 { #expect(abs(sa[i] - sb[i]) < 0.03, "SDR \(sa) vs \(sb)") }
    }

    /// iPhones before iOS 18 wrote only Apple's gain map: the JPEG gets an ISO one too, measured from the
    /// photo's two renditions. (ImageIO only writes ISO maps, so the measuring is tested on its own.)
    @Test func isoMapMeasuredFromTheRenditions() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("hdr.heic"), out = dir.appendingPathComponent("iso.jpg")
        try HDR.writeHDR(to: src)
        let s = try #require(CGImageSourceCreateWithURL(src as CFURL, nil))
        let map = try #require(JPEGConverter.isoGainMap(s))
        #expect(map.type == kCGImageAuxiliaryDataTypeISOGainMap)
        let d = try #require(CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(d, s, 0, nil)
        CGImageDestinationAddAuxiliaryDataInfo(d, map.type, map.info as CFDictionary)
        #expect(CGImageDestinationFinalize(d))
        let q = try HDR.quadrants(out, hdr: true)
        #expect(q[0] > 2 && q[3] < 0.5, "\(q)")
        // an SDR photo has none
        let sdr = dir.appendingPathComponent("sdr.jpg")
        Fixtures.writeJPEG(to: sdr)
        #expect(JPEGConverter.isoGainMap(try #require(CGImageSourceCreateWithURL(sdr as CFURL, nil))) == nil)
    }

    /// An HDR photo without a gain map (PQ) becomes SDR plus an ISO gain map.
    @Test func pqPhotoStaysHDR() throws {
        let dir = Fixtures.tempDir()
        let gm = dir.appendingPathComponent("gm.heic"), pq = dir.appendingPathComponent("pq.heic")
        try HDR.writeHDR(to: gm)
        let hdr = try #require(CIImage(contentsOf: gm, options: [.expandToHDR: true]))
        try CIContext().writeHEIF10Representation(of: hdr, to: pq, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!)
        #expect(aux(pq).isEmpty)
        let out = dir.appendingPathComponent("pq.jpg")
        try JPEGConverter.convert(source: pq, to: out)
        #expect(aux(out).contains(kCGImageAuxiliaryDataTypeISOGainMap as String))
        let q = try HDR.quadrants(out, hdr: true)
        #expect(q[0] > 2 && q[3] < 0.5, "\(q)")
    }

    @Test func sdrPhotoKeepsMetadataAndGetsTheAdjustedDate() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("a.png"), out = dir.appendingPathComponent("a.jpg")
        Fixtures.writeJPEG(to: src, dateTimeOriginal: "2021:07:04 15:30:00", offset: "+02:00", type: .png)
        try JPEGConverter.convert(source: src, to: out, date: (Date(timeIntervalSince1970: 1_600_000_000), 3600))
        #expect(type(out) == UTType.jpeg.identifier && aux(out).isEmpty)
        let p = try #require(ImageProbe.probe(url: out))
        #expect(p.exifLocalDate?.year == 2020 && p.exifLocalDate?.hour == 13, "\(String(describing: p.exifLocalDate))")
    }

    @Test func exportPlanConvertsNonJPEGPhotos() async throws {
        let (db, ex, ids) = try ExportPlanTests().setup()
        try MetadataService(db: db).change(ids: [ids["B/b.png"]!], DateChange(shift: -3600))
        var o = ExportOptions()
        o.library = true
        o.content = .both
        o.photosAsJPEG = true
        let entries = try ex.plan(o)
        #expect(entries.map(\.path) == ["a.jpg", "a (2).jpg", "b.jpg", "Originals/b.jpg"], "\(entries.map(\.path))")
        guard case .jpeg(_, true) = entries[2].source, case .original = entries[0].source, case .jpeg(_, false) = entries[3].source else {
            Issue.record("sources: \(entries.map(\.source))")
            return
        }
        let f = try #require(try await ex.resolve(entries[2], format: .jpeg))
        #expect(f.temporary && type(f.url) == UTType.jpeg.identifier)
        #expect(try #require(ImageProbe.probe(url: f.url)).exifLocalDate?.hour == 9)
        // without the option, the PNG stays a PNG
        o.photosAsJPEG = false
        #expect(try ex.plan(o).map(\.path).contains("b.png"))
    }

    @Test func animatedPNGIsRefused() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("anim.png")
        let d = try #require(CGImageDestinationCreateWithURL(src as CFURL, UTType.png.identifier as CFString, 2, nil))
        CGImageDestinationSetProperties(d, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        for c: CGFloat in [0, 1] {
            let ctx = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(red: c, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            CGImageDestinationAddImage(d, ctx.makeImage()!, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(d))
        #expect(throws: JPEGConverter.Failure.animated) { try JPEGConverter.convert(source: src, to: dir.appendingPathComponent("a.jpg")) }
    }

    /// CMYK becomes RGB: a CMYK JPEG shows wrong colours in much of the software JPEG is wanted for.
    @Test func cmykBecomesRGB() throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("cmyk.tiff"), out = dir.appendingPathComponent("cmyk.jpg")
        let ctx = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceCMYK(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        ctx.setFillColor(CGColor(genericCMYKCyan: 1, magenta: 0, yellow: 0, black: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let d = try #require(CGImageDestinationCreateWithURL(src as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(d))
        try JPEGConverter.convert(source: src, to: out)
        let img = try #require(CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(out as CFURL, nil)!, 0, nil))
        #expect(img.colorSpace?.model == .rgb)
    }

    /// A float TIFF brighter than SDR white keeps its highlights through an ISO gain map.
    @Test func floatHDRStaysHDR() throws {
        let dir = Fixtures.tempDir()
        let gm = dir.appendingPathComponent("gm.heic"), tiff = dir.appendingPathComponent("hdr.tiff")
        try HDR.writeHDR(to: gm)
        let hdr = try #require(CIImage(contentsOf: gm, options: [.expandToHDR: true]))
        try CIContext().writeTIFFRepresentation(of: hdr, to: tiff, format: .RGBAh,
                                                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
        let out = dir.appendingPathComponent("hdr.jpg")
        try JPEGConverter.convert(source: tiff, to: out)
        #expect(aux(out).contains(kCGImageAuxiliaryDataTypeISOGainMap as String))
        let q = try HDR.quadrants(out, hdr: true)
        #expect(q[0] > 2 && q[3] < 0.5, "\(q)")
    }

    /// A photo that can't be converted goes in as its original, under its own extension, and is listed.
    @Test func anUnconvertiblePhotoIsExportedAsItsOriginal() async throws {
        let (db, ex, ids) = try ExportPlanTests().setup()
        var o = ExportOptions()
        o.ids = [ids["B/b.png"]!]
        o.photosAsJPEG = true
        let entries = try ex.plan(o)
        #expect(entries.map(\.path) == ["b.jpg"])
        // a JPEG's estimate comes from its pixels, not the PNG's size
        let (w, h): (Int, Int) = try await db.writer.read { d in
            let r = try Row.fetchOne(d, sql: "SELECT width, height FROM asset WHERE id = ?", arguments: [ids["B/b.png"]!])!
            return (r["width"], r["height"])
        }
        #expect(entries[0].bytes == Int64(Double(w * h) * 0.35))
        // the file is damaged after the scan
        let url = try #require(try ex.catalog.originals.original(id: ids["B/b.png"]!))
        // (the scan's record follows, so the store still takes it for the scanned file)
        try Data(count: 4096).write(to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attrs[.modificationDate] as! Date).timeIntervalSince1970
        try await db.writer.write { try $0.execute(sql: "UPDATE file SET size = 4096, mtime = ? WHERE assetId = ?", arguments: [mtime, ids["B/b.png"]!]) }
        var written: [String: Data] = [:]
        try await ex.run(entries, format: .jpeg, write: { e, u, d in written[e.path] = try d ?? Data(contentsOf: u!) },
                         progress: { _ in }, isCancelled: { false })
        #expect(Set(written.keys) == ["b.png", ExportService.problemsFile], "\(written.keys)")
        #expect(String(decoding: written[ExportService.problemsFile]!, as: UTF8.self).contains("couldn't be converted to JPEG"))
    }
}
