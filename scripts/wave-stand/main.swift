// Wave backdrop test stand: runs the app's real SpectrumAnalyzer + WaveSmoother over a decoded
// track exactly as the app does (tap buffers ahead of the playhead, one smoother step per
// display frame) and either prints what they produce or renders WaveBlob.metal offscreen.
// Built and driven by scripts/wave-stand.sh.
//
//   wave-stand dump   --pcm f32le-stereo-file --rate 44100 --fps 60 --from 0 --to 20 [--lead 0.5] [--chunk 4096]
//       (CSV with one row per display frame, including low hits, ridge lights and section changes)
//   wave-stand uniforms --pcm ... (binary fullscreen WaveUniforms, including both endpoints)
//   wave-stand render --pcm ... --rate ... --fps 60 --from 5 --to 10 --size 1100x440 --shader WaveBlob.metal
//       (raw BGRA frames on stdout)
import CoreAudio
import Foundation
import Metal

setvbuf(stdout, nil, _IOFBF, 1 << 20)
let argv = CommandLine.arguments
func opt(_ name: String, _ fallback: String) -> String {
    guard let i = argv.firstIndex(of: "--" + name), i + 1 < argv.count else { return fallback }
    return argv[i + 1]
}
guard argv.count > 1 else { fputs("usage: wave-stand dump|render --pcm file ...\n", stderr); exit(2) }
let mode = argv[1]
let rate = Double(opt("rate", "44100"))!
let fps = Double(opt("fps", "60"))!
let from = Double(opt("from", "0"))!
let to = Double(opt("to", "20"))!
// How far ahead of the playhead the tap delivers audio (seconds) and in what buffers (frames). Measured live on a
// Mac over HDMI: buffers of 4096 frames whose end is 0.40–0.42 s ahead. The analyser must give the same lights
// with less lead than it is given here.
let lead = Double(opt("lead", "0.5"))!
let chunk = max(64, Int(opt("chunk", "4096"))!)

// Lab, stage 2 (flow). `synth` drives the smoother alone with made-up frames, no audio:
//   wave-stand synth --hits "1.0:1,1.11:1" [--level 0.5] [--tempo 2.0] --fps 60 --to 4     (prints t,flowSpeed,flow,pace)
if mode == "synth" {
    let hits = opt("hits", "").split(separator: ",").map { h -> (Double, Float) in
        let p = h.split(separator: ":"); return (Double(p[0])!, Float(p[1])!)
    }
    var sm = WaveSmoother(), total = 0.0, next = 0
    print("t,flowSpeed,travel,pace")
    var n = 0
    while Double(n) / fps <= to {
        let t = Double(n) / fps
        var f = SpectrumFrame.zero
        f.level = Float(opt("level", "0.5"))!; f.tempoHz = Float(opt("tempo", "2.0"))!; f.pulseHz = f.tempoHz
        if next < hits.count, hits[next].0 <= t { f.lowHit = hits[next].1; f.lowHitAt = hits[next].0; next += 1 }
        let before = sm.flow
        sm.step(dt: 1 / fps, frame: f, isPlaying: true, palette: [])
        var d = sm.flow - before; if d < 0 { d += WaveSmoother.period }
        total += d
        print(String(format: "%.4f,%.4f,%.4f,%.3f", t, d * fps, total, sm.pace))
        n += 1
    }
    exit(0)
}

var pcm = try Data(contentsOf: URL(fileURLWithPath: opt("pcm", "")))
let totalFrames = pcm.count / 8
// Lab: --mute a:b silences the file between a and b seconds; --seek T:TO jumps the playhead to TO when the display
// time reaches T (the tap then delivers from TO, the analyser restarts on the gap, the queue is discarded);
// --seek T:TO:GAP also leaves the picture without any analyser result for GAP seconds first (the app's dead time
// while the player refills; how long that is in the app was not measured).
if let m = Optional(opt("mute", "")), !m.isEmpty {
    let p = m.split(separator: ":").map { Double($0)! }
    let a = min(max(Int(p[0] * rate), 0), totalFrames), b = min(max(Int(p[1] * rate), a), totalFrames)
    pcm.resetBytes(in: (a * 8)..<(b * 8))
}
let seekParts = opt("seek", "").split(separator: ":").map { Double($0)! }
var mediaOffset = 0.0, seekDone = seekParts.count < 2, deadUntil = -1.0

let source = SpectrumSource()
let analyzer = SpectrumAnalyzer(source: source)
source.beginWatching()
analyzer.configure(AudioStreamBasicDescription(
    mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
    mBitsPerChannel: 32, mReserved: 0))

// The tap hands over buffers of a few thousand frames, well ahead of what is heard.
var fed = 0
func feed(upTo t: Double) {
    pcm.withUnsafeMutableBytes { raw in
        while Double(fed) / rate < t, fed < totalFrames {
            let n = min(chunk, totalFrames - fed)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: raw.baseAddress! + fed * 8))
            analyzer.process(&list, frames: n, mediaStart: Double(fed) / rate, mediaDuration: Double(n) / rate)
            fed += n
        }
    }
}

// Ground truth that doesn't go through the analyser: RMS of the whole signal and of its low end
// (two one-pole low-passes at 150 Hz) over each display frame, in dB.
var lp1: Float = 0, lp2: Float = 0, rawAt = 0
let lpK = Float(1 - exp(-2 * Double.pi * 150 / rate))
func rawLevels(upTo t: Double) -> (Float, Float) {
    var all: Float = 0, low: Float = 0, n: Float = 0
    pcm.withUnsafeBytes { raw in
        let s = raw.bindMemory(to: Float.self)
        while Double(rawAt) / rate < t, rawAt < totalFrames {
            let m = 0.5 * (s[rawAt * 2] + s[rawAt * 2 + 1])
            lp1 += (m - lp1) * lpK
            lp2 += (lp1 - lp2) * lpK
            all += m * m; low += lp2 * lp2; n += 1
            rawAt += 1
        }
    }
    func db(_ v: Float) -> Float { 10 * log10(max(v / max(n, 1), 1e-10)) }
    return (db(all), db(low))
}

func parsePalette(_ s: String) -> [SIMD3<Float>] {
    s.split(separator: ";").map { c in
        let v = c.split(separator: ",").map { Float($0)! }
        return SIMD3(v[0], v[1], v[2])
    }
}
// WaveBackground.defaultPalette.
let palette = parsePalette(opt("palette", "0.93,0.18,0.62;0.52,0.22,0.95;1.0,0.80,0.10;1.0,0.38,0.42"))

var smoother = WaveSmoother()
var prevFlow = 0.0

// Rendering.
let sizeParts = opt("size", "1100x440").split(separator: "x").map { Int($0)! }
let width = sizeParts[0], height = sizeParts[1]
var pipeline: (any MTLRenderPipelineState)?
var queue: (any MTLCommandQueue)?
var texture: (any MTLTexture)?
var pixels = [UInt8](repeating: 0, count: width * height * 4)
if mode == "render" {
    let device = MTLCreateSystemDefaultDevice()!
    let text = try String(contentsOfFile: opt("shader", ""), encoding: .utf8)
    let options = MTLCompileOptions()
    options.mathMode = .fast
    let library = try device.makeLibrary(source: text, options: options)
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = library.makeFunction(name: "waveVertex")
    d.fragmentFunction = library.makeFunction(name: "waveFragment")
    d.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipeline = try device.makeRenderPipelineState(descriptor: d)
    queue = device.makeCommandQueue()
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    td.usage = [.renderTarget]
    td.storageMode = .shared
    texture = device.makeTexture(descriptor: td)
} else if mode != "uniforms" {
    print("t,level,bass,lowmid,highmid,treble,kick,snare,snap,drop,bpm,beatConf,melody,tension,punch,energy,flowSpeed,thunder,ridge,bolt,rawDb,lowDb,pulseBpm,extra")
}

let extraKeys = opt("extra", "").split(separator: ",").map(String.init)
var i = 0
while true {
    let t = Double(i) / fps
    if t > to || t + mediaOffset > Double(totalFrames) / rate { break }
    if !seekDone, t >= seekParts[0] {
        seekDone = true
        let gap = seekParts.count > 2 ? seekParts[2] : 0
        deadUntil = t + gap
        mediaOffset = seekParts[1] - t - gap
        fed = min(max(Int(seekParts[1] * rate), 0), totalFrames)
        source.discard()
        rawAt = fed
    }
    if t >= deadUntil { feed(upTo: t + mediaOffset + lead) }
    let frame = t >= deadUntil ? source.frame(at: t + mediaOffset) : SpectrumFrame.zero
    smoother.step(dt: 1 / fps, frame: frame, isPlaying: true, palette: palette)
    let raw = rawLevels(upTo: t + mediaOffset)
    var speed = (smoother.flow - prevFlow) * fps
    if speed < 0 { speed += WaveSmoother.period * fps }
    prevFlow = smoother.flow
    if t >= from {
        if mode == "uniforms" {
            var u = smoother.uniforms
            u.view = SIMD4(Float(width), Float(height), 0, 0)
            u.framing = SIMD4(0.15, 0, 0, 1)
            withUnsafeBytes(of: &u) { FileHandle.standardOutput.write(Data($0)) }
        } else if mode == "render" {
            autoreleasepool {
                var u = smoother.uniforms
                u.view = SIMD4(Float(width), Float(height), 0, 0)
                u.misc.x = 1
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = texture
                pass.colorAttachments[0].loadAction = .dontCare
                pass.colorAttachments[0].storeAction = .store
                let buffer = queue!.makeCommandBuffer()!
                let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)!
                encoder.setRenderPipelineState(pipeline!)
                encoder.setFragmentBytes(&u, length: MemoryLayout<WaveUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
                buffer.commit()
                buffer.waitUntilCompleted()
                texture!.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                FileHandle.standardOutput.write(Data(pixels))
            }
        } else {
            let dtF = Float(1 / fps)
            var thunder: Float = 0
            for th in [smoother.thunder0, smoother.thunder1, smoother.thunder2] where th.z < dtF * 0.5 && th.w > 0 {
                thunder = max(thunder, th.w)
            }
            var ridge: Float = 0
            for rg in [smoother.ridge0, smoother.ridge1] where rg.z < dtF * 0.5 && rg.w > 0 {
                ridge = max(ridge, rg.w)
            }
            let boltEv: Float = (smoother.bolt.z < dtF * 0.5 && smoother.bolt.w > 0) ? smoother.bolt.w : 0
            let bpm: Float = frame.tempoHz > 0 ? frame.tempoHz * 60 : 0
            let m = Mirror(reflecting: smoother)
            let extra = extraKeys.map { key in m.children.first { $0.label == key }.map { "\($0.value)" } ?? "?" }.joined(separator: "|")
            print(String(format: "%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.1f,%.2f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.1f,%.1f,%.2f,",
                         t, frame.level, frame.bands.x, frame.bands.y, frame.bands.z, frame.bands.w,
                         frame.kick, frame.snare, frame.snap, frame.drop, bpm, frame.beatConfidence,
                         smoother.melody, smoother.tension, smoother.punch, smoother.energy, speed,
                         thunder, ridge, boltEv, raw.0, raw.1, frame.pulseHz * 60) + extra)
        }
    }
    i += 1
}
