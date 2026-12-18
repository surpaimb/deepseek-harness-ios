import CoreGraphics

/// Offline geometry composed in the order the user applies each change, followed by an optional crop.
public struct DSHWorkspaceImageTransform: Sendable, Equatable {
    public enum Adjustment: Sendable {
        case rotateLeft, rotateRight, flipHorizontal, flipVertical
    }

    private var turns = 0
    private var mirrored = false
    public private(set) var crop: Crop?

    public init() {}

    public var isIdentity: Bool { turns == 0 && !mirrored && crop == nil }

    /// Replaces the crop in the post-rotation, post-mirror image coordinates.
    public func cropped(to region: Crop?) -> Self {
        var result = self
        result.crop = region == Crop.fullImage ? nil : region
        return result
    }

    public func applying(_ adjustment: Adjustment) -> Self {
        var result = self
        // The representation rotates the source, then mirrors its rendered result.
        switch adjustment {
        case .rotateLeft:
            result.turns = (turns + (mirrored ? 1 : 3)) % 4
        case .rotateRight:
            result.turns = (turns + (mirrored ? 3 : 1)) % 4
        case .flipHorizontal:
            result.mirrored.toggle()
        case .flipVertical:
            result.turns = (turns + 2) % 4
            result.mirrored.toggle()
        }
        result.crop = crop?.applying(adjustment)
        return result
    }

    func render(_ image: CGImage) throws -> CGImage {
        let oriented = try renderOrientation(image)
        return try crop?.extract(from: oriented) ?? oriented
    }

    private func renderOrientation(_ image: CGImage) throws -> CGImage {
        guard turns != 0 || mirrored else { return image }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let swapsAxes = turns % 2 != 0
        let outputWidth = swapsAxes ? image.height : image.width
        let outputHeight = swapsAxes ? image.width : image.height
        let rotation: CGAffineTransform = switch turns {
        case 1: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 3: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        default: .identity
        }
        let reflection = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: CGFloat(outputWidth), ty: 0)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        func canvas(in space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: outputWidth, height: outputHeight, bitsPerComponent: 8,
                      bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo)
        }
        guard let context = colorSpace.flatMap(canvas) ?? canvas(in: CGColorSpaceCreateDeviceRGB()) else {
            throw DSHWorkspaceImageGalleryError.invalidImage
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.concatenate(mirrored ? rotation.concatenating(reflection) : rotation)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let transformed = context.makeImage() else { throw DSHWorkspaceImageGalleryError.invalidImage }
        return transformed
    }
}

extension DSHWorkspaceImageTransform {
    /// A nonempty rectangle measured in unit fractions from the upper-left of the displayed image.
    public struct Crop: Sendable, Equatable {
        // A fixed grid makes successive rotations and flips reversible without accumulating rounding error.
        private static let scale = 10_000
        private let x0, y0, x1, y1: Int

        public static let fullImage = Self(0, 0, scale, scale)
        public var left: Double { Double(x0) / Double(Self.scale) }
        public var top: Double { Double(y0) / Double(Self.scale) }
        public var right: Double { Double(x1) / Double(Self.scale) }
        public var bottom: Double { Double(y1) / Double(Self.scale) }

        public init?(left: Double, top: Double, right: Double, bottom: Double) {
            guard [left, top, right, bottom].allSatisfy({ (0...1).contains($0) }) else { return nil }
            func units(_ fraction: Double) -> Int { Int((fraction * Double(Self.scale)).rounded()) }
            let (x0, y0, x1, y1) = (units(left), units(top), units(right), units(bottom))
            guard x0 < x1, y0 < y1 else { return nil }
            self.init(x0, y0, x1, y1)
        }

        private init(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) {
            (self.x0, self.y0, self.x1, self.y1) = (x0, y0, x1, y1)
        }

        fileprivate func applying(_ adjustment: Adjustment) -> Self {
            let max = Self.scale
            return switch adjustment {
            case .rotateLeft: .init(y0, max - x1, y1, max - x0)
            case .rotateRight: .init(max - y1, x0, max - y0, x1)
            case .flipHorizontal: .init(max - x1, y0, max - x0, y1)
            case .flipVertical: .init(x0, max - y1, x1, max - y0)
            }
        }

        func extract(from image: CGImage) throws -> CGImage {
            let left = x0 * image.width / Self.scale
            let top = y0 * image.height / Self.scale
            let right = (x1 * image.width + Self.scale - 1) / Self.scale
            let bottom = (y1 * image.height + Self.scale - 1) / Self.scale
            let bounds = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            guard let output = image.cropping(to: bounds) else { throw DSHWorkspaceImageGalleryError.invalidImage }
            return output
        }
    }
}
