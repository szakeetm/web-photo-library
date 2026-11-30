import Testing
import Foundation
import Hummingbird
import HTTPTypes
import HummingbirdTesting
@testable import PhotoAPI
@testable import PhotoCore

@Suite struct RequestGuardTests {
    static let host = HTTPField.Name("Host")!
    static let origin = HTTPField.Name("Origin")!
    static let fetchSite = HTTPField.Name("Sec-Fetch-Site")!
    static let forwardedFor = HTTPField.Name("X-Forwarded-For")!
    static let forwardedHost = HTTPField.Name("X-Forwarded-Host")!
    static let json = Data(#"{"title":"x","ids":[]}"#.utf8)

    @Test func hostNames() {
        #expect(RequestGuard.hostAllowed("localhost:8787", extraHosts: []))
        #expect(RequestGuard.hostAllowed("127.0.0.1:8787", extraHosts: []))
        #expect(RequestGuard.hostAllowed("[::1]:8787", extraHosts: []))
        #expect(RequestGuard.hostAllowed("demo.localhost", extraHosts: []))
        #expect(RequestGuard.hostAllowed("mac.tail1234.ts.net", extraHosts: []))
        #expect(!RequestGuard.hostAllowed("evil.example:8787", extraHosts: []))
        #expect(!RequestGuard.hostAllowed("localhost.evil.example", extraHosts: []))
        #expect(!RequestGuard.hostAllowed("ts.net.evil.example", extraHosts: []))
        #expect(RequestGuard.hostAllowed("photos.example.org", extraHosts: ["photos.example.org"]))
    }

    /// DNS rebinding: a page whose name resolves to 127.0.0.1 gets nothing, not even the app.
    @Test func foreignHostRefused() async throws {
        let e = try APITests().env()
        try await e.app.test(.router) { client in
            try await client.execute(uri: "/api/catalog", method: .get, headers: [Self.host: "evil.example:8787"]) { res in
                #expect(res.status == .forbidden)
            }
            try await client.execute(uri: "/", method: .get, headers: [Self.host: "evil.example:8787"]) { res in
                #expect(res.status == .forbidden)
            }
            try await client.execute(uri: "/api/catalog", method: .get, headers: [Self.host: "127.0.0.1:8787"]) { res in
                #expect(res.status == .ok)
            }
        }
    }

    /// Another website can't make the owner's browser change anything (the Tailscale identity rides along).
    @Test func crossSiteChangesRefused() async throws {
        let e = try APITests().env()
        try await e.app.test(.router) { client in
            // a no-cors POST from another site
            try await client.execute(uri: "/api/albums", method: .post,
                                     headers: [Self.host: "mac.tail1.ts.net", Self.origin: "https://evil.example", .contentType: "text/plain"],
                                     body: ByteBuffer(data: Self.json)) { res in
                #expect(res.status == .forbidden)
            }
            // another machine in the tailnet is another site too
            try await client.execute(uri: "/api/albums", method: .post,
                                     headers: [Self.host: "mac.tail1.ts.net", Self.origin: "https://other.tail1.ts.net"],
                                     body: ByteBuffer(data: Self.json)) { res in
                #expect(res.status == .forbidden)
            }
            try await client.execute(uri: "/api/catalog", method: .get,
                                     headers: [Self.host: "mac.tail1.ts.net", Self.fetchSite: "cross-site"]) { res in
                #expect(res.status == .forbidden)
            }
            #expect(try e.services.albums.list().isEmpty)
        }
    }

    @Test func ownOriginAllowed() async throws {
        let e = try APITests().env()
        try await e.app.test(.router) { client in
            // the app itself over Tailscale (Host kept, or rewritten to the local address)
            try await client.execute(uri: "/api/albums", method: .post,
                                     headers: [Self.host: "mac.tail1.ts.net", Self.origin: "https://mac.tail1.ts.net", Self.fetchSite: "same-origin"],
                                     body: ByteBuffer(data: Self.json)) { res in
                #expect(res.status == .ok)
            }
            try await client.execute(uri: "/api/albums", method: .post,
                                     headers: [Self.host: "127.0.0.1:8787", Self.forwardedHost: "mac.tail1.ts.net",
                                               Self.origin: "https://mac.tail1.ts.net"],
                                     body: ByteBuffer(data: Self.json)) { res in
                #expect(res.status == .ok)
            }
            // on the Mac, and the Vite dev server
            try await client.execute(uri: "/api/albums", method: .post,
                                     headers: [Self.host: "127.0.0.1:8787", Self.origin: "http://localhost:5173"],
                                     body: ByteBuffer(data: Self.json)) { res in
                #expect(res.status == .ok)
            }
        }
    }

    /// Without an owner login, only a browser on the Mac may browse its disk.
    @Test func folderBrowsingNeedsMacOrOwner() async throws {
        let e = try APITests().env()
        try await e.app.test(.router) { client in
            try await client.execute(uri: "/api/fs/list?path=/", method: .get, headers: [Self.forwardedFor: "100.64.0.9"]) { res in
                #expect(res.status == .forbidden)
            }
            try await client.execute(uri: "/api/fs/list?path=/", method: .get) { res in
                #expect(res.status == .ok)
            }
            try e.services.settings.set(.ownerLogin, "me@example.com")
            try await client.execute(uri: "/api/fs/list?path=/", method: .get,
                                     headers: [Self.forwardedFor: "100.64.0.9", HTTPField.Name("Tailscale-User-Login")!: "me@example.com"]) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test func rcloneLocalPaths() {
        #expect(Rclone.isLocalPath("/"))
        #expect(Rclone.isLocalPath("/Users/me"))
        #expect(Rclone.isLocalPath(":local:/"))
        #expect(Rclone.isLocalPath("dir/with:colon"))
        #expect(!Rclone.isLocalPath("pcloud:"))
        #expect(!Rclone.isLocalPath("pcloud:Photos/2024"))
    }

    /// A folder export never writes into a source: the uploads folder would import the copies as new photos.
    @Test func folderExportStaysOutOfSources() async throws {
        let e = try APITests().env()
        let uploads = e.root.deletingLastPathComponent().appendingPathComponent("up")
        try FileManager.default.createDirectory(at: uploads.appendingPathComponent("Exports"), withIntermediateDirectories: true)
        try e.services.settings.set(.uploadsPath, uploads.path)
        let body = #"{"options":{"library":true},"target":"folder","folder":"\#(uploads.path)/Exports"}"#
        try await e.app.test(.router) { client in
            try await client.execute(uri: "/api/exports", method: .post, body: ByteBuffer(string: body)) { res in
                #expect(res.status == .badRequest)
                #expect(String(buffer: res.body).contains("the uploads folder"))
            }
        }
    }
}
