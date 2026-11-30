import Foundation
import GRDB

/// What a probe found in one library file.
enum MediaProbe {
    case image(ProbeResult)
    case video(VideoProbeResult, ext: String)   // ext lowercased

    static func isVideo(_ url: URL) -> Bool { LibraryScanner.videoExtensions.contains(url.pathExtension.lowercased()) }

    /// Videos via `VideoProbe` (blocks on AVFoundation: call from scanner threads only), everything else via ImageIO.
    static func probe(url: URL) -> MediaProbe? {
        if isVideo(url) { return VideoProbe.probe(url: url).map { .video($0, ext: url.pathExtension.lowercased()) } }
        return ImageProbe.probe(url: url).map(MediaProbe.image)
    }
}

extension LibraryScanner {
    /// Classifies each video: a Live Photo motion clip (same folder + basename as a still, or the same Apple
    /// content id) is attached to that still as a `motion` row; any other video is indexed as a video asset.
    func indexVideos(_ videos: [Candidate], existing: [String: FileRow], probeVersions: [String: Int],
                     folderIds: [String: Int64], dirEntries: inout LibraryScanner.SidecarDirs, report: inout ScanReport,
                     tick: (Int) throws -> Void) throws {
        guard !videos.isEmpty else { return }
        let stills = try stillsByStem()
        var motionAt: [String: MotionRow] = [:]
        for m in try db.writer.read({ try MotionRow.filter(Column("root") == rootName).fetchAll($0) }) { motionAt[m.relPath] = m }
        // What the catalog knows of these videos, read once rather than per video (this loop adds no
        // photos and hides none, so it stays true throughout): whether an unchanged clip's still is a
        // present photo, a known video's content id and duration, and the photo with that content id.
        let clipStills = videos.compactMap { v in motionAt[v.relPath].flatMap { $0.size == v.size && $0.mtime == v.mtime ? $0.assetId : nil } }
        let knownVideos = try Self.json(videos.compactMap { existing[$0.relPath]?.assetId })
        let (presentStills, catalogVideos, photoByContentId) = try db.writer.read { d in
            let present = Set(try String.fetchAll(d, sql: """
                SELECT id FROM asset WHERE kind = 'photo' AND missingSince IS NULL AND id IN (SELECT value FROM json_each(?))
                """, arguments: [try Self.json(clipStills)]))
            var known: [String: (contentId: String?, duration: Double?)] = [:]
            for r in try Row.fetchAll(d, sql: "SELECT id, contentId, duration FROM asset WHERE id IN (SELECT value FROM json_each(?))",
                                      arguments: [knownVideos]) {
                known[r["id"]] = (r["contentId"], r["duration"])
            }
            let photos = Dictionary(try Row.fetchAll(d, sql: """
                SELECT contentId, MIN(id) AS id FROM asset WHERE kind = 'photo' AND missingSince IS NULL
                  AND contentId IN (SELECT contentId FROM asset WHERE id IN (SELECT value FROM json_each(?)))
                GROUP BY contentId
                """, arguments: [knownVideos]).map { ($0["contentId"] as String, $0["id"] as String) }, uniquingKeysWith: { a, _ in a })
            return (present, known, photos)
        }

        for (i, v) in videos.enumerated() {
            try tick(i)
            let old = existing[v.relPath]
            let oldUnchanged = old.map { $0.size == v.size && $0.mtime == v.mtime } ?? false
            // current: probed by this scanner version, and its sidecar not edited since
            let oldCurrent = old.map { (probeVersions[$0.assetId] ?? 0) >= Asset.currentProbeVersion } ?? false
                && !(oldUnchanged && sidecarChanged(old!, v, dirEntries: &dirEntries))

            if let m = motionAt[v.relPath], m.size == v.size, m.mtime == v.mtime, presentStills.contains(m.assetId) {
                continue   // unchanged motion clip: no probing
            }

            if let stillRel = knownMotion[v.relPath], let stillId = try presentPhoto(root: rootName, relPath: stillRel) {
                try attachMotion(v, to: stillId, probe: nil, old: old, previous: motionAt[v.relPath], report: &report)
                continue
            }

            let stem = stills[stemKey(v.relPath)]
            // A same-named clip of the still that already has another (identical-size) clip is a Takeout
            // duplicate: drop it without probing.
            if old == nil, let stem, let taken = try db.writer.read({ try MotionRow.fetchOne($0, key: stem.id) }),
               taken.root != rootName || taken.relPath != v.relPath, taken.size == v.size {
                continue
            }

            // Duration and content id: from the catalog for an unchanged video asset, else from a probe
            // (which attachMotion and indexCandidate reuse).
            var probe: VideoProbeResult?
            let contentId: String?, duration: Double?
            let fromCatalog = old != nil && oldUnchanged && oldCurrent
            if let old, fromCatalog {
                contentId = catalogVideos[old.assetId]?.contentId ?? nil
                duration = catalogVideos[old.assetId]?.duration ?? nil
            } else {
                probe = VideoProbe.probe(url: v.url)
                contentId = probe?.contentId
                duration = probe?.duration
            }
            var stillId = try contentId.flatMap { fromCatalog ? photoByContentId[$0] : try photo(withContentId: $0) }
            if stillId == nil, let stem, Self.isStemMotion(duration: duration, videoContentId: contentId, stillContentId: stem.contentId) {
                stillId = stem.id
            }

            if let stillId {
                try attachMotion(v, to: stillId, probe: probe, old: old, previous: motionAt[v.relPath], report: &report)
                continue
            }

            if let m = motionAt[v.relPath] {
                try db.writer.write { d in
                    try m.delete(d)
                    try ChangeLog.record(d, entity: "asset", id: m.assetId, op: "upsert")
                }
            }
            if let old, oldUnchanged {
                if oldCurrent {
                    report.unchanged += 1
                } else if try refreshMetadata(old, url: v.url, mtime: v.mtime, dirEntries: &dirEntries) {
                    report.updated += 1
                } else {
                    report.skipped += 1
                    report.errors.append("Unreadable video: \(v.relPath)")
                }
                continue
            }
            if probe == nil { probe = VideoProbe.probe(url: v.url) }
            guard let probe else {
                report.skipped += 1
                report.errors.append("Unreadable video: \(v.relPath)")
                continue
            }
            switch try indexCandidate(v, old: old, folderId: folderIds[parentRel(v.relPath)]!, dirEntries: &dirEntries, video: probe) {
            case .indexed:
                if old == nil { report.added += 1 } else { report.updated += 1 }
            case .skipped(let why):
                report.skipped += 1
                report.errors.append(why)
            }
        }
    }

    /// Records `v` as the still's motion clip. A still keeps the first clip it got (Takeout duplicates);
    /// a video that used to be an asset loses its `file` row either way.
    private func attachMotion(_ v: Candidate, to stillId: String, probe: VideoProbeResult?, old: FileRow?,
                              previous: MotionRow?, report: inout ScanReport) throws {
        let taken = try db.writer.read { try MotionRow.fetchOne($0, key: stillId) }
        let duplicate = taken.map { $0.root != rootName || $0.relPath != v.relPath } ?? false
        var codec: String?
        if !duplicate {
            guard let p = probe ?? VideoProbe.probe(url: v.url) else {
                report.skipped += 1
                report.errors.append("Unreadable video: \(v.relPath)")
                return
            }
            codec = p.codec
        }
        try db.writer.write { d in
            if let previous, previous.assetId != stillId {
                try previous.delete(d)
                try ChangeLog.record(d, entity: "asset", id: previous.assetId, op: "upsert")
            }
            if !duplicate {
                try MotionRow(assetId: stillId, root: self.rootName, relPath: v.relPath, size: v.size, mtime: v.mtime, codec: codec)
                    .save(d)
                try ChangeLog.record(d, entity: "asset", id: stillId, op: "upsert")
            }
            if let old {
                try old.delete(d)
                try self.markMissingIfOrphaned(d, assetId: old.assetId)
            }
        }
        if !duplicate { report.liveMotion += 1 }
        if old != nil { report.removed += 1 }
    }

    /// Videos of this root that are a present photo's Live Photo clip by content id, attached to it from
    /// the catalog alone. A remote source looks only at changed files, a batch at a time: a clip that came
    /// in an earlier batch than its still (another folder) stayed a video. Returns how many were attached.
    func attachClipsByContentId() throws -> Int {
        try db.writer.write { d in
            let rows = try Row.fetchAll(d, sql: """
                SELECT f.id AS fileId, f.relPath, f.size, f.mtime, v.id AS videoId, v.videoCodec,
                       (SELECT p.id FROM asset p WHERE p.contentId = v.contentId AND p.kind = 'photo' AND p.missingSince IS NULL
                        ORDER BY p.id LIMIT 1) AS stillId
                FROM file f JOIN asset v ON v.id = f.assetId
                WHERE f.root = ? AND v.kind = 'video' AND v.missingSince IS NULL AND v.contentId IS NOT NULL
                """, arguments: [rootName])
            var attached = 0
            for r in rows {
                guard let stillId: String = r["stillId"] else { continue }
                if try MotionRow.fetchOne(d, key: stillId) == nil {
                    try MotionRow(assetId: stillId, root: rootName, relPath: r["relPath"], size: r["size"], mtime: r["mtime"],
                                  codec: r["videoCodec"]).insert(d)
                    try ChangeLog.record(d, entity: "asset", id: stillId, op: "upsert")
                    attached += 1
                }
                // the still has its clip already (a duplicate): the video goes either way
                try d.execute(sql: "DELETE FROM file WHERE id = ?", arguments: [r["fileId"] as Int64])
                try markMissingIfOrphaned(d, assetId: r["videoId"])
            }
            return attached
        }
    }

    /// Motion rows whose clip is no longer on disk (outside unreadable folders) are dropped.
    func removeVanishedMotion(present: Set<String>, keep: (String) -> Bool) throws {
        let rows = try db.writer.read { try MotionRow.filter(Column("root") == rootName).fetchAll($0) }
        let gone = rows.filter { !present.contains($0.relPath) && !keep($0.relPath) }
        guard !gone.isEmpty else { return }
        try db.writer.write { d in
            for m in gone {
                try m.delete(d)
                try ChangeLog.record(d, entity: "asset", id: m.assetId, op: "upsert")
            }
        }
    }

    /// Re-index: re-probe each motion clip of this root (size, mtime, codec); drop those that vanished.
    func refreshMotion(isCancelled: () -> Bool) throws {
        let rows = try db.writer.read { try MotionRow.filter(Column("root") == rootName).fetchAll($0) }
        for var m in rows {
            if isCancelled() { throw ScanError.cancelled }
            let url = root.appendingPathComponent(m.relPath)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let probe = attrs == nil ? nil : VideoProbe.probe(url: url)
            try db.writer.write { d in
                if let attrs, let probe {
                    m.size = (attrs[.size] as? NSNumber)?.int64Value ?? m.size
                    m.mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? m.mtime
                    m.codec = probe.codec
                    try m.update(d)
                } else {
                    try m.delete(d)
                }
                try ChangeLog.record(d, entity: "asset", id: m.assetId, op: "upsert")
            }
        }
    }

    /// Longest clip a same-name-only match treats as Live Photo motion (Apple's are about 3 s).
    static let maxStemMotionDuration = 6.0

    /// A video that matches a still by folder + basename only is its motion clip when it is short and
    /// their Live Photo ids don't contradict each other (a content-id match needs neither test).
    static func isStemMotion(duration: Double?, videoContentId: String?, stillContentId: String?) -> Bool {
        guard let duration, duration <= maxStemMotionDuration else { return false }
        if let v = videoContentId, let s = stillContentId, v != s { return false }
        return true
    }

    private struct Still { let id: String; let contentId: String? }

    /// "dir/lowercased-stem" → the first present photo with that name in this root.
    private func stillsByStem() throws -> [String: Still] {
        let rows = try db.writer.read { d in
            try Row.fetchAll(d, sql: """
                SELECT f.relPath, f.assetId, a.contentId FROM file f JOIN asset a ON a.id = f.assetId
                WHERE f.root = ? AND a.kind = 'photo' AND a.missingSince IS NULL ORDER BY f.relPath
                """, arguments: [rootName])
        }
        var out: [String: Still] = [:]
        for r in rows {
            let key = stemKey(r["relPath"])
            if out[key] == nil { out[key] = Still(id: r["assetId"], contentId: r["contentId"]) }
        }
        return out
    }

    private func stemKey(_ rel: String) -> String {
        parentRel(rel) + "/" + ((rel as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
    }

    /// The present photo whose file is `relPath` in `root`.
    private func presentPhoto(root: String, relPath: String) throws -> String? {
        try db.writer.read {
            try String.fetchOne($0, sql: """
                SELECT a.id FROM file f JOIN asset a ON a.id = f.assetId
                WHERE f.root = ? AND f.relPath = ? AND a.kind = 'photo' AND a.missingSince IS NULL
                """, arguments: [root, relPath])
        }
    }

    private func photo(withContentId cid: String) throws -> String? {
        try db.writer.read {
            try String.fetchOne($0, sql: "SELECT id FROM asset WHERE contentId = ? AND kind = 'photo' AND missingSince IS NULL ORDER BY id LIMIT 1",
                                arguments: [cid])
        }
    }
}
