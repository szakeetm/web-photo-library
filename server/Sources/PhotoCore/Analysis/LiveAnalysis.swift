import AVFoundation
import Foundation
import GRDB
import Vision

/// What a Live Photo's motion clip shows, to sort Live Photos into People & animals, Scenes and
/// Objects (the static candidates). Apple Vision on three frames of the clip (start, middle, end):
/// faces, hands, animals, and scene labels (people, outdoors, water, sky…). Calibrated on the owner's
/// verdicts (tools/live-calibration): what makes a Live Photo worth keeping is what's in it, not how
/// many pixels change, and when in doubt it stays Live.
///
/// The raw findings are stored, and the category is worked out from them when the catalog is read,
/// so a change of the rule (or faces found later in the still) needs no new analysis.
public enum LiveAnalysis {
    /// Bump to analyse every clip again (the findings stored changed).
    public static let version = 1

    /// Scene labels that mean people.
    static let peopleLabels: Set<String> = ["people", "adult", "crowd", "child", "baby", "teen"]
    /// Scene labels that mean outdoors, water, sky or plants: Scenes rather than Objects.
    static let sceneLabels: Set<String> = [
        "outdoor", "sky", "water", "water_body", "waterways", "liquid", "land", "plant", "foliage",
        "mountain", "snow", "beach", "lake", "sea", "river",
    ]

    /// Thresholds of the rule (see `category`).
    public static let peopleMin = 0.5, animalMin = 0.5, sceneMin = 0.25

    public struct Findings: Sendable, Equatable {
        public var faces = 0
        public var hands = 0
        /// The best confidence over the three frames.
        public var people = 0.0
        public var animal = 0.0
        public var scene = 0.0
        /// The strongest scene labels (label:confidence), for a look at why.
        public var labels = ""
    }

    /// The clip positions looked at (start, middle, end).
    static let framePositions = [0.15, 0.5, 0.85]

    /// Vision on three frames of the clip. One clip at a time: Vision schedules its work on the
    /// Neural Engine itself, and calling it from several threads at once can deadlock inside it.
    public static func analyze(clip: URL) throws -> Findings {
        try findings(frames: frames(clip: clip))
    }

    /// The three frames (fitted into 640 px), read with AVFoundation's async API (AsyncBridge).
    static func frames(clip: URL) throws -> [CGImage] {
        try AsyncBridge.wait { try await loadFrames(clip: clip) }
    }

    static func loadFrames(clip: URL) async throws -> [CGImage] {
        let asset = AVURLAsset(url: clip)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw LiveAnalysisError.unreadable }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        var out: [CGImage] = []
        for at in framePositions {
            out.append(try await gen.image(at: CMTime(seconds: duration * at, preferredTimescale: 600)).image)
        }
        return out
    }

    static func findings(frames: [CGImage]) throws -> Findings {
        var f = Findings()
        var best: [String: Float] = [:]
        for image in frames {
            let classify = VNClassifyImageRequest()
            let hands = VNDetectHumanHandPoseRequest()
            hands.maximumHandCount = 4
            let animals = VNRecognizeAnimalsRequest()
            let faces = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: image).perform([classify, hands, animals, faces])
            for o in classify.results ?? [] where o.confidence >= 0.1 {
                best[o.identifier] = max(best[o.identifier] ?? 0, o.confidence)
            }
            f.hands = max(f.hands, (hands.results ?? []).filter { $0.confidence > 0.5 }.count)
            f.faces = max(f.faces, (faces.results ?? []).filter { $0.confidence > 0.5 }.count)
            for a in animals.results ?? [] { f.animal = max(f.animal, Double(a.labels.map(\.confidence).max() ?? 0)) }
        }
        f.people = Double(peopleLabels.compactMap { best[$0] }.max() ?? 0)
        f.animal = max(f.animal, Double(best["animal"] ?? 0))
        f.scene = Double(sceneLabels.compactMap { best[$0] }.max() ?? 0)
        // equal confidences by name: the same clip always gives the same list
        f.labels = best.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(8)
            .map { "\($0.key):\(String(format: "%.2f", $0.value))" }.joined(separator: " ")
        return f
    }


    /// People & animals ("p"), Scenes ("s") or Objects ("o", the static candidates). A face in the
    /// still (found by face recognition) counts too.
    public static func category(_ f: Findings, stillFaces: Bool) -> String {
        if stillFaces || f.faces > 0 || f.hands > 0 || f.animal >= animalMin || f.people >= peopleMin { return "p" }
        if f.scene >= sceneMin { return "s" }
        return "o"
    }

    /// The same rule in SQL, over `live_analysis la` and the asset `a` (for the catalog). A clip that
    /// couldn't be read has no category ("Not sorted yet"): nothing says it is an Object.
    static let categorySQL = """
        CASE WHEN la.assetId IS NULL THEN NULL
             WHEN la.failed AND NOT EXISTS (SELECT 1 FROM face fc WHERE fc.assetId = a.id) THEN NULL
             WHEN la.faces > 0 OR la.hands > 0 OR la.animal >= \(animalMin) OR la.people >= \(peopleMin)
                  OR EXISTS (SELECT 1 FROM face fc WHERE fc.assetId = a.id) THEN 'p'
             WHEN la.scene >= \(sceneMin) THEN 's'
             ELSE 'o' END
        """

    /// `findings` nil: the clip is there but can't be read, so it isn't tried again. (One that can't be
    /// had now — its drive or remote is away — isn't stored at all: it is still pending.)
    public static func store(_ d: Database, assetId: String, findings f: Findings?) throws {
        try d.execute(sql: """
            INSERT OR REPLACE INTO live_analysis (assetId, version, faces, hands, people, animal, scene, labels, failed)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [assetId, version, f?.faces ?? 0, f?.hands ?? 0, f?.people ?? 0, f?.animal ?? 0, f?.scene ?? 0,
                             f?.labels ?? "", f == nil])
        try ChangeLog.record(d, entity: "asset", id: assetId, op: "upsert")
    }

    /// Live Photos (not missing, not in the Trash) whose clip isn't analysed yet, newest first.
    public static func pending(_ db: AppDatabase, limit: Int? = nil) throws -> [String] {
        try db.writer.read {
            try String.fetchAll($0, sql: """
                SELECT a.id FROM asset a JOIN motion m ON m.assetId = a.id
                LEFT JOIN live_analysis la ON la.assetId = a.id
                WHERE a.missingSince IS NULL AND NOT EXISTS (SELECT 1 FROM trash tr WHERE tr.assetId = a.id)
                  AND (la.assetId IS NULL OR la.version < ?)
                ORDER BY a.takenAt DESC \(limit.map { "LIMIT \($0)" } ?? "")
                """, arguments: [version])
        }
    }

    /// How many Live Photos are analysed, out of how many.
    public static func counts(_ db: AppDatabase) throws -> (done: Int, total: Int) {
        try db.writer.read { d in
            let row = try Row.fetchOne(d, sql: """
                SELECT COUNT(*) AS total, COALESCE(SUM(la.version >= ?), 0) AS done
                FROM asset a JOIN motion m ON m.assetId = a.id
                LEFT JOIN live_analysis la ON la.assetId = a.id
                WHERE a.missingSince IS NULL AND NOT EXISTS (SELECT 1 FROM trash tr WHERE tr.assetId = a.id)
                """, arguments: [version])
            return (row?["done"] ?? 0, row?["total"] ?? 0)
        }
    }
}

enum LiveAnalysisError: Error { case unreadable }
