import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import IOSurface

/// GPU-shareable frame buffers. Each emulator frame is written once, RGBA → BGRA, straight
/// into an IOSurface that Core Animation shows as a texture without copying it again.
/// Surfaces rotate so a frame still on screen (or waiting to be shown) is never overwritten.
final class FrameSurfaces {
    private var pool: [IOSurface] = []
    private var last: IOSurface?
    private let lock = NSLock()
    private static let maxSurfaces = 4
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!.copyPropertyList()

    /// Copies one RGBA8888 frame (`rowBytes` per source row) into a free surface.
    /// Returns nil when every surface is busy; the frame is dropped and the next one comes soon.
    func write(rgba: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int) -> IOSurface? {
        guard let s = take(width: width, height: height) else { return nil }
        s.lock(options: [], seed: nil)
        defer { s.unlock(options: [], seed: nil) }
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: rgba), height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: rowBytes)
        var dst = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: s.bytesPerRow)
        // R G B A → B G R A, alpha forced opaque (the guest leaves it undefined: RGBX).
        // Single-threaded: ~0.6 ms a frame; tiling wakes dozens of workers per frame and
        // costs several times more CPU than the copy itself.
        let map: [UInt8] = [2, 1, 0, 3]
        let opaque: [Pixel_8] = [0, 0, 0, 255]
        vImagePermuteChannelsWithMaskedInsert_ARGB8888(&src, &dst, map, 0x1, opaque, vImage_Flags(kvImageDoNotTile))
        return s
    }

    private func take(width: Int, height: Int) -> IOSurface? {
        lock.lock(); defer { lock.unlock() }
        pool.removeAll { $0.width != width || $0.height != height }  // rotated or resized
        // Not the newest one (it may still be queued for the main thread), not one CA is showing.
        if let s = pool.first(where: { $0 !== last && !$0.isInUse }) {
            last = s
            return s
        }
        guard pool.count < Self.maxSurfaces, let s = Self.make(width: width, height: height) else { return nil }
        pool.append(s)
        last = s
        return s
    }

    private static func make(width: Int, height: Int) -> IOSurface? {
        let s = IOSurface(properties: [
            .width: width, .height: height,
            .bytesPerElement: 4,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ])
        if let s, let colorSpace { IOSurfaceSetValue(s, kIOSurfaceColorSpace, colorSpace) }
        return s
    }
}

extension IOSurface {
    /// A CPU copy of the frame, for the Devices preview and `--snap`.
    func makeImage() -> CGImage? {
        lock(options: .readOnly, seed: nil)
        defer { unlock(options: .readOnly, seed: nil) }
        let data = Data(bytes: baseAddress, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
