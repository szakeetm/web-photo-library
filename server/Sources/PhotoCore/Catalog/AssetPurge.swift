import Foundation
import GRDB

/// Every table with rows of a photo (an `assetId`), and what happens to them when the photo's file gets
/// new content (a tool rewrote it): the photo is then another asset, see `LibraryScanner.relink`.
/// Purging a photo deletes its rows from all of them. A new table must be added here: a test compares
/// this with the database, and checks that what is `carried` really is.
enum AssetTables {
    enum OnNewContent {
        /// what the user did: follows the photo to its new content
        case carried
        /// worked out from the file: made again for the new content
        case rebuilt
        /// where the files are: written by the scan itself
        case location
    }
    static let all: [(name: String, onNewContent: OnNewContent)] = [
        ("album_asset", .carried), ("edit", .carried), ("meta_edit", .carried), ("trash", .carried),
        ("video_trim", .carried), ("video_rotation", .carried),
        // (faces are found again and matched to the people by likeness; corrections made by hand aren't kept)
        ("face", .rebuilt), ("asset_text", .rebuilt), ("asset_print", .rebuilt), ("search_index", .rebuilt),
        ("live_analysis", .rebuilt),
        ("motion", .location), ("file", .location),
    ]
}

/// Forgets photos completely: their album memberships, edits, adjusted dates, trims and rotations, faces, recognised
/// objects and text, fingerprints, Live Photo clip and Trash entry go with them. Their files aren't
/// touched (the caller deletes cached images).
public enum AssetPurge {
    public static func purge(_ ids: [String], _ d: Database) throws {
        guard !ids.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        for a in ids { try ChangeLog.record(d, entity: "asset", id: a, op: "delete") }
        try ChangeLog.recordAlbums(d, containing: ids)
        for t in AssetTables.all { try d.execute(sql: "DELETE FROM \(t.name) WHERE assetId IN (SELECT value FROM json_each(?))", arguments: [json]) }
        try d.execute(sql: "DELETE FROM asset WHERE id IN (SELECT value FROM json_each(?))", arguments: [json])
    }

    /// Removes a source's files from the catalog, then purges the photos that were only there.
    /// Returns the purged photos.
    static func removeRoot(_ root: String, scanner: LibraryScanner, db: AppDatabase) throws -> [String] {
        let before = try db.writer.read { try String.fetchAll($0, sql: "SELECT DISTINCT assetId FROM file WHERE root = ?", arguments: [root]) }
        _ = try scanner.finishBatches(present: [], videos: [], dirs: [])
        return try db.writer.write { d in
            let orphaned = try before.filter { try Int.fetchOne(d, sql: "SELECT count(*) FROM file WHERE assetId = ?", arguments: [$0]) == 0 }
            try purge(orphaned, d)
            try d.execute(sql: "DELETE FROM remote_skip WHERE root = ?", arguments: [root])
            return orphaned
        }
    }
}
