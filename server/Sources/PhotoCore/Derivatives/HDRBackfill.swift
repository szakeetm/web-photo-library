import Foundation
import GRDB
import ImageIO

/// Marks the HDR photos indexed before scans looked for HDR (`MediaFlags.hdr`), once: from the original
/// when it is on this Mac, else from the Mac's preview of it (which keeps the gain map), so nothing is
/// fetched from a remote source. A photo with neither is tried again at the next start.
public enum HDRBackfill {
    /// Runs through every photo not checked yet, in batches; returns how many were found HDR.
    @discardableResult
    public static func run(db: AppDatabase, originals: OriginalStore, derivatives: DerivativeStore,
                           batch: Int = 200, isCancelled: @Sendable () -> Bool = { false }) throws -> Int {
        var found = 0
        var tried = Set<String>()  // checked without an answer: not again in this run
        while !isCancelled() {
            let ids = try db.writer.read {
                try String.fetchAll($0, sql: "SELECT id FROM asset WHERE kind = 'photo' AND hdrChecked = 0 ORDER BY id")
            }.filter { !tried.contains($0) }.prefix(batch)
            if ids.isEmpty { break }
            let results = LockedBox([String: Bool]())
            let list = Array(ids)
            parallelFor(list.count, workers: 4) { i in
                let id = list[i]
                guard let hdr = autoreleasepool(invoking: { isHDR(id: id, originals: originals, derivatives: derivatives) }) else { return }
                results.mutate { $0[id] = hdr }
            }
            let answers = results.value
            tried.formUnion(list)
            try db.writer.write { d in
                for (id, hdr) in answers {
                    try d.execute(sql: "UPDATE asset SET hdrChecked = 1, mediaFlags = mediaFlags | ? WHERE id = ? AND hdrChecked = 0",
                                  arguments: [hdr ? MediaFlags.hdr : 0, id])
                    if hdr && d.changesCount > 0 { try ChangeLog.record(d, entity: "asset", id: id, op: "upsert") }
                }
            }
            found += answers.values.filter { $0 }.count
        }
        return found
    }

    /// nil when neither the original nor a preview is on this Mac.
    static func isHDR(id: String, originals: OriginalStore, derivatives: DerivativeStore) -> Bool? {
        var url: URL?
        if (try? originals.pendingFetch(id: id)) ?? nil == nil, let u = try? originals.original(id: id) { url = u }
        if url == nil {
            url = ImageFormat.allCases.lazy.filter { derivatives.exists(id: id, kind: .preview, format: $0) }
                .map { derivatives.url(id: id, kind: .preview, format: $0) }.first
        }
        guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { return nil }
        return HDRInfo.kind(of: src) != nil
    }
}
