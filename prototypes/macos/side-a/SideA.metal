#include <metal_stdlib>
using namespace metal;

namespace side_a {
constant float tau = 6.2831853;

float2 rotate(float2 p, float a) {
    float s = sin(a), c = cos(a);
    return float2(c*p.x - s*p.y, s*p.x + c*p.y);
}

float hash(float2 p) {
    float3 h = fract(p.xyx * float3(.1031, .1030, .0973));
    h += dot(h, h.yzx + 33.33);
    return fract((h.x + h.y) * h.z);
}

float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f*f*(3.-2.*f);
    return mix(mix(hash(i), hash(i+float2(1,0)), f.x),
               mix(hash(i+float2(0,1)), hash(i+1.), f.x), f.y);
}

float3 vinyl(float2 p, float2 size, float phase) {
    float scale = min(size.x * .49, size.y * 1.25);
    float2 center = float2(size.x * .81, size.y * .42);
    float2 pos = rotate((p-center) / scale, .22);
    pos.y /= .56;
    float r = length(pos);
    float theta = atan2(pos.y, pos.x);
    float aa = 1.8 / scale;
    float grain = hash(floor(p)) - .5;

    // A dim reflection on the plinth extends beyond the bevel.
    float spill = exp(-4.0 * abs(r - 1.04)) * (.5 + .5 * sin(theta - .8));
    float3 ground = float3(.021,.016,.020) + float3(.165,.062,.022)*spill;
    float shadow = exp(-23.*abs(length(pos - float2(.009,.052)) - 1.));
    ground *= 1. - .78*shadow;
    if (r > 1. + aa) return ground + grain*.009;

    float2 wax = rotate(pos, -phase);
    // Ink suspended in amber resin. Bend the coordinates before sampling
    // so the inclusions form long pressed swirls instead of round clouds.
    float2 ink = rotate(wax, .8*sin(3.3*r) + .4*noise(wax*3.));
    ink *= float2(4., 1.8);
    float bend = noise(ink + float2(7.2,1.9));
    float veins = noise(ink*2. + bend*2.5);
    float wisps = noise(ink*5. + float2(veins*2., bend));
    float density = smoothstep(.25,.8, .60*veins + .29*bend + .11*wisps);
    float3 body = mix(float3(.19,.039,.032), float3(.94,.385,.065), density);
    body += .08*float3(1.,.65,.30)*smoothstep(.78,.93,wisps);

    // The record turns under a fixed strip light. Its reflection widens
    // toward the outer grooves across two opposing sectors.
    float lightAngle = -1.04 + .12*sin(phase) + .16*r;
    float lobe = abs(cos(theta - lightAngle));
    float satin = pow(lobe, 5.);
    float highlight = pow(lobe, 31.);
    float radialPx = length(float2(dot(pos/max(r,.001),float2(1,0)),
                                   dot(pos/max(r,.001),float2(0,1))/.56)) / scale;
    float grooveCount = min(107., scale*.26);
    float groovePhase = r*grooveCount + .12*sin(theta-phase + r*16.);
    float grooves = .5 + .5*cos(tau*groovePhase);
    float resolved = 1. - smoothstep(.24,.65,radialPx*grooveCount);
    grooves = mix(.5, grooves, resolved);
    float track = smoothstep(.027,.105,abs(fract((r-.34)*7.1)-.5));
    float playingArea = smoothstep(.335,.37,r)*(1.-smoothstep(.973,.99,r));
    float grooveLight = (grooves-.5)*playingArea*track;
    body *= (.66 + .36*satin) * (1. + .24*grooveLight);
    body += float3(.80,.74,.63)*(highlight*.53 + satin*.10)
          * (1. + 1.4*grooveLight);
    float glint = pow(lobe, 155.) * smoothstep(.32,.66,r);
    body += float3(.35,.31,.27)*glint*(.65 + .35*grooves);
    body -= .055*(1.-track)*playingArea;
    // Cut lead-out spiral and polished outer lip.
    float spiral = .5 + .5*cos(tau*r*41. - theta + phase);
    body += float3(.12,.085,.05)*pow(spiral,6.)
          * smoothstep(.284,.299,r)*(1.-smoothstep(.338,.35,r));
    body *= 1.-.54*smoothstep(.986,.997,r);
    body += float3(.69,.45,.23)*exp(-abs(r-.991)*470.)*(.27+.73*satin);

    // Printed centre label: vermilion stock with a rotating fan of
    // cream and dark wedges. The small nickel spindle stays stationary.
    float2 label = wax / .28;
    float lr = length(label);
    float angle = fract(atan2(label.y,label.x)/tau + 1.);
    float3 paper = mix(float3(.91,.247,.11),float3(.97,.37,.16), .55+.45*label.x);
    float fan = smoothstep(.24,.26,lr)*(1.-smoothstep(.84,.86,lr));
    float stripe = smoothstep(.11,.16,fract(angle*18.))*(1.-smoothstep(.71,.76,fract(angle*18.)));
    float sector = smoothstep(.04,.047,angle)*(1.-smoothstep(.48,.487,angle));
    paper = mix(paper,float3(1.,.84,.57),fan*stripe*sector);
    float counter = smoothstep(.61,.62,angle)*(1.-smoothstep(.88,.89,angle));
    paper = mix(paper,float3(.18,.064,.055),counter*smoothstep(.48,.5,lr)*(1.-smoothstep(.82,.84,lr)));
    paper *= .91+.09*satin;
    body = mix(body,paper,1.-smoothstep(.278-aa*.5,.28+aa*.5,r));
    body = mix(body,float3(.104,.065,.054),1.-smoothstep(.011,.019,r));
    body += float3(.93,.82,.67)*exp(-dot(pos+float2(.002,.004),pos+float2(.002,.004))*22000.);

    float3 color = mix(ground,body,1.-smoothstep(1.-aa,1.+aa,r));
    return color + grain*.012;
}
}

float3 sideAColor(float2 p, float2 size, float phase) {
    float3 color = side_a::vinyl(p,size,phase);
    float2 title = (p/size - float2(.505,.493)) / float2(.247,.205);
    color *= 1.-.39*exp(-dot(title,title)*.74);
    return color * (1.-smoothstep(.733,1.,p.y/size.y));
}

// phase is in radians. A full revolution loops exactly.
[[ stitchable ]] half4 sideAVinyl(float2 position, half4 source, float2 size, float phase) {
    return half4(half3(sideAColor(position,size,phase)), source.a);
}
