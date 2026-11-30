import Foundation

/// The ffmpeg command line and its `-progress` output, for VideoConversions.
extension VideoConversions {
    /// HEVC (VideoToolbox) MP4: short side scaled to 1080 when larger, HDR (HLG, or PQ with `pq`) kept as
    /// 10-bit HDR. With `h264`, an 8-bit H.264 MP4 instead, for browsers that can't decode HEVC (an HDR
    /// source keeps its color tags, which ffmpeg carries over from the input: HLG is made to look right on
    /// SDR displays too, and browsers tone-map PQ). `width`/`height` are the display size; ffmpeg
    /// autorotates before the scale filter.
    static func arguments(source: URL, output: URL, width: Int, height: Int, hdr: Bool, pq: Bool = false, h264: Bool = false) -> [String] {
        var a = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", source.path,
                 "-map", "0:v:0", "-map", "0:a:0?"]
        if min(width, height) > 1080 {
            a += ["-vf", width <= height ? "scale=1080:-2" : "scale=-2:1080"]
        }
        if h264 {
            a += ["-c:v", "h264_videotoolbox", "-b:v", "6M", "-profile:v", "high", "-pix_fmt", "yuv420p"]
        } else {
            // Constant quality, not a fixed bitrate: 4 Mb/s left busy 4K60 at VMAF 63 and gave 480p 3x what it
            // needs. HLG gets a lower q (VideoToolbox spends far more on 10-bit: q60 made 4K HLG 35 Mb/s). Measured
            // at VMAF 88+ (SDR) and 90+ (HLG), same speed as the bitrate mode. A -maxrate cap turns this into ~ABR.
            a += ["-c:v", "hevc_videotoolbox", "-q:v", hdr ? "45" : "60", "-tag:v", "hvc1"]
            a += hdr
                ? ["-profile:v", "main10", "-pix_fmt", "p010le", "-color_primaries", "bt2020",
                   "-color_trc", pq ? "smpte2084" : "arib-std-b67", "-colorspace", "bt2020nc"]
                : ["-pix_fmt", "yuv420p"]
        }
        a += ["-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", "-map_metadata", "-1",
              "-progress", "pipe:1", "-nostats", output.path]
        return a
    }

    /// Fraction done from one `-progress` line (`out_time_us=…`).
    static func progress(line: String, duration: Double) -> Double? {
        guard duration > 0, let us = outTime(line: line) else { return nil }
        return min(1, max(0, us / 1_000_000 / duration))
    }

    /// Microseconds encoded so far, from one `-progress` line (`out_time_us=…`).
    static func outTime(line: String) -> Double? {
        guard line.hasPrefix("out_time_us=") else { return nil }
        return Double(line.dropFirst("out_time_us=".count))
    }
}

/// When ffmpeg last got anywhere. Output alone doesn't say: `-progress` repeats its block on a timer even
/// when the encoder hangs, and prints nothing while +faststart rewrites the finished file. So it counts as
/// alive when the encoded time moves forward, or when the output file changes (size or modification time).
final class Stamp: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var outTime = -Double.infinity
    private var file: (size: Int64, modified: timespec)?
    func touch() { lock.lock(); last = Date(); lock.unlock() }
    var age: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(last) }

    func encoded(_ us: Double) {
        lock.lock(); defer { lock.unlock() }
        if us > outTime { outTime = us; last = Date() }
    }

    func check(_ url: URL) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return }
        let now = (size: Int64(st.st_size), modified: st.st_mtimespec)
        lock.lock(); defer { lock.unlock() }
        if let f = file, f.size == now.size, f.modified.tv_sec == now.modified.tv_sec, f.modified.tv_nsec == now.modified.tv_nsec { return }
        file = now
        last = Date()
    }
}

/// Splits pipe output into lines across reads.
final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    func append(_ data: Data) -> [String] {
        pending.append(data)
        guard let end = pending.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let complete = pending[pending.startIndex...end]
        pending = Data(pending[(end + 1)...])
        return String(decoding: complete, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }
}
