import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import MorphCore

final class CodeImageInputTests: XCTestCase {
    // MARK: Fixtures

    /// A width × height image in one color, or in random noise that no codec can shrink.
    private func cgImage(width: Int, height: Int, noise: Bool = false, alpha: Bool = false) -> CGImage {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info
        )!
        if noise, let base = ctx.data {
            let bytes = base.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * height)
            var seed: UInt32 = 2_463_534_242
            for i in 0..<(ctx.bytesPerRow * height) {
                seed ^= seed << 13
                seed ^= seed >> 17
                seed ^= seed << 5
                bytes[i] = UInt8(truncatingIfNeeded: seed)
            }
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: alpha ? 0.5 : 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return ctx.makeImage()!
    }

    private func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    // MARK: Normalizing

    func testReencodeAsJPEGAlwaysProducesUprightJPEGWithoutGPS() throws {
        let jpeg = encode(cgImage(width: 640, height: 480), as: .jpeg, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.5, kCGImagePropertyGPSLatitudeRef: "N"]
        ])
        let photo = try CodeImageNormalizer.normalize(jpeg, reencodeAsJPEG: true).data
        XCTAssertEqual(pixelSize(photo)?.width, 480)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertNil(props?[kCGImagePropertyGPSDictionary])
        let png = encode(cgImage(width: 2000, height: 1200, noise: true), as: .png)
        let converted = try CodeImageNormalizer.normalize(png, maxBytes: 1_000_000, reencodeAsJPEG: true).data
        XCTAssertTrue(converted.starts(with: [0xff, 0xd8, 0xff]))
        XCTAssertLessThanOrEqual(converted.base64EncodedString().count + 23, 1_500_000)
        XCTAssertThrowsError(try CodeImageNormalizer.normalize(Data(), reencodeAsJPEG: true))
    }
    func testKeepsASmallPNGByteForByte() throws {
        let png = encode(cgImage(width: 320, height: 200), as: .png)
        let image = try CodeImageNormalizer.normalize(png)
        XCTAssertEqual(image.data, png)
        XCTAssertEqual(image.mimeType, "image/png")
        XCTAssertEqual(image.fileExtension, "png")
        XCTAssertEqual(image.pixelWidth, 320)
        XCTAssertEqual(image.pixelHeight, 200)
    }

    func testKeepsASmallJPEGByteForByte() throws {
        let jpeg = encode(cgImage(width: 640, height: 480), as: .jpeg)
        let image = try CodeImageNormalizer.normalize(jpeg)
        XCTAssertEqual(image.data, jpeg)
        XCTAssertEqual(image.mimeType, "image/jpeg")
        XCTAssertEqual(image.fileExtension, "jpg")
    }

    /// A Mac clipboard often holds only TIFF, which the models do not take.
    func testTurnsTIFFIntoPNG() throws {
        let tiff = encode(cgImage(width: 300, height: 300, alpha: true), as: .tiff)
        let image = try CodeImageNormalizer.normalize(tiff)
        XCTAssertEqual(image.mimeType, "image/png")
        XCTAssertEqual(image.fileExtension, "png")
        XCTAssertEqual(pixelSize(image.data)?.width, 300)
        XCTAssertEqual(UTType(CGImageSourceGetType(CGImageSourceCreateWithData(image.data as CFData, nil)!)! as String), .png)
    }

    /// iPhone photos arrive as HEIC, which the models do not take either.
    func testTurnsAnOpaqueHEICIntoJPEG() throws {
        let heic = encode(cgImage(width: 400, height: 300), as: .heic)
        let image = try CodeImageNormalizer.normalize(heic)
        XCTAssertEqual(image.mimeType, "image/jpeg")
        XCTAssertEqual(image.fileExtension, "jpg")
        XCTAssertEqual(pixelSize(image.data)?.width, 400)
    }

    func testShrinksTheLongEdgeToTheLimitKeepingTheShape() throws {
        let png = encode(cgImage(width: 4000, height: 1000), as: .png)
        let image = try CodeImageNormalizer.normalize(png, maxLongEdge: 2048)
        XCTAssertEqual(image.pixelWidth, 2048)
        XCTAssertEqual(image.pixelHeight, 512)
        XCTAssertEqual(pixelSize(image.data)?.width, 2048)
        XCTAssertEqual(image.mimeType, "image/png")
    }

    func testFallsBackToJPEGWhenPNGStaysOverTheByteLimit() throws {
        let png = encode(cgImage(width: 900, height: 900, noise: true), as: .png)
        XCTAssertGreaterThan(png.count, 1_000_000)
        let image = try CodeImageNormalizer.normalize(png, maxBytes: 1_000_000)
        XCTAssertEqual(image.mimeType, "image/jpeg")
        XCTAssertLessThanOrEqual(image.data.count, 1_000_000)
    }

    /// A photo held sideways by its EXIF orientation is stored upright, since not every model reads the tag.
    func testStoresARotatedPhotoUpright() throws {
        let jpeg = encode(
            cgImage(width: 400, height: 300),
            as: .jpeg,
            properties: [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue]
        )
        let image = try CodeImageNormalizer.normalize(jpeg)
        XCTAssertEqual(image.pixelWidth, 300)
        XCTAssertEqual(image.pixelHeight, 400)
        XCTAssertEqual(pixelSize(image.data)?.width, 300)
    }

    func testRejectsDataThatIsNotAnImage() {
        XCTAssertThrowsError(try CodeImageNormalizer.normalize(Data("not an image".utf8))) { error in
            XCTAssertEqual(error as? CodeImageNormalizer.Failure, .unreadable)
        }
    }

    func testMakesAThumbnailNoLargerThanAsked() throws {
        let png = encode(cgImage(width: 1600, height: 800), as: .png)
        let thumb = try XCTUnwrap(CodeImageNormalizer.thumbnail(png, maxPixelSize: 192))
        XCTAssertEqual(thumb.width, 192)
        XCTAssertEqual(thumb.height, 96)
    }

    // MARK: File names

    func testFileNameTakesTheOutputExtension() {
        XCTAssertEqual(CodeImageNormalizer.fileName(original: "IMG_0001.HEIC", fileExtension: "jpg"), "IMG_0001.jpg")
        XCTAssertEqual(CodeImageNormalizer.fileName(original: "화면 캡처.png", fileExtension: "png"), "화면 캡처.png")
        let date = ISO8601DateFormatter().date(from: "2026-11-30T12:35:01Z")!
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(
            CodeImageNormalizer.fileName(original: nil, fileExtension: "png", date: date, timeZone: utc),
            "image-20261130-123501.png"
        )
        XCTAssertEqual(
            CodeImageNormalizer.fileName(original: "  ", fileExtension: "jpg", date: date, timeZone: utc),
            "image-20261130-123501.jpg"
        )
    }

    // MARK: What a paste or a drop attaches

    func testAttachesImageFilesCopiedInFinderInsteadOfTheirNames() {
        let decision = CodeImagePasteDecision.decide(
            fileURLs: [URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/notes.md"), URL(fileURLWithPath: "/tmp/b.HEIC")],
            hasImageData: true,
            plainText: "a.png\nnotes.md\nb.HEIC"
        )
        XCTAssertEqual(decision, .imageFiles([URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.HEIC")]))
    }

    /// Finder puts a file's icon on the clipboard beside its name; a copied source file still pastes its name.
    func testPastesTheNameOfACopiedFileThatIsNotAnImage() {
        let decision = CodeImagePasteDecision.decide(
            fileURLs: [URL(fileURLWithPath: "/tmp/main.swift")],
            hasImageData: true,
            plainText: "main.swift"
        )
        XCTAssertEqual(decision, .text)
    }

    func testAttachesAScreenshotCopiedToTheClipboard() {
        XCTAssertEqual(CodeImagePasteDecision.decide(fileURLs: [], hasImageData: true, plainText: nil), .imageData)
        XCTAssertEqual(CodeImagePasteDecision.decide(fileURLs: [], hasImageData: true, plainText: "  "), .imageData)
    }

    /// A browser's Copy Image can put the image's address beside it.
    func testAttachesAnImageCopiedWithItsAddress() {
        XCTAssertEqual(
            CodeImagePasteDecision.decide(fileURLs: [], hasImageData: true, plainText: "https://example.com/cat.png"),
            .imageData
        )
    }

    /// Spreadsheet cells and rich text carry a picture of themselves; their text is what the member meant.
    func testPastesTextThatCameWithAPictureOfItself() {
        XCTAssertEqual(
            CodeImagePasteDecision.decide(fileURLs: [], hasImageData: true, plainText: "이름\t점수\n민지\t92"),
            .text
        )
        XCTAssertEqual(CodeImagePasteDecision.decide(fileURLs: [], hasImageData: false, plainText: "hello"), .text)
        XCTAssertEqual(CodeImagePasteDecision.decide(fileURLs: [], hasImageData: false, plainText: nil), .text)
    }
}
