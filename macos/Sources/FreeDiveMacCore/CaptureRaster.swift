import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum CaptureFailure: Error { case invalidCrop, geometry, raster, encoding }

struct FrameFingerprint: Equatable, Sendable {
    let overview: SHA256.Digest
    let detail: SHA256.Digest?
    let crop: CGRect?
    let visibleElements: [CaptureElement]
}

struct CaptureRaster: Sendable {
    private let windowBounds: CGRect
    private let overview: CGImage
    private let detail: CGImage?
    private let elements: [CaptureElement]
    private let generation: UInt64
    private let masks: [CGRect]
    let fingerprint: FrameFingerprint

    private static func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              width * height <= 40_000_000,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CaptureFailure.raster }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    /// Paint before any resampling and again on the output grid. Only integer
    /// pixel boxes are filled, with the top-left to Quartz flip performed once.
    private static func paint(_ masks: [CGRect], on ctx: CGContext, in region: CGRect) {
        let sx = CGFloat(ctx.width) / region.width, sy = CGFloat(ctx.height) / region.height
        ctx.setShouldAntialias(false)
        for mask in masks where mask.intersects(region) {
            let box = mask.intersection(region)
            let pixels = CGRect(x: (box.minX - region.minX) * sx, y: (region.maxY - box.maxY) * sy,
                                width: box.width * sx, height: box.height * sy)
            ctx.fill(pixels.integral)
        }
    }

    private static func freeze(_ ctx: CGContext) throws -> (image: CGImage, digest: SHA256.Digest) {
        guard let image = ctx.makeImage(), let pixels = ctx.data else { throw CaptureFailure.raster }
        let digest = withExtendedLifetime(ctx) {
            SHA256.hash(data: Data(bytesNoCopy: pixels, count: ctx.bytesPerRow * ctx.height, deallocator: .none))
        }
        return (image, digest)
    }

    func encode() async throws -> PreparedCapture {
        try PreparedCapture(windowBounds: windowBounds, overview: Self.jpeg(overview), detail: detail.map(Self.jpeg),
                            cropBounds: fingerprint.crop, elements: elements, generation: generation, masks: masks)
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CaptureFailure.encoding }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw CaptureFailure.encoding }
        return data as Data
    }

    static func prepare(_ raw: CGImage, scope: CaptureScope, crop: CGRect?,
                        sizing: OverviewSizing) async throws -> CaptureRaster {
        let region = scope.frame
        guard sizing.supports(scope), let size = scope.nativeSize,
              size.width == raw.width, size.height == raw.height else {
            throw CaptureFailure.geometry
        }
        if let crop, !crop.validCaptureRect || !region.contains(crop) {
            throw CaptureFailure.invalidCrop
        }
        let masks = scope.masks.filter { $0.intersects(region) }.map { $0.intersection(region) }
        let elements = scope.elements.filter { element in !masks.contains { $0.intersects(element.bounds) } }
        let native = try bitmap(raw.width, raw.height)
        native.draw(raw, in: CGRect(x: 0, y: 0, width: raw.width, height: raw.height))
        paint(masks, on: native, in: region)
        guard let clean = native.makeImage() else { throw CaptureFailure.raster }
        let overview: CGContext
        switch sizing {
        case .compact:
            let ratio = min(1, 1024 / CGFloat(max(raw.width, raw.height)))
            overview = try bitmap(max(1, Int(CGFloat(raw.width) * ratio)), max(1, Int(CGFloat(raw.height) * ratio)))
        case .logicalPoints:
            overview = try bitmap(Int(region.width), Int(region.height))
        }
        overview.draw(clean, in: CGRect(x: 0, y: 0, width: overview.width, height: overview.height))
        paint(masks, on: overview, in: region)
        let small = try freeze(overview)
        var detail: (image: CGImage, digest: SHA256.Digest)?
        var aligned: CGRect?
        if let crop {
            let sx = CGFloat(raw.width) / region.width, sy = CGFloat(raw.height) / region.height
            let pixels = crop.offsetBy(dx: -region.minX, dy: -region.minY)
                .applying(CGAffineTransform(scaleX: sx, y: sy)).integral
                .intersection(CGRect(x: 0, y: 0, width: raw.width, height: raw.height))
            guard pixels.width <= 2048, pixels.height <= 2048 else { throw CaptureFailure.invalidCrop }
            guard let part = clean.cropping(to: pixels) else { throw CaptureFailure.geometry }
            let actual = pixels.applying(CGAffineTransform(scaleX: 1 / sx, y: 1 / sy))
                .offsetBy(dx: region.minX, dy: region.minY)
            let zoom = try bitmap(part.width, part.height)
            zoom.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
            paint(masks, on: zoom, in: actual)
            detail = try freeze(zoom)
            aligned = actual
        }
        let fingerprint = FrameFingerprint(overview: small.digest, detail: detail?.digest,
                                           crop: aligned, visibleElements: elements)
        return CaptureRaster(windowBounds: region, overview: small.image, detail: detail?.image, elements: elements,
                             generation: scope.generation, masks: masks, fingerprint: fingerprint)
    }
}
