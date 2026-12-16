import Foundation

/// In display fractions, top left origin. The Metal drawable always fills the display.
/// Move the shader's coordinate system instead of resizing a window or stretching a frame.
struct WaveTransition {
    static let fullscreen = CGRect(x: 0, y: 0.15, width: 1, height: 1)
    let home: CGRect
    var start: TimeInterval?
    let duration: TimeInterval
    let from: CGFloat
    let to: CGFloat

    func progress(at time: TimeInterval) -> CGFloat {
        guard let start else { return from }
        let t = min(1, max(0, (time - start) / duration))
        let eased = t * t * (3 - 2 * t)
        return from + (to - from) * eased
    }

    func apply(to u: inout WaveUniforms, at time: TimeInterval) {
        let p = progress(at: time)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
        let full = Self.fullscreen
        let width = mix(home.width, full.width)
        let height = mix(home.height, full.height)
        let aspect = CGFloat(u.view.x / u.view.y)
        u.view.x *= Float(width)
        u.view.y *= Float(height)
        u.framing = SIMD4(Float(mix(home.minY, full.minY) / height),
                          Float(mix(home.minX, full.minX) * aspect / height),
                          Float(1 - p), 0)
    }
}
