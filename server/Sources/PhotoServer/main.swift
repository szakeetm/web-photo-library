import Foundation
import PhotoAPI
import PhotoCore

// The log is a file (deploy, the Mac app): without this, print() output sits in a buffer until exit,
// so the log shows lines late and out of order, and loses them when the process is killed.
setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let port = env["PORT"].flatMap(Int.init) ?? 8787
let webRoot = env["WEB_ROOT"].map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../web/build").standardizedFileURL
let services = try Services(paths: .resolve(), restart: {
    // Re-exec ourselves so the database is reopened at its new location.
    // Don't leak the listening socket (or the old database files) into the new process.
    for fd in 3..<getdtablesize() { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    RcloneProcesses.terminateAll()
    let args = CommandLine.arguments
    let cArgs = args.map { strdup($0) } + [nil]
    execv(Bundle.main.executablePath ?? args[0], cArgs)
    exit(75)
})
print("PhotoServer \(serverVersion) [\(BuildInfo.current.label)] on http://127.0.0.1:\(port) — data \(services.paths.dataDir.path), web \(webRoot.path)")
if !services.dataLocationMissing {
    // photos indexed before archiving existed get their Takeout "archived" flag (once; reads sidecars only)
    Task.detached(priority: .utility) {
        do { try services.albums.applyTakeoutArchiveOnce() } catch { print("Takeout archive flags: \(error)") }
    }
}
// A shutdown signal stops rclone downloads at once: whoever sent it (a deploy, the Mac app) kills us
// after a few seconds, maybe before the graceful shutdown below gets to it. The server's own handler
// (Hummingbird's) still runs that shutdown.
let shutdownSignals = [SIGTERM, SIGINT].map { sig in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    source.setEventHandler { @Sendable in RcloneProcesses.terminateAll() }
    source.resume()
    return source
}
let app = buildApplication(services: services, webRoot: webRoot, port: port)
try await app.runService()
withExtendedLifetime(shutdownSignals) {}
// shut down (e.g. by a deploy): a scan's rclone download must not carry on without us
RcloneProcesses.terminateAll()
