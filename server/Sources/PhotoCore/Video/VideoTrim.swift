@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

public enum TrimError: Error, CustomStringConvertible {
    case invalid(String)
    case notAVideo
    case failed(String)
    public var description: String {
        switch self {
        case .invalid(let s): s
        case .notAVideo: "Only videos can be trimmed."
        case .failed(let s): "Trimming failed: \(s)"
        }
    }
}

/// Video trims: kept in the database (`video_trim`), applied when playing and when exporting. The
/// library's files are never changed; "Save as New" writes a trimmed copy into the uploads folder.
public final class VideoTrimService: Sendable {
    /// Shortest clip a trim may leave.
    public static let minLength = 0.5

    let db: AppDatabase
    public init(db: AppDatabase) { self.db = db }

    /// Checks a range against the video's duration (it is clamped to the end).
    public func validated(id: String, start: Double, end: Double) throws -> (Double, Double) {
        let asset = try db.writer.read { try Asset.fetchOne($0, key: id) }
        guard let asset, asset.kind == "video", let duration = asset.duration else { throw TrimError.notAVideo }
        let s = max(0, start), e = min(duration, end)
        guard s.isFinite, e.isFinite, e - s >= Self.minLength else { throw TrimError.invalid("The trimmed clip is too short.") }
        return (s, e)
    }

    /// Sets the trim; the whole video (or nearly) removes it.
    public func set(id: String, start: Double, end: Double) throws {
        let (s, e) = try validated(id: id, start: start, end: end)
        let duration = try db.writer.read { try Double.fetchOne($0, sql: "SELECT duration FROM asset WHERE id = ?", arguments: [id]) } ?? e
        try db.writer.write { d in
            if s < 0.05 && duration - e < 0.05 {
                try d.execute(sql: "DELETE FROM video_trim WHERE assetId = ?", arguments: [id])
            } else {
                try d.execute(sql: "INSERT OR REPLACE INTO video_trim (assetId, start, \"end\", createdAt) VALUES (?, ?, ?, ?)",
                              arguments: [id, s, e, Date()])
            }
            try ChangeLog.record(d, entity: "asset", id: id, op: "upsert")
        }
    }

    public func revert(id: String) throws {
        try db.writer.write { d in
            try d.execute(sql: "DELETE FROM video_trim WHERE assetId = ?", arguments: [id])
            try ChangeLog.record(d, entity: "asset", id: id, op: "upsert")
        }
    }

    /// The video's content changed (same file): its trim follows it, unless it has another length now
    /// (the tool that rewrote it cut it).
    static func relink(_ d: Database, from old: Asset, to new: Asset) throws {
        guard new.kind == "video", let was = old.duration, let now = new.duration, abs(was - now) < 0.1 else { return }
        try d.execute(sql: """
            INSERT OR IGNORE INTO video_trim (assetId, start, "end", createdAt)
            SELECT ?, start, "end", createdAt FROM video_trim WHERE assetId = ?
            """, arguments: [new.id, old.id])
    }

    public func trim(id: String) throws -> (start: Double, end: Double)? {
        try db.writer.read { d in
            try Row.fetchOne(d, sql: "SELECT start, \"end\" FROM video_trim WHERE assetId = ?", arguments: [id]).map { ($0["start"], $0["end"]) }
        }
    }
}

/// Cutting and previewing videos without re-encoding.
public enum VideoCutter {
    /// File types AVFoundation writes without re-encoding.
    static func fileType(_ ext: String) -> AVFileType? {
        switch ext.lowercased() {
        case "mov", "qt": .mov
        case "mp4": .mp4
        case "m4v": .m4v
        default: nil
        }
    }

    /// Writes `[start, end]` of `source` to `output` without re-encoding (AVFoundation passthrough, or
    /// ffmpeg's stream copy for containers AVFoundation can't write). With `creationDate`, the copy
    /// carries that date (adjusted dates), in the time zone `tzOffset` when known. `turns`: quarter turns
    /// clockwise added to the video's rotation flag (players turn it; the pictures aren't re-encoded);
    /// containers without such a flag (AVI…) fail. A cut that fails leaves no file behind.
    public static func cut(source: URL, start: Double = 0, end: Double?, to output: URL, creationDate: Date? = nil,
                           tzOffset: Int? = nil, turns: Int = 0, ffmpeg: URL?) async throws {
        do {
            try await write(source: source, start: start, end: end, to: output, creationDate: creationDate, tzOffset: tzOffset,
                            turns: ((turns % 4) + 4) % 4, ffmpeg: ffmpeg)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Containers with a rotation flag that ffmpeg writes (QuickTime and MP4 family).
    public static let rotatable: Set<String> = ["mov", "qt", "mp4", "m4v", "3gp", "3g2"]

    /// `transform` turned `turns` quarter turns clockwise, moved back to the origin (as players expect).
    static func turned(_ transform: CGAffineTransform, naturalSize: CGSize, turns: Int) -> CGAffineTransform {
        var m = transform.concatenating(CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2))
        let r = CGRect(origin: .zero, size: naturalSize).applying(m)
        m = m.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
        return m
    }

    private static func write(source: URL, start: Double, end: Double?, to output: URL, creationDate: Date?,
                              tzOffset: Int?, turns: Int, ffmpeg: URL?) async throws {
        let stamp = creationDate.map { d -> String in
            let f = ISO8601DateFormatter()
            f.timeZone = TimeZone(secondsFromGMT: tzOffset ?? 0) ?? TimeZone(identifier: "UTC")!
            return f.string(from: d)
        }
        try? FileManager.default.removeItem(at: output)
        if turns != 0 && !rotatable.contains(output.pathExtension.lowercased()) {
            throw TrimError.failed("a .\(output.pathExtension) file can't say how it is rotated")
        }
        if let type = fileType(source.pathExtension), fileType(output.pathExtension) == type {
            let asset: AVAsset
            if turns != 0 {
                // the tracks' rotation is changed on a movie in memory; passthrough copies it into the file
                let movie = AVMutableMovie(url: source, options: nil)
                for t in try await movie.loadTracks(withMediaType: .video) {
                    t.preferredTransform = turned(t.preferredTransform, naturalSize: t.naturalSize, turns: turns)
                }
                asset = movie
            } else {
                asset = AVURLAsset(url: source)
            }
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw TrimError.failed("this video can't be exported")
            }
            let timescale: CMTimeScale = 600
            if let end {
                session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: timescale),
                                                end: CMTime(seconds: end, preferredTimescale: timescale))
            }
            var metadata = (try? await asset.load(.metadata)) ?? []
            if let creationDate {
                metadata.removeAll { $0.identifier == .commonIdentifierCreationDate || $0.identifier == .quickTimeMetadataCreationDate }
                let item = AVMutableMetadataItem()
                item.identifier = type == .mov ? .quickTimeMetadataCreationDate : .commonIdentifierCreationDate
                item.value = (stamp ?? ISO8601DateFormatter().string(from: creationDate)) as NSString
                item.dataType = kCMMetadataBaseDataType_UTF8 as String
                metadata.append(item)
            }
            session.metadata = metadata
            do {
                try await session.export(to: output, as: type)
            } catch {
                throw TrimError.failed(error.localizedDescription)
            }
            return
        }
        guard let ffmpeg else { throw TrimError.failed("this video format needs ffmpeg (brew install ffmpeg)") }
        var args = ["-nostdin", "-y", "-ss", String(format: "%.3f", start)]
        if let end { args += ["-to", String(format: "%.3f", end)] }
        if turns != 0 {
            // ffmpeg's rotation replaces the file's own (counter-clockwise degrees): add ours to it
            var current = 0
            if let track = try? await AVURLAsset(url: source).loadTracks(withMediaType: .video).first,
               let t = try? await track.load(.preferredTransform) {
                current = Int((atan2(t.b, t.a) * 180 / .pi).rounded())
            }
            let clockwise = ((current + turns * 90) % 360 + 360) % 360
            args += ["-display_rotation:v:0", String(-clockwise)]
        }
        args += ["-i", source.path, "-map", "0", "-c", "copy", "-map_metadata", "0"]
        if let creationDate { args += ["-metadata", "creation_time=\(ISO8601DateFormatter().string(from: creationDate))"] }
        args.append(output.path)
        let finalArgs = args
        // waits for ffmpeg: off the threads requests share
        let r = try await offCooperativePool { try ProcessOutput.run(ffmpeg, finalArgs) }
        guard r.status == 0 else { throw TrimError.failed(String(decoding: r.stderr.suffix(400), as: UTF8.self)) }
    }

    /// `count` frames across the video side by side in one JPEG (the trim editor's filmstrip), each turned
    /// `turns` quarter turns clockwise (a rotated video).
    public static func filmstrip(source: URL, duration: Double, count: Int, height: Int = 120, turns: Int = 0) async throws -> Data {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = turns % 2 == 1 ? CGSize(width: height, height: height * 4) : CGSize(width: height * 4, height: height)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        var frames: [CGImage] = []
        for i in 0..<count {
            let t = duration * (Double(i) + 0.5) / Double(count)
            if let (image, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)),
               let image = VideoRotationService.turned(image, turns: turns) { frames.append(image) }
            else if let last = frames.last { frames.append(last) }
        }
        guard let first = frames.first else { throw TrimError.failed("no frames") }
        let w = max(1, Int(Double(first.width) * Double(height) / Double(max(1, first.height))))
        let ctx = CGContext(data: nil, width: w * frames.count, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (i, f) in frames.enumerated() { ctx.draw(f, in: CGRect(x: i * w, y: 0, width: w, height: height)) }
        let data = NSMutableData()
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw TrimError.failed("filmstrip")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TrimError.failed("filmstrip") }
        return data as Data
    }
}
