import ImageIO
import SwiftUI

/// Extracts a 4-color wave palette from cover art.
///
/// The cover is downscaled to 32×32, pixels are bucketed by hue (12 buckets) weighted by
/// saturation × brightness (greys and near-blacks are ignored), and the 4 heaviest buckets
/// become the palette. Colors are saturation-boosted and brightness-clamped so they glow on
/// black yet keep contrast for white text. On macOS the wave blends this palette with the
/// measured light, shadow and pigment tones of the cover. Results are cached per URL.
enum CoverPalette {
    private static var cache: [URL: [Color]] = [:]

    /// `nil` when the image can't be loaded or has no usable palette.
    static func colors(for url: URL) async -> [Color]? {
        if let hit = cache[url] { return hit }
        guard let rgb = await extract(url), !rgb.isEmpty else { return nil }
        let colors = rgb.map { Color(.sRGB, red: Double($0.x), green: Double($0.y), blue: Double($0.z)) }
        cache[url] = colors
        return colors
    }

    // MARK: - Off-main work

    @concurrent
    private nonisolated static func extract(_ url: URL) async -> [SIMD3<Float>]? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let pixels = downscale(cg, side: 32) else { return nil }
        #if os(macOS)
        return WavePalette.colors(pixels)
        #else
        return dominant(pixels)
        #endif
    }

    /// RGBA8 pixels of `image` drawn into a `side`×`side` bitmap.
    private nonisolated static func downscale(_ image: CGImage, side: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: side * side * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? buf : nil
    }

    #if os(macOS)
    nonisolated static func neutral(_ pixels: [UInt8]) -> [SIMD3<Float>]? {
        silver(pixels) ?? graphite(pixels)
    }

    // Keep dark prints with sparse metal highlights out of the hue wheel.
    // Read the tint from the actual light strokes. Pure black has no such
    // strokes and retains the normal wave palette, as do saturated covers.
    private nonisolated static func silver(_ px: [UInt8]) -> [SIMD3<Float>]? {
        let n = px.count / 4
        var dark = 0, vivid = 0, bright = 0
        var tint = SIMD3<Float>.zero
        var shadows = SIMD3<Float>.zero
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = SIMD3(Float(px[i]), Float(px[i+1]), Float(px[i+2])) / 255
            let peak = c.max()
            let color = peak - c.min()
            if color > 0.21 { vivid += 1 }
            if peak < 0.24 && color < 0.11 {
                dark += 1
                shadows += c
            } else if peak > 0.55 && color < 0.25 {
                bright += 1
            }
            if peak > 0.26 && color < 0.34 { tint += c }
        }
        guard dark > n / 2, bright > n / 100, vivid < n / 28, tint.max() > 0 else { return nil }
        let base = shadows / Float(dark)
        let silver = tint / tint.max()
        let steel = silver * silver * silver * silver * silver
        return [base * 0.52, silver * silver * 0.98, steel * 0.64, base * 0.42 + steel * 0.17]
    }

    // When no hue survives, use the photograph's tonal range even if snow,
    // sky or paper occupies most of the image. Ignore isolated hot pixels.
    private nonisolated static func graphite(_ px: [UInt8]) -> [SIMD3<Float>]? {
        var levels: [UInt8] = []
        levels.reserveCapacity(px.count / 4)
        var chroma = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = SIMD3(px[i], px[i+1], px[i+2])
            levels.append(c.max())
            chroma += Int(c.max() - c.min())
        }
        guard !levels.isEmpty, chroma < levels.count * 12 else { return nil }
        levels.sort()
        let trim = levels.count / 100
        let low = Float(levels[trim]) / 255
        let high = Float(levels[levels.count - 1 - trim]) / 255
        guard high > 0.05 else { return nil } // Featureless black keeps the default wave.
        let mid = Float(levels[levels.count / 2]) / 255
        let black = min(0.10, low * 0.50)
        let highlight = min(0.99, 0.76 + 0.23 * high)
        let slate = 0.36 + 0.28 * mid + 0.12 * (high - low)
        return [SIMD3(repeating: black), SIMD3(0.89, 0.94, 1.0) * highlight,
                SIMD3(0.77, 0.85, 1.0) * slate, SIMD3(0.73, 0.81, 1.0) * (0.13 + 0.13 * mid)]
    }

    // A light photograph may have enough colour for several hue buckets
    // even when nearly all the print is neutral. Keep the highlights and
    // shadows, and let the small coloured details tint a single fold.
    private nonisolated static func pearl(_ px: [UInt8]) -> [SIMD3<Float>]? {
        let n = px.count / 4
        var lights = 0, vivid = 0, strong = 0
        var paper = SIMD3<Float>.zero, shade = SIMD3<Float>.zero, color = SIMD3<Float>.zero
        var shadeWeight: Float = 0, colorWeight: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = SIMD3(Float(px[i]), Float(px[i+1]), Float(px[i+2])) / 255
            let peak = c.max()
            let chroma = peak - c.min()
            // Preserve a small but distinct ink, such as a red logo on white.
            if chroma > 0.30 { strong += 1 }
            if chroma > 0.21 { vivid += 1 }
            if strong > n / 512 || vivid > n / 32 { return nil }
            if peak > 0.6 && chroma < 0.14 {
                lights += 1
                paper += c
            }
            let dark = max(0, 0.50 - peak)
            shade += c * dark
            shadeWeight += dark
            let accent = max(0, chroma - 0.19)
            color += c * (accent * accent)
            colorWeight += accent * accent
        }
        guard lights > n / 2 else { return nil }
        let light = paper * (0.98 / paper.max())
        let shadow = shadeWeight > 0 ? shade / shadeWeight : light * 0.20
        let steel = shadow / max(0.10, shadow.max())
        let tint = colorWeight > 0.01 ? color / colorWeight : paper / Float(lights)
        return [shadow * 0.42, light, steel * 0.48 + light * 0.14, tint * 0.78 + light * 0.10]
    }

    // One ink on neutral paper: sample the light stock and the dark pigment
    // instead of completing the palette with three unrelated hue rotations.
    private nonisolated static func duotone(_ px: [UInt8], ink: SIMD3<Float>) -> [SIMD3<Float>] {
        var paper = SIMD3<Float>.zero, weight: Float = 0
        var shade = SIMD3<Float>.zero, count: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = SIMD3(Float(px[i]), Float(px[i+1]), Float(px[i+2])) / 255
            let peak = c.max()
            if peak < 0.34 {
                shade += c
                count += 1
            } else if peak - c.min() < 0.16 {
                paper += c * peak
                weight += peak
            }
        }
        let shadow = count > 0 ? shade / count : ink * 0.24
        let light = weight > 1 ? paper / weight : ink * 0.52 + SIMD3<Float>(repeating: 0.46)
        let pearl = light * (0.90 / max(0.35,light.max()))
        let saturated = ink * (0.98 / ink.max())
        return [saturated, pearl, shadow * 0.66, saturated * 0.62 + light * 0.32]
    }
    #endif

    nonisolated static func dominant(_ px: [UInt8]) -> [SIMD3<Float>]? {
        #if os(macOS)
        if let metal = silver(px) { return metal }
        #endif
        let bucketCount = 12
        var weight = [Float](repeating: 0, count: bucketCount)
        var sum = [SIMD3<Float>](repeating: .zero, count: bucketCount)

        for i in stride(from: 0, to: px.count, by: 4) {
            let c = SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2])) / 255
            let (h, s, v) = hsv(c)
            guard s > 0.18, v > 0.15 else { continue }        // skip greys and shadows
            let w = s * v * s                                  // favour vivid pixels
            let b = min(Int(h * Float(bucketCount)), bucketCount - 1)
            weight[b] += w
            sum[b] += c * w
        }

        let ranked = weight.indices.filter { weight[$0] > 0.5 }.sorted { weight[$0] > weight[$1] }
        guard !ranked.isEmpty else {
            #if os(macOS)
            return graphite(px)
            #else
            return nil
            #endif
        }

        #if os(macOS)
        if let soft = pearl(px) { return soft }
        #endif
        var out = ranked.prefix(4).map { tune(sum[$0] / weight[$0]) }
        #if os(macOS)
        if out.count == 1 { return duotone(px, ink: out[0]) }
        #endif
        // Fewer than 4 hues: fill with hue-shifted variants of the dominant one.
        let base = hsv(out[0])
        // Wider hue spread than before so a one-hue cover still yields a multi-colour cloud.
        var shift: Float = 0.14
        while out.count < 4 {
            out.append(rgb(h: (base.h + shift).truncatingRemainder(dividingBy: 1), s: base.s, v: max(0.5, base.v - 0.15)))
            shift = -shift * 1.6
        }
        return out
    }

    /// Boost saturation, clamp brightness to a range that blooms but keeps white text readable.
    private nonisolated static func tune(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let (h, s, v) = hsv(c)
        // Floor saturation high so muted covers still give a vivid, Yandex-like glow.
        return rgb(h: h, s: min(1, max(0.82, s * 1.6)), v: min(0.98, max(0.78, v * 1.3)))
    }

    private nonisolated static func hsv(_ c: SIMD3<Float>) -> (h: Float, s: Float, v: Float) {
        let mx = c.max(), mn = c.min(), d = mx - mn
        var h: Float = 0
        if d > 1e-5 {
            if mx == c.x { h = (c.y - c.z) / d }
            else if mx == c.y { h = 2 + (c.z - c.x) / d }
            else { h = 4 + (c.x - c.y) / d }
            h = (h / 6).truncatingRemainder(dividingBy: 1)
            if h < 0 { h += 1 }
        }
        return (h, mx > 0 ? d / mx : 0, mx)
    }

    private nonisolated static func rgb(h: Float, s: Float, v: Float) -> SIMD3<Float> {
        let i = Int(h * 6) % 6, f = h * 6 - Float(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: return [v, t, p]
        case 1: return [q, v, p]
        case 2: return [p, v, t]
        case 3: return [p, q, v]
        case 4: return [t, p, v]
        default: return [v, p, q]
        }
    }
}
