
// Concatenated with CoverPalette.swift by test-wave.sh to exercise its private classifier.
extension CoverPalette {
    static func checkPalettes() {
        func sample(_ runs: [(Int, SIMD3<UInt8>)], hybrid: Bool = false) -> [SIMD3<Float>]? {
            var bytes = [UInt8]()
            for (count, c) in runs {
                for _ in 0..<count { bytes += [c.x, c.y, c.z, 255] }
            }
            precondition(bytes.count == 32 * 32 * 4)
            return hybrid ? WavePalette.colors(bytes) : dominant(bytes)
        }

        let black = SIMD3<UInt8>(repeating: 0)
        let snow = SIMD3<UInt8>(repeating: 108)
        let white = SIMD3<UInt8>(repeating: 255)
        let red = SIMD3<UInt8>(240, 16, 8)
        // The same photo should stay neutral on either side of the majority
        // threshold, even if it has no bright whites or no deep shadows.
        for dark in [0, 460, 512, 513] {
            let colors = sample([(dark, black), (1004 - dark, snow), (20, white)])!
            precondition(colors.count == 4 && colors.allSatisfy {
                $0.min() >= 0 && $0.max() <= 1 && $0.max() - $0.min() < 0.18
            })
            precondition(colors[1].max() - colors[0].max() > 0.6)
        }
        precondition(sample([(660, black), (364, snow)]) != nil)
        precondition(sample([(1024, black)]) == nil)
        let metal = sample([(601, black), (423, white)])!
        precondition(metal[1] == SIMD3<Float>(repeating: 0.98))
        let accent = sample([(920, snow), (104, red)])!
        precondition(accent[0].x - accent[0].y > 0.6)
        // Light portraits can pass the HSV cutoff in two warm buckets
        // without being predominantly warm. Preserve the cooler shadows.
        let portrait = sample([(770, [227, 233, 230]), (138, [42, 49, 50]),
                               (58, [178, 145, 128]), (50, [160, 143, 125]),
                               (8, [185, 120, 134])])!
        precondition(portrait.count == 4 && portrait.allSatisfy {
            $0.min() >= 0 && $0.max() <= 1 && $0.max() - $0.min() < 0.26
        })
        precondition(portrait[0].z > portrait[0].x && portrait[1].min() > 0.90)
        precondition(portrait[3].x > portrait[3].y + 0.1)
        let logo = sample([(1016, white), (8, red)])!
        precondition(logo[0].x - logo[0].y > 0.6)
        // Exercise the Mac blending path, including the zero median of a dark print.
        precondition(sample([(1024, black)], hybrid: true) == nil)
        precondition(sample([(601, black), (423, white)], hybrid: true) == metal)
        let vivid = [(512, red), (512, SIMD3<UInt8>(10, 128, 252))]
        precondition(sample(vivid, hybrid: true) == sample(vivid))
        let concrete = sample([(805, [123, 130, 123]), (160, [40, 45, 54]),
                               (48, [191, 199, 193]), (11, red)], hybrid: true)!
        precondition(concrete[1].min() > 0.75)
        precondition(concrete[2].max() - concrete[2].min() < 0.13)
        for area in stride(from: 0, through: 1024, by: 32) {
            let mixed = sample([(area, red), (1024 - area, snow)], hybrid: true)!
            precondition(mixed.count == 4 && mixed.allSatisfy {
                $0.sum().isFinite && $0.min() >= 0 && $0.max() <= 1
            })
        }
        print("PASS macOS wave palettes: hybrid coverage, pale portraits, small logos, neutral photos, black ink, silver and saturated accents")
    }
}

@main
struct WavePaletteTests {
    static func main() { CoverPalette.checkPalettes() }
}
