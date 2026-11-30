import Foundation

/// Runs a short-lived tool (ffprobe, an ffmpeg copy) and collects what it printed. Output goes to
/// temporary files, not pipes: a process started meanwhile (another ffmpeg, rclone) inherits open
/// pipe ends, and reading a pipe to its end would then also wait for that unrelated process.
public enum ProcessOutput {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
    }

    public static func run(_ executable: URL, _ args: [String]) throws -> Result {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("proc-\(UUID().uuidString)")
        let outURL = base.appendingPathExtension("out"), errURL = base.appendingPathExtension("err")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)
        defer {
            try? fm.removeItem(at: outURL)
            try? fm.removeItem(at: errURL)
        }
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        let outW = try FileHandle(forWritingTo: outURL), errW = try FileHandle(forWritingTo: errURL)
        p.standardOutput = outW
        p.standardError = errW
        p.standardInput = FileHandle.nullDevice
        try p.run()
        try? outW.close()
        try? errW.close()
        p.waitUntilExit()
        return Result(status: p.terminationStatus,
                      stdout: (try? Data(contentsOf: outURL)) ?? Data(),
                      stderr: (try? Data(contentsOf: errURL)) ?? Data())
    }
}
