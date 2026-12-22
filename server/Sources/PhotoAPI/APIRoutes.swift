import Foundation
import Hummingbird
import NIOCore
import HTTPTypes
import PhotoCore
import UniformTypeIdentifiers

struct ErrorBody: Encodable { let error: String; var updateRequired: Bool? = nil }
/// GET /api/assets/:id/original/where: whether the original is on the Mac, else the rclone remote's name.
struct OriginalWhere: Encodable { let onMac: Bool; let remote: String? }

func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) throws -> Response {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = [.withoutEscapingSlashes]
    var buffer = ByteBuffer()
    buffer.writeBytes(try enc.encode(value))
    return Response(status: status, headers: [.contentType: "application/json; charset=utf-8", .cacheControl: "no-store"],
                    body: .init(byteBuffer: buffer))
}

func errorResponse(_ status: HTTPResponse.Status, _ message: String, updateRequired: Bool? = nil) -> Response {
    (try? json(ErrorBody(error: message, updateRequired: updateRequired), status: status)) ?? Response(status: status)
}

/// On-demand thumbnail/preview rendering shares the hardware codec; keep a few at a time.
let renderLimiter = AsyncLimiter(limit: 4)
/// One upload per content hash at a time.
let uploadLocks = KeyedLock()

struct APIRoutes {
    /// The rclone remote's name ("pcloud" of "pcloud:Photos/2024").
    static func remoteName(_ path: String) -> String {
        path.firstIndex(of: ":").map { String(path[..<$0]) } ?? path
    }

    let services: Services
    let webRoot: URL?

    /// Build id of the served web app (SvelteKit writes _app/version.json).
    var webVersion: String? {
        guard let root = webRoot,
              let data = try? Data(contentsOf: root.appendingPathComponent("_app/version.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["version"] as? String
    }
    let fileIO = FileIO()

    struct Health: Encodable {
        let ok: Bool; let version: String; let apiVersion: Int; let uploadsConfigured: Bool
        let webVersion: String?; let libraryConfigured: Bool
        let mapStyleURL: String
        /// The request comes from a browser on the server's own Mac.
        let local: Bool
        let commit: String?; let commitDate: String?; let dirty: Bool
    }
    struct SettingsBody: Codable {
        var libraryPath: String?; var uploadsPath: String?; var ownerLogin: String?
        var facesEnabled: Bool?; var objectsEnabled: Bool?; var liveAnalysisEnabled: Bool?; var mapStyleURL: String?
        var originalsCacheGB: Int?
        /// A source's auto-refresh: minutes between scans (one of SourceRefresh.choices), 0 for Immediate
        /// (watched; not remote sources), or nil for off.
        var sourceRefresh: SourceRefreshBody?
    }
    struct SourceRefreshBody: Codable { var root: String; var minutes: Int? }
    struct LocalFolderInfo: Encodable {
        let id: Int; let path: String; let root: String; let title: String
        let files: Int
        let bytes: Int64
        let lastScan: SourceScan?
    }
    struct PhotosLibraryInfo: Encodable {
        let id: Int; let path: String; let root: String; let title: String
        /// files indexed from it
        let files: Int
        let bytes: Int64
        /// what the last scan found (nil before the first)
        let stats: PhotosLibraryStats?
        let lastScan: SourceScan?
    }
    struct SourceInfo: Encodable {
        let id: Int; let path: String; let root: String; let title: String
        /// photo and video files indexed from it
        let files: Int
        let bytes: Int64
        let lastScan: SourceScan?
    }
    struct TakeoutImport: Decodable { let keys: [String] }
    struct TakeoutImportResult: Encodable { let created: Int; let updated: Int }
    struct CachePart: Encodable { let name: String; let bytes: Int64 }
    struct SettingsResponse: Encodable {
        let libraryPath: String?; let uploadsPath: String?; let ownerLogin: String?
        let dataDir: String; let cacheBytes: Int64; let databaseBytes: Int64; let dataLocationMissing: Bool
        /// cache size by kind (folder name: thumb, preview, video, faces, exports…), largest first
        let cacheParts: [CachePart]
        let facesEnabled: Bool; let objectsEnabled: Bool; let faceModelInstalled: Bool; let faceModelPath: String
        let mapStyleURL: String?; let defaultMapStyleURL: String
        /// Photos and videos still waiting for Analyse photos (text, duplicates), out of all of them.
        let analysisPending: Int; let analysisTotal: Int
        let liveAnalysisEnabled: Bool; let liveAnalysisDone: Int; let liveAnalysisTotal: Int
        /// rclone on this Mac (for backups and remote sources); nil when it isn't installed
        let rclone: RcloneInfo.Info?
        /// library folders on rclone remotes
        let remoteSources: [SourceInfo]
        /// Apple Photos libraries
        let photosLibraries: [PhotosLibraryInfo]
        /// more library folders on the Mac, and how the library folder's last scan went
        let localFolders: [LocalFolderInfo]
        let libraryFiles: Int
        let libraryLastScan: SourceScan?
        /// the uploads folder, a source of its own when set
        let uploadsFiles: Int
        let uploadsBytes: Int64
        let uploadsLastScan: SourceScan?
        /// remote originals kept on this Mac: the limit, and what they take now
        let originalsCacheGB: Int
        let originalsCacheBytes: Int64
        /// each source's auto-refresh (root → minutes; not listed = off), and the intervals offered
        let sourceRefreshMinutes: [String: Int]
        let refreshChoices: [Int]
        /// the sources that can be set to Immediate (0): all but remote ones
        let watchableSources: [String]
    }
    static let defaultMapStyle = "https://tiles.openfreemap.org/styles/liberty"
    struct PersonPatch: Decodable { var name: String??; var hidden: Bool?; var coverFaceId: Int64? }
    struct MergeBody: Decodable { let ids: [Int64]; let into: Int64 }
    struct FacePatch: Decodable { let personId: Int64? }
    struct NewPerson: Decodable { let name: String; let faceIds: [Int64] }
    struct Created: Encodable { let id: Int64 }
    struct MoveBody: Decodable { let path: String }
    struct UploadResponse: Encodable { let asset: CatalogAsset?; let duplicate: Bool }
    struct NewAlbum: Decodable { let title: String; var assetIds: [String]? }
    struct AlbumPatch: Decodable { var title: String?; var coverAssetId: String? }
    struct AlbumMembers: Decodable { var add: [String]?; var remove: [String]?; var order: [String]? }
    struct FavoriteBody: Decodable { let ids: [String]; let favorite: Bool }
    struct ArchiveBody: Decodable { let ids: [String]; let archived: Bool }
    struct StillBody: Decodable { let ids: [String]; let still: Bool }
    struct DateChangeBody: Decodable { let ids: [String]; let change: DateChange }
    struct DismissBody: Decodable { let key: String }
    struct KeepDuplicateBody: Decodable { let keep: String; let others: [String] }
    struct DeleteBody: Decodable { let ids: [String] }
    /// What to show in the Finder: a photo or video, a folder, or the uploads folder / its Trash.
    struct RevealBody: Decodable { let asset: String?; let folder: Int64?; let place: String? }
    struct TrashBody: Decodable { let ids: [String]? }
    struct DeleteResponse: Encodable { let deleted: [String] }
    struct SearchResult: Encodable { let ids: [String] }
    struct MoveResponse: Encodable { let dataDir: String; let restarting: Bool }
    struct Jobs: Encodable { let current: JobRow?; let recent: [JobRow] }
    struct SaveEdit: Decodable { let recipe: EditRecipe }
    struct Edited: Encodable { let asset: CatalogAsset }
    struct AutoRecipe: Encodable { let recipe: EditRecipe }
    struct Enqueued: Encodable { let id: Int64 }

    func register(on router: Router<BasicRequestContext>) {
        let api = router.group("api")

        api.get("health") { req, _ in
            let local = LocalClient.isLocal(req)
            // settings reads and a file read: off the threads requests share (the app polls this)
            return try await offCooperativePool { try json(Health(ok: true, version: serverVersion, apiVersion: apiVersion,
                            uploadsConfigured: ((try? services.settings.get(.uploadsPath)).flatMap { $0 }) != nil,
                            webVersion: webVersion,
                            libraryConfigured: ((try? services.settings.get(.libraryPath)).flatMap { $0 }) != nil
                                || ((try? services.settings.get(.uploadsPath)).flatMap { $0 }) != nil
                                || !((try? RemoteSources.all(services.settings)) ?? []).isEmpty
                                || !((try? PhotosLibraries.all(services.settings)) ?? []).isEmpty
                                || !((try? LocalFolders.all(services.settings)) ?? []).isEmpty,
                            mapStyleURL: ((try? services.settings.get(.mapStyleURL)).flatMap { $0 }) ?? Self.defaultMapStyle,
                            local: local,
                            commit: BuildInfo.current.commit, commitDate: BuildInfo.current.commitDate, dirty: BuildInfo.current.dirty)) }
        }

        api.get("settings") { _, _ in try await settingsResponse() }

        api.put("settings") { req, ctx in
            let body = try await req.decode(as: SettingsBody.self, context: ctx)
            for p in [body.libraryPath, body.uploadsPath] {
                if let refused = LocalClient.refusal(forPath: p, req, settings: services.settings) { return refused }
            }
            let routes = self
            if let refused = try await offCooperativePool({ try routes.applySettings(body) }) { return refused }
            return try await settingsResponse()
        }

        api.post("data/move") { req, ctx in
            let body = try await req.decode(as: MoveBody.self, context: ctx)
            if let refused = LocalClient.refusal(forPath: body.path, req, settings: services.settings) { return refused }
            if services.dataLocationMissing { return errorResponse(.conflict, "The data location is unavailable.") }
            if services.jobs.current() != nil || !services.jobs.active().isEmpty {
                return Self.jobsBusy
            }
            let target = URL(fileURLWithPath: body.path, isDirectory: true)
            if let up = try services.settings.get(.uploadsPath), PathOverlap.overlaps(up, target.path) {
                return errorResponse(.badRequest, "The data location can't be inside the uploads folder (or contain it).")
            }
            do {
                try await offCooperativePool {
                    try DataMover.move(db: services.db, from: services.paths, to: target, bootstrapDir: services.bootstrapDir,
                                       libraryPath: try services.settings.get(.libraryPath))
                }
            } catch let e as DataMoveError {
                return errorResponse(.badRequest, e.description)
            }
            services.restartSoon()
            return try json(MoveResponse(dataDir: target.path, restarting: true))
        }

        // Restarts the server in place (Settings → Restart server): it re-executes itself, so running
        // jobs are interrupted and resumed, and rclone downloads in progress stop.
        // Trims the originals kept from cloud folders to their limit now (otherwise done at the next
        // download): least recently used first. Only copies go; they are fetched again when needed.
        api.post("originals-cache/trim") { _, _ in
            let dataDir = services.paths.dataDir
            let budget = try RemoteSources.cacheBytes(services.settings)
            try await offCooperativePool { OriginalsCache.evict(dataDir: dataDir, budget: budget, force: true) }
            return try await settingsResponse()
        }

        api.post("server/restart") { _, _ in
            services.restartSoon()
            return Response(status: .noContent)
        }

        api.post("data/reset") { _, _ in
            // Only used to recover when the configured data folder is gone.
            guard services.dataLocationMissing else { return errorResponse(.conflict, "The data location is available.") }
            try Bootstrap.save(BootstrapConfig(dataDir: nil), in: services.bootstrapDir)
            services.restartSoon()
            return try json(MoveResponse(dataDir: services.bootstrapDir.path, restarting: true))
        }

        api.get("fs/list") { req, _ in
            guard LocalClient.mayBrowse(req, settings: services.settings) else { return errorResponse(.forbidden, LocalClient.browseRefusal) }
            let path = req.uri.queryParameters.get("path") ?? FileManager.default.homeDirectoryForCurrentUser.path
            do { return try json(try DirectoryBrowser.list(path)) } catch {
                return errorResponse(.badRequest, "Cannot list \(path)")
            }
        }

        api.post("jobs/:kind") { req, ctx in
            guard let kind = ctx.parameters.get("kind").flatMap(JobKind.init(rawValue:)) else {
                return errorResponse(.badRequest, "Unknown job kind")
            }
            // ?root=: Detect changes of that one source (its Refresh button)
            if let root = req.uri.queryParameters.get("root") {
                guard kind == .detectChanges, try services.jobs.sourceRoots().contains(root) else {
                    return errorResponse(.badRequest, "Unknown source")
                }
                return try json(Enqueued(id: services.jobs.enqueue(kind, target: root)))
            }
            return try json(Enqueued(id: services.jobs.enqueue(kind)))
        }
        api.delete("jobs/:kind") { _, ctx in
            guard let id = ctx.parameters.get("kind", as: Int64.self) else { return errorResponse(.badRequest, "Bad id") }
            services.jobs.cancel(id: id)
            return Response(status: .noContent)
        }
        api.get("jobs") { _, _ in
            try json(Jobs(current: services.jobs.current(), recent: services.jobs.recent(limit: 10)))
        }

        api.get("catalog") { _, _ in
            let snap = try await offCooperativePool { try services.catalog.catalog() }
            return try json(snap)
        }
        api.get("catalog/changes") { req, _ in
            let since = req.uri.queryParameters.get("since", as: Int64.self) ?? -1
            let catalogId = req.uri.queryParameters.get("catalog")
            let have = ListHashes(query: req.uri.queryParameters.get("have"))
            let delta = try await offCooperativePool { try services.catalog.changes(since: since, catalogId: catalogId, have: have) }
            return try json(delta)
        }
        api.get("folders") { _, _ in try json(try services.catalog.folderTree()) }

        api.get("assets/:id") { _, ctx in
            guard let id = validId(ctx), let detail = try services.catalog.asset(id: id) else { throw HTTPError(.notFound) }
            return try json(detail)
        }

        // Albums
        api.get("albums") { _, _ in try json(try services.albums.list()) }
        // Google Takeout album folders, and importing the chosen ones
        api.get("takeout-albums") { _, _ in try json(try services.albums.takeoutAlbums()) }
        api.post("takeout-albums/import") { req, ctx in
            let body = try await req.decode(as: TakeoutImport.self, context: ctx)
            let r = try await offCooperativePool { try services.albums.importTakeoutAlbums(keys: Set(body.keys)) }
            return try json(TakeoutImportResult(created: r.created, updated: r.updated))
        }
        api.post("albums") { req, ctx in
            let body = try await req.decode(as: NewAlbum.self, context: ctx)
            return try await albumCall { try json(try services.albums.create(title: body.title, assetIds: body.assetIds ?? [])) }
        }
        api.patch("albums/:album") { req, ctx in
            let body = try await req.decode(as: AlbumPatch.self, context: ctx)
            guard let id = ctx.parameters.get("album", as: Int64.self) else { throw HTTPError(.notFound) }
            return try await albumCall {
                try services.albums.update(id: id, title: body.title, coverAssetId: body.coverAssetId)
                return try json(try services.albums.list().first { $0.id == id })
            }
        }
        api.delete("albums/:album") { _, ctx in
            guard let id = ctx.parameters.get("album", as: Int64.self) else { throw HTTPError(.notFound) }
            return try await albumCall {
                try services.albums.delete(id: id)
                return Response(status: .noContent)
            }
        }
        api.post("albums/:album/assets") { req, ctx in
            let body = try await req.decode(as: AlbumMembers.self, context: ctx)
            guard let id = ctx.parameters.get("album", as: Int64.self) else { throw HTTPError(.notFound) }
            return try await albumCall {
                try services.albums.modify(id: id, add: body.add ?? [], remove: body.remove ?? [], order: body.order)
                return try json(try services.albums.list().first { $0.id == id })
            }
        }

        // Favourites (batch) and search
        api.patch("assets") { req, ctx in
            let body = try await req.decode(as: FavoriteBody.self, context: ctx)
            try await offCooperativePool { try services.albums.setFavorite(ids: body.ids, favorite: body.favorite) }
            return Response(status: .noContent)
        }
        @Sendable func validIds(_ ids: [String]) -> Bool { ids.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) } }
        // Archive / unarchive (batch): out of the Library view, still everywhere else
        api.patch("assets/archive") { req, ctx in
            guard let body = try? await req.decode(as: ArchiveBody.self, context: ctx), validIds(body.ids) else {
                return Response(status: .badRequest)
            }
            try await offCooperativePool { try services.albums.setArchived(ids: body.ids, archived: body.archived) }
            return Response(status: .noContent)
        }
        // Keep Live Photos as stills (batch): database only; the app and exports leave the motion clip out
        api.patch("assets/still") { req, ctx in
            guard let body = try? await req.decode(as: StillBody.self, context: ctx), validIds(body.ids) else {
                return Response(status: .badRequest)
            }
            try await offCooperativePool { try services.albums.setStillOnly(ids: body.ids, still: body.still) }
            return Response(status: .noContent)
        }
        // Dates the user set (database only; exports write them into the copy)
        api.patch("assets/meta") { req, ctx in
            guard let body = try? await req.decode(as: DateChangeBody.self, context: ctx), validIds(body.ids) else {
                return errorResponse(.badRequest, "Invalid date change.")
            }
            let meta = MetadataService(db: services.db)
            do { try await offCooperativePool { try meta.change(ids: body.ids, body.change) } } catch let e as MetadataError {
                return errorResponse(.badRequest, e.description)
            }
            return try json(try services.catalog.catalogAssets(ids: body.ids))
        }
        api.post("assets/meta/revert") { req, ctx in
            guard let body = try? await req.decode(as: DeleteBody.self, context: ctx), validIds(body.ids) else {
                throw HTTPError(.badRequest)
            }
            let meta = MetadataService(db: services.db)
            try await offCooperativePool { try meta.revert(ids: body.ids) }
            return try json(try services.catalog.catalogAssets(ids: body.ids))
        }
        api.get("search") { req, _ in
            let q = req.uri.queryParameters.get("q") ?? ""
            let ids = try await offCooperativePool { try services.albums.search(q) }
            return try json(SearchResult(ids: ids))
        }

        // Text in photos and descriptions, for searching on the device
        api.get("search/texts") { req, _ in
            let since = req.uri.queryParameters.get("since", as: Int64.self) ?? -1
            let catalogId = req.uri.queryParameters.get("catalog")
            let delta = try await offCooperativePool { try services.catalog.texts(since: since, catalogId: catalogId) }
            return try json(delta)
        }

        // People and faces
        let faces = FaceService(db: services.db)
        api.get("people") { _, _ in try json(try faces.people()) }
        api.post("people") { req, ctx in
            let body = try await req.decode(as: NewPerson.self, context: ctx)
            let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return errorResponse(.badRequest, "A name is required.") }
            return try await peopleCall { try json(Created(id: try faces.createPerson(name: name, faceIds: body.faceIds))) }
        }
        api.patch("people/:person") { req, ctx in
            guard let id = ctx.parameters.get("person", as: Int64.self) else { throw HTTPError(.notFound) }
            let body = try await req.decode(as: PersonPatch.self, context: ctx)
            return try await peopleCall {
                try faces.update(personId: id, name: body.name, hidden: body.hidden, coverFaceId: body.coverFaceId)
                return Response(status: .noContent)
            }
        }
        api.post("people/merge") { req, ctx in
            let body = try await req.decode(as: MergeBody.self, context: ctx)
            return try await peopleCall {
                try faces.merge(sources: body.ids, into: body.into)
                return Response(status: .noContent)
            }
        }
        api.get("people/:person/faces") { _, ctx in
            guard let id = ctx.parameters.get("person", as: Int64.self) else { throw HTTPError(.notFound) }
            return try json(try faces.faces(personId: id))
        }
        api.patch("faces/:face") { req, ctx in
            guard let id = ctx.parameters.get("face", as: Int64.self) else { throw HTTPError(.notFound) }
            let body = try await req.decode(as: FacePatch.self, context: ctx)
            return try await peopleCall {
                try faces.assign(faceId: id, to: body.personId)
                return Response(status: .noContent)
            }
        }
        api.get("faces/:face/thumb") { _, ctx in
            guard let id = ctx.parameters.get("face", as: Int64.self), let f = try faces.face(id: id) else { throw HTTPError(.notFound) }
            let store = services.derivatives()
            var preview = store.url(id: f.assetId, kind: .preview, format: .heic)
            if !store.exists(id: f.assetId, kind: .preview, format: .heic) {
                guard let src = try await services.catalog.originals.file(f.assetId) else { throw HTTPError(.notFound) }
                preview = try await renderLimiter.run { try await offCooperativePool { try store.ensure(id: f.assetId, source: src, kind: .preview, format: .heic) } }
            }
            let base = preview
            let url = try await renderLimiter.run { try await offCooperativePool { try faces.thumbnail(faceId: id, preview: base, cacheDir: store.cacheDir) } }
            let body = try await fileIO.loadFile(path: url.path, context: ctx)
            return Response(status: .ok, headers: [.contentType: "image/jpeg", .cacheControl: "public, max-age=31536000, immutable"], body: body)
        }

        // Editing
        api.get("assets/:id/edits") { _, ctx in
            guard let id = validId(ctx), let h = try services.edits.history(id: id) else { throw HTTPError(.notFound) }
            return try json(h)
        }
        api.post("assets/:id/edits") { req, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            if try isVideo(id) { return Self.notEditable }
            let body: SaveEdit
            do { body = try await req.decode(as: SaveEdit.self, context: ctx) } catch {
                return errorResponse(.badRequest, "Invalid edit.")
            }
            let edits = services.edits
            return try await editCall {
                let asset = try await renderLimiter.run { try await offCooperativePool { try edits.save(id: id, recipe: body.recipe) } }
                return try json(Edited(asset: asset))
            }
        }
        api.post("assets/:id/revert") { _, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            let edits = services.edits
            return try await editCall { try json(Edited(asset: try await offCooperativePool { try edits.revert(id: id) })) }
        }
        api.post("assets/:id/auto-enhance") { _, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            if try isVideo(id) { return Self.notEditable }
            let edits = services.edits
            return try await editCall { try json(AutoRecipe(recipe: try await offCooperativePool { try edits.autoEnhance(id: id) })) }
        }
        // One photo or video with its edits, at full resolution: pixel edits rendered, an adjusted date
        // written in without re-encoding, a video trimmed without re-encoding.
        api.get("assets/:id/export") { req, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            let format = req.uri.queryParameters.get("fmt").flatMap(ImageFormat.init(rawValue:)) ?? .jpeg
            let exporter = ExportService(db: services.db, catalog: services.catalog, edits: services.edits, ffmpeg: services.ffmpeg,
                                         cacheDir: services.paths.cacheDir)
            ExportWork.sweep(services.paths.cacheDir)
            return try await editCall {
                // the original first (maybe a download from a remote): a render slot is only held to render
                _ = try await services.catalog.originals.file(id)
                guard let f = try await renderingSlot(if: rendersOnExport(id), { try await exporter.editedFile(id: id, format: format) }) else {
                    throw EditError.notFound
                }
                // a file made for this request is deleted once sent
                let body = f.temporary ? streamedFile(f.url, delete: true) : try await fileIO.loadFile(path: f.url.path, context: ctx)
                return Response(status: .ok, headers: [
                    .contentType: contentType(forExtension: f.url.pathExtension),
                    .contentDisposition: "attachment; filename*=UTF-8''\(percentEncoded(f.name))",
                    .cacheControl: "private, no-store",
                ], body: body)
            }
        }

        // One photo as a JPEG: the original converted (metadata and HDR kept), with its adjusted date if any
        // (`dated=0`: without, like an original).
        api.get("assets/:id/jpeg") { req, ctx in
            guard let id = validId(ctx), let a = try services.catalog.record(id: id) else { throw HTTPError(.notFound) }
            guard a.kind == "photo", JPEGConverter.converts(type: a.mime) else {
                let jpeg = a.kind == "photo" && (UTType(a.mime)?.conforms(to: .jpeg) ?? false)
                return errorResponse(.badRequest, jpeg ? "This photo is already a JPEG." : "This file can't be converted to JPEG.")
            }
            let dated = req.uri.queryParameters.get("dated") != "0"
            guard let name = try services.catalog.originalName(id: id) else { throw HTTPError(.notFound) }
            let exporter = ExportService(db: services.db, catalog: services.catalog, edits: services.edits, ffmpeg: services.ffmpeg,
                                         cacheDir: services.paths.cacheDir)
            ExportWork.sweep(services.paths.cacheDir)
            // the original first (maybe a download from a remote): a render slot is only held to convert
            _ = try await services.catalog.originals.file(id)
            let url: URL?
            do { url = try await renderingSlot(if: true) { try await exporter.jpegFile(id: id, dated: dated) } } catch let e as JPEGConverter.Failure {
                return errorResponse(e == .animated ? .badRequest : .internalServerError, e.description)
            }
            guard let url else { return errorResponse(.conflict, EditError.sourceUnavailable.description) }
            let filename = ((name as NSString).lastPathComponent as NSString).deletingPathExtension + ".jpg"
            return Response(status: .ok, headers: [
                .contentType: "image/jpeg",
                .contentDisposition: "attachment; filename*=UTF-8''\(percentEncoded(filename))",
                .cacheControl: "private, no-store",
            ], body: streamedFile(url, delete: true))
        }

        api.head("assets/:id") { _, ctx in
            guard let id = validId(ctx), try services.catalog.catalogAsset(id: id) != nil else { throw HTTPError(.notFound) }
            return Response(status: .ok)
        }

        api.post("uploads") { req, ctx in try await upload(req, ctx) }

        // The Trash: uploads are moved there (and deleted from disk for good); every other photo is only
        // hidden, and deleting it for good keeps it hidden.
        @Sendable func uploadsRoot() throws -> URL? {
            try services.settings.get(.uploadsPath).map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
        @Sendable func trashCall(_ work: @escaping @Sendable () throws -> [String], purged: Bool = false) async throws -> Response {
            let services = self.services
            do {
                let ids = try await offCooperativePool(work)
                if purged { services.removeDerivatives(of: ids) }
                return try json(DeleteResponse(deleted: ids))
            } catch let e as UploadDeleteError {
                switch e {
                case .notFound: return errorResponse(.notFound, e.description)
                case .notAnUpload: return errorResponse(.forbidden, e.description)
                case .fileError: return errorResponse(.internalServerError, e.description)
                }
            }
        }
        let db = services.db
        // Any photo to the Trash: uploads are moved, the rest only hidden (their files are never touched).
        for path in ["assets/delete", "uploads/delete"] {
            api.post(RouterPath(path)) { req, ctx in
                let body = try await req.decode(as: DeleteBody.self, context: ctx)
                guard validIds(body.ids) else { throw HTTPError(.badRequest) }
                let root = try uploadsRoot()
                return try await trashCall { try PhotoTrash.trash(ids: body.ids, db: db, uploadsRoot: root) }
            }
        }
        // Nothing leaves the Trash on its own: uploads are deleted only by hand
        api.get("trash") { _, _ in
            let items = try await offCooperativePool { try PhotoTrash.list(db: db) }
            var res = try json(items)
            res.headers[.cacheControl] = "no-store"
            return res
        }
        api.post("trash/restore") { req, ctx in
            let body = try await req.decode(as: DeleteBody.self, context: ctx)
            guard validIds(body.ids) else { throw HTTPError(.badRequest) }
            let root = try uploadsRoot()
            return try await trashCall { try PhotoTrash.restore(ids: body.ids, db: db, uploadsRoot: root) }
        }
        // ids omitted: empty the Trash
        api.post("trash/delete") { req, ctx in
            let body = try await req.decode(as: TrashBody.self, context: ctx)
            guard validIds(body.ids ?? []) else { throw HTTPError(.badRequest) }
            let root = try uploadsRoot()
            return try await trashCall({ try PhotoTrash.deleteForever(ids: body.ids, db: db, uploadsRoot: root) }, purged: true)
        }

        // Duplicates (photos that look the same, or nearly)
        let duplicates = DuplicateService(db: services.db)
        api.get("duplicates") { _, _ in try json(try await offCooperativePool { try duplicates.groups() }) }
        api.post("duplicates/dismiss") { req, ctx in
            guard let body = try? await req.decode(as: DismissBody.self, context: ctx), body.key.count < 64 else { throw HTTPError(.badRequest) }
            try await offCooperativePool { try duplicates.dismiss(key: body.key) }
            return Response(status: .noContent)
        }
        api.post("duplicates/merge") { req, ctx in
            guard let body = try? await req.decode(as: KeepDuplicateBody.self, context: ctx), validIds([body.keep] + body.others) else {
                throw HTTPError(.badRequest)
            }
            try await offCooperativePool { try duplicates.merge(keep: body.keep, others: body.others) }
            return Response(status: .noContent)
        }

        // Reveal in Finder: only for a browser on this Mac (the Finder opens on this Mac's screen).
        api.post("reveal") { req, ctx in
            guard LocalClient.isLocal(req) else { return errorResponse(.forbidden, "Reveal in Finder works only on the Mac running the server.") }
            let body = try await req.decode(as: RevealBody.self, context: ctx)
            let roots = try services.catalog.rootURLs()
            let target: (URL, Bool)?
            if let id = body.asset {
                guard id.count == 64, id.allSatisfy(\.isHexDigit) else { throw HTTPError(.badRequest) }
                target = try services.catalog.fileURL(id: id).map { ($0, true) }
            } else if let fid = body.folder {
                target = try services.catalog.folderURL(id: fid).map { ($0, false) }
            } else if body.place == "uploads" {
                target = roots[Roots.uploads].map { ($0, false) }
            } else if body.place == "trash" {
                target = try roots[Roots.uploads].map { up in
                    let dir = up.appendingPathComponent(UploadTrash.dirName, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    return (dir, false)
                }
            } else { throw HTTPError(.badRequest) }
            guard let (url, select) = target, FileManager.default.fileExists(atPath: url.path) else { throw HTTPError(.notFound) }
            try LocalClient.reveal(url, select: select)
            return Response(status: .noContent)
        }

        // Where the original is: on this Mac, or still to be fetched from a remote source (rclone)
        // before /original can send it. Fetches nothing, so clients can say what they're waiting for.
        api.get("assets/:id/original/where") { _, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            let store = services.catalog.originals
            let remote = try await offCooperativePool { try store.pendingFetch(id: id) }
            return try json(OriginalWhere(onMac: remote == nil, remote: remote.map { Self.remoteName($0.path) }))
        }

        // Whether a photo is HDR, and how (the info panel): read from the original when it is on the
        // Mac, else from the Mac's preview of it (nothing is downloaded from a remote for this).
        api.get("assets/:id/hdr") { _, ctx in
            guard let id = validId(ctx), let a = try services.catalog.record(id: id), a.kind == "photo" else { throw HTTPError(.notFound) }
            let store = services.catalog.originals
            let derivatives = services.derivatives()
            let info: HDRInfo? = try await offCooperativePool {
                if try store.pendingFetch(id: id) == nil, let url = try store.original(id: id) { return HDRInfo.read(url) }
                for format in ImageFormat.allCases where derivatives.exists(id: id, kind: .preview, format: format) {
                    if var info = HDRInfo.read(derivatives.url(id: id, kind: .preview, format: format)) {
                        info.fromPreview = true
                        return info
                    }
                }
                return nil
            }
            guard let info else { return Response(status: .noContent) }
            return try json(info)
        }

                api.get("assets/:id/original") { req, ctx in
            guard let id = validId(ctx), let url = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
            // the original's own name (a Photos library stores files under UUIDs)
            let name = (try services.catalog.originalName(id: id)) ?? url.lastPathComponent
            return try await fileResponse(path: url.path, contentType: contentType(forExtension: url.pathExtension), request: req,
                                          context: ctx, extraHeaders: [
                                              .contentDisposition: "attachment; filename*=UTF-8''\(percentEncoded(name))",
                                              .cacheControl: Self.originalCache,
                                          ])
        }

        for kind in DerivativeKind.allCases {
            // interactive: background jobs pause while these are rendered
            api.get("\(kind.rawValue)/:id") { req, ctx in try await InteractiveWork.run { try await derivative(kind, req, ctx) } }
        }

        // The photo's HDR gain map for the editor (NormalizedGainMap wire format); 204 for SDR photos.
        api.get("gainmap/:id") { _, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            let cache = "public, max-age=31536000, immutable"
            if try isVideo(id) { return Response(status: .noContent, headers: [.cacheControl: cache]) }
            let store = services.derivatives()
            // the original (maybe a large file on a remote) only when the gain map isn't made yet
            let data: Data?
            if let made = store.cachedGainMap(id: id) {
                data = made
            } else {
                guard let source = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
                data = try await renderLimiter.run { try await offCooperativePool { try store.ensureGainMap(id: id, source: source) } }
            }
            guard let data else { return Response(status: .noContent, headers: [.cacheControl: cache]) }
            return Response(status: .ok, headers: [.contentType: "application/octet-stream", .cacheControl: cache],
                            body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }

        registerVideoRoutes(on: api)
        registerExportRoutes(on: api)
        registerBackupRoutes(on: api)
    }

    func upload(_ req: Request, _ ctx: BasicRequestContext) async throws -> Response {
        guard let uploadsPath = try services.settings.get(.uploadsPath) else {
            return errorResponse(.conflict, UploadError.notConfigured.description)
        }
        let root = URL(fileURLWithPath: uploadsPath, isDirectory: true)
        let source = req.uri.queryParameters.get("source").flatMap(UploadSource.init(rawValue:)) ?? .desktop
        let name = req.uri.queryParameters.get("name") ?? "upload"
        let clientMTime = req.uri.queryParameters.get("mtime", as: Double.self).map { Date(timeIntervalSince1970: $0 / 1000) }

        // 1. receive into .incoming while hashing
        let session = try UploadSession(uploadsRoot: root)
        let received: UploadSession.Result
        do {
            for try await chunk in req.body {
                try session.write(Data(buffer: chunk))
            }
            received = try session.finish()
        } catch UploadError.tooLarge {
            return errorResponse(.contentTooLarge, UploadError.tooLarge.description)
        } catch {
            session.abort()
            throw error
        }

        // 2–4 run under a per-content lock so simultaneous uploads of the same photo write one copy.
        let services = self.services
        return try await uploadLocks.withLock(received.sha256) {
            do {
                // Uploading a photo that is in the Trash brings it back: an upload moved there, or the same
                // photo from another source only hidden (even one deleted for good: it's wanted again).
                try await services.db.writer.write { d in
                    try d.execute(sql: "UPDATE trash SET forever = 0 WHERE assetId = ? AND virtual = 1", arguments: [received.sha256])
                }
                // file moves, database writes and reading the file: off the threads requests share
                enum Checked: Sendable { case duplicate(CatalogAsset), notAnImage, new(finalName: String, meta: ResolvedMetadata) }
                let checked = try await offCooperativePool { () -> Checked in
                    _ = try PhotoTrash.restore(ids: [received.sha256], db: services.db, uploadsRoot: root)
                    if let existing = try services.catalog.catalogAsset(id: received.sha256) { return .duplicate(existing) }
                    guard let probe = ImageProbe.probe(url: received.tempURL),
                          let finalName = UploadPlacer.filename(name, mime: probe.mime) else { return .notAnImage }
                    return .new(finalName: finalName,
                                meta: MetadataResolver.resolve(probe: probe, sidecar: nil, fileMTime: clientMTime ?? Date(), serverTZ: .current))
                }
                let finalName: String, meta: ResolvedMetadata
                switch checked {
                case .duplicate(let existing):
                    try? FileManager.default.removeItem(at: received.tempURL)
                    return try json(UploadResponse(asset: existing, duplicate: true))
                case .notAnImage:
                    try? FileManager.default.removeItem(at: received.tempURL)
                    return errorResponse(.unsupportedMediaType, UploadError.notAnImage.description)
                case .new(let n, let m): (finalName, meta) = (n, m)
                }
                let asset: CatalogAsset? = try await renderLimiter.run {
                    try await offCooperativePool {
                        let rel = try UploadPlacer.place(temp: received.tempURL, uploadsRoot: root, source: source, name: finalName,
                                                         takenAt: meta.takenAt, tzOffset: meta.tzOffset)
                        let fileURL = root.appendingPathComponent(rel)
                        if let clientMTime { try? FileManager.default.setAttributes([.modificationDate: clientMTime], ofItemAtPath: fileURL.path) }
                        let scanner = LibraryScanner(db: services.db, root: root, rootName: Roots.uploads)
                        let id = try scanner.indexFile(relPath: rel)
                        // the catalog shows it either way; Detect changes makes what's missing later
                        do { try services.jobs.render(assetId: id, source: fileURL) } catch {
                            FileHandle.standardError.write(Data("upload \(rel): thumbnails not made: \(error)\n".utf8))
                        }
                        _ = try? PlaceService(db: services.db).geocodePending(ids: [id])
                        services.jobs.enqueueFacesIfNeeded()
                        return try services.catalog.catalogAsset(id: id)
                    }
                }
                return try json(UploadResponse(asset: asset, duplicate: false))
            } catch {
                try? FileManager.default.removeItem(at: received.tempURL)  // no-op once placed
                throw error
            }
        }
    }

    /// Saves the settings a PUT /settings names (blocking: file checks, database writes); the error to
    /// answer with when one is refused, nil when all were saved.
    func applySettings(_ body: SettingsBody) throws -> Response? {
        if let p = body.libraryPath {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else {
                return errorResponse(.badRequest, "Folder does not exist: \(p)")
            }
            guard (try? FileManager.default.contentsOfDirectory(atPath: p)) != nil else {
                return errorResponse(.badRequest, "Folder is not readable: \(p). Grant PhotoServer Full Disk Access.")
            }
            if let hit = try SourcePaths.overlap(p, services.settings, dataDir: services.paths.dataDir, except: [Roots.library]) {
                return errorResponse(.badRequest, "The library can't contain \(hit.label), or be inside it.")
            }
            try services.settings.set(.libraryPath, p)
        }
        if let u = body.uploadsPath {
            if u.isEmpty {
                try services.settings.set(.uploadsPath, nil)
            } else {
                // Sources are never written to, and uploads must not be indexed twice.
                if let hit = try SourcePaths.overlap(u, services.settings, dataDir: services.paths.dataDir, except: [Roots.uploads]) {
                    return errorResponse(.badRequest, "The uploads folder can't contain \(hit.label), or be inside it.")
                }
                // Symlinks only resolve once the folder exists: create it, re-check the real path,
                // and undo the creation if it turns out to be inside the library or data location.
                let existed = FileManager.default.fileExists(atPath: u)
                if !existed {
                    var parent = URL(fileURLWithPath: u).deletingLastPathComponent()
                    while !FileManager.default.fileExists(atPath: parent.path) { parent.deleteLastPathComponent() }
                    let real = PathOverlap.normalized(parent.path)
                    let inside = try SourcePaths.all(services.settings, dataDir: services.paths.dataDir).first {
                        $0.root != Roots.uploads && { let x = PathOverlap.normalized($0.path); return real == x || real.hasPrefix(x + "/") }($0)
                    }
                    if let inside {
                        return errorResponse(.badRequest, "The uploads folder can't be inside \(inside.label).")
                    }
                }
                do { try FileManager.default.createDirectory(atPath: u, withIntermediateDirectories: true) } catch {
                    return errorResponse(.badRequest, "Cannot create \(u).")
                }
                if let hit = try SourcePaths.overlap(u, services.settings, dataDir: services.paths.dataDir, except: [Roots.uploads]) {
                    if !existed { try? FileManager.default.removeItem(atPath: u) }
                    return errorResponse(.badRequest, "The uploads folder can't contain \(hit.label), or be inside it.")
                }
                guard FileManager.default.isWritableFile(atPath: u) else {
                    return errorResponse(.badRequest, "The uploads folder is not writable: \(u).")
                }
                try services.settings.set(.uploadsPath, u)
            }
        }
        if let o = body.ownerLogin { try services.settings.set(.ownerLogin, o.isEmpty ? nil : o) }
        if let f = body.facesEnabled {
            try services.settings.set(.facesEnabled, f)
            if f { services.jobs.enqueueFacesIfNeeded() } else { services.jobs.cancelAll(.faces) }
        }
        if let o = body.objectsEnabled {
            try services.settings.set(.objectsEnabled, o)
            if o { services.jobs.enqueueObjectsIfNeeded() } else { services.jobs.cancelAll(.objects) }
        }
        if let l = body.liveAnalysisEnabled {
            // off pauses it (what's done stays); on carries on where it stopped
            try services.settings.set(.liveAnalysisEnabled, l)
            if l { services.jobs.enqueueLiveAnalysisIfNeeded() } else { services.jobs.cancelAll(.liveAnalysis) }
        }
        if let r = body.sourceRefresh {
            guard try services.jobs.sourceRoots().contains(r.root) else { return errorResponse(.badRequest, "Unknown source") }
            if let m = r.minutes, !SourceRefresh.choices.contains(m) {
                guard m == SourceRefresh.immediate else { return errorResponse(.badRequest, "Unsupported interval") }
                guard SourceWatcher.canWatch(r.root) else {
                    return errorResponse(.badRequest, "A remote source can't be watched: changes made there don't reach this Mac.")
                }
            }
            var all = try services.settings.get(.sourceRefreshMinutes)
            all[r.root] = r.minutes
            try services.settings.set(.sourceRefreshMinutes, all)
            services.jobs.watcher.sync()
        }
        if let g = body.originalsCacheGB {
            guard (1...10_000).contains(g) else { return errorResponse(.badRequest, "Keep between 1 GB and 10 TB of originals.") }
            try services.settings.set(.originalsCacheGB, g == RemoteSources.defaultCacheGB ? nil : g)
        }
        if let m = body.mapStyleURL {
            let t = m.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, !(t.hasPrefix("https://") || t.hasPrefix("http://")) {
                return errorResponse(.badRequest, "The map style must be an http(s) URL.")
            }
            try services.settings.set(.mapStyleURL, t.isEmpty ? nil : t)
        }
        return nil
    }

    func percentEncoded(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_.~"))) ?? "photo"
    }

    func editCall(_ work: () async throws -> Response) async throws -> Response {
        do { return try await work() } catch EditError.notFound {
            return errorResponse(.notFound, EditError.notFound.description)
        } catch EditError.sourceUnavailable {
            return errorResponse(.conflict, EditError.sourceUnavailable.description)
        } catch let e as EditRecipe.Invalid {
            if case .schema = e { return errorResponse(.conflict, e.description, updateRequired: true) }
            return errorResponse(.badRequest, e.description)
        } catch let e as EditRenderError {
            return errorResponse(.internalServerError, e.description)
        }
    }

    /// Database writes (and the answer read after them) off the threads requests share.
    func peopleCall(_ work: @escaping @Sendable () throws -> Response) async throws -> Response {
        do { return try await offCooperativePool(work) } catch PeopleError.notFound {
            return errorResponse(.notFound, PeopleError.notFound.description)
        }
    }

    func albumCall(_ work: @escaping @Sendable () throws -> Response) async throws -> Response {
        do { return try await offCooperativePool(work) } catch AlbumError.notFound {
            return errorResponse(.notFound, AlbumError.notFound.description)
        } catch AlbumError.emptyTitle {
            return errorResponse(.badRequest, AlbumError.emptyTitle.description)
        }
    }

    /// Runs `work` in one of the few render slots when it renders (`limit`), else right away.
    func renderingSlot<T: Sendable>(if limit: Bool, _ work: @Sendable () async throws -> T) async throws -> T {
        limit ? try await renderLimiter.run(work) : try await work()
    }

    /// Whether exporting the photo renders pixels (its edits, at full size). Writing a date into a copy
    /// or cutting a video copies bytes and doesn't take a render slot.
    func rendersOnExport(_ id: String) throws -> Bool {
        guard let a = try services.catalog.record(id: id) else { return false }
        return a.kind != "video" && a.editVersion > 0
    }

    static var notEditable: Response { errorResponse(.badRequest, "Videos can't be edited.") }

    func isVideo(_ id: String) throws -> Bool { try services.catalog.kind(id: id) == "video" }

    func validId(_ ctx: BasicRequestContext) -> String? {
        guard let id = ctx.parameters.get("id"), id.count == 64, id.allSatisfy({ $0.isHexDigit }) else { return nil }
        return id
    }

    func derivative(_ kind: DerivativeKind, _ req: Request, _ ctx: BasicRequestContext) async throws -> Response {
        guard let id = validId(ctx) else { throw HTTPError(.notFound) }
        let format = req.uri.queryParameters.get("fmt").flatMap(ImageFormat.init(rawValue:)) ?? .heic
        let ev = req.uri.queryParameters.get("e", as: Int.self) ?? 0
        guard ev >= 0 else { throw HTTPError(.notFound) }
        let store = services.derivatives()
        let url: URL
        if try isVideo(id) {
            // Videos have no edits; their poster is the thumbnail and preview, turned when the video is
            // rotated (the version is its quarter turns: VideoRotationService).
            guard ev <= 3 else { throw HTTPError(.notFound) }
            if store.exists(id: id, kind: kind, editVersion: ev, format: format) {
                url = store.url(id: id, kind: kind, editVersion: ev, format: format)
            } else {
                guard let source = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
                let made = try await renderLimiter.run {
                    try await offCooperativePool { try store.ensurePoster(id: id, source: source, format: format, ffmpeg: services.ffmpeg, turns: ev) }
                }
                url = kind == .thumb ? made.thumb : made.preview
            }
        } else if store.exists(id: id, kind: kind, editVersion: ev, format: format) {
            // Already rendered: served without the original, which for an rclone source may not be on
            // this Mac and would otherwise be downloaded just to be ignored.
            url = store.url(id: id, kind: kind, editVersion: ev, format: format)
        } else {
            guard let source = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
            if ev > 0 {
                // Edited renders are regenerated from the stored recipe (e.g. after the caches were cleared).
                guard let recipe = try services.edits.recipe(id: id, version: ev) else { throw HTTPError(.notFound) }
                let edits = services.edits
                try await renderLimiter.run {
                    try await offCooperativePool { try edits.ensureRendered(id: id, version: ev, recipe: recipe, source: source, formats: [format]) }
                }
                url = store.url(id: id, kind: kind, editVersion: ev, format: format)
            } else {
                url = try await renderLimiter.run {
                    try await offCooperativePool { try store.ensure(id: id, source: source, kind: kind, editVersion: ev, format: format) }
                }
            }
        }
        let body = try await fileIO.loadFile(path: url.path, context: ctx)
        return Response(status: .ok, headers: [
            .contentType: format.mimeType,
            .cacheControl: "public, max-age=31536000, immutable",
        ], body: body)
    }

    /// Settings with what they cost on disk: walks the cache and the originals mirror (tens of
    /// thousands of files), so it runs off the threads requests share.
    func settingsResponse() async throws -> Response {
        let routes = self
        return try await offCooperativePool { try routes.settingsResponseNow() }
    }

    func settingsResponseNow() throws -> Response {
        let s = services.settings
        let dbBytes = ["", "-wal"].reduce(Int64(0)) { sum, suffix in
            let attrs = try? FileManager.default.attributesOfItem(atPath: services.paths.databaseURL.path + suffix)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let analysis = try JobRunner.analysisCounts(services.db)
        let live = try LiveAnalysis.counts(services.db)
        let counts = try RemoteSources.fileCounts(services.db)
        let scans = try s.get(.sourceScans)
        let cacheParts = services.derivatives().sizeByFolder().filter { $0.bytes > 0 }.map { CachePart(name: $0.name, bytes: $0.bytes) }
        return try json(SettingsResponse(libraryPath: try s.get(.libraryPath), uploadsPath: try s.get(.uploadsPath), ownerLogin: try s.get(.ownerLogin),
                                         dataDir: services.paths.dataDir.path, cacheBytes: cacheParts.reduce(0) { $0 + $1.bytes },
                                         databaseBytes: dbBytes, dataLocationMissing: services.dataLocationMissing, cacheParts: cacheParts,
                                         facesEnabled: try s.get(.facesEnabled), objectsEnabled: try s.get(.objectsEnabled),
                                         faceModelInstalled: FaceAnalyzer.modelInstalled(dataDir: services.paths.dataDir),
                                         faceModelPath: FaceAnalyzer.modelURL(dataDir: services.paths.dataDir).path,
                                         mapStyleURL: try s.get(.mapStyleURL), defaultMapStyleURL: Self.defaultMapStyle,
                                         analysisPending: analysis.pending, analysisTotal: analysis.total,
                                         liveAnalysisEnabled: try s.get(.liveAnalysisEnabled), liveAnalysisDone: live.done, liveAnalysisTotal: live.total,
                                         rclone: RcloneInfo.current(), remoteSources: try sourceInfos(counts, scans), photosLibraries: try photosInfos(counts, scans),
                                         localFolders: try localFolderInfos(counts, scans),
                                         libraryFiles: counts[Roots.library]?.0 ?? 0,
                                         libraryLastScan: scans.first { $0.root == Roots.library },
                                         uploadsFiles: counts[Roots.uploads]?.0 ?? 0, uploadsBytes: counts[Roots.uploads]?.1 ?? 0,
                                         uploadsLastScan: scans.first { $0.root == Roots.uploads },
                                         originalsCacheGB: try s.get(.originalsCacheGB) ?? RemoteSources.defaultCacheGB,
                                         originalsCacheBytes: OriginalsCache.size(dataDir: services.paths.dataDir),
                                         sourceRefreshMinutes: try s.get(.sourceRefreshMinutes), refreshChoices: SourceRefresh.choices,
                                         watchableSources: ((try? services.jobs.sourceRoots()) ?? []).filter(SourceWatcher.canWatch)))
    }

    /// Files and bytes indexed per root (`RemoteSources.fileCounts`).
    typealias RootCounts = [String: (Int, Int64)]

    func localFolderInfos(_ counts: RootCounts, _ scans: [SourceScan]) throws -> [LocalFolderInfo] {
        return try LocalFolders.all(services.settings).map { f in
            LocalFolderInfo(id: f.id, path: f.path, root: f.root, title: f.title, files: counts[f.root]?.0 ?? 0,
                            bytes: counts[f.root]?.1 ?? 0, lastScan: scans.first { $0.root == f.root })
        }
    }

    func photosInfos(_ counts: RootCounts, _ scans: [SourceScan]) throws -> [PhotosLibraryInfo] {
        let stats = try services.settings.get(.photosLibraryStats)
        return try PhotosLibraries.all(services.settings).map { p in
            PhotosLibraryInfo(id: p.id, path: p.path, root: p.root, title: p.title, files: counts[p.root]?.0 ?? 0,
                              bytes: counts[p.root]?.1 ?? 0, stats: stats.first { $0.root == p.root }, lastScan: scans.first { $0.root == p.root })
        }
    }

    func sourceInfos(_ counts: RootCounts, _ scans: [SourceScan]) throws -> [SourceInfo] {
        let sources = try RemoteSources.all(services.settings)
        return sources.map { s in SourceInfo(id: s.id, path: s.path, root: s.root, title: s.title,
                                             files: counts[s.root]?.0 ?? 0, bytes: counts[s.root]?.1 ?? 0,
                                             lastScan: scans.first { $0.root == s.root }) }
    }
}
