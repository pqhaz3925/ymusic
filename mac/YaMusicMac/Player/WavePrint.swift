import CoreGraphics
import Foundation
import ImageIO
import Metal
import QuartzCore

/// Only the Mac visualizer with a central image uses this variant of the wave.
final class WavePrint {
    static func pipeline(device: any MTLDevice, library: any MTLLibrary) -> (any MTLRenderPipelineState)? {
        let d = MTLRenderPipelineDescriptor()
        guard let vertex = library.makeFunction(name: "waveVertex"),
              let fragment = library.makeFunction(name: "printFragment") else { return nil }
        d.vertexFunction = vertex
        d.fragmentFunction = fragment
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: d)
    }

    // Decode once per track. The wave's drawable already contains encoded sRGB.
    nonisolated static let resolution = 600
    nonisolated static func pixels(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let side = resolution
        var rgba = Data(count: side * side * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }
        markBackground(&rgba)
        return rgba
    }

    // The cover is opaque. Reuse its alpha channel for a soft connectivity map.
    // Only large, smooth patches connected to the outside can supply moving paint.
    // Classify once, off the render thread, at about the displayed cover size.
    private nonisolated static func markBackground(_ data: inout Data) {
        let n = resolution / 4
        let count = n * n
        var colors = [SIMD3<Int>](repeating: .zero, count: count)
        var seen = [Bool](repeating: false, count: count)
        var wet = [Float](repeating: 0, count: count)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let b = bytes.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let base = ((i / n) * resolution + i % n) * 16
                var sum = SIMD3<Int>.zero
                var lo = SIMD3<Int>(repeating: 255), hi = SIMD3<Int>.zero
                for y in 0..<4 {
                    for x in 0..<4 {
                        let j = base + (y * resolution + x) * 4
                        let rgb = SIMD3(Int(b[j]), Int(b[j+1]), Int(b[j+2]))
                        sum &+= rgb
                        lo = pointwiseMin(lo, rgb)
                        hi = pointwiseMax(hi, rgb)
                    }
                }
                colors[i] = sum / 16
                // Preserve fine type, small logos and high-frequency detail.
                seen[i] = (hi &- lo).max() > 25
            }
            var queue = [Int]()
            queue.reserveCapacity(count)
            func visit(_ i: Int, _ from: Int, _ seed: Int) {
                guard !seen[i] else { return }
                let delta = colors[i] &- colors[from]
                let drift = colors[i] &- colors[seed]
                let gap = min(9, 3 + colors[from].max() / 14)
                let span = min(35, 10 + colors[seed].max() / 6)
                guard delta.max() <= gap, delta.min() >= -gap,
                      drift.max() <= span, drift.min() >= -span else { return }
                seen[i] = true
                queue.append(i)
            }
            for side in 0..<4 {
                for k in 0..<n {
                    let seed = [k * n, k * n + n - 1, k, count - n + k][side]
                    guard !seen[seed] else { continue }
                    queue.removeAll(keepingCapacity: true)
                    seen[seed] = true
                    queue.append(seed)
                    var head = 0, border = 0
                    while head < queue.count {
                        let i = queue[head]
                        head += 1
                        let x = i % n, y = i / n
                        if x == 0 || y == 0 || x == n - 1 || y == n - 1 { border += 1 }
                        if x > 0 { visit(i - 1, i, seed) }
                        if x + 1 < n { visit(i + 1, i, seed) }
                        if y > 0 { visit(i - n, i, seed) }
                        if y + 1 < n { visit(i + n, i, seed) }
                    }
                    guard border >= 9, queue.count > count / 90 else { continue }
                    let weight = min(1, Float(queue.count - count / 90) / Float(count / 15))
                    // Adjacent dark tones often connect through a whole photograph.
                    // Measure the spread over the entire region before treating
                    // near-black as one ink. Flat graphic backgrounds stay liquid.
                    var protection: Float = 0
                    if queue.count > count / 3 {
                        var sum = SIMD3<Int>.zero, squares = SIMD3<Int>.zero
                        for i in queue {
                            let c = colors[i]
                            sum &+= c
                            squares &+= c &* c
                        }
                        let nPixels = Float(queue.count)
                        let mean = SIMD3<Float>(sum) / nPixels
                        let variance = (SIMD3<Float>(squares) / nPixels - mean * mean).max()
                        let spread = min(1, max(0, (variance - 1) / 8))
                        let area = min(1, 3 * nPixels / Float(count) - 1)
                        let darkness = min(1, max(0, (48 - mean.max()) / 24))
                        protection = darkness * area * spread * spread * (3 - 2 * spread)
                    }
                    if protection == 0 {
                        for i in queue { wet[i] = weight }
                    } else {
                        // Let the moving lip borrow colour at the border, then
                        // taper it away before it can isolate small highlights.
                        for i in queue {
                            let x = i % n, y = i / n
                            let depth = min(x, y, n - 1 - x, n - 1 - y)
                            let t = min(1, Float(depth) / (0.12 * Float(n)))
                            wet[i] = weight * (1 - 0.72 * protection * t * t * (3 - 2 * t))
                        }
                    }
                }
            }

            // Feather towards protected details, without leaking into them.
            let support = wet
            for _ in 0..<6 {
                var next = wet
                for i in 0..<count {
                    let x = i % n
                    let a = x == 0 ? i : i - 1, c = x == n - 1 ? i : i + 1
                    let u = i < n ? i : i - n, v = i + n < count ? i + n : i
                    next[i] = (wet[a] + wet[c] + wet[u] + wet[v] + 2 * wet[i]) / 6
                }
                wet = next
            }
            for y in 0..<resolution {
                for x in 0..<resolution {
                    let i = (y / 4) * n + x / 4
                    let value = support[i] > 0 ? wet[i] : 0
                    b[(y * resolution + x) * 4 + 3] = UInt8(clamping: Int(value * 255))
                }
            }
        }
    }

    @concurrent nonisolated static func load(_ url: URL) async -> Data? {
        guard let (data, _) = try? await URLSession.shared.data(from: url), !Task.isCancelled else { return nil }
        return pixels(data)
    }

    private let texture: any MTLTexture
    private let pipeline: any MTLRenderPipelineState
    private var start: CFTimeInterval?
    private var end: CFTimeInterval?

    init?(device: any MTLDevice, queue: any MTLCommandQueue, pipeline: any MTLRenderPipelineState, pixels: Data, fadeIn: Bool) {
        let side = Self.resolution
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side,
                                                                   height: side, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard pixels.count == side * side * 4, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: side * 4)
        }
        guard let buffer = queue.makeCommandBuffer(),
              let blit = buffer.makeBlitCommandEncoder() else { return nil }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        self.texture = texture
        self.pipeline = pipeline
        if fadeIn { start = CACurrentMediaTime() }
    }

    func fadeOut() -> CFTimeInterval {
        if end == nil { end = CACurrentMediaTime() + 0.16 }
        return max(0, (end ?? 0) - CACurrentMediaTime())
    }

    func bind(_ encoder: any MTLRenderCommandEncoder, bounds: CGSize, size: CGSize,
              reveal: Float, animated: Bool) {
        let now = CACurrentMediaTime()
        if !animated { start = nil }
        let arrival = start.map { min(1, (now - $0) / 0.30) } ?? 1
        let departure = end.map { animated ? max(0, ($0 - now) / 0.16) : 0 } ?? 1
        let t = Float(min(arrival, departure)) * min(1, max(0, (reveal - 0.58) / 0.42))
        let side = min(320, min(bounds.width, bounds.height) * 0.34) * size.width / bounds.width
        var params = SIMD4(Float(side), t * t * (3 - 2 * t), Float(size.width * 0.5), Float(size.height * 0.5))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&params, length: MemoryLayout.size(ofValue: params), index: 1)
        encoder.setFragmentTexture(texture, index: 0)
    }
}
