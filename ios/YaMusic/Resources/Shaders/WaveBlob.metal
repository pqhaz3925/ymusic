// WaveBlob.metal — audio-reactive "Моя волна" backdrop: sculpted layered storm clouds with crisp
// backlit borders ("обводка"), per-cloud localized thunder pulses and organic rolling storm waves.
//
// Drawn by `WaveRenderer` into a small CAMetalLayer drawable (0.5 px/pt on iPhone, 1 px/pt on Mac).
// Every field is smooth and band-limited, so it upscales cleanly with zero grain or aliasing.
//
// Musical mapping:
//   - Bass & macro loudness: deep cloud density, gentle elastic breath, storm contrast.
//   - Vocals & melody (low-mid / high-mid): warm luminous inner cloud glow and OKLab colour flow.
//   - Treble & hi-hats: scattered reflections on the wet edges of the folds.
//   - Kicks / heavy beats: localized internal thunder pulses lighting up 1–2 specific clouds and
//     their backlit borders on the beat. A heavy sub carries pigment through the lit fold.
//   - Snares / claps: sharp, dry border flares along specific cloud contours in a complementary zone.
//   - Drops & rare standout accents: a rich, saturated rolling storm wave sweeping organically from
//     cloud to cloud (zero milky wash-out, zero camera-flash feel, preserves deep shadows & palette).

#include <metal_stdlib>
using namespace metal;

// Must match `WaveUniforms` in WaveDynamics.swift (all float4 for zero padding ambiguity).
struct WaveUniforms {
    float4 bands;      // x = bass, y = lowMid, z = highMid, w = treble
    float4 pulse;      // x = kickPunch, y = sparkle, z = energy, w = sway
    float4 music;      // x = melody, y = tension, z = beatConfidence, w = beatPeriod (s)
    float4 fluid;      // accumulated travel (radians), xy = folds, zw = cross-currents
    float4 ink;        // delayed pigment travel, xy = left/right eddies, z = forward, w = break shadow
    float4 dye;        // sustained tones moving from the wet edge into the fold
    float4 thunder0;   // xy = zone (-1...1), z = age (s), w = amp
    float4 thunder1;
    float4 thunder2;
    float4 ridge0;     // xy = zone (-1...1), z = age (s), w = amp
    float4 ridge1;
    float4 ridgeEdge;  // xy = treble attack at each ridge onset
    float4 bolt;       // xy = originating thunder zone, z = age (s), w = amp (rolling storm wave)
    float4 lab0;       // cover palette in OKLab (xyz)
    float4 lab1;
    float4 lab2;
    float4 lab3;
    float4 view;       // xy = drawable size in px, zw = touch in px
    float4 clocks;     // x = time, y = flow, z = touchAmt, w = intensity
    float4 misc;       // x = dim, y = beatCos, z = heft, w = close follow-up accent
    float4 framing;    // xy = vertical/horizontal offset, z = unrevealed fraction, w = extra fold opacity
};

struct WaveVertexOut {
    float4 position [[position]];
};

#ifndef WAVE_PRINT
// Full-screen triangle, no vertex buffer.
vertex WaveVertexOut waveVertex(uint vid [[vertex_id]]) {
    WaveVertexOut out;
    float2 p = float2((vid << 1) & 2, vid & 2);
    out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

#endif

// Interleaved gradient noise (Jimenez): high-frequency dither without visible grain or grid.
static float ign(float2 p) {
    return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715))));
}

// MARK: - OKLab -> sRGB (Björn Ottosson)

static float3 linearToSrgb(float3 c) {
    c = max(c, 0.0);
    return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
}

static float3 oklabToLinear(float3 c) {
    float l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z;
    float m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z;
    float s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                  -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                  -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}

// Chroma-preserving OKLab blend (avoids muddy grey midpoints between vivid hues).
static float3 mixLab(float3 a, float3 b, float t) {
    float3 c = mix(a, b, t);
    float want = mix(length(a.yz), length(b.yz), t);
    c.yz *= min(want / max(length(c.yz), 1e-3), 3.0);
    return c;
}

// MARK: - Band-limited subtle volumetric cloud texture

static float cloudFbm(float2 p, float flow, float t) {
    const float2x2 rot = float2x2(0.80, -0.60, 0.60, 0.80);
    float sum = 0.0;
    float amp = 0.52;
    float norm = 0.0;
    float2 q = p;
    for (int i = 0; i < 3; i++) {
        float fi = float(i);
        float phaseA = flow * (0.20 + 0.08 * fi) + t * 0.03 * (fi + 1.0);
        float phaseB = -flow * (0.16 + 0.06 * fi) + t * 0.02 * (fi + 1.0);
        float w = sin(q.x * 1.40 + phaseA + 0.50 * cos(q.y * 1.15 + phaseB))
                * cos(q.y * 1.30 + phaseB - 0.45 * sin(q.x * 1.10 - phaseA));
        sum += amp * (0.5 + 0.5 * w);
        norm += amp;
        q = rot * q * 1.85 + float2(1.7, -1.3);
        amp *= 0.52;
    }
    return sum / norm;
}

// MARK: - Per-cloud localized internal thunder pulse (kick)

static void addThunder(float4 ev, float2 p, float xSpan, float beatPeriod, float followUp,
                       float s, float over, float sheet, float sheetDelay, float resolved,
                       float cloudVol, float rimLight, float bend, float dropAge,
                       thread float &innerGlow, thread float &rimGlow, thread float &sheetWash,
                       thread float &pigmentWake) {
    float age = ev.z;
    float amp = ev.w;
    if (amp < 0.01 || age > 1.4) { return; }

    float decayRate = 2.75 / max(beatPeriod, 0.30);
    // On a double, the second edge catches immediately. Older blooms keep their own timing.
    float accent = followUp * (1.0 - smoothstep(0.045, 0.09, age));
    float localAge = age - sheetDelay * (0.55 - 0.48 * accent);
    float onset = smoothstep(-0.015, 0.0, localAge);
    float a = max(localAge, 0.0);

    // Tight localized zone + per-cloud affinity so each beat illuminates 1–2 concrete clouds
    // while the rest of the sky stays deep and moody (zero canvas-wide spill!).
    float2 orig = float2(ev.x * xSpan, ev.y * 0.38);
    // A heavy hit (amp above 1) lights a wider part of the sky.
    float spread = (1.0 + a * 0.38) * (1.0 + 0.9 * max(amp - 1.0, 0.0));
    float2 d = (p - orig) / (float2(max(xSpan * 0.52, 0.28), 0.26) * spread);
    float zone = exp(-dot(d, d) * 2.15);
    float cloudPick = 0.55 + 0.45 * sin(sheet * 2.1 + ev.x * 5.0);
    float mask = zone * cloudPick;

    float bloomEnv = amp * onset * exp(-a * decayRate);
    innerGlow += bloomEnv * mask * (0.45 + 0.80 * cloudVol);

    float rimEnv = amp * onset * exp(-a * max(decayRate * 1.65, 8.0));
    rimGlow += rimEnv * mask * rimLight * resolved * (1.0 + 0.85 * accent);

    float back = a * (1.20 / max(beatPeriod, 0.32));
    float x = (1.0 - s - back) / (0.10 + 0.26 * back);
    sheetWash += amp * onset * exp(-a * decayRate * 1.05) * mask * exp(-x * x) * resolved * (1.0 - over);

    // The drop already has a travelling front at this exact onset. For other
    // heavy strokes, draw a smaller vein through the moving dye behind the hit.
    if (amp <= 1.08 || age >= 0.60 || abs(age - dropAge) < 0.001) { return; }
    float weight = smoothstep(1.08, 1.53, amp);
    float elapsed = a - 0.075 * length(d);
    float progress = saturate(elapsed / (0.23 + 0.24 * beatPeriod));
    float envelope = smoothstep(0.0, 0.22, progress) * (1.0 - smoothstep(0.62, 1.0, progress));
    // The thin leading lip runs ahead of a diffuse trail. Both follow the
    // pigment's curvature and disappear into the edge without retracing it.
    float front = 0.20 + 0.80 * progress + 0.12 * bend;
    float width = (s > front ? 0.076 : 0.18) + 0.05 * cloudVol;
    float offset = (s - front) / width;
    float local = exp(-dot(d, d) * 0.94 - offset * offset) * (0.50 + 0.50 * cloudPick);
    pigmentWake += weight * envelope * local;
}

// MARK: - Per-cloud crisp border discharge (snare / clap)

static void addRidgeDischarge(float4 ev, float edge, float2 p, float xSpan,
                              float s, float over, float sheet, float sheetDelay, float resolved,
                              float rimLight,
                              thread float &crestFlash, thread float &crestWash) {
    float age = ev.z;
    float amp = ev.w;
    if (amp < 0.01 || age > 0.70) { return; }

    float localAge = age - sheetDelay * 0.40;
    float onset = smoothstep(-0.012, 0.0, localAge);
    float a = max(localAge, 0.0);

    // Keep an immediate soft reflection for every mid hit. A sharp attack sends
    // the highlight farther along the existing rim, leaving a short, softer tail.
    float2 orig = float2(ev.x * xSpan, ev.y * 0.34);
    float2 d = (p - orig) / float2(max(xSpan * 0.50, 0.27), 0.25);
    float dist2 = dot(d, d);
    float pick = 0.50 + 0.50 * cos(sheet * 2.3 - ev.x * 4.5);
    float zone = exp(-dist2 * 2.25) * pick;
    float sharp = smoothstep(0.25, 0.85, edge);
    float offset = sqrt(dist2) - (0.06 + 5.6 * a);
    float width = offset > 0.0 ? 0.17 : 0.34;
    float front = exp(-offset * offset / (width * width)) * exp(-dist2 * 0.97);
    float glint = sharp * smoothstep(0.0, 0.035, a) * (1.0 - smoothstep(0.12, 0.21, a));
    float reflection = zone * exp(-a * 13.5) + 2.35 * glint * front * (0.40 + 0.60 * pick);
    crestFlash += amp * onset * reflection * rimLight * resolved;

    float back = a * 2.4;
    float x = (1.0 - s - back) / (0.09 + 0.26 * back);
    crestWash += amp * onset * exp(-a * (5.0 + 5.5 * sharp)) * zone * exp(-x * x) * resolved * (1.0 - over);
}

// MARK: - Section change: light travels through the pigment towards the lip of each fold.

static void addRollingStormWave(float4 ev, float2 p, float xSpan,
                                float s, float over, float sheetDelay, float resolved,
                                float cloudVol, float bend, float rimLight,
                                thread float &waveInner, thread float &waveRim, thread float &waveWash) {
    if (ev.w < 0.01 || ev.z > 1.25) { return; }

    // Follow the same origin as the kick. Neighbouring folds take the light
    // slightly later, with a softer front where the pigment is diffuse.
    float2 orig = float2(ev.x * xSpan, ev.y * 0.38);
    float2 delta = (p - orig) / float2(max(xSpan * 0.82, 0.42), 0.36);
    float dist = length(delta);
    float age = ev.z - 0.16 * dist - sheetDelay;
    float a = max(age, 0.0);
    float light = ev.w * smoothstep(-0.02, 0.04, age) * exp(-dot(delta, delta));
    float front = 0.21 + 2.45 * a + 0.09 * bend;
    float offset = (s - front) / (0.16 + 0.12 * cloudVol + 0.12 * a);
    float band = light * exp(-offset * offset) * resolved * (1.0 - over);
    float wake = smoothstep(0.0, 0.28, front - s) * exp(-a * 3.8);
    float body = smoothstep(0.06, 0.36, s) * (1.0 - over);
    waveInner = (band + 0.67 * light * wake) * body * (0.55 + 0.85 * cloudVol);
    waveWash = 1.18 * band * body;
    waveRim = 0.78 * band * rimLight;
}

// MARK: - Fragment

#ifdef WAVE_PRINT
fragment half4 printFragment(WaveVertexOut in [[stage_in]], constant WaveUniforms &u [[buffer(0)]],
                             constant float4 &printSize [[buffer(1)]], texture2d<float> art [[texture(0)]]) {
#else
fragment half4 waveFragment(WaveVertexOut in [[stage_in]], constant WaveUniforms &u [[buffer(0)]]) {
#endif
    float2 position = in.position.xy;
    float2 size = max(u.view.xy, float2(1.0));
    float aspect = size.x / size.y;
    float2 uv = position / size.y;
    uv -= u.framing.yx;
    float yN = uv.y;
    float2 centre = float2(aspect * 0.5, 0.35);

    float bass = u.bands.x;
    float lowMid = u.bands.y;
    float highMid = u.bands.z;
    float treble = u.bands.w;

    float punch = u.pulse.x;
    float sparkle = u.pulse.y;
    float energy = u.pulse.z;
    float sway = u.pulse.w;

    float melody = u.music.x;
    float tension = u.music.y;
    float beatConf = u.music.z;
    float beatPeriod = u.music.w;

    float t = u.clocks.x;
    float f = u.clocks.y;
    float touchAmt = u.clocks.z;
    float intensity = u.clocks.w;
    float dim = u.misc.x;
    float beatCos = u.misc.y;
    float heft = u.misc.z;

    // Finger pull (iOS touch interaction).
    float2 toTouch = u.view.zw / size.y - uv;
    float pull = touchAmt * exp(-dot(toTouch, toTouch) * 9.0);
    uv += toTouch * pull * 0.45;

    // Steady camera (no rubber-band zoom in-and-out on beats).
    float2 p = uv - centre;
    float xSpan = max(0.42 * aspect, 0.32);
#ifdef WAVE_PRINT
    float2 printCoord = (position - printSize.zw) * (2.0 / printSize.x);
#if defined(WAVE_PRINT_DRIFT)
    printCoord = carryPrint(printCoord,u.ink);
#endif
    // Divert the existing folds gently around the print. Vanishes on exit.
    float2 corner = max(abs(printCoord) - 0.57, 0.0);
    float pressure = exp(-0.74 * dot(corner,corner));
    p -= printCoord * (0.12 * printSize.x / size.y) * pressure * printSize.y;
#endif

    // 1. Spilled-paint double-gyre curl: two slowly wandering counter-rotating eddies gently
    // swirl the medium in all directions like poured liquid pigment mixing inside storm clouds
    // (never a flat conveyor scroll, never rubber-band dragging back and forth!).
    float2 v1 = float2(-0.34 * xSpan + 0.08 * sin(t * 0.14), -0.08 + 0.05 * cos(t * 0.11));
    float2 v2 = float2( 0.34 * xSpan + 0.08 * cos(t * 0.12),  0.04 + 0.05 * sin(t * 0.15));
    // Two travelling shears per eddy. Each bends the path of the other. The phase
    // stays where the last stroke left it when the bass lets go, even in silence.
    float2 dL = p - v1, dR = p - v2;
    float2 radius = float2(clamp(xSpan * 0.50, 0.24, 0.56), 0.255);
    float2 l = dL / radius, r = dR / radius;
    float2 falloff = exp(-float2(dot(l, l), dot(r, r)));
    float2 shear = float2(l.y, r.y) * 1.65;
    float2 sweep = sin(shear + u.fluid.xy);
    float2 lift = cos(float2(l.x, -r.x) * 1.85 + 0.42 * sweep - u.fluid.zw);
    float2 drift = float2(dot(falloff, sweep * float2(1.0, -1.0)), dot(falloff, lift));
    float2 reach = radius * float2(0.165, 0.24);
    float2 pushed = p + reach * drift;
    float inkFlow = u.ink.z;
    float inkSweep = dot(falloff, sin(shear + u.ink.xy) * float2(1.0, -1.0));
    float2 dv1 = pushed - v1;
    float2 dv2 = pushed - v2;
    float a1 =  (0.32 + 0.24 * sin(f * 0.15 + 0.8)) * exp(-dot(dv1, dv1) * 3.0);
    float a2 = -(0.32 + 0.24 * cos(f * 0.13 + 1.4)) * exp(-dot(dv2, dv2) * 3.0);
    float2 pSwirl = p;
    {
        float s1 = sin(a1), c1 = cos(a1);
        float2 r1 = float2(c1 * dv1.x - s1 * dv1.y, s1 * dv1.x + c1 * dv1.y) + v1;
        float2 dv2r = r1 - v2;
        float s2 = sin(a2), c2 = cos(a2);
        pSwirl = float2(c2 * dv2r.x - s2 * dv2r.y, s2 * dv2r.x + c2 * dv2r.y) + v2;
    }

    // Background cloud & pigment volume moving with the fluid curl.
    float2 volCoord = pSwirl * float2(1.75, 2.35);
    float cloudVol = cloudFbm(volCoord, inkFlow * 0.52, t * 0.85);

    // 2. Sculpted storm clouds × liquid-paint marbling:
    // 5-pass fluid folding driven monotonically by `flow` (beats surge the swirl forward with
    // viscous momentum; `swirl` follows slow macro energy only so shapes never recoil backward).
    float swirl = 0.65 + 0.09 * energy + 0.05 * tension;
    float fine = 2.34 * (1.0 + 0.68 * saturate((1.0 - aspect) * 2.0));
    // Transport the edge and the pigment through the same folds at different speeds.
    // Keep one set of ridges: the second coordinate only samples colour within them.
    float2 seed = pSwirl * fine + float2(cloudVol - 0.5, 0.5 - cloudVol) * 0.18;
    float2 x = float2(seed.x, seed.x + fine * reach.x * (inkSweep - drift.x));
    float2 y = float2(seed.y);
    float2 travel = float2(f, inkFlow);
    for (int i = 1; i <= 5; i++) {
        float n = float(i);
        x += swirl / n * sin(n * 1.35 * y + travel * (0.27 + 0.11 * n) + 1.7 * n);
        y += swirl / n * cos(n * 1.15 * x - travel * (0.24 + 0.09 * n) + t * 0.05 + 2.3 * n);
    }
    float2 q = float2(x.x, y.x);
    float2 dye = float2(x.y, y.y);

    // Overlapping sculpted cloud-paint layers with crisp backlit borders ("обводка").
    float phi = q.x * 0.66 + q.y * 0.44 + 0.28 * sin(q.y * 0.85 + f * 0.16 + t * 0.05) + 0.10 * (cloudVol - 0.5);
    float aa = fwidth(phi) * 1.5 + 1e-4;
    float s = fract(phi);
    float sheet = floor(phi);
    float over = smoothstep(1.0 - aa, 1.0, s);
    float ramp = s * (1.0 - over);
    // Prominent crisp backlit border ("обводка") + soft luminous rim halo.
    float rimCore = smoothstep(0.905 - aa, 1.0 - aa, s) * (1.0 - over);
    float rimHalo = smoothstep(0.75 - aa, 1.0 - aa, s) * (1.0 - over);
    float resolved = 1.0 - smoothstep(0.18, 0.55, aa);
    ramp = mix(0.5, ramp, resolved);
    rimCore *= resolved;
    rimHalo *= resolved;
    float rimLight = rimCore + 0.28 * rimHalo;

    float sheetDelay = fract(sheet * 0.618034) * 0.055;

    // 3. Swirling spilled-paint OKLab colour currents marbling inside the cloud layers:
    // Vivid pigment ribbons actively curl, eddy and bleed with `flow` and vocal/melodic mids.
    float melodicShift = 0.36 * (lowMid - highMid);
    float2 pq = dye + 0.48 * float2(sin(dye.y * 1.15 + inkFlow * 0.26), cos(dye.x * 1.10 - inkFlow * 0.22));
    // Stretch a vein of the neighbouring pigment just inside the leading edge.
    // It follows the sheet coordinate, so its tip bends with the existing marbling.
    float drag = dot(falloff, 0.39 + 0.24 * lift);
    float vein = s - 0.73 - 0.13 * sin(pq.y * 2.4 + pq.x * 1.3 + inkFlow * 0.31 + drift.y);
    float strand = exp(-vein * vein / (0.0045 + aa * aa)) * resolved * drag;
    pq += 0.30 * float2(-drift.y, inkSweep) + strand * float2(1.13, -0.76);
    float a = 0.5 + 0.5 * sin(pq.x * 1.38 + 0.68 * sin(pq.y * 0.85 + f * 0.18 + t * 0.06) + sheet * 2.35 + melodicShift);
    float b = 0.5 + 0.5 * sin(pq.y * 1.28 + 1.9 + 0.68 * sin(pq.x * 0.75 - f * 0.16 - t * 0.05) + sheet * 1.70 - melodicShift);
    a = smoothstep(0.08, 0.92, a);
    b = smoothstep(0.08, 0.92, b);
    // Sample the recent phrase at increasing depths inside each fold. A curved
    // path through the same dye coordinates keeps the colour on the moving sheet.
    float bend = sin(dye.y * 2.2 + dye.x * 1.4 + sheet * 1.9 + inkFlow * 0.27);
    float depth = saturate((0.87 - s + 0.11 * bend) * 1.48);
    float near = 1.0 - depth;
    float4 weights = float4(near * near * near, 3.0 * near * near * depth,
                            3.0 * near * depth * depth, depth * depth * depth);
    float pigment = dot(u.dye, weights);
    float width = 0.068 + 0.17 * depth;
    float threadDist = (s - 0.61 - 0.14 * bend) / width;
    float ribbon = exp(-threadDist * threadDist) * resolved
                 * smoothstep(0.13, 0.38, s) * (1.0 - smoothstep(0.80, 0.92, s));

    // Sample the kick here so its wake can pick up the neighbouring pigment.
    float pigmentWake = 0.0;
    float thunderInner = 0.0, thunderRim = 0.0, thunderWash = 0.0;
    addThunder(u.thunder0, p, xSpan, beatPeriod, u.misc.w, s, over, sheet, sheetDelay, resolved, cloudVol, rimLight, bend, u.bolt.z,
               thunderInner, thunderRim, thunderWash, pigmentWake);
    addThunder(u.thunder1, p, xSpan, beatPeriod, u.misc.w, s, over, sheet, sheetDelay, resolved, cloudVol, rimLight, bend, u.bolt.z,
               thunderInner, thunderRim, thunderWash, pigmentWake);
    addThunder(u.thunder2, p, xSpan, beatPeriod, u.misc.w, s, over, sheet, sheetDelay, resolved, cloudVol, rimLight, bend, u.bolt.z,
               thunderInner, thunderRim, thunderWash, pigmentWake);
    thunderInner = min(thunderInner, 1.45);
    thunderRim = min(thunderRim, 1.55);
    thunderWash = min(thunderWash, 1.35);

    pigmentWake = saturate(pigmentWake) * resolved * smoothstep(0.10, 0.34, s)
                * (1.0 - smoothstep(0.80, 0.96, s));
    // Draw from the neighbouring pair of cover colours. The shadow and the
    // backlit edge remain clear even at the peak of a sustained note.
    float tint = mix(0.64 * pigment * ribbon, 0.78, pigmentWake);
    float3 first = mixLab(u.lab0.xyz, u.lab1.xyz, a);
    float3 second = mixLab(u.lab2.xyz, u.lab3.xyz, a);
    float3 lab = mixLab(first, second, mix(b, 1.0 - b, tint));
    // Let the original light shine through when a darker pigment crosses a bright fold.
    lab.x += 0.56 * max(0.0, mix(first.x, second.x, b) - lab.x);

    float3 deep = u.lab0.xyz;
    deep = u.lab1.x < deep.x ? u.lab1.xyz : deep;
    deep = u.lab2.x < deep.x ? u.lab2.xyz : deep;
    deep = u.lab3.x < deep.x ? u.lab3.xyz : deep;

    float3 vivid = u.lab0.xyz;
    vivid = u.lab1.x > vivid.x ? u.lab1.xyz : vivid;
    vivid = u.lab2.x > vivid.x ? u.lab2.xyz : vivid;
    vivid = u.lab3.x > vivid.x ? u.lab3.xyz : vivid;

    // 4. Cloud sky silhouette centred in the hero, undulating organically with the paint swirl.
    float2 pe = mix(p, q / fine, 0.32);
    float2 e = pe / float2(max(0.41 * aspect, 0.24), 0.29 + 0.04 * energy);
    float cloudMask = exp(-dot(e, e));
    cloudMask = saturate(cloudMask * (0.92 + 0.16 * cloudVol));
    cloudMask *= 1.0 - smoothstep(0.50, 0.93, yN);

    // 5. Per-cloud pulses + organic rolling storm wave.
    float ridgeFlash = 0.0, ridgeWash = 0.0;
    addRidgeDischarge(u.ridge0, u.ridgeEdge.x, p, xSpan, s, over, sheet, sheetDelay, resolved, rimLight, ridgeFlash, ridgeWash);
    addRidgeDischarge(u.ridge1, u.ridgeEdge.y, p, xSpan, s, over, sheet, sheetDelay, resolved, rimLight, ridgeFlash, ridgeWash);
    ridgeFlash = min(ridgeFlash, 1.40);
    ridgeWash = min(ridgeWash, 1.20);

    float waveInner = 0.0, waveRim = 0.0, waveWash = 0.0;
    addRollingStormWave(u.bolt, p, xSpan, s, over, sheetDelay, resolved, cloudVol, bend, rimLight, waveInner, waveRim, waveWash);

    // 6. Shading that NEVER bleaches shadows into milky grey:
    //    - Cloud interiors stay richly saturated in the cover's own OKLab hues (boosted through
    //      the cloud's own sculpted body rather than adding pale white over dark shadows).
    //    - Bright white-tinted light lives strictly on the crisp backlit borders ("обводка").
    float totalWash = min(thunderWash + 0.65 * ridgeWash + 0.80 * waveWash + 0.82 * pigmentWake, 1.45);
    float shelfBody = pow(ramp, 1.32);
    float body = saturate(mix(shelfBody, cloudVol, 0.16) + 0.52 * totalWash + 0.15 * melody * cloudVol);

    float weather = mix(0.58, 1.04, saturate(0.75 * energy + 0.25 * tension));
    float vocalVeil = melody * smoothstep(0.24, 0.84, cloudVol);
    float bassSwell = (0.55 * bass + 0.45 * sway) * (0.45 + 0.55 * cloudVol);

    // Lift OKLab lightness slightly (keeping full chroma!) inside lit storm pulses instead of adding white.
    float innerEnergy = min(0.55 * thunderInner + 0.72 * waveInner + 0.48 * pigmentWake, 1.15);
    float3 litLab = mixLab(lab, vivid, saturate(0.42 * innerEnergy));
    litLab.x = min(litLab.x + 0.10 * innerEnergy, 0.92);

    float3 cloudLab = mixLab(deep, litLab, saturate(mix(0.42, 1.0, body) * smoothstep(0.0, 0.44, cloudMask) + 0.16 * vocalVeil));
    float3 baseLin = max(oklabToLinear(cloudLab), 0.0);
    float3 accentLin = max(oklabToLinear(vivid), 0.0);
    // Rich saturated glow tint (ZERO white mixed into the cloud body!).
    float3 bodyGlowTint = mix(baseLin, accentLin, 0.35);
    // Clean luminous border tint (white mix reserved strictly for the crisp rim!).
    float3 rimTint = mix(baseLin, float3(1.0), 0.46);
    float3 brightRimTint = mix(accentLin, float3(1.0), 0.50);

    float lum = cloudMask * mix(0.56, 1.0, body) * mix(0.60, 1.0, intensity) * weather
              * (1.0 + 0.18 * punch + 0.12 * bassSwell + 0.30 * heft * (0.40 + 0.60 * cloudVol));

    // With the bass absent, deepen the troughs while preserving the wet edge.
    lum *= 1.0 - 0.17 * u.ink.w * (1.0 - smoothstep(0.48, 0.91, ramp));

    // Sculpted cloud body + saturated internal glow (modulated by `body` so dark troughs stay deep!).
    float bodyMask = smoothstep(0.06, 0.82, body);
    float3 lin = baseLin * lum * lum * (1.0 + 0.46 * totalWash);
    lin += baseLin * cloudMask * vocalVeil * (0.20 + 0.14 * highMid) * intensity * (0.45 + 0.55 * bodyMask);
    lin += bodyGlowTint * cloudMask * cloudMask * (0.55 * thunderInner + 0.78 * waveInner) * (0.28 + 0.72 * bodyMask);

    // A translucent inner pleat anchored to each moving paint sheet. Fade before
    // either seam and suppress undersampled folds. Leave the outer rim intact.
    if (u.framing.w > 0.0) {
        float seam = s - (0.40 + 0.12 * bend + 0.08 * (a - b));
        float veil = smoothstep(-0.20, 0.0, seam) * (1.0 - smoothstep(0.0, 0.07 + aa, seam));
        float shade = smoothstep(0.0, 0.08, seam) * (1.0 - smoothstep(0.08, 0.24, seam));
        float opacity = u.framing.w * resolved * cloudMask * (1.0 - smoothstep(0.80, 0.92, s));
        lin *= 1.0 - 0.13 * shade * opacity;
        lin = mix(lin, bodyGlowTint * weather, 0.17 * veil * opacity * intensity);
    }

    // Crisp luminous cloud borders ("обводка"): alive on highs/melody, localized flares on kicks,
    // snares, and sweeping organically across cloud contours during rolling storm waves.
    // The paint coordinate moves with the fold. Highlights stay attached to it
    // as hi-hats catch a few short stretches of the rim at a time.
    float reflection = sin(q.y * 5.4 + sheet * 2.1 + 1.2 * cloudVol);
    float sheen = 0.12 + 0.75 * smoothstep(0.33, 0.96, reflection);
    float rimAmbient = 0.14 + 0.12 * tension + 0.14 * melody + sheen * sparkle + 0.12 * treble
                     + 0.08 * beatConf * max(beatCos, 0.0);
    lin += rimLight * cloudMask * cloudMask * rimAmbient * rimTint;
    lin += mix(rimTint, float3(1.0), 0.22) * cloudMask * cloudMask * (1.15 * thunderRim);
    lin += brightRimTint * cloudMask * cloudMask * (1.15 * ridgeFlash + 1.05 * waveRim);

    // On silver prints, bend the mirrored light with the actual fold.
    // Fade out with palette saturation during the existing track transition.
    float sat2 = max(max(dot(u.lab0.yz,u.lab0.yz),dot(u.lab1.yz,u.lab1.yz)),
                     max(dot(u.lab2.yz,u.lab2.yz),dot(u.lab3.yz,u.lab3.yz)));
    float metal = (1.0 - smoothstep(0.0016,0.0081,sat2)) * smoothstep(0.50,0.69,vivid.x-deep.x);
    if (metal > 0.0) {
        float seam = s - (0.66 + 0.14*bend + 0.072*(a-b));
        float facet = exp(-abs(seam) / (aa + (seam < 0.0 ? 0.078 : 0.018)));
        float glancing = 0.28 + 0.72*smoothstep(-0.74,0.94,reflection);
        float glint = (0.34+0.52*glancing)*rimCore + 0.56*facet*glancing*resolved*(1.0-over);
        float3 mirror = mix(accentLin,float3(1.0),0.26);
        float3 steel = lin * (0.67 + 0.45*body) + mirror * glint * cloudMask * cloudMask
                     * intensity * (0.77 + 0.28*melody + 0.35*punch);
        lin = mix(lin,steel,metal);
    }

    // Gentle highlight compression: preserves rich vivid colour in bright peaks without washing out text.
    float peakCh = max(lin.r, max(lin.g, lin.b));
    if (peakCh > 0.80) {
        float compressed = 0.80 + (peakCh - 0.80) / (1.0 + (peakCh - 0.80) * 1.10);
        lin *= compressed / peakCh;
    }
    lin *= dim;

    float3 rgb = linearToSrgb(lin);

#ifdef WAVE_PRINT
    rgb = wetPrint(art, printCoord, rgb, q, dye, u.fluid, u.ink, f, ramp, body, metal,
                   printSize.y, rimLight, thunderInner + ridgeFlash + waveRim + 0.65 * totalWash);
#endif

    // 1-LSB triangular IGN dither on lit pixels only (pure black stays pure black).
    float d1 = ign(position), d2 = ign(position + float2(47.0, 17.0));
    float lit = saturate(max(rgb.r, max(rgb.g, rgb.b)) * 24.0);
    rgb += (d1 + d2 - 1.0) / 255.0 * lit;

    // Reveal the outer folds before the surrounding black. The edge follows the same
    // moving pigment as the wave, so there's no visible rectangle around the expansion.
    float alpha = 1.0;
    if (u.framing.z > 0.0) {
        float radius = length(p / float2(0.52 * aspect, 0.54));
        float edge = 1.55 - 1.06 * u.framing.z;
        alpha = 1.0 - smoothstep(edge, edge + 0.66, radius - 0.24 * cloudMask - 0.10 * cloudVol);
        alpha *= 1.0 - smoothstep(0.90, 1.0, u.framing.z);
    }
    return half4(half3(clamp(rgb, 0.0, 1.0) * alpha), half(alpha));
}
