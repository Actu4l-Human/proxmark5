import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PM5VaultPhoto {
    static let maximumJPEGBytes = 256 * 1024
    static let maximumDimension = 1024
    private static let maximumInputBytes = 24 * 1024 * 1024
    private static let maximumInputDimension = 16_384
    private static let maximumInputPixels = 64_000_000

    enum ImportError: LocalizedError, Equatable {
        case inputTooLarge, unreadableImage, cannotEncode

        var errorDescription: String? {
            switch self {
            case .inputTooLarge: return "Choose a photo up to 24 MiB, 64 megapixels, and 16,384 pixels on each side."
            case .unreadableImage: return "This photo could not be read. Choose a still image."
            case .cannotEncode: return "This photo could not be saved as a small JPEG."
            }
        }
    }

    static func makeJPEG(from url: URL) throws -> Data {
        do {
            return try makeJPEG(from: PM5BoundedFile.read(from: url, maximumBytes: maximumInputBytes))
        } catch PM5StorageError.fileTooLarge(_) {
            throw ImportError.inputTooLarge
        }
    }

    static func makeJPEG(from data: Data) throws -> Data {
        try Task.checkCancellation()
        guard data.count <= maximumInputBytes else { throw ImportError.inputTooLarge }
        guard let source = imageSource(for: data),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true else {
            throw ImportError.unreadableImage
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index < CGImageSourceGetCount(source), let properties = imageProperties(source, at: index),
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0 else { throw ImportError.unreadableImage }
        guard width <= maximumInputDimension, height <= maximumInputDimension,
              width * height <= maximumInputPixels else { throw ImportError.inputTooLarge }

        let options: [String: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways as String: true,
            kCGImageSourceCreateThumbnailWithTransform as String: true,
            kCGImageSourceShouldCacheImmediately as String: true,
            kCGImageSourceThumbnailMaxPixelSize as String: maximumDimension
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              validOutputDimensions(thumbnail) else { throw ImportError.unreadableImage }

        // Render fresh RGB pixels rather than copying the source or its properties.
        // This bakes in orientation and excludes GPS, original thumbnails and profiles.
        for limit in [maximumDimension, maximumDimension / 2, maximumDimension / 4] {
            try Task.checkCancellation()
            guard let pixels = render(thumbnail, limit: limit) else { throw ImportError.cannotEncode }
            for quality in [0.82, 0.65, 0.45, 0.25] {
                if let jpeg = encode(pixels, quality: quality), jpeg.count <= maximumJPEGBytes { return jpeg }
            }
        }
        throw ImportError.cannotEncode
    }

    static func isValidJPEG(_ data: Data) -> Bool {
        guard data.count >= 4, data.count <= maximumJPEGBytes,
              data.prefix(2).elementsEqual([0xFF, 0xD8]), data.suffix(2).elementsEqual([0xFF, 0xD9]),
              let source = imageSource(for: data),
              let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = imageProperties(source),
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              (1...maximumDimension).contains(width), (1...maximumDimension).contains(height) else { return false }
        guard hasOnlyDimensions(source, properties: properties, width: width, height: height) else { return false }
        let options = [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
        return validOutputDimensions(image) && width == image.width && height == image.height
    }

    // ImageIO adds the encoded pixel dimensions to both EXIF and the XMP tag view,
    // even when the encoder is given only freshly rendered pixels.
    private static func hasOnlyDimensions(_ source: CGImageSource, properties: [String: Any],
                                          width: Int, height: Int) -> Bool {
        let privateGroups = [kCGImagePropertyExifAuxDictionary, kCGImagePropertyGPSDictionary,
                             kCGImagePropertyIPTCDictionary, kCGImagePropertyTIFFDictionary,
                             kCGImagePropertyMakerAppleDictionary]
        guard privateGroups.allSatisfy({ properties[$0 as String] == nil }) else { return false }
        let dimensions = [kCGImagePropertyExifPixelXDimension as String: width,
                          kCGImagePropertyExifPixelYDimension as String: height]
        if let raw = properties[kCGImagePropertyExifDictionary as String] {
            guard let fields = raw as? [String: Int],
                  fields.allSatisfy({ dimensions[$0.key] == $0.value }) else { return false }
        }
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let rawTags = CGImageMetadataCopyTags(metadata) else { return true }
        guard let tags = rawTags as? [CGImageMetadataTag] else { return false }
        return tags.allSatisfy { tag in
            guard let namespace = CGImageMetadataTagCopyNamespace(tag),
                  namespace as String == kCGImageMetadataNamespaceExif as String,
                  let name = CGImageMetadataTagCopyName(tag), let expected = dimensions[name as String],
                  CGImageMetadataTagCopyQualifiers(tag) == nil else { return false }
            return CGImageMetadataTagCopyValue(tag) as? String == String(expected)
        }
    }

    private static func imageSource(for data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache as String: false] as CFDictionary)
    }

    private static func imageProperties(_ source: CGImageSource, at index: Int = 0) -> [String: Any]? {
        CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
    }

    private static func validOutputDimensions(_ image: CGImage) -> Bool {
        (1...maximumDimension).contains(image.width) && (1...maximumDimension).contains(image.height)
    }

    private static func render(_ image: CGImage, limit: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        let width = max(1, longest > limit ? image.width * limit / longest : image.width)
        let height = max(1, longest > limit ? image.height * limit / longest : image.height)
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(bounds)
        canvas.interpolationQuality = .high
        canvas.draw(image, in: bounds)
        return canvas.makeImage()
    }

    private static func encode(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        let type = UTType.jpeg.identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality as String: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
