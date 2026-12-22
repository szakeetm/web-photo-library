import CoreGraphics
import Foundation
import GRDB

/// Video rotations in quarter turns clockwise (1–3): kept in the database (`video_rotation`), applied
/// when playing (the app turns the picture), to the poster and filmstrip, and when exporting (the
/// copy's rotation flag is set; the video isn't re-encoded). The library's files are never changed.
///
/// The catalog gives a turned video its turns as its edit version (`ev`, so thumbnail URLs change with
/// it), its turns in `ro`, and its width and height as shown.
public final class VideoRotationService: Sendable {
    let db: AppDatabase
    public init(db: AppDatabase) { self.db = db }

    /// Turns a video a quarter turn; a full turn removes the rotation. Returns the new turns (0–3).
    @discardableResult
    public func rotate(id: String, clockwise: Bool) throws -> Int {
        try turn(id: id) { ($0 + (clockwise ? 1 : 3)) % 4 }
    }

    /// Sets a video's quarter turns clockwise (0: as filmed). The same however often it is asked, so an
    /// app that never got the answer can ask again.
    @discardableResult
    public func set(id: String, turns: Int) throws -> Int {
        try turn(id: id) { _ in ((turns % 4) + 4) % 4 }
    }

    private func turn(id: String, _ change: (Int) -> Int) throws -> Int {
        try db.writer.write { d in
            guard try String.fetchOne(d, sql: "SELECT kind FROM asset WHERE id = ?", arguments: [id]) == "video" else {
                throw TrimError.notAVideo
            }
            let now = try Int.fetchOne(d, sql: "SELECT turns FROM video_rotation WHERE assetId = ?", arguments: [id]) ?? 0
            let next = change(now)
            if next == 0 {
                try d.execute(sql: "DELETE FROM video_rotation WHERE assetId = ?", arguments: [id])
            } else {
                try d.execute(sql: "INSERT OR REPLACE INTO video_rotation (assetId, turns, createdAt) VALUES (?, ?, ?)",
                              arguments: [id, next, Date()])
            }
            try ChangeLog.record(d, entity: "asset", id: id, op: "upsert")
            return next
        }
    }

    /// The video's content changed (same file): its rotation follows it, unless its picture has another
    /// size now (the tool that rewrote it may have turned it).
    static func relink(_ d: Database, from old: Asset, to new: Asset) throws {
        guard new.kind == "video", old.width == new.width, old.height == new.height else { return }
        try d.execute(sql: """
            INSERT OR IGNORE INTO video_rotation (assetId, turns, createdAt)
            SELECT ?, turns, createdAt FROM video_rotation WHERE assetId = ?
            """, arguments: [new.id, old.id])
    }

    /// Quarter turns clockwise (0 when not turned).
    public func turns(id: String) throws -> Int {
        try db.writer.read { try Int.fetchOne($0, sql: "SELECT turns FROM video_rotation WHERE assetId = ?", arguments: [id]) } ?? 0
    }

    /// An image turned `turns` quarter turns clockwise.
    public static func turned(_ image: CGImage, turns: Int) -> CGImage? {
        let q = ((turns % 4) + 4) % 4
        guard q != 0 else { return image }
        let (w, h) = (image.width, image.height)
        let (ow, oh) = q % 2 == 1 ? (h, w) : (w, h)
        guard let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            ?? CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        // CoreGraphics' y axis points up: a clockwise turn on screen is a negative angle here
        ctx.translateBy(x: CGFloat(ow) / 2, y: CGFloat(oh) / 2)
        ctx.rotate(by: -CGFloat(q) * .pi / 2)
        ctx.draw(image, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }
}
