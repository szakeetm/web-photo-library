// What's in a Live Photo clip, per Vision (prototype for the calibration):
// scene/object labels (VNClassifyImageRequest), hands, animals, faces, on 3 frames (start, middle, end).
//
//   swiftc -O classify.swift -o out/classify && out/classify < clips.tsv > classes.jsonl
import AVFoundation
import Foundation
import Vision

struct Out: Encodable {
    let id: String
    /// label → best confidence over the 3 frames (labels at ≥ 0.1 only)
    let labels: [String: Float]
    let hands: Int
    let animals: [String]
    let faces: Int
    let error: String?
}

func classify(id: String, path: String) async -> Out {
    do {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let dur = try await asset.load(.duration).seconds
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        var labels: [String: Float] = [:], hands = 0, faces = 0
        var animals = Set<String>()
        for f in [0.15, 0.5, 0.85] {
            let img = try await gen.image(at: CMTime(seconds: dur * f, preferredTimescale: 600)).image
            let cls = VNClassifyImageRequest()
            let hand = VNDetectHumanHandPoseRequest()
            hand.maximumHandCount = 4
            let ani = VNRecognizeAnimalsRequest()
            let face = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: img).perform([cls, hand, ani, face])
            for o in cls.results ?? [] where o.confidence >= 0.1 {
                labels[o.identifier] = max(labels[o.identifier] ?? 0, o.confidence)
            }
            hands = max(hands, (hand.results ?? []).filter { $0.confidence > 0.5 }.count)
            for a in ani.results ?? [] { for l in a.labels where l.confidence > 0.5 { animals.insert(l.identifier) } }
            faces = max(faces, (face.results ?? []).filter { $0.confidence > 0.5 }.count)
        }
        return Out(id: id, labels: labels.mapValues { ($0 * 100).rounded() / 100 }, hands: hands, animals: animals.sorted(),
                   faces: faces, error: nil)
    } catch {
        return Out(id: id, labels: [:], hands: 0, animals: [], faces: 0, error: "\(error)")
    }
}

let enc = JSONEncoder()
var lines: [(String, String)] = []
while let line = readLine() {
    let p = line.split(separator: "\t", maxSplits: 1).map(String.init)
    if p.count == 2 { lines.append((p[0], p[1])) }
}
await withTaskGroup(of: Out.self) { group in
    var next = 0
    for _ in 0..<min(6, lines.count) {
        let (id, path) = lines[next]; next += 1
        group.addTask { await classify(id: id, path: path) }
    }
    for await o in group {
        print(String(decoding: try! enc.encode(o), as: UTF8.self))
        fflush(stdout)
        if next < lines.count {
            let (id, path) = lines[next]; next += 1
            group.addTask { await classify(id: id, path: path) }
        }
    }
}
