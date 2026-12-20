#include <metal_stdlib>
using namespace metal;

namespace last_train {
constant float tau = 6.2831853;

float hash(float2 p) {
    float3 h = fract(p.xyx * float3(.1031,.1030,.0973));
    h += dot(h, h.yzx + 33.33);
    return fract((h.x+h.y)*h.z);
}

float noise(float2 p) {
    float2 i=floor(p), f=fract(p);
    f=f*f*(3.-2.*f);
    return mix(mix(hash(i),hash(i+float2(1,0)),f.x),
               mix(hash(i+float2(0,1)),hash(i+1.),f.x),f.y);
}

float box(float2 p, float2 halfSize, float radius, float aa) {
    float2 q = abs(p)-halfSize+radius;
    float d = length(max(q,0.)) + min(max(q.x,q.y),0.) - radius;
    return 1.-smoothstep(-aa,aa,d);
}

float3 skyline(float3 sky, float2 p, float cell, float baseline, float height,
               float seed, float3 wall, float3 lamps, float aa) {
    float id = floor(p.x/cell);
    float x = fract(p.x/cell)*cell;
    float n = hash(float2(id,seed));
    float inset = 1.+3.*hash(float2(id,seed+23.));
    float h = height*(.17+.83*n*n);
    float roof = baseline - h;
    float roofStep = (n>.55 && x<cell*.31) ? 3.5 : 0.;
    float silhouette = smoothstep(roof+roofStep-aa,roof+roofStep+aa,p.y)
                     * smoothstep(inset-aa,inset+aa,x);
    float2 grid = float2((x-inset-2.)/4.7,(p.y-roof-3.)/5.2);
    float2 pane = (fract(grid)-.5)*float2(4.7,5.2);
    float lit = smoothstep(.73,.92,hash(floor(grid)+float2(id*79.,seed)));
    float windows = box(pane,float2(.89,.66),.13,aa)*lit
                  * step(0.,min(grid.x,grid.y))*step(x,cell-1.5);
    return mix(sky,wall+lamps*windows,silhouette);
}

float stroke(float2 p, float2 a, float2 b, float radius, float aa) {
    float2 line=b-a;
    float t=clamp(dot(p-a,line)/dot(line,line),0.,1.);
    return 1.-smoothstep(radius-aa,radius+aa,length(p-a-t*line));
}

// A luffing dock crane, silhouetted above the low warehouses.
float crane(float2 q, float aa) {
    float2 foot=float2(0.,54.), pivot=float2(0.,15.), tip=float2(41.,-14.);
    float metal=stroke(q,foot,pivot,2.1,aa);
    metal=max(metal,stroke(q,foot+float2(-7.,0.),pivot,1.2,aa));
    metal=max(metal,stroke(q,float2(-13.,14.),tip,1.15,aa));
    metal=max(metal,stroke(q,pivot+float2(0.,5.),tip,.75,aa));
    metal=max(metal,stroke(q,float2(-12.,13.),float2(0.,0.),.75,aa));
    metal=max(metal,stroke(q,float2(0.,0.),tip,.5,aa));
    metal=max(metal,box(q-float2(-7.,15.),float2(6.,3.),.5,aa));
    metal=max(metal,stroke(q,tip,tip+float2(0.,21.),.38,aa)*.8);
    return metal;
}

float3 skyAndShore(float2 p, float moonX, float phase, float aa) {
    float v=clamp(p.y/283.,0.,1.);
    float3 sky=mix(float3(.052,.068,.183),float3(.31,.29,.52),smoothstep(.01,.77,v));
    float horizon = exp(-pow((p.y-207.)/62.,2.));
    float sunset = .48+.52*smoothstep(-50.,740.,p.x);
    sky += horizon*sunset*float3(.46,.185,.077);
    float2 lunar = p-float2(moonX,111.);
    float d=length(lunar);
    sky += float3(.18,.072,.035)*exp(-d*d/5200.);
    float disc=1.-smoothstep(22.-aa,22.+aa,d);
    float3 moon=mix(float3(1.,.87,.71),float3(1.,.69,.57),smoothstep(-19.,22.,lunar.y));
    sky=mix(sky,moon,disc);
    float2 tile=floor(p/22.);
    float2 star = (tile+.13+.74*float2(hash(tile+3.),hash(tile+9.)))*22.;
    float starMask = step(.81,hash(tile+15.))*(1.-smoothstep(73.,173.,p.y));
    sky += float3(.62,.63,.75)*starMask*exp(-dot(p-star,p-star)/.90);

    // Long strands of evening cloud occasionally veil the lower limb of the moon.
    float drift=4.*sin(phase);
    float cloud=noise(float2((p.x+drift)/95.,p.y/6.4))*.68
               +noise(float2((p.x+drift)/32.,p.y/3.8))*.32;
    float belt=exp(-pow((p.y-135.)/48.,2.));
    sky=mix(sky,float3(.43,.36,.52),smoothstep(.53,.78,cloud)*belt*.57);

    float hills = 203.+13.*sin(.009*p.x)+8.*sin(.018*p.x+.3)
                +7.*noise(float2(p.x*.037,4.));
    sky=mix(sky,float3(.34,.30,.47),smoothstep(hills-aa,hills+aa,p.y));
    sky=skyline(sky,p,13.7,242.,39.,13.,float3(.26,.248,.397),float3(.30,.18,.14),aa);
    float2 dock = p-float2(148.,182.);
    if (abs(dock.x-14.)<32. && abs(dock.y-20.)<39.) {
        sky=mix(sky,float3(.206,.192,.30),crane(dock,aa));
    }
    sky=skyline(sky,p,24.1,257.,44.,28.,float3(.145,.163,.285),float3(.61,.37,.18),aa);

    // A quayside chimney, roof and water tower break up the silhouette.
    float2 tower=p-float2(moonX+84.,209.);
    float pillars=max(box(tower-float2(-5.,8.),float2(1.,12.),0.,aa),
                      box(tower-float2(5.,8.),float2(1.,12.),0.,aa));
    float tank=box(tower+float2(0.,6.),float2(9.,6.),1.6,aa);
    float roof=1.-smoothstep(-aa,aa,max(abs(tower.x)-10.,max(-tower.y-16.+abs(tower.x)*.39,tower.y+11.)));
    sky=mix(sky,float3(.113,.132,.243),max(roof,max(tank,pillars)));
    float2 stack=p-float2(116.,230.);
    float chimney=box(stack,float2(3.8-stack.y*.034,24.),.45,aa);
    float bands=step(.55,fract(stack.y/12.));
    sky=mix(sky,mix(float3(.193,.19,.29),float3(.334,.242,.338),bands),chimney);
    return sky;
}

float trackY(float x) { return 276.-.018*x; }

float3 train(float3 scene, float2 p, float nose, float aa) {
    float back=nose-p.x, y=p.y-trackY(p.x);
    if (back < -12. || back > 235. || y < -24. || y > 2.) return scene;
    float car=floor(back/77.);
    float local=back-car*77.;
    float frontCut = (car==0.) ? max(-y-5.,0.)*.56 : 0.;
    float body=box(float2(local-frontCut*.5-38.,y+9.),
                   float2(37.-frontCut*.5,7.9),2.0,aa)*step(0.,car)*step(car,2.);
    float3 paint=mix(float3(.91,.57,.34),float3(.71,.29,.20),smoothstep(-7.,-2.,y));
    paint=mix(paint,float3(.31,.31,.42),(1.-smoothstep(-16.,-14.,y)));
    float windowBand=smoothstep(-14.7,-13.5,y)*(1.-smoothstep(-7.1,-6.6,y));
    paint=mix(paint,float3(.20,.19,.245),windowBand);
    float pane=fract((local-3.)/9.);
    float window=box(float2((pane-.5)*9.,y+10.65),float2(3.35,2.56),.83,aa)
                  *smoothstep(5.,8.,local)*(1.-smoothstep(70.,72.,local));
    float lit=hash(float2(floor((local-3.)/9.),car+41.));
    float3 glow=mix(float3(.92,.52,.29),float3(1.,.91,.63),lit);
    paint=mix(paint,glow,window);
    paint=mix(paint,float3(.22,.18,.24),.48*box(float2(local-57.,y+8.),float2(.5,5.8),0.,aa));
    paint+=float3(.21,.15,.10)*exp(-abs(y+16.)*1.6);
    scene=mix(scene,paint,body);
    float2 head=float2(back-2.8,y+5.4);
    scene+=float3(.95,.74,.44)*exp(-dot(head,head)/2.6);
    scene+=float3(.48,.28,.13)*exp(-dot(head/float2(6.,3.),head/float2(6.,3.)));
    return scene;
}

float3 artwork(float2 position, float2 size, float phase) {
    float unit=371./size.y;
    float width=size.x*unit;
    float aa=max(.46,unit*.61);
    float2 p=float2((position.x-size.x*.5)*unit+435.,position.y*unit);
    float moonX=435.+width*.295;
    float nose=435.-width*.5-50. +fract(phase/tau+.49)*(width+330.);
    float3 c;
    if (p.y < 265.) {
        c=skyAndShore(p,moonX,phase,aa);
    } else {
        float depth=p.y-265.;
        float row=floor(depth*.72);
        float ripple=noise(float2(p.x/(10.+depth*.19)+sin(phase+row)*.65,row))
                    *.66+.34*noise(float2(p.x/26.,row+cos(phase)));
        c=mix(float3(.217,.219,.35),float3(.054,.108,.192),smoothstep(0.,96.,depth));
        c+=(ripple-.5)*float3(.092,.086,.14);
        float lantern=exp(-pow((p.x-moonX)/(15.+depth*.40),2.));
        c+=float3(.52,.282,.178)*lantern*smoothstep(.45,.78,ripple);
        float carriage=clamp(nose-p.x,0.,228.);
        float reflected=exp(-pow((p.x-(nose-carriage))/12.,2.))*exp(-depth/55.);
        float windows=.55+.45*cos((carriage+5.*ripple)/9.*tau);
        c+=float3(.85,.38,.15)*windows*reflected*smoothstep(.44,.80,ripple);
    }

    c=train(c,p,nose,aa);
    // Low masonry viaduct. Elliptic openings reveal the quay and moving water.
    float y=p.y-trackY(p.x);
    float bay=fract((p.x+21.)/115.);
    float archX=(bay-.5)/.409;
    float arch=11.+27.*(1.-sqrt(max(0.,1.-archX*archX)));
    float open=smoothstep(arch-aa,arch+aa,y)*(1.-smoothstep(.987,1.013,abs(archX)));
    float deck=smoothstep(-1.-aa,-1.+aa,y)*(1.-open);
    float cap=exp(-abs(y-2.4)*.93);
    float archRim=(1.-smoothstep(1.,2.7,abs(y-arch+2.2)))*step(abs(archX),.99);
    float3 masonry=mix(float3(.158,.153,.237),float3(.063,.084,.153),smoothstep(0.,46.,y));
    masonry+=cap*float3(.32,.21,.185)+archRim*float3(.09,.07,.10);
    c=mix(c,masonry,deck);
    float cell=fract((p.x+51.)/163.);
    float mast=(1.-smoothstep(.45,1.4,abs(cell-.5)*163.))*smoothstep(-32.,-31.,y)*(1.-smoothstep(-1.,0.,y));
    float sag=-28.+1.7*(1.-pow(fract(cell+.5)*2.-1.,2.));
    float wire=1.-smoothstep(.16,1.,abs(y-sag));
    c=mix(c,float3(.153,.15,.241),max(mast,wire*.81));

    float2 textZone=(position/size-float2(.50,.51))/float2(.32,.29);
    c*=1.-.26*exp(-dot(textZone,textZone)*1.55);
    c+=(hash(floor(position))-.5)*.011;
    return c*(1.-smoothstep(316.,371.,p.y));
}
}

[[ stitchable ]] half4 lastTrain(float2 position, half4 source, float2 size, float phase) {
    return half4(half3(last_train::artwork(position,size,phase)),source.a);
}
