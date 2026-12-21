#include <metal_stdlib>
using namespace metal;

static float joinPaint(float a, float b, float radius) {
    float h = max(0.0, radius - abs(a - b)) / radius;
    return max(a, b) + 0.25 * radius * h * h;
}

static float chroma(float3 c) {
    return max3(c.r, c.g, c.b) - min3(c.r, c.g, c.b);
}

// Carry the print's colour into the lit side of a fold while retaining its shading.
static float3 stainFold(float3 wave, float3 paint, float strength, float light) {
    constexpr float3 grey(0.25, 0.65, 0.10);
    float luma = dot(wave, grey);
    float3 pigment = (paint - dot(paint, grey)) / (0.18 + chroma(paint));
    float3 stained = luma + 0.17 * (wave-luma) + pigment * (0.21 + 1.12*luma);
    return mix(wave, saturate(stained + light*0.08), strength);
}

#if defined(WAVE_PRINT_DRIFT)
// Follow the two eddies with a delayed drift and very slight roll. Rigid
// motion only, so type and faces retain their original proportions.
static float2 carryPrint(float2 p, float4 dye) {
    float2 drift = float2(0.034*sin(dye.x+0.46) + 0.018*cos(dye.z*0.81),
                          0.033*cos(dye.y-0.53) + 0.016*sin(dye.z*0.66));
    float lean = 0.017*sin(dye.x-dye.y+0.44*dye.z);
    float2 v = p-drift;
    return v*cos(lean) + float2(-v.y,v.x)*sin(lean);
}
#endif

// A smooth expanse of paper or ink has very little chroma to transfer.
// Use the wave's luminance and moving rim as reflections on that surface.
// The core has the proportions of the print. Adjacent folds pick up its tone.
static float3 liquidTone(float3 wave, float3 paint, float2 p, float2 current,
                         float2 phase, float curl, float line, float wake,
                         float ramp, float rim, float flash, float white, float silver) {
    float2 a = abs(p);
    float2 corner = a - 0.63;
    float core = 0.41 - length(max(corner, 0.0)) - min(0.0, max(corner.x,corner.y));
    float sweep = sin(2.15 * p.x + 0.77 * p.y + phase.y + 0.84 * curl);
    float roll = sin(1.63 * p.y - 0.68 * p.x + phase.x + 0.74 * line);
    // A continuous black ground can turn into an eddy under metallic marks.
    float2 drift = float2(0.90*p.x + 0.12*roll, p.y - 0.22*p.x + 0.14*sweep);
    core = mix(core,1.08-length(drift),0.19*silver);
    core += (0.12*line + 0.095*sweep + 0.11*roll) * (1.0-0.60*silver);
    float span = 2.48 + 0.83*wake + 0.34*curl;
    float bend = 0.39*p.x + 0.26*roll + 0.17*curl;
    float2 lobe = float2(p.x/span, (p.y-bend)/(0.87 + 0.22*sweep + 0.10*wake));
    float petal = 0.54 * (1.0-dot(lobe,lobe)) + 0.14*line;
    float field = joinPaint(core,petal,0.37);
    field += 0.08*sin(4.0*p.y - 2.4*p.x + phase.y + 1.4*line) + 0.065*curl;
    float reach = smoothstep(0.64,3.18,length(p));
    float pool = smoothstep(-0.028-0.18*reach-0.06*silver,0.045+0.12*reach+0.08*silver,field);
    float eddy = sin(2.8*current.x + 1.77*current.y + 1.4*line + phase.x);
    float vane = 0.52*roll + 0.30*eddy + 0.18*sweep;

    // Fold a ribbon of reflected light across the ink. A narrow bright side
    // rolls into a soft shoulder; the lower lip reflects the opposite sheet.
    float ridge = 0.87*p.y - 0.33*p.x + 0.40*line + 0.32*sweep + 0.26*eddy + 0.23*curl;
    float valley = ridge - 0.44 - 0.24*roll;
    float silk = exp(-abs(ridge)*(ridge > 0.0 ? 6.0 : 35.0));
    silk += 0.55*exp(-abs(valley)*(valley < 0.0 ? 9.0 : 46.0));
    float bounce = 0.5+0.5*sin(2.7*p.x + phase.y + line + 0.61*roll);
    float meniscus = exp(-23.0*abs(field-0.05)) * (0.25 + 0.75*bounce);
    float gleam = 0.035 + 0.12*ramp + 0.30*rim + 0.10*flash;
    float returnLight = exp(-12.0*abs(core - 0.15 - 0.12*vane))
                      * smoothstep(0.12,0.88,0.5-0.5*eddy);
    float3 sheen = (wave + 0.05)*gleam;
    float3 reflection = (wave + 0.075) / (0.46 + max3(wave.r,wave.g,wave.b));
    float3 glint = (0.08 + reflection) * (0.63*meniscus + 0.83*silk*(0.34+0.66*bounce) + 0.36*returnLight);
    float3 dark = paint * 0.82 + sheen + glint;
    float3 light = paint * (0.76 + 0.10*ramp + 0.065*vane) + sheen*0.46 + wave*0.12 + glint*0.40;
    float density = pool * (1.0 - 0.80*reach) * (1.0-0.38*reach*rim);
    return mix(wave,mix(dark,light,white),density);
}

// The photo carries a continuous allowance for paint in its alpha channel.
static float3 wetPrint(texture2d<float> art, float2 p, float3 wave, float2 q, float2 dye, float4 fluid, float4 lagged,
                       float flow, float ramp, float body, float metal, float opacity, float rim, float flash) {
    constexpr sampler brush(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 a = abs(p);
    if (a.x > 5.1 || a.y > 3.6) return wave;
    float2 gap = max(fluid.xy - lagged.xy,0.0);
    float right = smoothstep(-0.45,0.45,p.x);
    float drive = mix(gap.x,gap.y,right) + 0.55*max(flow-lagged.z,0.0);
    float wake = drive / (0.18 + drive);
    // Pressure arrives at each side at a different point in the cycle.
    // The paint is sampled in these coordinates, the photo stays registered.
    float2 lipPhase = lagged.xy + 0.44*sin(lagged.yx + float2(0.6,1.5));
    float2 bow = sin(2.38*p.yx + lipPhase + float2(0.42,-0.27));
    float2 tilt = cos(1.33*p.yx - lipPhase.yx + lagged.z*0.45);
    float2 shift = bow * (0.080 + 0.042*wake) + tilt*0.043;
    // Bend only the outer strip of a coloured print. Silver outlines
    // are finer and stay sharp by moving their black ground separately.
    float2 strip = smoothstep(0.66,1.04,a)*(1.0-smoothstep(1.05,1.65,a));
    p -= (1.0-metal) * 0.31 * shift * strip;
    a = abs(p);
    float d = length(max(a - 1.0, 0.0));
    float2 uv = p * 0.5 + 0.5;
    float inside = 1.0 - max(a.x, a.y);
    // The smoother integrates the same advances twice: the edge responds
    // first, then the dye catches up over a fraction of a beat. Both clocks
    // wrap together, so interpolation never crosses a phase discontinuity.
    float2 edgeUV = saturate(uv);
    float4 swatch = art.sample(brush, edgeUV, level(5.4));
    float wet = smoothstep(0.05, 0.95, swatch.a);
    float side = sign(p.x);
    float anchor = 0.5 + 0.418*side;
    float2 sampleUV = clamp(uv, 0.082, 0.918);
    float4 base = art.sample(brush, sampleUV, level(6.5));
    float color = smoothstep(0.045,0.33,chroma(base.rgb));
    float mass = saturate(0.18 + 0.53*base.a + 0.24*(1.0-color));
    float drag = mix(0.14,0.94,mass) * smoothstep(0.0,0.78,d);
    float2 phase = mix(fluid.xy,lagged.xy,drag);
    float2 current = mix(q, dye, drag);
    float travel = mix(flow,lagged.z,drag);
    float curl = sin(current.y * 2.6 + current.x * 1.1 + travel * 0.36);
    float line = 0.55 * sin(2.6*p.y - 1.7*p.x + phase.x + 0.7*curl)
               + 0.45 * sin(current.x * 2.3 + current.y * 1.6 + travel * 0.23);
    float tide = smoothstep(-0.65,0.82,line);
    float strength = saturate(flash);
    // The top mip stores the average amount of connected, smooth paint.
    // Use this to let blank artwork flow farther than busy photographs.
    float fieldSize = art.sample(brush,float2(0.5),level(9)).a;
    float wash = smoothstep(0.58,0.98,fieldSize);
    float detailMask = 1.0;
    float3 ink;
    if (inside >= 0.0) {
        float2 tap = float2(0.0011, 0.0011);
        float4 photo = art.sample(brush, uv + tap, level(0)) + art.sample(brush, uv - tap, level(0));
        tap.x = -tap.x;
        photo += art.sample(brush, uv + tap, level(0)) + art.sample(brush, uv - tap, level(0));
        ink = 0.25 * photo.rgb;
        detailMask = smoothstep(0.20,0.95,photo.a*0.25);
        wet = mix(wet, smoothstep(0.06,0.98,photo.a*0.25), 0.35);
    } else {
        // q already contains the two eddies and all five folds of the wave.
        float2 eddy = sin(phase + float2(p.y, -p.x) * 1.6);
        float reach = 2.30 + 0.78*color + 0.43*mass + 0.66*wake + 0.23*eddy.x + 0.22*curl;
        float rise = 0.42 * p.x + 0.22 * eddy.y + 0.21 * curl;
        float width = 0.86 + 0.33*mass + 0.11*eddy.x + 0.09*wake;
        float y = (p.y - rise) / width;
        float2 stroke = float2(p.x / reach, y);
        float lip = (1.0 - dot(stroke, stroke)) * 0.52;
        float2 v = max(a - 0.68, 0.0);
        float wisp = sin(3.2 * p.x - p.y + phase.x + 0.80 * curl);
        float corner = 0.55 - length(v) + 0.09 * curl + 0.075 * wisp;
        // Give the tips of the square enough room, even as the crest recedes.
        float seat = 0.37 - length(max(a - 0.80, 0.0));
        float paint = joinPaint(lip, joinPaint(seat, corner, 0.20), 0.38);
        // One long tongue and a narrow, curling wake. The two can part at the tip.
        // Only whole turns of the eddy phases survive their 2π wrap.
        float tangentPhase = p.y * 3.7 - p.x * 1.9 + 0.9*curl;
        float split = exp(-36.0 * powr(abs(y - 0.34*sin(tangentPhase*0.6 + phase.y)),2.0));
        float peel = smoothstep(0.12,0.73,d);
        paint += 0.059 * line
               - (0.085 + 0.095 * tide) * split * peel
               + 0.026 * sin(tangentPhase*1.3 + phase.y + 1.2*line);
        paint = joinPaint(paint, 0.083 - d, 0.095);
        float run = smoothstep(0.0, reach - 0.86, d);
        float touch = sin(4.0 * p.y - 2.2 * p.x + 1.6 * curl + phase.y);
        float depth = d / max(0.26, d + 1.25 * paint);
        float contact = smoothstep(0.0, 0.72 + 0.26 * touch, depth);
        float soft = 0.017 + 0.054 * run;
        float coverage = smoothstep(-soft, soft, paint);
        coverage *= 1.0 - smoothstep(3.12,3.55,a.y);
        float amount = (1.0 - run) * coverage;
        if (coverage == 0.0 && (a.x <= 1.0 || a.y >= 2.88 || a.x >= 5.0)
            && (fieldSize <= 0.20 || a.y >= 3.1 || a.x >= 4.12)) return wave;

        // The normal component stays clamped outside the picture. Filter only
        // along the tangent so a letter at the cut cannot reappear in the trail.
        float2 margin = 1.0 - clamp(a, 0.0, 1.0);
        float2 bend = float2(0.18 + 0.20 * curl - 0.56 * sin(4.0 * d), -0.62 * rise);
        float2 coord = uv + margin * bend * (d / (0.65 + d));
        float transition = smoothstep(0.0,0.28 + 0.12 * wet, d);
        // Trace a strand back along a fold to the edge of the sleeve.
        float2 ribbon = float2(0.14 * line + 0.13 * curl, -0.22 * line + 0.105 * curl);
        coord += margin * ribbon * (d / (0.32 + d));
        float2 border = saturate(coord);
        // A broad root follows the print. Farther downstream its two ends
        // spread along the moving sheet. Use unwrapped coordinates for motion;
        // the crests affect illumination and coverage, never the source UV.
        float h = max(a.x - 1.0, 0.0);
        float sweep = smoothstep(0.0, 1.68, h);
        float lean = 0.35 + 0.18*sin(0.74*travel + current.y) - 0.14*curl;
        float bendY = 0.22*line - 0.24*sin(current.x*1.72 + travel*0.17);
        float back = (p.y - lean*side*h + sweep*bendY) / (1.0+0.52*sweep);
        float2 rootUV = float2(anchor, clamp(0.5 + 0.48*back,0.025,0.975));
        // A saturated line can be much narrower than a mip texel. Keep the
        // richer of two nearby washes, fading fine lines out towards the tip.
        float lodHue = 4.0 + 1.15*sweep;
        float3 hue = art.sample(brush, rootUV, level(lodHue)).rgb;
        float3 inner = art.sample(brush, rootUV - float2(0.066*side,0), level(lodHue)).rgb;
        hue = mix(hue,inner,smoothstep(-0.018,0.070,chroma(inner)-chroma(hue)));
        float vividWing = smoothstep(0.055,0.25,chroma(hue));
        float span = 1.28 + 1.14*color + 0.85*wake + 0.33*curl;
        float band = sin(5.2*back + 0.9*line + side*mix(phase.x,phase.y,right));
        float blade = 0.44 + 0.23*band + 0.19*curl + 0.47*ramp - 0.33*sweep;
        float ribbonWidth = 0.56 + 0.36*mass + 0.21*color;
        float tip = 1.0-smoothstep(span*0.41,span+0.40,h);
        float wing = (1.0-smoothstep(0.32,ribbonWidth+0.19,abs(back))) * tip
                   * smoothstep(0.0,0.33,h) * (1.0-smoothstep(2.15,2.88,a.y));
        float glaze = wing * (0.12 + 0.88*vividWing) * smoothstep(0.0,0.48,blade);
        float3 coloredWave = stainFold(wave,hue,glaze*(0.78+0.22*ramp),rim+strength);
        coloredWave += wing * exp(-24.0*abs(blade-0.18)) * 0.11*vividWing;
        // A narrow strip blooms into large areas of colour. Progressively
        // discard small detail to avoid pulling spikes of type across the canvas.
        float lod = 0.80 + 4.12*smoothstep(0.0,0.10 + 0.09*wet,d);
        ink = art.sample(brush,border,level(lod)).rgb;
        float3 broad = art.sample(brush,border,level(5.9)).rgb;
        ink = mix(ink,broad,0.34*transition);
        float pale = smoothstep(0.25, 0.94, dot(ink, float3(0.21, 0.72, 0.07)));
        amount *= 1.0 - 0.41 * smoothstep(0.0,0.36,d) * pale;
        amount *= 1.0 - (1.0-wet)*transition*0.19;

        float2 normal = sign(p) * smoothstep(0.84,1.0,a);
        float2 root = border - normal * (0.029 + 0.014 * tide);
        float3 pigment = art.sample(brush,root,level(4.5)).rgb;
        float3 nearColor = art.sample(brush,root-normal*0.068,level(4.1)).rgb;
        float sat0 = chroma(pigment);
        float sat1 = chroma(nearColor);
        pigment = mix(pigment,nearColor,smoothstep(-0.02,0.11,sat1-sat0));
        float vivid = smoothstep(0.045,0.25,max(sat0,sat1));
        float vPhase = 4.1 * (p.y-0.42*p.x) + 1.4*line + 0.67*curl;
        float bud = 0.5 + 0.5 * sin(vPhase + phase.y + 1.35*sin(vPhase*0.62 + phase.y + current.y*0.45));
        float petal = smoothstep(0.03,0.84,bud) * (0.6 + 0.4*ramp);
        float pull = smoothstep(0.0,0.20,d) * (1.0-smoothstep(0.45,1.42+0.64*color+0.42*wake,d));
        float bloom = pull * (0.24 + 0.76*petal) * (0.16 + 0.84*vivid) * (0.56 + 0.44*abs(normal.x));
        float3 tint = max(0.0,pigment + 0.91*(pigment - dot(pigment,float3(0.26,0.58,0.16))));
        ink = mix(ink,tint,bloom);
        contact *= 1.0 - 0.86*bloom;
        amount = mix(amount,coverage,0.58*bloom);
        // Let the current sheet light the wet lip. Fast accents affect light only.
        float ridge = exp(-14.0 * abs(paint));
        float crest = exp(-20.0 * abs(lip - 0.072));
        float shade = 0.20 + 0.08 * curl + 0.28 * rim;
        float gloss = (0.65 + 0.45 * wisp + 0.3 * rim + 0.42 * strength);
        float feather = smoothstep(0.0, 0.39, depth);
        float rolling = exp(-12.0 * abs(paint - 0.14 - 0.095 * touch));
        float glint = min(1.0, 0.22 * rim + 0.43 * strength + 0.43 * rolling);
        ink = mix(ink, ink * 0.35 + wave * shade, contact);
        ink += wave * glint * (0.25 + 0.24 * touch) * feather;
        ink += (1.0 - 0.64 * pale) * (0.28 + wave) * gloss * (ridge + 0.44 * crest) * feather;
        ink += (1.0 - 0.42 * pale) * wave * (0.49 + 0.29 * wisp) * exp(-4.0 * abs(paint - 0.08)) * feather;
        float peak = max(ink.r, max(ink.g, ink.b));
        float high = max(0.0, peak - 0.85);
        ink *= 1.0 - feather * high * high / ((0.19 + high) * max(peak, 0.01));
        ink += bloom * (0.31 + 0.43*strength) * tint
             + pull * exp(-23.0*abs(bud - 0.78)) * (0.052 + 0.093*wave) * vivid;
        // The large wave crosses the tip. Leave a small glint on the contact.
        float overlap = smoothstep(0.09,0.75,d) * (0.28 + 0.65*rim);
        amount *= 1.0 - overlap * smoothstep(0.22,0.96, ramp);
        ink = mix(coloredWave, ink, amount);
        float3 pigmentLight = max(0.0,hue + (hue-dot(hue,float3(0.25,0.65,0.10))));
        ink = mix(ink, pigmentLight * (0.85 + 0.65*ramp) + 0.23*coloredWave,
                  glaze * (0.59*amount + 0.20));
    }

    // Fold light runs across the edge in both directions. The original drawing
    // stays registered, even if a large region is classified as background.
    float luma = dot(ink,float3(0.23,0.68,0.09));
    float paper = smoothstep(0.15,0.88,luma);
    float fade = 1.0 - smoothstep(0.0,0.28,d);
    float edge = 1.0 - smoothstep(0.0,0.16 + 0.49*tide,inside);
    float fold = 0.19 + 0.49 * ramp + 0.32 * body;
    float highlight = smoothstep(0.68,0.98,ramp);
    float3 sheen = mix(wave, wave * 0.65 + float3(0.08), paper);
    float3 colored = ink * (0.62 + 0.32*fold + 0.09*line);
    // Keep dark hair and jackets in shadow even in large connected regions.
    float accept = smoothstep(0.012,0.21,luma);
    colored += sheen * (0.16 + 0.34*fold + 0.07*strength) * (0.065 + 0.935*accept) * (1.0 - 0.46*paper);
    colored += (0.10 + 0.26*wave) * (highlight*0.24 + 0.45*rim) * (0.075+0.925*accept);
    float pool = wet * (0.09 + edge * (0.48 + 0.30*tide));
    float3 result = mix(ink, colored, pool * fade);
    // A thin veil of light also grazes the protected details.
    result += (wave + 0.1) * (0.015 + 0.05*edge) * (0.52*rim + highlight + 0.33*strength) * fade;
    float2 contour = p - shift * smoothstep(0.36,0.98,a)
                          * (1.0-smoothstep(1.06,1.94,length(p)));
    float2 offset = abs(contour) - 0.78;
    float border = length(max(offset,0.0)) + min(0.0,max(offset.x,offset.y)) - 0.24;
    float smoothArea = mix(detailMask,1.0,smoothstep(0.0,0.09,d));
    float clear = smoothArea * wet;
    float contact = exp(-14.0*abs(border));
    float glint = 0.5+0.5*sin(2.4*p.y-1.6*p.x+lagged.x+0.86*line);
    result += (0.05+wave)*contact*clear*glint*(0.14+0.10*wake);
    // Sparse neutral flecks cannot form a pool. Keep their coloured trails.
    if (fieldSize <= 0.20) return mix(wave, saturate(result), opacity);
    float4 poolSample = mix(swatch, base, smoothstep(0.0,0.64,d));
    float3 sampleColor = poolSample.rgb;
    float neutral = 1.0 - smoothstep(0.035,0.17,chroma(sampleColor));
    float value = dot(sampleColor,float3(0.25,0.65,0.10));
    float white = smoothstep(0.51,0.81,value);
    float solid = 1.0-smoothstep(0.06,0.26,min(value,1.0-value));
    float amount = neutral * solid * smoothstep(0.28,0.93,poolSample.a);
    // A black jacket can connect to the border. Require agreement over a
    // broader neighbourhood before allowing the fold to cut through the print.
    float broad = smoothstep(0.52,0.96,base.a);
    float allowance = mix(0.15,0.38,white) * broad * smoothstep(0.20,0.54,fieldSize);
    amount *= mix(allowance,1.0,wash);
    amount *= 1.0 - (1.0-wash) * smoothstep(0.25,1.46,d);
    if (inside >= 0.0) {
        float detail = max3(abs(ink.r-sampleColor.r),abs(ink.g-sampleColor.g),abs(ink.b-sampleColor.b));
        float flat = 1.0 - smoothstep(0.016,0.092,detail);
        float protect = smoothstep(0.0,0.12,inside);
        amount *= mix(1.0,detailMask * flat * mix(0.42+0.58*white,1.0,wash),protect);
        sampleColor = mix(sampleColor,ink,protect);
    }
    float silver = metal * smoothstep(0.48,0.78,fieldSize);
    if (silver > 0.0) {
        float surround = smoothstep(0.45,0.98,length(p)) * (1.0-smoothstep(1.46,2.50,length(p)));
        float dark = 1.0-smoothstep(0.10,0.28,max3(sampleColor.r,sampleColor.g,sampleColor.b));
        float clean = mix(detailMask,1.0,smoothstep(0.0,0.12,d));
        amount = mix(amount,1.0,silver*surround*dark*clean);
    }
    if (amount > 0.0) {
        float3 poured = liquidTone(wave,sampleColor,contour,current,phase,curl,line,wake,
                                    ramp,rim,strength,white,silver);
        result = mix(result,poured,amount);
        // Keep only short arcs of the reflected edge visible at any time.
        float catchLight = exp(-34.0*abs(border+0.018)) + 0.30*contact;
        result += (0.075+wave)*silver*clear*glint*glint*catchLight*(0.44+0.32*wake);
        result = mix(result,wave,0.54*silver*clear*smoothstep(-0.15,0.12,border)
                                *(1.0-smoothstep(0.06,0.55,border)));

    }
    return mix(wave, saturate(result), opacity);
}

#define WAVE_PRINT
#include "../../../ios/YaMusic/Resources/Shaders/WaveBlob.metal"
