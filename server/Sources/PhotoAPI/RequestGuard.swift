import Foundation
import Hummingbird
import HTTPTypes
import PhotoCore

/// Keeps other websites out of the server, whatever the owner setting:
///
/// - **DNS rebinding**: a page on `evil.example` whose name is made to resolve to 127.0.0.1 would be
///   "same-origin" with the server and could read every photo. Only requests addressed to this Mac
///   (localhost names), its Tailscale name (`*.ts.net`) or `PHOTOSERVER_ALLOWED_HOSTS` are served.
/// - **Cross-site requests**: Tailscale adds the owner's identity to any request their browser makes,
///   including one a page on another site fires with `fetch(…, {mode: "no-cors"})`. A request that
///   changes something must come from the app's own origin (browsers always send `Origin` on them),
///   and no API request may be `Sec-Fetch-Site: cross-site`.
struct RequestGuardMiddleware<Context: RequestContext>: RouterMiddleware {
    /// Extra host names (comma-separated `PHOTOSERVER_ALLOWED_HOSTS`), e.g. a custom domain in front of the server.
    let extraHosts: Set<String>

    init(extraHosts: Set<String> = RequestGuard.configuredHosts()) {
        self.extraHosts = extraHosts
    }

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        if let reason = RequestGuard.refusal(request, extraHosts: extraHosts) {
            return errorResponse(.forbidden, reason)
        }
        return try await next(request, context)
    }
}

enum RequestGuard {
    static func configuredHosts() -> Set<String> {
        let raw = ProcessInfo.processInfo.environment["PHOTOSERVER_ALLOWED_HOSTS"] ?? ""
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// Why the request is refused, or nil when it may go on.
    static func refusal(_ request: Request, extraHosts: Set<String>) -> String? {
        let hosts = [request.head.authority, request.headers[HTTPField.Name("Host")!]].compactMap { $0 }
        if hosts.contains(where: { !hostAllowed($0, extraHosts: extraHosts) }) {
            return "This server only answers to its own address."
        }
        guard request.uri.path.hasPrefix("/api/") else { return nil }
        if request.headers[HTTPField.Name("Sec-Fetch-Site")!]?.lowercased() == "cross-site" {
            return "Requests from other websites are not accepted."
        }
        let safe = request.method == .get || request.method == .head || request.method == .options
        if !safe, let origin = request.headers[.origin], !originAllowed(origin, request: request, extraHosts: extraHosts) {
            return "Requests from other websites are not accepted."
        }
        return nil
    }

    /// `name[:port]` → lower-cased name without the port (IPv6 literals keep their brackets).
    static func hostName(_ authority: String) -> String {
        let a = authority.lowercased()
        if a.hasPrefix("["), let end = a.firstIndex(of: "]") { return String(a[...end]) }
        return String(a.split(separator: ":", maxSplits: 1).first ?? "")
    }

    static func isLoopback(_ name: String) -> Bool {
        name == "localhost" || name.hasSuffix(".localhost") || name == "127.0.0.1" || name == "[::1]"
    }

    static func hostAllowed(_ authority: String, extraHosts: Set<String>) -> Bool {
        let name = hostName(authority)
        return isLoopback(name) || name.hasSuffix(".ts.net") || extraHosts.contains(name)
    }

    /// The page that sent the request was served by this server: its origin is the address the request
    /// went to (as the browser saw it: Host, or the Tailscale name Tailscale forwarded it from), or a
    /// page on this Mac (localhost: the Vite dev server, which proxies /api).
    static func originAllowed(_ origin: String, request: Request, extraHosts: Set<String>) -> Bool {
        guard let url = URL(string: origin), let originHost = url.host?.lowercased() else { return false }
        let originName = originHost.contains(":") && !originHost.hasPrefix("[") ? "[\(originHost)]" : originHost
        if isLoopback(originName) { return true }
        let seen = [request.head.authority, request.headers[HTTPField.Name("Host")!], request.headers[HTTPField.Name("X-Forwarded-Host")!]]
            .compactMap { $0 }.map(hostName)
        return seen.contains(originName) && hostAllowed(originName, extraHosts: extraHosts)
    }
}
