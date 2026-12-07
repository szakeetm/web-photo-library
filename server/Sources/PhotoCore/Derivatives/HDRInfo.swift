import Foundation
import CoreGraphics
import ImageIO

/// Whether a photo is HDR, and how, for the info panel: read from the file each time it is asked for
/// (a header and a small decode), nothing stored.
public struct HDRInfo: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// an SDR image plus a gain map (iPhones, Pixels, Ultra HDR…)
        case gainMap
        /// HDR pixels with the PQ or HLG transfer (HEIF/AVIF from some cameras and phones)
        case pq, hlg
        /// floating-point pixels brighter than SDR white (OpenEXR, float TIFF)
        case extended
    }
    /// nil: an SDR photo
    public var kind: Kind?
    /// The gain maps in the file: "apple" (iPhones' own format), "iso" (ISO 21496-1, read by browsers,
    /// Android and Windows too).
    public var gainMaps: [String] = []
    /// How much brighter than SDR white the photo can be shown on an HDR screen (1 = no brighter).
    public var headroom: Double?
    /// Read from the Mac's preview of the photo, because the original is on a remote source and isn't
    /// on the Mac (previews carry the gain maps, not PQ/HLG pixels).
    public var fromPreview: Bool = false

    /// The HDR of image 0 of `url`; nil when it can't be read.
    public static func read(_ url: URL) -> HDRInfo? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { return nil }
        var info = HDRInfo()
        info.gainMaps = gainMapNames(src)
        info.kind = info.gainMaps.isEmpty ? kind(of: src, extended: true) : .gainMap
        guard let kind = info.kind else { return info }
        // the HDR rendition, small: its declared headroom (or, for floats, its brightest pixel)
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512,
                                     kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR]
        if let hdr = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            let declared = Double(hdr.contentHeadroom)
            let headroom = declared > 1.001 ? declared : kind == .extended ? JPEGConverter.peakLuminance(hdr) : declared
            if headroom > 1.001 { info.headroom = (headroom * 100).rounded() / 100 }
        }
        if kind == .extended && (info.headroom ?? 1) <= 1.05 { return HDRInfo() }  // float pixels, nothing above white
        return info
    }

    static var gainMapTypes: [(CFString, String)] { [(kCGImageAuxiliaryDataTypeHDRGainMap, "apple"), (kCGImageAuxiliaryDataTypeISOGainMap, "iso")] }

    static func gainMapNames(_ src: CGImageSource) -> [String] {
        gainMapTypes.filter { CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, $0.0) != nil }.map(\.1)
    }

    /// The kind of HDR from the file's header alone (no pixels decoded); nil for SDR. Extended-range
    /// floats only with `extended` (whether they go above white takes a decode).
    public static func kind(of src: CGImageSource, extended: Bool = false) -> Kind? {
        if !gainMapNames(src).isEmpty { return .gainMap }
        guard let space = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)?.colorSpace else { return nil }
        if CGColorSpaceUsesITUR_2100TF(space) { return ((space.name as String?) ?? "").contains("HLG") ? .hlg : .pq }
        return extended && CGColorSpaceUsesExtendedRange(space) ? .extended : nil
    }
}
