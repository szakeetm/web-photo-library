import Foundation
import Hummingbird
import HTTPTypes
import PhotoCore

/// Video playback (originals or converted previews), Live Photo motion clips and "Convert all".
extension APIRoutes {
    struct StatusBody: Encodable {
        let status: VideoStatus
        /// A converted copy exists (the original needed one), downloadable from `/video/download`.
        var converted: Bool? = nil
        /// `?info=1`: the converted copy's codec, display size and bytes (for the download sheet).
        var convertedInfo: FileInfo? = nil
    }
    struct FileInfo: Encodable { let codec: String; let w: Int; let h: Int; let size: Int64 }

    /// `/video` and `/motion` URLs are unversioned (the file behind them can change, e.g. a re-converted
    /// preview), so they are cached briefly and revalidated by ETag.
    static let videoCache = "private, max-age=3600"
    static let originalCache = "private, max-age=3600"

    /// `?h264=1`: the browser can't decode HEVC (Chrome and Firefox on Linux, Windows PCs without HEVC
    /// support), so it gets H.264 originals as they are and H.264 copies of everything else.
    static func wantsH264(_ req: Request) -> Bool { req.uri.queryParameters.get("h264") == "1" }

    func registerVideoRoutes(on api: RouterGroup<BasicRequestContext>) {
        let videos = services.videos

        api.get("assets/:id/video") { req, ctx in
            guard let id = validId(ctx),
                  let asset = try services.catalog.record(id: id), asset.kind == "video"
            else { throw HTTPError(.notFound) }
            // the original's type from the catalog: the file is only fetched when it's served
            let ext = (try services.catalog.originalName(id: id)).map { ($0 as NSString).pathExtension }
            let h264 = Self.wantsH264(req)
            let playable = ext.map { VideoProbe.safariPlayable(codec: asset.videoCodec, ext: $0, h264Only: h264) } ?? false
            // ?original=1 (local mode): the original whenever browsers can play it, whatever its size
            let wantsOriginal = req.uri.queryParameters.get("original") == "1"
            // servePlan "original" means H.264 or HEVC: an H.264-only browser checks the codec too
            if (asset.servePlan != "preview" && (playable || !h264)) || (wantsOriginal && playable) {
                guard let original = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
                return try await serveOriginal(original, req, ctx)
            }
            let preview = videos.previewURL(id: id, h264: h264)
            if FileManager.default.fileExists(atPath: preview.path) { return try await servePreview(preview, req, ctx) }
            let status = videos.request(id: id, h264: h264)
            switch status {
            case .ready:
                return try await servePreview(preview, req, ctx)
            case .queued, .converting:
                return try json(StatusBody(status: status), status: .accepted)
            case .unavailable, .failed:
                guard ext != nil else { throw HTTPError(.notFound) }
                guard playable else { return errorResponse(.conflict, "unplayable") }
                guard let original = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
                return try await serveOriginal(original, req, ctx)
            }
        }

        api.get("assets/:id/video/status") { req, ctx in
            guard let id = validId(ctx), let asset = try services.catalog.record(id: id), asset.kind == "video" else { throw HTTPError(.notFound) }
            let plan = asset.servePlan
            let preview = videos.previewURL(id: id)
            let converted = plan == "preview" && FileManager.default.fileExists(atPath: preview.path)
            var info: FileInfo? = nil
            if converted, req.uri.queryParameters.get("info") == "1" {
                let size = ((try? FileManager.default.attributesOfItem(atPath: preview.path)[.size]) as? NSNumber)?.int64Value ?? 0
                if let p = try await offCooperativePool({ VideoProbe.probe(url: preview) }) {
                    info = FileInfo(codec: p.codec, w: p.width, h: p.height, size: size)
                }
            }
            return try json(StatusBody(status: videos.status(id: id, h264: Self.wantsH264(req)), converted: converted, convertedInfo: info))
        }

        // The converted copy as a download (only for videos that needed one).
        api.get("assets/:id/video/download") { req, ctx in
            guard let id = validId(ctx),
                  let asset = try services.catalog.record(id: id), asset.kind == "video", asset.servePlan == "preview"
            else { throw HTTPError(.notFound) }
            let preview = videos.previewURL(id: id)
            guard FileManager.default.fileExists(atPath: preview.path) else { throw HTTPError(.notFound) }
            videos.touch(preview)
            let base = (try services.catalog.originalName(id: id)).map { ($0 as NSString).deletingPathExtension } ?? id
            return try await fileResponse(path: preview.path, contentType: "video/mp4", request: req, context: ctx, extraHeaders: [
                .contentDisposition: "attachment; filename*=UTF-8''\(percentEncoded(base + "-converted.mp4"))",
                .cacheControl: Self.videoCache,
            ])
        }

        api.get("assets/:id/motion") { req, ctx in
            guard let id = validId(ctx),
                  let motion = try services.catalog.motion(id: id)
            else { throw HTTPError(.notFound) }
            // Clips the browser plays (H.264/HEVC in MOV/MP4; H.264 only with ?h264=1) are served as they are.
            let h264 = Self.wantsH264(req)
            if VideoProbe.safariPlayable(codec: motion.codec, ext: (motion.relPath as NSString).pathExtension, h264Only: h264) {
                guard let url = try await services.catalog.originals.motionFile(id) else { throw HTTPError(.notFound) }
                return try await serveOriginal(url, req, ctx)
            }
            let preview = videos.motionPreviewURL(id: id, h264: h264)
            if FileManager.default.fileExists(atPath: preview.path) { return try await servePreview(preview, req, ctx) }
            let status = videos.request(id: id, motion: true, h264: h264)
            switch status {
            case .ready: return try await servePreview(preview, req, ctx)
            case .queued, .converting: return try json(StatusBody(status: status), status: .accepted)
            case .unavailable, .failed: return errorResponse(.conflict, "unplayable")
            }
        }

        // A Live Photo's motion clip as a file: the original, named like the still (IMG_1234.HEIC →
        // IMG_1234.MOV) so the pair stays recognisable; Photos pairs them by their content identifier.
        // A photo kept as a still has no movie to download (it can still be played): make it Live again first.
        api.get("assets/:id/motion/download") { req, ctx in
            guard let id = validId(ctx), try services.catalog.record(id: id)?.stillOnly != true,
                  let still = try services.catalog.originalName(id: id),
                  let url = try await services.catalog.originals.motionFile(id)
            else { throw HTTPError(.notFound) }
            let name = (still as NSString).deletingPathExtension + "." + url.pathExtension.uppercased()
            return try await fileResponse(path: url.path, contentType: contentType(forExtension: url.pathExtension), request: req,
                                          context: ctx, extraHeaders: [
                                              .contentDisposition: "attachment; filename*=UTF-8''\(percentEncoded(name))",
                                              .cacheControl: Self.originalCache,
                                          ])
        }

        // Trims (database only; playing and exports apply them)
        let trims = VideoTrimService(db: services.db)
        struct TrimBody: Decodable { let start: Double; let end: Double }
        struct TrimmedAsset: Encodable { let asset: CatalogAsset }
        @Sendable func trimCall(_ work: @escaping @Sendable () async throws -> Response) async throws -> Response {
            do { return try await work() } catch let e as TrimError {
                return errorResponse(e.description.hasPrefix("Trimming failed") ? .internalServerError : .badRequest, e.description)
            }
        }
        api.put("assets/:id/trim") { req, ctx in
            guard let id = validId(ctx), let body = try? await req.decode(as: TrimBody.self, context: ctx) else { throw HTTPError(.badRequest) }
            return try await trimCall {
                try await offCooperativePool { try trims.set(id: id, start: body.start, end: body.end) }
                guard let a = try services.catalog.catalogAsset(id: id) else { throw HTTPError(.notFound) }
                return try json(TrimmedAsset(asset: a))
            }
        }
        api.delete("assets/:id/trim") { _, ctx in
            guard let id = validId(ctx) else { throw HTTPError(.notFound) }
            try await offCooperativePool { try trims.revert(id: id) }
            guard let a = try services.catalog.catalogAsset(id: id) else { throw HTTPError(.notFound) }
            return try json(TrimmedAsset(asset: a))
        }
        // Rotations (database only; playing, posters and exports apply them)
        let rotations = VideoRotationService(db: services.db)
        // `turns`: the rotation wanted (0–3 from how it was filmed); `clockwise`: one more quarter turn.
        struct RotateBody: Decodable { let turns: Int?; let clockwise: Bool? }
        api.post("assets/:id/rotate") { req, ctx in
            guard let id = validId(ctx), let body = try? await req.decode(as: RotateBody.self, context: ctx),
                  body.turns != nil || body.clockwise != nil else { throw HTTPError(.badRequest) }
            return try await trimCall {
                _ = try await offCooperativePool {
                    if let turns = body.turns { return try rotations.set(id: id, turns: turns) }
                    return try rotations.rotate(id: id, clockwise: body.clockwise ?? true)
                }
                guard let a = try services.catalog.catalogAsset(id: id) else { throw HTTPError(.notFound) }
                return try json(TrimmedAsset(asset: a))
            }
        }
        // Save as New: a losslessly trimmed copy in the uploads folder (edited-uploads/), as a new video.
        api.post("assets/:id/trim/copy") { req, ctx in
            guard let id = validId(ctx), let body = try? await req.decode(as: TrimBody.self, context: ctx) else { throw HTTPError(.badRequest) }
            guard let rootPath = try services.settings.get(.uploadsPath) else {
                return errorResponse(.conflict, UploadError.notConfigured.description)
            }
            let root = URL(fileURLWithPath: rootPath, isDirectory: true)
            return try await trimCall {
                let (start, end) = try trims.validated(id: id, start: body.start, end: body.end)
                guard let source = try await services.catalog.originals.file(id), let record = try services.catalog.record(id: id) else {
                    throw HTTPError(.notFound)
                }
                let incoming = root.appendingPathComponent(".incoming", isDirectory: true)
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                let ext = source.pathExtension
                let temp = incoming.appendingPathComponent(UUID().uuidString + "." + ext)
                defer { try? FileManager.default.removeItem(at: temp) }
                // a rotated video's copy is turned the same way (its rotation flag)
                let turns = try rotations.turns(id: id)
                try await VideoCutter.cut(source: source, start: start, end: end, to: temp,
                                          creationDate: record.takenAt.addingTimeInterval(start), tzOffset: record.tzOffset,
                                          turns: VideoCutter.rotatable.contains(ext.lowercased()) ? turns : 0,
                                          ffmpeg: services.ffmpeg)
                let name = source.deletingPathExtension().lastPathComponent + " (trimmed)." + ext
                let asset = try await offCooperativePool {
                    let rel = try UploadPlacer.place(temp: temp, uploadsRoot: root, source: .edited, name: name,
                                                     takenAt: record.takenAt, tzOffset: record.tzOffset)
                    let id = try LibraryScanner(db: services.db, root: root, rootName: Roots.uploads).indexFile(relPath: rel)
                    guard let a = try services.catalog.catalogAsset(id: id) else { throw HTTPError(.internalServerError) }
                    return a
                }
                return try json(TrimmedAsset(asset: asset))
            }
        }
        // The trim editor's filmstrip: `n` frames side by side in one JPEG (cached).
        api.get("assets/:id/frames") { req, ctx in
            guard let id = validId(ctx), let record = try services.catalog.record(id: id), record.kind == "video",
                  let duration = record.duration else { throw HTTPError(.notFound) }
            let n = min(30, max(2, req.uri.queryParameters.get("n", as: Int.self) ?? 12))
            let turns = min(3, max(0, req.uri.queryParameters.get("r", as: Int.self) ?? 0))
            let dir = services.paths.cacheDir.appendingPathComponent("frames", isDirectory: true)
            let file = dir.appendingPathComponent(turns == 0 ? "\(id)-\(n).jpg" : "\(id)-\(n)-r\(turns).jpg")
            if !FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                guard let source = try await services.catalog.originals.file(id) else { throw HTTPError(.notFound) }
                let data: Data
                do { data = try await VideoCutter.filmstrip(source: source, duration: duration, count: n, turns: turns) } catch {
                    // formats AVFoundation can't read: the converted preview, if there is one
                    let preview = videos.previewURL(id: id)
                    guard FileManager.default.fileExists(atPath: preview.path) else { throw HTTPError(.notFound) }
                    data = try await VideoCutter.filmstrip(source: preview, duration: duration, count: n, turns: turns)
                }
                try data.write(to: file, options: .atomic)
            }
            return try await fileResponse(path: file.path, contentType: "image/jpeg", request: req, context: ctx,
                                          extraHeaders: [.cacheControl: "private, max-age=86400"])
        }

        api.get("videos") { _, _ in try json(try await offCooperativePool { videos.allState() }) }
        api.post("videos/convert-all") { _, _ in
            try json(try await offCooperativePool { videos.startAll(); return videos.allState() })
        }
        api.post("videos/pause") { _, _ in
            try json(try await offCooperativePool { videos.pause(); return videos.allState() })
        }
        // How long unplayed conversions are kept (1, 7 or 30 days; null = forever). Applied at once.
        struct CacheBody: Decodable { let keepDays: Int? }
        api.put("videos/cache") { req, ctx in
            guard let body = try? await req.decode(as: CacheBody.self, context: ctx),
                  body.keepDays.map({ [1, 7, 30, 90].contains($0) }) ?? true
            else { throw HTTPError(.badRequest) }
            return try json(try await offCooperativePool {
                try services.settings.set(.videoCacheDays, body.keepDays)
                if let days = body.keepDays { videos.cleanUp(olderThanDays: days) }
                return videos.allState()
            })
        }
    }

    func serveOriginal(_ url: URL, _ req: Request, _ ctx: BasicRequestContext) async throws -> Response {
        let type = url.pathExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"
        return try await fileResponse(path: url.path, contentType: type, request: req, context: ctx,
                                      extraHeaders: [.cacheControl: Self.videoCache], etag: true)
    }

    func servePreview(_ url: URL, _ req: Request, _ ctx: BasicRequestContext) async throws -> Response {
        services.videos.touch(url)
        return try await fileResponse(path: url.path, contentType: "video/mp4", request: req, context: ctx,
                               extraHeaders: [.cacheControl: Self.videoCache], etag: true)
    }
}
