import UIKit

/// Creates a square JPEG that fits safely inside GitHub's workflow-dispatch payload limit.
enum IconCompressor {
    static let maximumJPEGBytes = 42_000

    static func makePayload(from source: UIImage) throws -> String {
        let dimensions = [512, 448, 384, 320, 288, 256, 224, 192, 160, 128]
        let qualities: [CGFloat] = [0.72, 0.60, 0.48, 0.36, 0.26, 0.18]

        for dimension in dimensions {
            let rendered = renderSquare(source, dimension: dimension)
            for quality in qualities {
                guard let jpeg = rendered.jpegData(compressionQuality: quality) else { continue }
                if jpeg.count <= maximumJPEGBytes {
                    let encoded = jpeg.base64EncodedString()
                    // Leave headroom for the JSON envelope and the other workflow inputs.
                    guard encoded.utf8.count <= 56_000 else { continue }
                    return encoded
                }
            }
        }
        throw BuilderError.imageTooLarge
    }

    private static func renderSquare(_ image: UIImage, dimension: Int) -> UIImage {
        let size = CGSize(width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        return renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let imageSize = image.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }
            let scale = max(size.width / imageSize.width, size.height / imageSize.height)
            let drawSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
            let drawRect = CGRect(
                x: (size.width - drawSize.width) / 2,
                y: (size.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            image.draw(in: drawRect)
        }
    }
}
