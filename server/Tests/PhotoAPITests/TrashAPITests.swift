import Testing
import Foundation
import Hummingbird
import HTTPTypes
import HummingbirdTesting
@testable import PhotoAPI
@testable import PhotoCore

/// The Trash over HTTP: a library photo is only hidden (its file stays), shows in the Trash, is left
/// out of the catalog, and comes back on Restore; emptying the Trash never touches library photos.
@Suite struct TrashAPITests {
    @Test func hideRestoreAndEmpty() async throws {
        let e = try APITests().env()
        let id = APITests().indexed(e)
        let file = e.root.appendingPathComponent("Trip/IMG 1.jpg")
        let ids = ByteBuffer(string: #"{"ids":["\#(id)"]}"#)
        try await e.app.test(.router) { client in
            try await client.execute(uri: "/api/assets/delete", method: .post, body: ids) { res in
                #expect(res.status == .ok)
            }
            try await client.execute(uri: "/api/trash", method: .get) { res in
                #expect(String(buffer: res.body).contains(id))
            }
            #expect(try e.services.catalog.catalog().assets.isEmpty)
            #expect(FileManager.default.fileExists(atPath: file.path))

            try await client.execute(uri: "/api/trash/restore", method: .post, body: ids) { res in
                #expect(res.status == .ok)
            }
            #expect(try e.services.catalog.catalog().assets.map(\.id) == [id])

            // again, then Empty Trash: only uploads are deleted for good; a library photo stays hidden in
            // the Trash (restorable), its file untouched
            try await client.execute(uri: "/api/assets/delete", method: .post, body: ids) { _ in }
            try await client.execute(uri: "/api/trash/delete", method: .post, body: ByteBuffer(string: "{}")) { res in
                #expect(res.status == .ok)
            }
            try await client.execute(uri: "/api/trash", method: .get) { res in
                #expect(String(buffer: res.body).contains(id))
            }
            #expect(try e.services.catalog.catalog().assets.isEmpty)
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func refusesBadIds() async throws {
        let e = try APITests().env()
        try await e.app.test(.router) { client in
            try await client.execute(uri: "/api/assets/delete", method: .post, body: ByteBuffer(string: #"{"ids":["../etc"]}"#)) { res in
                #expect(res.status == .badRequest)
            }
        }
    }
}
