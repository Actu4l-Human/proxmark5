import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
#if canImport(PM5Wire)
@testable import PM5Wire
#else
@testable import Proxmark5
#endif

final class PM5VaultPhotoTests: XCTestCase {
    func testImportReducesDimensionsAndStripsGPSMetadata() throws {
        let original = try encodedJPEG(width: 1600, height: 800, withGPS: true)
        let originalSource = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let originalProperties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil) as? [String: Any]
        )
        XCTAssertNotNil(originalProperties[kCGImagePropertyGPSDictionary as String])
        XCTAssertFalse(PM5VaultPhoto.isValidJPEG(original))

        let photo = try PM5VaultPhoto.makeJPEG(from: original)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual(image.width, 1024)
        XCTAssertEqual(image.height, 512)
        XCTAssertLessThanOrEqual(photo.count, 256 * 1024)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String])
        XCTAssertTrue(PM5VaultPhoto.isValidJPEG(photo))
    }

    func testRejectsPhotoFileOverInputLimitBeforeDecoding() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 24 * 1024 * 1024 + 1)
        try handle.close()
        XCTAssertThrowsError(try PM5VaultPhoto.makeJPEG(from: file)) {
            XCTAssertEqual($0 as? PM5VaultPhoto.ImportError, .inputTooLarge)
        }
    }

    func testRejectsNonImageData() {
        XCTAssertThrowsError(try PM5VaultPhoto.makeJPEG(from: Data("not an image".utf8))) {
            XCTAssertEqual($0 as? PM5VaultPhoto.ImportError, .unreadableImage)
        }
    }

    func testStoredPhotoCannotBeOversizedOrTruncatedJPEG() throws {
        let original = try encodedJPEG(width: 1025, height: 8)
        XCTAssertFalse(PM5VaultPhoto.isValidJPEG(original))
        let valid = try encodedJPEG(width: 16, height: 16)
        XCTAssertFalse(PM5VaultPhoto.isValidJPEG(Data(valid.prefix(valid.count / 2))))
        let geoTagged = try encodedJPEG(width: 16, height: 16, withGPS: true)
        XCTAssertFalse(PM5VaultPhoto.isValidJPEG(geoTagged))
    }

    func testStoredPhotoAcceptsEncoderDimensionsButRejectsPrivateEXIF() throws {
        let plain = try encodedJPEG(width: 23, height: 10)
        XCTAssertTrue(PM5VaultPhoto.isValidJPEG(plain))
        let annotated = try encodedJPEG(width: 23, height: 10, comment: "Private note")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(annotated as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary as String] as? [String: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifUserComment as String] as? String, "Private note")
        XCTAssertFalse(PM5VaultPhoto.isValidJPEG(annotated))
        XCTAssertTrue(PM5VaultPhoto.isValidJPEG(try PM5VaultPhoto.makeJPEG(from: annotated)))
    }

    func testComplexPhotoFitsOutputByteLimit() throws {
        let original = try encodedJPEG(width: 1024, height: 1024, noisy: true)
        XCTAssertGreaterThan(original.count, 256 * 1024)
        let photo = try PM5VaultPhoto.makeJPEG(from: original)
        XCTAssertLessThanOrEqual(photo.count, 256 * 1024)
        XCTAssertTrue(PM5VaultPhoto.isValidJPEG(photo))
    }

    private func encodedJPEG(width: Int, height: Int, withGPS: Bool = false, noisy: Bool = false,
                             comment: String? = nil) throws -> Data {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if noisy {
            var random: UInt32 = 0xFEDCBA98
            let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
            for index in 0..<(bitmap.bytesPerRow * height) {
                random = random &* 1_664_525 &+ 1_013_904_223
                pixels[index] = UInt8(random >> 24)
            }
        } else {
            bitmap.setFillColor(red: 0.15, green: 0.35, blue: 0.75, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let image = try XCTUnwrap(bitmap.makeImage())
        let bytes = NSMutableData()
        let type = UTType.jpeg.identifier as CFString
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, type, 1, nil))
        var properties: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: 0.96]
        if let comment {
            properties[kCGImagePropertyExifDictionary as String] = [kCGImagePropertyExifUserComment as String: comment]
        }
        if withGPS {
            properties[kCGImagePropertyGPSDictionary as String] = [
                kCGImagePropertyGPSLatitude as String: 37.5, kCGImagePropertyGPSLatitudeRef as String: "N",
                kCGImagePropertyGPSLongitude as String: 122.0, kCGImagePropertyGPSLongitudeRef as String: "W"
            ]
        }
        CGImageDestinationAddImage(output, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return bytes as Data
    }
}
