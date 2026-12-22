import Foundation
import Hummingbird
import PhotoCore

/// rclone on this Mac (path and version), looked up once a minute at most.
enum RcloneInfo {
    struct Info: Encodable, Sendable { let path: String; let version: String }
    private static let cache = LockedBox<(at: Date, info: Info?)?>(nil)

    static func current() -> Info? {
        if let c = cache.value, Date().timeIntervalSince(c.at) < 60 { return c.info }
        let info = Rclone.locate().map { r -> Info in
            let first = (try? r.run(["version"])).map { String(decoding: $0, as: UTF8.self) }?.split(separator: "\n").first
            return Info(path: r.binary.path, version: first.map(String.init) ?? "rclone")
        }
        cache.set((Date(), info))
        return info
    }
}

extension APIRoutes {
    struct BackupStatus: Encodable {
        let rclone: RcloneInfo.Info?
        let enabled: Bool
        let destination: String
        let defaultDestination: String
        let intervalHours: Int
        let last: BackupReport?
        let activity: BackupActivity?
        /// when the next scheduled backup runs (nil when off)
        let nextAt: Date?
        /// what there is to back up now
        let local: BackupService.LocalStats
        /// why the last restore attempt failed
        let restoreError: String?
    }
    struct BackupPatch: Decodable { var enabled: Bool?; var destination: String?; var intervalHours: Int? }
    struct LocationBody: Decodable { let location: String }
    /// `withoutSources`: also when photo sources are not where they were.
    struct RestoreBody: Decodable { let location: String; let withoutSources: Bool? }
    struct PathBody: Decodable { let path: String }
    struct Folders: Encodable { let path: String; let folders: [String] }

    /// Points a folder on this Mac that was moved at its new place, keeping its photos; then scans it.
    func relocateLocal(_ root: String, _ path: String, _ req: Request) async throws -> Response {
        if let refused = LocalClient.refusal(forPath: path, req, settings: services.settings) { return refused }
        do {
            let done: Void? = try await offCooperativePool {
                try services.jobs.whileNoJobRuns {
                    try SourceRelocation.relocateLocal(root: root, to: path, db: services.db, services.settings, dataDir: services.paths.dataDir)
                }
            }
            if done == nil { return Self.jobsBusy }
        } catch let e as LocalFolderError {
            return errorResponse(.badRequest, e.description)
        } catch let e as SourceRelocation.Failure {
            return errorResponse(.badRequest, e.description)
        }
        _ = services.jobs.enqueue(.detectChanges)
        return try await settingsResponse()
    }

    static func notRemote(_ path: String) -> String {
        "\(path) is a folder on this Mac: add it under Folders on the server instead."
    }

    static var jobsBusy: Response { errorResponse(.conflict, "Wait for running jobs to finish first.") }

    func registerBackupRoutes(on api: RouterGroup<BasicRequestContext>) {
        let services = self.services
        let backup = services.backup
        let restoreError = LockedBox<String?>(nil)

        @Sendable func status() throws -> BackupStatus {
            let s = services.settings
            let enabled = try s.get(.backupEnabled)
            let last = try s.get(.lastBackup)
            let interval = try backup.intervalHours()
            var next: Date?
            if enabled {
                next = last.map { $0.startedAt.addingTimeInterval($0.ok ? TimeInterval(interval) * 3600 : 3600) } ?? Date()
                if let n = next, n < Date() { next = Date() }
            }
            return BackupStatus(rclone: RcloneInfo.current(), enabled: enabled, destination: try backup.destination(),
                                defaultDestination: BackupService.defaultDestination, intervalHours: interval, last: last,
                                activity: backup.current, nextAt: next, local: try backup.localStats(), restoreError: restoreError.value)
        }
        @Sendable func rclone() throws -> Rclone {
            guard let r = Rclone.locate() else { throw HTTPError(.conflict, message: RcloneError.notInstalled.description) }
            return r
        }
        @Sendable func rcloneCall<T: Encodable & Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> Response {
            do { return try json(try await offCooperativePool(work)) } catch let e as RcloneError {
                return errorResponse(.badRequest, e.description)
            } catch let e as BackupError {
                return errorResponse(.conflict, e.description)
            }
        }

        api.get("backup") { _, _ in try json(try await offCooperativePool { try status() }) }

        api.put("backup") { req, ctx in
            let body = try await req.decode(as: BackupPatch.self, context: ctx)
            if let d = body.destination {
                let t = d.trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { return errorResponse(.badRequest, "Choose where to back up to.") }
                if let refused = LocalClient.refusal(forPath: t, req, settings: services.settings) { return refused }
                try services.settings.set(.backupDestination, t == BackupService.defaultDestination ? nil : t)
            }
            if let h = body.intervalHours {
                guard (1...24 * 30).contains(h) else { return errorResponse(.badRequest, "Back up between every hour and every 30 days.") }
                try services.settings.set(.backupIntervalHours, h == BackupService.defaultIntervalHours ? nil : h)
            }
            if let e = body.enabled {
                if e && Rclone.locate() == nil { return errorResponse(.conflict, RcloneError.notInstalled.description) }
                try services.settings.set(.backupEnabled, e)
            }
            return try json(try await offCooperativePool { try status() })
        }

        // Backs up now, in the background (GET /backup shows how it goes).
        api.post("backup/run") { _, _ in
            guard Rclone.locate() != nil else { return errorResponse(.conflict, RcloneError.notInstalled.description) }
            guard backup.current == nil else { return errorResponse(.conflict, BackupError.busy.description) }
            Thread.detachNewThread { _ = try? backup.backup() }
            // let it register, so the answer already shows it running
            for _ in 0..<20 where backup.current == nil { try await Task.sleep(for: .milliseconds(10)) }
            return try json(try await offCooperativePool { try status() })
        }

        // rclone's remotes and their folders, for choosing a destination or a backup to restore.
        api.get("rclone/remotes") { _, _ in
            try await rcloneCall { try rclone().remotes() }
        }
        api.get("rclone/folders") { req, _ in
            guard let path = req.uri.queryParameters.get("path"), !path.isEmpty else { throw HTTPError(.badRequest) }
            // A path without "remote:" is on this Mac's disk.
            if let refused = LocalClient.refusal(forPath: path, req, settings: services.settings) { return refused }
            return try await rcloneCall { Folders(path: path, folders: try rclone().folders(path)) }
        }
        api.post("rclone/folders") { req, ctx in
            let body = try await req.decode(as: PathBody.self, context: ctx)
            if let refused = LocalClient.refusal(forPath: body.path, req, settings: services.settings) { return refused }
            return try await rcloneCall {
                try rclone().makeFolder(body.path)
                return Folders(path: body.path, folders: [])
            }
        }

        // Library folders on rclone remotes: added (then scanned), removed.
        api.post("sources") { req, ctx in
            let body = try await req.decode(as: PathBody.self, context: ctx)
            let path = body.path.trimmingCharacters(in: .whitespaces)
            // a folder on this Mac is added as a library folder (scanned in place, watched), never as a
            // remote one, which would mirror it into the data location
            if Rclone.isLocalPath(path) { return errorResponse(.badRequest, Self.notRemote(path)) }
            guard let r = Rclone.locate() else { return errorResponse(.conflict, RcloneError.notInstalled.description) }
            if try RemoteSources.all(services.settings).contains(where: { $0.path == path }) {
                return errorResponse(.conflict, "\(path) is already a source.")
            }
            let entry: Rclone.Entry?
            do { entry = try await offCooperativePool { try r.stat(path) } } catch let e as RcloneError {
                return errorResponse(.badRequest, e.description)
            }
            guard let entry, entry.IsDir else { return errorResponse(.badRequest, "\(path) isn't a folder rclone can read.") }
            _ = try RemoteSources.add(path: path, services.settings)
            _ = services.jobs.enqueue(.detectChanges)
            return try await settingsResponse()
        }
        // An rclone folder that was moved: point it at its new place, keeping its photos.
        api.put("sources/:id") { req, ctx in
            guard let id = ctx.parameters.get("id", as: Int.self) else { throw HTTPError(.badRequest) }
            let path = try await req.decode(as: PathBody.self, context: ctx).path.trimmingCharacters(in: .whitespaces)
            if Rclone.isLocalPath(path) { return errorResponse(.badRequest, Self.notRemote(path)) }
            if services.jobs.current() != nil { return Self.jobsBusy }
            guard let r = Rclone.locate() else { return errorResponse(.conflict, RcloneError.notInstalled.description) }
            if try RemoteSources.all(services.settings).contains(where: { $0.path == path && $0.id != id }) {
                return errorResponse(.conflict, "\(path) is already a source.")
            }
            do {
                guard let entry = try await offCooperativePool({ try r.stat(path) }), entry.IsDir else {
                    return errorResponse(.badRequest, "\(path) isn't a folder rclone can read.")
                }
                let done: Void? = try await offCooperativePool {
                    try services.jobs.whileNoJobRuns {
                        try SourceRelocation.relocateRemote(id: id, to: path, db: services.db, services.settings) { files in
                            Set(try r.sizes(in: path, files: files).keys)
                        }
                    }
                }
                if done == nil { return Self.jobsBusy }
            } catch let e as RcloneError {
                return errorResponse(.badRequest, e.description)
            } catch let e as SourceRelocation.Failure {
                return errorResponse(.badRequest, e.description)
            }
            _ = services.jobs.enqueue(.detectChanges)
            return try await settingsResponse()
        }
        api.delete("sources/:id") { _, ctx in
            guard let id = ctx.parameters.get("id", as: Int.self) else { throw HTTPError(.badRequest) }
            // A running job (e.g. this source's scan, still fetching) is stopped first.
            if let running = services.jobs.current(), let jobId = running.id {
                services.jobs.cancel(id: jobId)
                let stopped = try await offCooperativePool { () -> Bool in
                    let deadline = Date().addingTimeInterval(120)
                    while services.jobs.current() != nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
                    return services.jobs.current() == nil
                }
                if !stopped { return errorResponse(.conflict, "The running job didn't stop in time; try again in a moment.") }
            }
            guard let purged = try await offCooperativePool({
                try services.jobs.whileNoJobRuns { try RemoteSources.remove(id: id, db: services.db, services.settings, dataDir: services.paths.dataDir) }
            }) else { return Self.jobsBusy }
            services.removeDerivatives(of: purged)
            return try await settingsResponse()
        }

        // More library folders on this Mac: added (then scanned), removed.
        api.post("local-folders") { req, ctx in
            let body = try await req.decode(as: PathBody.self, context: ctx)
            if let refused = LocalClient.refusal(forPath: body.path, req, settings: services.settings) { return refused }
            do { _ = try LocalFolders.add(path: body.path, services.settings, dataDir: services.paths.dataDir) } catch let e as LocalFolderError {
                return errorResponse(.badRequest, e.description)
            }
            _ = services.jobs.enqueue(.detectChanges)
            return try await settingsResponse()
        }
        // A folder that was moved: point it at its new place, keeping its photos.
        api.put("local-folders/:id") { req, ctx in
            guard let id = ctx.parameters.get("id", as: Int.self) else { throw HTTPError(.badRequest) }
            return try await relocateLocal(LocalFolders.rootPrefix + String(id), try await req.decode(as: PathBody.self, context: ctx).path, req)
        }
        api.put("library-folder") { req, ctx in
            try await relocateLocal(Roots.library, try await req.decode(as: PathBody.self, context: ctx).path, req)
        }
        api.delete("local-folders/:id") { _, ctx in
            guard let id = ctx.parameters.get("id", as: Int.self) else { throw HTTPError(.badRequest) }
            guard let purged = try await offCooperativePool({ try services.jobs.whileNoJobRuns { try LocalFolders.remove(id: id, db: services.db, services.settings) } })
            else { return Self.jobsBusy }
            services.removeDerivatives(of: purged)
            return try await settingsResponse()
        }

        api.delete("library-folder") { _, _ in
            guard let purged = try await offCooperativePool({ try services.jobs.whileNoJobRuns { try LocalFolders.removeLibrary(db: services.db, services.settings) } })
            else { return Self.jobsBusy }
            services.removeDerivatives(of: purged)
            return try await settingsResponse()
        }

        // Apple Photos libraries on this Mac: added (then scanned), removed.
        api.post("photos-libraries") { req, ctx in
            let body = try await req.decode(as: PathBody.self, context: ctx)
            if let refused = LocalClient.refusal(forPath: body.path, req, settings: services.settings) { return refused }
            if try PhotosLibraries.all(services.settings).contains(where: { $0.path == URL(fileURLWithPath: body.path).standardizedFileURL.path }) {
                return errorResponse(.conflict, "That Photos library is already a source.")
            }
            do { _ = try PhotosLibraries.add(path: body.path, services.settings, dataDir: services.paths.dataDir) } catch let e as PhotosLibraryError {
                return errorResponse(.badRequest, e.description)
            }
            _ = services.jobs.enqueue(.detectChanges)
            return try await settingsResponse()
        }
        api.delete("photos-libraries/:id") { _, ctx in
            guard let id = ctx.parameters.get("id", as: Int.self) else { throw HTTPError(.badRequest) }
            guard let purged = try await offCooperativePool({ try services.jobs.whileNoJobRuns { try PhotosLibraries.remove(id: id, db: services.db, services.settings) } })
            else { return Self.jobsBusy }
            services.removeDerivatives(of: purged)
            return try await settingsResponse()
        }

        // What a backup holds and whether it can be restored here.
        api.get("backup/inspect") { req, _ in
            guard let location = req.uri.queryParameters.get("location"), !location.isEmpty else { throw HTTPError(.badRequest) }
            if let refused = LocalClient.refusal(forPath: location, req, settings: services.settings) { return refused }
            return try await rcloneCall { try backup.inspect(location) }
        }

        // Restores a backup in the background, then restarts the server with it.
        api.post("backup/restore") { req, ctx in
            let body = try await req.decode(as: RestoreBody.self, context: ctx)
            if let refused = LocalClient.refusal(forPath: body.location, req, settings: services.settings) { return refused }
            if services.dataLocationMissing { return errorResponse(.conflict, "The data location is unavailable.") }
            if services.jobs.current() != nil { return Self.jobsBusy }
            guard backup.current == nil else { return errorResponse(.conflict, BackupError.busy.description) }
            // the checks run first, so a backup that can't be restored is refused right away
            let inspection = try await offCooperativePool { try backup.inspect(body.location) }
            guard inspection.canRestore else {
                return errorResponse(.conflict, inspection.refusal.description)
            }
            let withoutSources = body.withoutSources ?? false
            guard withoutSources || !inspection.sourcesAway else { return errorResponse(.conflict, inspection.awayRefusal.description) }
            restoreError.set(nil)
            Thread.detachNewThread {
                do {
                    _ = try backup.restore(body.location, withoutSources: withoutSources)   // checked above (inspection)
                    services.restartSoon()
                } catch {
                    restoreError.set(String(describing: error))
                }
            }
            for _ in 0..<20 where backup.current == nil { try await Task.sleep(for: .milliseconds(10)) }
            return try json(try await offCooperativePool { try status() })
        }
    }
}
