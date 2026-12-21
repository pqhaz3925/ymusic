import simd

/// Builds the four wave colours once per cover on the extraction task.
/// Area controls how much of the original high-saturation palette survives.
nonisolated enum WavePalette {
    private typealias RGB = SIMD3<Float>
    private typealias AB = SIMD2<Float>
    private static func ramp(_ a: Float, _ b: Float, _ x: Float) -> Float {
        guard b > a else { return x >= b ? 1 : 0 }
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }
    // Preserve the angle of the sampled tint as the lightness changes.
    private static func display(_ l: Float, _ ab: AB) -> RGB {
        func linear(_ k: Float) -> RGB {
            let a = ab.x * k
            let b = ab.y * k
            let v = RGB(
                l + 0.3963377774 * a + 0.2158037573 * b, l - 0.1055613458 * a - 0.0638541728 * b,
                l - 0.0894841775 * a - 1.291485548 * b)
            let q = v * v * v
            return RGB(
                simd_dot(q, [4.0767416621, -3.3077115913, 0.2309699292]),
                simd_dot(q, [-1.2684380046, 2.6097574011, -0.3413193965]),
                simd_dot(q, [-0.0041960863, -0.7034186147, 1.707614701]))
        }
        var lower: Float = 0
        var upper: Float = 1
        for _ in 0..<10 {
            let k = (lower + upper) * 0.5
            let c = linear(k)
            if c.min() >= 0 && c.max() <= 1 { lower = k } else { upper = k }
        }
        func gamma(_ v: Float) -> Float { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
        let c = linear(lower)
        return RGB(gamma(c.x), gamma(c.y), gamma(c.z))
    }
    static func colors(_ bytes: [UInt8]) -> [SIMD3<Float>]? {
        let n = bytes.count / 4
        guard n > 0 else { return nil }
        var labs = [SIMD3<Float>]()
        var chroma = [AB]()
        labs.reserveCapacity(n)
        chroma.reserveCapacity(n)
        var rich: Float = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let v = waveOKLab(RGB(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2])) / 255)
            let ab = AB(v.y, v.z)
            labs.append(SIMD3(v.x, v.y, v.z))
            chroma.append(ab)
            rich += ramp(0.045, 0.165, simd_length(ab))
        }
        let amount = ramp(0.032, 0.23, rich / Float(n))
        let vivid =
            amount > 0 ? CoverPalette.dominant(bytes)?.map { simd_clamp($0, RGB.zero, RGB(repeating: 1)) } : nil
        if amount == 1, let vivid { return vivid }
        guard let base = sample(bytes, labs, chroma) else { return vivid ?? CoverPalette.dominant(bytes) }
        guard let vivid else { return base }
        return zip(base, vivid).map {
            let a = waveOKLab($0)
            let b = waveOKLab($1)
            let v = a + (b - a) * amount
            return display(v.x, AB(v.y, v.z))
        }
    }
    private static func sample(_ bytes: [UInt8], _ labs: [SIMD3<Float>], _ chroma: [AB]) -> [RGB]? {
        let n = labs.count
        let byLight = labs.sorted { $0.x < $1.x }
        let lo = byLight[n / 50].x
        let hi = byLight[n - 1 - n / 50].x
        guard hi > 0.065 else { return nil }
        let mid = byLight[n / 2].x
        // Integrate local colour density in OKLab, merging light and dark shades.
        // Nearby pigments share votes. Greys remain part of the light/shadow model.
        var keys = Set<Int>()
        var spots = [(ab: AB, score: Float, mass: Float)]()
        for c in chroma {
            let x = Int((c.x * 50).rounded())
            let y = Int((c.y * 50).rounded())
            guard keys.insert(128 * x + y).inserted else { continue }
            let center = AB(Float(x), Float(y)) / 50
            var sum = AB.zero
            var weight: Float = 0
            for p in chroma {
                let vote = max(0, 1 - simd_distance_squared(center, p) / 0.005)
                sum += p * (vote * vote)
                weight += vote * vote
            }
            let mass = weight / Float(n)
            let ab = sum / weight
            let score = simd_length(ab) * sqrt(mass)
            spots.append((ab, score, mass))
        }
        // Smooth top votes so a small resampling error cannot flip two equal hues.
        func vote(_ score: ((ab: AB, score: Float, mass: Float)) -> Float) -> (ab: AB, score: Float) {
            let scores = spots.map(score)
            let peak = scores.max() ?? 0
            guard peak > 0.00001 else { return (.zero, 0) }
            var sum = AB.zero
            var total: Float = 0
            for (i, p) in spots.enumerated() {
                let w = pow(scores[i] / peak, 8)
                sum += p.ab * w
                total += w
            }
            return (sum / total, peak)
        }
        let main = vote { $0.score * sqrt(sqrt($0.mass)) }
        let a = main.ab
        let second = vote { p in
            let cosine = simd_dot(a, p.ab) / max(0.00001, simd_length(a) * simd_length(p.ab))
            let distinct = 1 - ramp(0.78, 0.998, cosine)
            return p.score * distinct * ramp(0.008, 0.075, simd_length(p.ab))
        }
        let punch = ramp(0.008, 0.050, main.score)
        let weight = ramp(0.001, 0.021, second.score)
        let pigment = a * (1.60 + 0.38 * punch)
        let accent = pigment * (1 - weight) + second.ab * (1.64 * weight)
        var lit = AB.zero
        var dark = AB.zero
        var lightWeight: Float = 0
        var darkWeight: Float = 0
        for (v, c) in zip(labs, chroma) {
            let h = ramp(hi - 0.20, hi, v.x)
            let d = 1 - ramp(lo, lo + 0.20, v.x)
            lit += c * h
            lightWeight += h
            dark += c * d
            darkWeight += d
        }
        lit /= max(1, lightWeight)
        dark /= max(1, darkWeight)
        let shadowL = min(0.22, 0.085 + lo * 0.42)
        let shineL = 0.76 + 0.19 * hi - 0.21 * punch
        let bodyL = 0.425 + 0.19 * mid + 0.135 * punch
        let inkL = 0.28 + 0.13 * mid + 0.16 * punch + 0.075 * weight
        let bright = lit * (1.3 - 0.70 * punch) + pigment * (0.14 + 0.60 * punch)
        // Give the midtones a trace of the artwork’s shaded contours:
        // dark pigments are otherwise lost in the falloff at the periphery.
        var tint = AB.zero
        var total: Float = 0
        for (v, c) in zip(labs, chroma) {
            let w = simd_length_squared(c) * (1 - ramp(mid * 0.63, mid, v.x))
            tint += c * w
            total += w
        }
        let body = pigment + dark * 0.60
        let low = tint / max(total, 0.001 * Float(n))
        let reflected = accent * 0.55 + low * 1.35
        let palette = [
            display(shadowL, dark * 1.35 + pigment * 0.19), display(shineL, bright),
            display(bodyL, body), display(inkL, reflected + lit * 0.10),
        ]
        // Preserve the established metal response where there is no colour to extend.
        let color = ramp(0.003, 0.014, max(main.score, second.score))
        if color < 1, let neutral = CoverPalette.neutral(bytes) {
            return zip(neutral, palette).map { $0 + ($1 - $0) * color }
        }
        return palette
    }
}
