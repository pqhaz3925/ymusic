// Render the actual Mac shader offscreen, without an account or an audio stream.
//   swift scripts/preview-backdrop.swift --suspension /tmp/suspension.png
//   swift scripts/preview-backdrop.swift --suspension --raw | ffmpeg -f rawvideo -pixel_format rgba \
//     -video_size 1100x440 -framerate 30 -i - -c:v libx264 -pix_fmt yuv420p /tmp/suspension.mp4
// Omit --suspension to render the original Resonance variant.
import AppKit
import Metal

struct Uniforms {
    var viewport: SIMD4<Float>
    var audio = SIMD4<Float>.zero
    var accents = SIMD4<Float>.zero
    var cool = SIMD4<Float>(0.22, 0.38, 1, 0)
    var warm = SIMD4<Float>(1, 0.42, 0.20, 0)
}

let width = 1100, height = 440
let suspension = CommandLine.arguments.contains("--suspension")
let name = suspension ? "Suspension" : "Resonance"
let prefix = name.lowercased()
let device = MTLCreateSystemDefaultDevice()!
let source = try String(contentsOfFile: "mac/YaMusicMac/Resources/\(name).metal", encoding: .utf8)
let library = try device.makeLibrary(source: source, options: nil)
let descriptor = MTLRenderPipelineDescriptor()
descriptor.vertexFunction = library.makeFunction(name: "\(prefix)Vertex")
descriptor.fragmentFunction = library.makeFunction(name: "\(prefix)Fragment")
descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
var particles: (any MTLRenderPipelineState)?
if suspension {
    descriptor.vertexFunction = library.makeFunction(name: "suspensionParticleVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "suspensionParticleFragment")
    let attachment = descriptor.colorAttachments[0]!
    attachment.isBlendingEnabled = true
    attachment.sourceRGBBlendFactor = .one
    attachment.destinationRGBBlendFactor = .one
    attachment.sourceAlphaBlendFactor = .zero
    attachment.destinationAlphaBlendFactor = .one
    particles = try device.makeRenderPipelineState(descriptor: descriptor)
}
let queue = device.makeCommandQueue()!
let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
textureDescriptor.usage = [.renderTarget]
textureDescriptor.storageMode = .shared
let texture = device.makeTexture(descriptor: textureDescriptor)!
let pass = MTLRenderPassDescriptor()
pass.colorAttachments[0].texture = texture
pass.colorAttachments[0].loadAction = .clear
pass.colorAttachments[0].storeAction = .store
let raw = CommandLine.arguments.contains("--raw")
let count = raw ? 480 : 1
var pixels = [UInt8](repeating: 0, count: width * height * 4)

for frame in 0..<count {
    autoreleasepool {
        var uniforms = Uniforms(viewport: SIMD4(Float(width), Float(height), Float(frame) / 30 + 4, 0))
        if suspension {
            uniforms.cool = SIMD4(0.22, 0.88, 0.70, 0)
            uniforms.warm = SIMD4(0.62, 0.40, 1.0, 0)
        }
        let command = queue.makeCommandBuffer()!
        let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        if let particles {
            encoder.setRenderPipelineState(particles)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: 40_960)
        }
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed, "Metal render failed")
        texture.getBytes(&pixels, bytesPerRow: width * 4,
                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let data = Data(pixels)
        if raw {
            FileHandle.standardOutput.write(data)
        } else {
            let provider = CGDataProvider(data: data as CFData)!
            let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
            let output = CommandLine.arguments.dropFirst().first { !$0.hasPrefix("--") } ?? "/tmp/backdrop.png"
            try! png.write(to: URL(fileURLWithPath: output))
        }
    }
}
