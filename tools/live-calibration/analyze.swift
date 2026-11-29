// Live Photo motion analysis, for calibrating "static" vs "lively" (prototype, not part of the server).
//
//   swiftc -O analyze.swift -o analyze && ./analyze < clips.tsv > scores.jsonl
//
// Input lines: <assetId>\t<path to the motion clip>. Output: one JSON object per clip.
// For each clip: 10 frames evenly over the clip, 192 px wide, gray, lightly blurred. Each consecutive
// pair is aligned for the camera's movement (Vision homographic registration: shake, panning,
// rotation), then compared after matching their brightness. Per pair: the shares of pixels that
// changed by more than 6% and 12%. Faces and people: Vision on 3 frames (start, middle, end) at 512 px.
import AVFoundation
import CoreGraphics
import Foundation
import Vision

let W = 192
let FRAMES = 10

struct Gray { let w: Int; let h: Int; var px: [Float]; let image: CGImage }

func gray(_ img: CGImage, width: Int) -> Gray {
    let h = max(1, Int((Double(img.height) / Double(img.width) * Double(width)).rounded()))
    var bytes = [UInt8](repeating: 0, count: width * h)
    let ctx = CGContext(data: &bytes, width: width, height: h, bitsPerComponent: 8, bytesPerRow: width,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.interpolationQuality = .medium
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: h))
    let image = ctx.makeImage()!
    let px = bytes.map { Float($0) / 255 }
    // 3×3 box blur: sensor noise and sub-pixel misalignment aren't motion
    var out = px
    for y in 1..<(h - 1) {
        for x in 1..<(width - 1) {
            var s: Float = 0
            for dy in -1...1 { for dx in -1...1 { s += px[(y + dy) * width + x + dx] } }
            out[y * width + x] = s / 9
        }
    }
    return Gray(w: width, h: h, px: out, image: image)
}

@inline(__always) func sample(_ g: Gray, _ x: Float, _ y: Float) -> Float? {
    guard x >= 0, y >= 0, x < Float(g.w - 1), y < Float(g.h - 1) else { return nil }
    let x0 = Int(x), y0 = Int(y), fx = x - Float(x0), fy = y - Float(y0)
    let i = y0 * g.w + x0
    let top = g.px[i] * (1 - fx) + g.px[i + 1] * fx
    let bot = g.px[i + g.w] * (1 - fx) + g.px[i + g.w + 1] * fx
    return top * (1 - fy) + bot * fy
}

/// Compares a with b seen through `map` (a's pixel → b's pixel), brightness-matched, over the
/// pixels that land inside b away from a's borders: mean |Δ|, and the shares changed by > 6% and > 12%.
let GX = 6, GY = 8

func compare(_ a: Gray, _ b: Gray, map: (Float, Float) -> (Float, Float))
    -> (mad: Float, c6: Float, c12: Float, cover: Float, grid: [Float]) {
    let m = 4
    var pairs: [(Float, Float, Int)] = []   // a, b, grid cell
    pairs.reserveCapacity(a.w * a.h)
    for y in m..<(a.h - m) {
        for x in m..<(a.w - m) {
            let (u, v) = map(Float(x), Float(y))
            if let bv = sample(b, u, v) {
                let cell = min(GY - 1, y * GY / a.h) * GX + min(GX - 1, x * GX / a.w)
                pairs.append((a.px[y * a.w + x], bv, cell))
            }
        }
    }
    let total = Float((a.w - 2 * m) * (a.h - 2 * m))
    guard pairs.count > Int(total * 0.5) else { return (1, 1, 1, 0, [Float](repeating: 1, count: GX * GY)) }
    let n = Float(pairs.count)
    let off = pairs.reduce(Float(0)) { $0 + $1.0 - $1.1 } / n
    var sum: Float = 0, c6: Float = 0, c12: Float = 0
    var hit = [Float](repeating: 0, count: GX * GY), cnt = [Float](repeating: 0, count: GX * GY)
    for (av, bv, cell) in pairs {
        let d = abs(av - bv - off)
        sum += d
        if d > 0.06 { c6 += 1 }
        if d > 0.12 { c12 += 1; hit[cell] += 1 }
        cnt[cell] += 1
    }
    let grid = zip(hit, cnt).map { $1 > 20 ? $0 / $1 : -1 }   // -1: cell (mostly) outside the aligned frame
    return (sum / n, c6 / n, c12 / n, n / total, grid)
}

/// The camera's movement between a and b (Vision homography), tried in the conventions it may use;
/// the one that matches best wins (identity too: a tripod).
func pairMotion(_ a: Gray, _ b: Gray) -> (c6: Float, c12: Float, mad: Float, aligned: Bool, grid: [Float]) {
    var candidates: [(Float, Float) -> (Float, Float)] = [{ ($0, $1) }]
    let req = VNHomographicImageRegistrationRequest(targetedCGImage: b.image)
    if (try? VNImageRequestHandler(cgImage: a.image).perform([req])) != nil,
       let h = (req.results?.first as? VNImageHomographicAlignmentObservation)?.warpTransform {
        let hf = Float(a.h - 1)
        for m in [h, h.inverse] {
            let apply = { (x: Float, y: Float) -> (Float, Float) in
                let p = m * SIMD3<Float>(x, y, 1)
                return (p.x / p.z, p.y / p.z)
            }
            candidates.append(apply)
            candidates.append { x, y in   // Vision's origin is bottom-left
                let (u, v) = apply(x, hf - y)
                return (u, hf - v)
            }
        }
    }
    var best = (c6: Float(1), c12: Float(1), mad: Float.greatestFiniteMagnitude, aligned: false, grid: [Float]())
    for (i, c) in candidates.enumerated() {
        let r = compare(a, b, map: c)
        if r.mad < best.mad { best = (r.c6, r.c12, r.mad, i > 0, r.grid) }
    }
    return best
}

func detect(_ img: CGImage) -> (faces: Int, people: Int, maxFace: Double) {
    let f = VNDetectFaceRectanglesRequest()
    let p = VNDetectHumanRectanglesRequest()
    p.upperBodyOnly = false
    try? VNImageRequestHandler(cgImage: img).perform([f, p])
    let faces = f.results ?? []
    let maxFace = faces.map { Double($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0
    return (faces.filter { $0.confidence > 0.5 }.count, (p.results ?? []).filter { $0.confidence > 0.5 }.count, maxFace)
}

struct Out: Encodable {
    let id: String
    let duration: Double
    /// per pair, share of pixels that changed by > 6% / > 12% after aligning the camera
    let changed: [Float]
    let changed12: [Float]
    let mad: [Float]
    /// per pair, a 6×8 grid (rows top to bottom) of the share changed by > 12% in each cell; -1 outside
    let grids: [[Float]]
    let maxShift: Int   // pairs Vision couldn't align better than not moving (kept name for the report)
    let faces: Int
    let people: Int
    let maxFace: Double
    let ms: Int
    let error: String?
}

func analyze(id: String, path: String) async -> Out {
    let t0 = Date()
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    do {
        let dur = try await asset.load(.duration).seconds
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 512, height: 512)
        let tol = CMTime(seconds: 0.03, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        var frames: [CGImage] = []
        for i in 0..<FRAMES {
            let t = CMTime(seconds: dur * (Double(i) + 0.5) / Double(FRAMES), preferredTimescale: 600)
            frames.append(try await gen.image(at: t).image)
        }
        let g = frames.map { gray($0, width: W) }
        var changed: [Float] = [], changed12: [Float] = [], mad: [Float] = [], grids: [[Float]] = [], maxShift = 0
        for i in 1..<g.count {
            let r = pairMotion(g[i - 1], g[i])
            changed.append(r.c6); changed12.append(r.c12); mad.append(r.mad)
            grids.append(r.grid.map { ($0 * 1000).rounded() / 1000 })
            if !r.aligned { maxShift += 1 }
        }
        var faces = 0, people = 0, maxFace = 0.0
        for i in [0, FRAMES / 2, FRAMES - 1] {
            let d = detect(frames[i])
            faces = max(faces, d.faces); people = max(people, d.people); maxFace = max(maxFace, d.maxFace)
        }
        return Out(id: id, duration: dur, changed: changed, changed12: changed12, mad: mad, grids: grids, maxShift: maxShift, faces: faces, people: people,
                   maxFace: maxFace, ms: Int(Date().timeIntervalSince(t0) * 1000), error: nil)
    } catch {
        return Out(id: id, duration: 0, changed: [], changed12: [], mad: [], grids: [], maxShift: 0, faces: 0, people: 0, maxFace: 0,
                   ms: Int(Date().timeIntervalSince(t0) * 1000), error: "\(error)")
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
        group.addTask { await analyze(id: id, path: path) }
    }
    for await o in group {
        print(String(decoding: try! enc.encode(o), as: UTF8.self))
        fflush(stdout)
        if next < lines.count {
            let (id, path) = lines[next]; next += 1
            group.addTask { await analyze(id: id, path: path) }
        }
    }
}
