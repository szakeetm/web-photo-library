import Testing
import Foundation
@preconcurrency import AVFoundation
import GRDB
@testable import PhotoCore

@Suite struct VideoTrimTests {
    @Test func cutsWithoutReencodingAndKeepsTheDate() async throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("clip.mov")
        try await Fixtures.writeVideo(to: src, width: 320, height: 240, seconds: 4, creationDate: "2021-07-04T15:30:00+0200")
        let out = dir.appendingPathComponent("cut.mov")
        let date = ISO8601DateFormatter().date(from: "2020-01-02T03:04:05Z")!
        try await VideoCutter.cut(source: src, start: 1, end: 3, to: out, creationDate: date, tzOffset: 3600, ffmpeg: nil)
        let asset = AVURLAsset(url: out)
        let seconds = try await asset.load(.duration).seconds
        #expect(abs(seconds - 2) < 0.2)
        let probe = try #require(VideoProbe.probe(url: out))
        #expect(probe.takenAt == date && probe.tzOffset == 3600)
    }

    @Test func rotatesWithoutReencoding() async throws {
        let dir = Fixtures.tempDir()
        let src = dir.appendingPathComponent("clip.mov")
        try await Fixtures.writeVideo(to: src, width: 320, height: 240, seconds: 2)
        // AVFoundation (QuickTime), a quarter turn
        let out = dir.appendingPathComponent("turned.mov")
        try await VideoCutter.cut(source: src, end: nil, to: out, turns: 1, ffmpeg: nil)
        var p = try #require(VideoProbe.probe(url: out))
        #expect(p.width == 240 && p.height == 320)
        // turning a turned file adds up: half a turn
        let again = dir.appendingPathComponent("again.mov")
        try await VideoCutter.cut(source: out, end: nil, to: again, turns: 1, ffmpeg: nil)
        let t = try await AVURLAsset(url: again).loadTracks(withMediaType: .video)[0].load(.preferredTransform)
        #expect(t.a == -1 && t.d == -1)
        // AVI can't say it is turned
        await #expect(throws: TrimError.self) {
            try await VideoCutter.cut(source: src, end: nil, to: dir.appendingPathComponent("x.avi"), turns: 1, ffmpeg: nil)
        }
        // ffmpeg (a 3GP copy), three quarter turns
        if let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let gp = dir.appendingPathComponent("clip.3gp")
            try await VideoCutter.cut(source: src, end: nil, to: gp, ffmpeg: URL(fileURLWithPath: ffmpeg))
            let turned = dir.appendingPathComponent("turned.3gp")
            try await VideoCutter.cut(source: gp, end: nil, to: turned, turns: 3, ffmpeg: URL(fileURLWithPath: ffmpeg))
            let t3 = try await AVURLAsset(url: turned).loadTracks(withMediaType: .video)[0].load(.preferredTransform)
            #expect(abs(atan2(t3.b, t3.a) * 180 / .pi - -90) < 0.5)
            p = try #require(VideoProbe.probe(url: turned))
            #expect(p.width == 240 && p.height == 320)
        }
    }

    @Test func turnsImages() throws {
        let ctx = CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = ctx.makeImage()!
        let q = try #require(VideoRotationService.turned(image, turns: 1))
        #expect(q.width == 2 && q.height == 4)
        let h = try #require(VideoRotationService.turned(image, turns: 2))
        #expect(h.width == 4 && h.height == 2)
    }

    @Test func storesRotations() throws {
        let db = try AppDatabase.inMemory()
        let id = String(repeating: "a", count: 64)
        try db.writer.write { d in
            var a = Asset.placeholder(id: id)
            a.kind = "video"; a.duration = 10
            try a.insert(d)
        }
        let s = VideoRotationService(db: db)
        #expect(try s.rotate(id: id, clockwise: false) == 3)
        #expect(try s.rotate(id: id, clockwise: true) == 0)
        #expect(try s.set(id: id, turns: 1) == 1)
        #expect(try s.set(id: id, turns: 1) == 1) // asked again: not turned twice
        #expect(try s.set(id: id, turns: 0) == 0)
        #expect(try s.turns(id: id) == 0)
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM video_rotation") } == 0)
    }

    @Test func filmstripHasFrames() async throws {
        let src = Fixtures.tempDir().appendingPathComponent("clip.mov")
        try await Fixtures.writeVideo(to: src, width: 320, height: 240, seconds: 2)
        let data = try await VideoCutter.filmstrip(source: src, duration: 2, count: 4, height: 60)
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.height == 60 && image.width == 4 * 80)
    }

    @Test func storesAndValidatesTrims() throws {
        let db = try AppDatabase.inMemory()
        let id = String(repeating: "a", count: 64)
        try db.writer.write { d in
            var a = Asset.placeholder(id: id)
            a.kind = "video"; a.duration = 10
            try a.insert(d)
        }
        let s = VideoTrimService(db: db)
        try s.set(id: id, start: 2, end: 20)  // clamped to the end
        #expect(try s.trim(id: id)! == (2, 10))
        #expect(throws: TrimError.self) { try s.set(id: id, start: 5, end: 5.2) }
        try s.set(id: id, start: 0, end: 10)  // the whole video: no trim
        #expect(try s.trim(id: id) == nil)
    }
}
