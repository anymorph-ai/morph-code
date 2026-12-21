import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// An image the composer attaches, in a form every coding engine takes: PNG, JPEG, GIF or WebP, upright, at most
/// `CodeImageNormalizer.defaultMaxLongEdge` pixels on its long edge and `defaultMaxBytes` in size.
public struct CodeImagePayload: Sendable, Equatable {
    public let data: Data
    public let mimeType: String
    public let fileExtension: String
    public let pixelWidth: Int
    public let pixelHeight: Int
}

/// Turns whatever image a member pastes, drops or picks into a `CodeImagePayload`.
///
/// Claude takes images up to 5 MB of base64 and scales anything over 1568 px down; GPT reads at most 2048 px; agy
/// sends the bytes inline. So an image keeps its own bytes when it is already a PNG, JPEG, GIF or WebP that is
/// upright, within 2048 px and within 3.75 MB (5 MB once base64-encoded). Anything else (TIFF from the clipboard,
/// HEIC from an iPhone, a 5K screenshot, a photo stored sideways) is redrawn upright within those bounds: as PNG when
/// it came from a lossless source, as JPEG when it was a photo or the PNG stays too large.
public enum CodeImageNormalizer {
    public enum Failure: Error, Equatable, Sendable {
        /// The data is not an image this device can decode.
        case unreadable
        /// No size and quality brought the image under the byte limit.
        case tooLarge
    }

    public static let defaultMaxBytes = 3_750_000
    public static let defaultMaxLongEdge = 2048

    private static let passthrough: [UTType: (mime: String, ext: String)] = [
        .png: ("image/png", "png"),
        .jpeg: ("image/jpeg", "jpg"),
        .gif: ("image/gif", "gif"),
        .webP: ("image/webp", "webp"),
    ]

    /// Photo formats, which are redrawn as JPEG rather than PNG.
    private static let lossySources: Set<UTType> = [.jpeg, .heic, .heif, .webP]

    public static func normalize(
        _ data: Data,
        maxBytes: Int = defaultMaxBytes,
        maxLongEdge: Int = defaultMaxLongEdge,
        reencodeAsJPEG: Bool = false
    ) throws -> CodeImagePayload {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let typeIdentifier = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else {
            throw Failure.unreadable
        }
        let type = UTType(typeIdentifier as String)
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up

        if !reencodeAsJPEG, let type, let kind = passthrough[type], orientation == .up,
           max(width, height) <= maxLongEdge, data.count <= maxBytes {
            return CodeImagePayload(data: data, mimeType: kind.mime, fileExtension: kind.ext, pixelWidth: width, pixelHeight: height)
        }

        var longEdge = min(max(width, height), maxLongEdge)
        let prefersJPEG = reencodeAsJPEG || (type.map(lossySources.contains) ?? false)
        // Each pass shrinks the picture a quarter until it fits; a 2048 px image that still does not fit after the
        // lowest JPEG quality is noise, and noise at 512 px always fits.
        while longEdge >= 256 {
            guard let image = upright(source, maxPixelSize: longEdge) else { throw Failure.unreadable }
            if !prefersJPEG, let png = encode(image, as: .png), png.count <= maxBytes {
                return CodeImagePayload(data: png, mimeType: "image/png", fileExtension: "png", pixelWidth: image.width, pixelHeight: image.height)
            }
            let flat = flattened(image) ?? image
            for quality in [0.85, 0.7, 0.55, 0.4] {
                if let jpeg = encode(flat, as: .jpeg, quality: quality), jpeg.count <= maxBytes {
                    return CodeImagePayload(data: jpeg, mimeType: "image/jpeg", fileExtension: "jpg", pixelWidth: image.width, pixelHeight: image.height)
                }
            }
            longEdge = longEdge * 3 / 4
        }
        throw Failure.tooLarge
    }

    /// A small upright picture of the image for previews, its long edge at most maxPixelSize.
    public static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return upright(source, maxPixelSize: maxPixelSize)
    }

    /// The name an attachment goes by: the original name with the extension of what is sent, or `image-<time>`.
    public static func fileName(
        original: String?,
        fileExtension: String,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let trimmed = original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            let stem = (trimmed as NSString).deletingPathExtension
            return "\(stem.isEmpty ? trimmed : stem).\(fileExtension)"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "image-\(formatter.string(from: date)).\(fileExtension)"
    }

    // MARK: Drawing

    private static func upright(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The image on white, for JPEG, which has no transparency.
    private static func flattened(_ image: CGImage) -> CGImage? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return image
        default:
            break
        }
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// What a paste or a drop onto the composer attaches, from what the pasteboard holds.
///
/// Finder puts copied files on the pasteboard with their names as text and their icons as an image: image files
/// attach, other files paste their names. A screenshot copied to the clipboard, or an image a browser copied with
/// its address, attaches. Spreadsheet cells and rich text come with a picture of themselves: their text pastes.
public enum CodeImagePasteDecision: Equatable, Sendable {
    case imageFiles([URL])
    case imageData
    case text

    public static func decide(fileURLs: [URL], hasImageData: Bool, plainText: String?) -> CodeImagePasteDecision {
        if !fileURLs.isEmpty {
            let images = fileURLs.filter(isImageFile)
            return images.isEmpty ? .text : .imageFiles(images)
        }
        guard hasImageData else { return .text }
        let text = plainText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty || isLoneURL(text) ? .imageData : .text
    }

    public static func isImageFile(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }

    private static func isLoneURL(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace),
              let scheme = URL(string: text)?.scheme?.lowercased() else { return false }
        return ["http", "https", "file", "data"].contains(scheme)
    }
}
