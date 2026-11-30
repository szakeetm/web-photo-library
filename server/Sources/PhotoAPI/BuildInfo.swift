import Foundation
import PhotoCore

/// Which source the running server was built from. In order:
/// 1. PHOTOSERVER_COMMIT / PHOTOSERVER_COMMIT_DATE in the environment;
/// 2. `build-info.json` written when it was built, beside the executable (scripts/deploy.sh) or in
///    the app bundle's Resources (scripts/build-app.sh): what was compiled, even once the checkout moved on;
/// 3. the git checkout of the sources (a development build, `swift run`).
public struct BuildInfo: Sendable, Codable {
    public let commit: String?
    /// ISO-8601 commit date.
    public let commitDate: String?
    /// The checkout had uncommitted changes to tracked files when the server started.
    public let dirty: Bool

    public static let current = detect()

    static func detect() -> BuildInfo {
        let env = ProcessInfo.processInfo.environment
        if let c = env["PHOTOSERVER_COMMIT"], !c.isEmpty {
            return BuildInfo(commit: c, commitDate: env["PHOTOSERVER_COMMIT_DATE"], dirty: false)
        }
        if let dir = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
            // beside the binary (deploy.sh), or in the app bundle's Resources (Contents/Helpers/PhotoServer)
            for url in [dir.appendingPathComponent("build-info.json"), dir.appendingPathComponent("../Resources/build-info.json")] {
                if let data = try? Data(contentsOf: url), let stamped = try? JSONDecoder().decode(BuildInfo.self, from: data) {
                    return stamped
                }
            }
        }
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        guard let log = git(["log", "-1", "--format=%h%n%cI"], in: sourceDir) else {
            return BuildInfo(commit: nil, commitDate: nil, dirty: false)
        }
        let parts = log.split(separator: "\n").map(String.init)
        // only the server's own sources count (Sources/PhotoAPI → ../.. is server/)
        let status = git(["status", "--porcelain", "--untracked-files=no", "--", "../.."], in: sourceDir) ?? ""
        return BuildInfo(commit: parts.first, commitDate: parts.count > 1 ? parts[1] : nil, dirty: !status.isEmpty)
    }

    static func git(_ args: [String], in dir: String) -> String? {
        guard let r = try? ProcessOutput.run(URL(fileURLWithPath: "/usr/bin/git"), ["-C", dir] + args), r.status == 0 else { return nil }
        return String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var label: String {
        guard let commit else { return "unknown build" }
        return commit + (dirty ? "+local changes" : "") + (commitDate.map { " (\($0))" } ?? "")
    }
}
