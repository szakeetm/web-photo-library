import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Photos saved as JPEG for devices and apps that don't read HEIC (Windows, older software), made on
/// demand and not kept.
///
/// The photo's own pixels are re-encoded and nothing else changes: its metadata (EXIF, GPS, Apple's
/// maker note with the Live Photo identifier), its orientation tag and its HDR. An HDR photo stays HDR:
///
/// - a gain-map photo (iPhones, Pixels, Ultra HDR…) keeps its gain maps as they are (JPEG holds Apple's
///   and ISO 21496-1 maps just like HEIC). One with only Apple's map (iPhones before iOS 18) also gets
///   an ISO map made from its two renditions, which browsers and other systems read;
/// - an HDR photo without a gain map (PQ or HLG, e.g. HEIF from some cameras) becomes an SDR image with
///   an ISO gain map, the only way a JPEG holds HDR.
public enum JPEGConverter {
    /// Photos that are converted: every still format but JPEG itself, GIF and HEIF sequences (whose
    /// animation would be lost). An animated PNG or WebP is only recognised when converting (`.animated`).
    public static func converts(type: String) -> Bool {
        guard let t = UTType(type), t.conforms(to: .image) else { return false }
        return !t.conforms(to: .jpeg) && !t.conforms(to: .gif) && !t.conforms(to: .heics)
    }

    public enum Failure: Error, CustomStringConvertible {
        case unreadable, encode, animated
        public var description: String {
            switch self {
            case .unreadable: "This photo can't be read."
            case .encode: "Converting to JPEG failed."
            case .animated: "This image is animated: as a JPEG it would be a single frame."
            }
        }
    }

    /// Writes `source` as a JPEG to `target`, with `date` (and its time zone) written in when given.
    public static func convert(source: URL, to target: URL, date: (Date, Int?)? = nil) throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { throw Failure.unreadable }
        if isAnimated(src) { throw Failure.animated }
        var props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        if let date { MetadataRewriter.dateProperties(date.0, tzOffset: date.1, into: &props) }
        props[kCGImageDestinationLossyCompressionQuality] = 0.92

        let maps: [(CFString, CFDictionary)] = GainMap.types.compactMap { type in
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, type).map { (type, $0) }
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.encode
        }
        if !maps.isEmpty {
            CGImageDestinationAddImageFromSource(dest, src, 0, props as CFDictionary)
            for (type, info) in maps { CGImageDestinationAddAuxiliaryDataInfo(dest, type, info) }
            if !maps.contains(where: { $0.0 == kCGImageAuxiliaryDataTypeISOGainMap }), let iso = isoGainMap(src) {
                CGImageDestinationAddAuxiliaryDataInfo(dest, iso.type, iso.info as CFDictionary)
            }
        } else if let hdr = hdrWithoutGainMap(src) {
            props[kCGImageDestinationEncodeRequest] = kCGImageDestinationEncodeToISOGainmap
            CGImageDestinationAddImage(dest, hdr, props as CFDictionary)
        } else if let rgb = rgbFromCMYK(src) {
            // a CMYK JPEG shows wrong colours in much of the software a JPEG is made for
            props.removeValue(forKey: kCGImagePropertyColorModel)
            props.removeValue(forKey: kCGImagePropertyProfileName)
            CGImageDestinationAddImage(dest, rgb, props as CFDictionary)
        } else {
            CGImageDestinationAddImageFromSource(dest, src, 0, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: target)
            throw Failure.encode
        }
    }

    /// An ISO gain map for a photo that has only Apple's: measured from its SDR and HDR renditions (as
    /// stored, without orientation: the map goes with the stored pixels), at most 2048 px like every
    /// measured map (the map is low resolution anyway). Nil when it can't be made.
    static func isoGainMap(_ src: CGImageSource) -> GainMap? {
        let opts: (Bool) -> CFDictionary = { hdr in
            var o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: false,
                                      kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceShouldCacheImmediately: true]
            if hdr { o[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR }
            return o as CFDictionary
        }
        guard let sdr = CGImageSourceCreateThumbnailAtIndex(src, 0, opts(false)),
              let hdr = CGImageSourceCreateThumbnailAtIndex(src, 0, opts(true)), hdr.contentHeadroom > 1.05,
              let derived = try? HDRMetadata.derived(sdr: sdr, hdr: hdr) else { return nil }
        return derived.gainMaps.first { $0.type == kCGImageAuxiliaryDataTypeISOGainMap }
    }

    /// The photo decoded in HDR when it is an HDR image with no gain map (PQ or HLG, or extended-range
    /// floats such as OpenEXR and float TIFF), else nil.
    static func hdrWithoutGainMap(_ src: CGImageSource) -> CGImage? {
        guard let plain = CGImageSourceCreateImageAtIndex(src, 0, nil), let space = plain.colorSpace,
              CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space) else { return nil }
        guard let hdr = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary)
        else { return nil }
        if hdr.contentHeadroom > 1.05 { return hdr }
        // extended-range files often declare no headroom: the encoder needs one to make a gain map
        let peak = peakLuminance(hdr)
        return peak > 1.05 ? CGImageCreateCopyWithContentHeadroom(Float(peak), hdr) : nil
    }

    /// The brightest pixel of `image` relative to SDR white (measured on a small rendition).
    static func peakLuminance(_ image: CGImage) -> Double {
        let ci = CIImage(cgImage: image)
        let s = min(1, 256 / max(ci.extent.width, ci.extent.height, 1))
        let small = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let w = max(1, Int(small.extent.width)), h = max(1, Int(small.extent.height))
        var px = [Float](repeating: 0, count: w * h * 4)
        CIContext(options: [.cacheIntermediates: false]).render(
            small, toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)
        var peak: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) { peak = max(peak, px[i], px[i + 1], px[i + 2]) }
        return Double(peak)
    }

    /// A CMYK photo as 8-bit sRGB (stored orientation kept), else nil.
    static func rgbFromCMYK(_ src: CGImageSource) -> CGImage? {
        guard let image = CGImageSourceCreateImageAtIndex(src, 0, nil), image.colorSpace?.model == .cmyk,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    /// An animated PNG or WebP (several frames with animation timing).
    static func isAnimated(_ src: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(src) > 1 else { return false }
        let props = CGImageSourceCopyProperties(src, nil) as? [CFString: Any] ?? [:]
        return props[kCGImagePropertyPNGDictionary] != nil || props[kCGImagePropertyWebPDictionary] != nil
            || props[kCGImagePropertyHEICSDictionary] != nil || props[kCGImagePropertyGIFDictionary] != nil
    }
}
