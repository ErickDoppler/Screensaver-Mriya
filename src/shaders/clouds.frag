// The clouds: one ray per pixel (at reduced resolution) marched through the
// cloud layers, lit by the sun or the moon with a short march toward it, by
// the sky from above and the ground from below, by lightning inside them and
// by the aircraft's own strobes when it is flying through them.
//
// Output: rgb = light scattered toward the camera (aerial perspective
// applied), a = how much of what is behind still shows through.
in vec2 vUV;
layout(location = 0) out vec4 frag;
layout(location = 1) out vec4 fragDepth;

uniform mat3  uCamBasis;
uniform vec2  uTanLo, uTanHi; // the view's half-angles as tangents:
                              // left/down and right/up, not symmetric in a headset
uniform sampler2D uDistTex;     // scene distance, metres (sky: huge)
uniform float uAircraftReach;   // nearer than this is the aircraft: march past it
uniform sampler2D uProbe;
uniform vec2  uFullRes;         // size of the distance texture
uniform float uFrame;
uniform int   uSteps;
uniform float uSkip;
#ifdef X_LOOSE
#define X_DT 0.10
#define X_DC 0.20
#define X_DD 1.7
#else
#define X_DT 0.06
#define X_DC 0.10
#define X_DD 1.35
#endif
uniform float uPass;            // 0 every pixel; 1 one ray for four; 2 those blended, edges marched
uniform sampler2D uLowC, uLowD;
uniform sampler2D uOcc;
uniform float uMaxDist;
uniform float uHMin, uHMax;     // the slab everything lives in
uniform vec3  uLightDir;
uniform vec3  uLightIllum;      // outside the atmosphere
uniform vec2  uCirrus;          // cover, altitude
uniform vec2  uCirrusDir;
uniform float uFlash;
uniform vec3  uFlashRel;
uniform vec4  uPointPos[4];     // camera-relative, w = on (0/1)
uniform vec3  uPointCol[4];
uniform vec3  uCityGlow;        // the lit towns' glow on the undersides
uniform float uGlory;           // how much of the pilot's glory to show

// --- the far clouds: a picture of the whole sky, painted a strip at a time ------
// (After The Graveyard, Copyright (c) 2026 Andrii Kamlyk, MIT License.) Pass 3
// paints it: nothing nearer than kNear, seen from where the eye was when it was
// begun. The other passes march only as far as kFar and look the rest up.
uniform vec2 uHandOver;             // from the near clouds to the picture: begins, ends
#define kNear uHandOver.x
#define kFar uHandOver.y
uniform float uFarOn;
uniform vec2  uPicSize;
uniform sampler2D uPicA, uPicB, uPicDA, uPicDB;
uniform vec3  uPicEyeA, uPicEyeB;     // where each was painted from, from here
uniform float uPicMix;
// up and down it is closest drawn at the horizon, where the far clouds are
float pic_up(float s) { return 1.5 * s * (0.3 + 0.7 * s * s); }
float pic_at(float e) { float s = clamp(e / 1.5, -1.0, 1.0); for (int i = 0; i < 4; ++i) s -= (pic_up(s) - e) / (1.5 * (0.3 + 2.1 * s * s)); return s * 0.5 + 0.5; }
vec2 pic_uv(vec3 d) { return vec2(atan(d.z, d.x) / 6.2831853, pic_at(asin(clamp(d.y, -1.0, 1.0)))); }
// Where in a picture painted from `e` the cloud along `d` stands now: guess how far it is, look, and guess again.
vec2 pic_find(sampler2D far_, vec3 e, vec3 d, out float D) {
    D = 30000.0;
    vec2 q = vec2(0.0);
    for (int i = 0; i < 3; ++i) {
        vec3 k = normalize(d * D - e);
        q = pic_uv(k);
        // One over the distance, weighed by how much cloud there is, and of a
        // whole neighbourhood: at an outline it must not leap from the cloud to
        // the empty sky beside it, or the picture tears there.
        vec2 a = textureLod(far_, q, 4.0).rg + 0.05 * textureLod(far_, q, 6.0).rg + 0.002 * textureLod(far_, q, 8.0).rg + vec2(2.5e-7, 1e-6);
        D = clamp(dot(e + k * (a.g / a.r) * 10000.0, d), kNear, 200000.0);
    }
    return q;
}
// Smoothed between its dots, so that none shows as a square: four looks of the card's own make sixteen.
vec4 pic_soft(sampler2D s, vec2 q) {
    vec2 z = uPicSize, p = q * z - 0.5, i = floor(p), f = p - i;
    vec2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0, w1 = (4.0 - 6.0 * f * f + 3.0 * f * f * f) / 6.0, w3 = f * f * f / 6.0, w2 = 1.0 - w0 - w1 - w3;
    vec2 a = w0 + w1, b = w2 + w3, u = (i - 0.5 + w1 / a) / z, v = (i + 1.5 + w3 / b) / z;
    return (textureLod(s, u, 0.0) * a.x + textureLod(s, vec2(v.x, u.y), 0.0) * b.x) * a.y + (textureLod(s, vec2(u.x, v.y), 0.0) * a.x + textureLod(s, v, 0.0) * b.x) * b.y;
}

float cam_r_km() { return (EARTH_R + uCamWorld.y) * 0.001; }

vec3 light_at(vec3 prel) {
    vec3 c = prel + vec3(0.0, EARTH_R + uCamWorld.y, 0.0);
    float r = length(c);
    return uLightIllum * transmittance(r * 0.001, dot(c / r, uLightDir));
}

// The slab [uHMin, uHMax] along the ray, respecting the earth's curve.
vec2 slab(vec3 rd) {
    vec3 ro = vec3(0.0, EARTH_R + uCamWorld.y, 0.0);
    float rmin = EARTH_R + uHMin, rmax = EARTH_R + uHMax;
    vec2 outer = ray_sphere(ro, rd, rmax);
    vec2 inner = ray_sphere(ro, rd, rmin);
    float alt = uCamWorld.y;
    float t0, t1;
    if (alt < uHMin) {
        if (inner.y < 0.0) return vec2(1.0, -1.0);
        t0 = inner.y;
        t1 = outer.y;
    } else if (alt > uHMax) {
        if (outer.y < 0.0 || outer.x < 0.0) return vec2(1.0, -1.0);
        t0 = outer.x;
        t1 = inner.x > 0.0 ? inner.x : outer.y;
    } else {
        t0 = 0.0;
        t1 = inner.x > 0.0 ? inner.x : outer.y;
    }
    return vec2(t0, t1);
}

float light_march(vec3 p, vec3 L) {
#ifdef X_LM
    return 1.0;
#endif
#ifdef X_GY
    float was = gSmall;
#endif
    float od = 0.0, t = 0.0, dt = 40.0, hf;
    for (int i = 0; i < 6; ++i) {
#if defined(X_GY) && !defined(X_FULL)
        gSmall = i < 3 ? max(was, dt * 1.5) : 0.0;     // far through the cloud only its body counts
#endif
        od += cloud_density(p + L * (t + dt * 0.5), 0.0, hf) * dt;
        t += dt;
        dt *= 1.9;
    }
#ifdef X_GY
    gSmall = was;
#endif
    return od * CLOUD_EXT;
}

// Cirrus: a thin, fibrous shell high up, combed out along the wind.
vec4 cirrus(vec3 rd, float scene_t) {
    if (uCirrus.x <= 0.0) return vec4(0.0, 0.0, 0.0, 1.0);
    vec3 ro = vec3(0.0, EARTH_R + uCamWorld.y, 0.0);
    vec2 hit = ray_sphere(ro, rd, EARTH_R + uCirrus.y);
    float t = uCamWorld.y < uCirrus.y ? hit.y : hit.x;
    if (t <= 0.0 || t > scene_t || t > 350000.0) return vec4(0.0, 0.0, 0.0, 1.0);
    vec3 p = rd * t;
    vec2 air = uCamWorld.xz + p.xz - uAirOffset;
    vec2 a = vec2(dot(air, uCirrusDir), dot(air, vec2(-uCirrusDir.y, uCirrusDir.x)));
    float n = texture(uNoiseBase, vec3(a.x / 60000.0, 0.37, a.y / 9000.0)).g;
    n = n * 0.7 + texture(uNoiseBase, vec3(a.x / 17000.0, 0.61, a.y / 2600.0)).b * 0.3;
    float d = saturate(remap(n, 1.0 - uCirrus.x * 0.8, 1.0, 0.0, 1.0));
    d *= smoothstep(350000.0, 120000.0, t);
    float alpha = d * 0.55;
    float c = dot(rd, uLightDir);
    vec3 sun = light_at(p) * (hg(c, 0.65) * 0.7 + hg(c, -0.2) * 0.3) * 3.0;
    vec3 amb = texelFetch(uProbe, ivec2(1, 0), 0).rgb * 1.2;
    vec3 col = (sun + amb) * alpha;
    vec3 S, T;
    aerial(vUV, t, S, T);
    return vec4(col * T + S * alpha, 1.0 - alpha);
}

void main() {
    vec2 ndc = vUV * 2.0 - 1.0;
    vec3 rd = normalize(uCamBasis * vec3(mix(uTanLo, uTanHi, ndc * 0.5 + 0.5), -1.0));
    bool painting = uPass == 3.0;
    if (painting) {
        float az = gl_FragCoord.x / uPicSize.x * 6.2831853, el = pic_up(gl_FragCoord.y / uPicSize.y * 2.0 - 1.0);
        rd = vec3(cos(el) * cos(az), sin(el), cos(el) * sin(az));
    }

    // nearest surface under this low-res pixel (conservative: the closest of
    // the full-res pixels it covers)
    vec2 fp = vUV * uFullRes;
    ivec2 ip = ivec2(uPass == 1.0 ? fp - 0.5 : fp);
    // March to the farthest surface in this texel's footprint, and past the
    // aircraft altogether: the composite decides per pixel whether a cloud
    // is in front of what it shows (see composite.frag).
    ivec2 mx = ivec2(uFullRes) - 1;
    float scene_t = texelFetch(uDistTex, ip, 0).r;
    scene_t = max(scene_t, texelFetch(uDistTex, min(ip + ivec2(1, 0), mx), 0).r);
    scene_t = max(scene_t, texelFetch(uDistTex, min(ip + ivec2(0, 1), mx), 0).r);
    scene_t = max(scene_t, texelFetch(uDistTex, min(ip + ivec2(1, 1), mx), 0).r);
    if (painting || scene_t < uAircraftReach) scene_t = 1e7;

    vec4 ci = cirrus(rd, scene_t);
    bool cirrus_behind = uCamWorld.y < uCirrus.y;

    vec2 tr = slab(rd);
    float t0 = max(tr.x, painting ? kNear : 0.0), t1 = min(min(tr.y, scene_t), painting || uFarOn < 0.5 ? uMaxDist : kFar);
    vec3 S = vec3(0.0);
    float T = 1.0;
    float tw = 0.0, ww = 0.0;
    vec4 xs = vec4(0.0);
    int guards = 0;
    float last_od = -1.0, owed = 0.0;

    // The neighbours' rays, in a form good for any step.
    const float C = 400.0;
    float k = pow((max(t1, t0 + 1.0) + C) / (t0 + C), 1.0 / float(uSteps)) - 1.0;
    float jitter = ign(gl_FragCoord.xy, uFrame);
    float lk = log(1.0 + k), ls0 = log((t0 + (t0 + C) * k * jitter + C) * (1.0 + k * 0.5));
    vec4 nx = vec4(dFdx(rd), dFdx(ls0)), ny = vec4(dFdy(rd), dFdy(ls0));
    vec2 nk = vec2(dFdx(lk), dFdy(lk));
    // one ray for four still wants the noise as sharp as a pixel's own ray
    if (uPass == 1.0) { nx.xyz *= 0.5; ny.xyz *= 0.5; }
    float marched = 1.0;
    if (uPass == 2.0) {
        ivec2 lm = textureSize(uLowC, 0) - 1, lc = ivec2(gl_FragCoord.xy) / 2;
        vec4 lo = vec4(1e9), hi = vec4(-1e9);
        float dlo = 1e9, dhi = 0.0, slo = 1e9, shi = 0.0;
        for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x) {
            ivec2 q = clamp(lc + ivec2(x, y), ivec2(0), lm);
            vec4 c = texelFetch(uLowC, q, 0);
            float d = texelFetch(uLowD, q, 0).r;
            float sd = texelFetch(uDistTex, min(q * 2 + 1, mx), 0).r;
            lo = min(lo, c); hi = max(hi, c); dlo = min(dlo, d); dhi = max(dhi, d); slo = min(slo, sd); shi = max(shi, sd);
        }
        float lum = max(max(hi.r, hi.g), hi.b);
        vec3 rg = hi.rgb - lo.rgb;
        bool solid = hi.a < 0.02, empty = lo.a > 0.985;
        // smooth: as thick all round, as bright all round, one cloud at one
        // distance, and nothing standing in it that cuts it short
        bool smooth_ = hi.a - lo.a < X_DT && max(max(rg.r, rg.g), rg.b) < X_DC * lum + 0.003
                    && (empty || dhi < dlo * X_DD) && (solid || empty || shi < slo * 1.25);
        if (smooth_) {
            vec2 lp = gl_FragCoord.xy * 0.5;
            frag = textureLod(uLowC, lp / vec2(lm + 1), 0.0);
            fragDepth = vec4(empty ? min(scene_t, 1e6) : textureLod(uLowD, lp / vec2(lm + 1), 0.0).r, 0.0, 0.0, 1.0);
#ifdef X_SHOW
            frag = vec4(0.0, 0.3 * (1.0 - frag.a), 0.0, frag.a);
#endif
#ifdef X_STAT
            frag = vec4(0.0);
#endif
            return;
        }
    }
    if (t1 > t0) {
        // Ambient inside a cloud is not the blue of the sky: most of the
        // light arriving from all round has been scattered many times by
        // the cloud itself, and it was sunlight to begin with.
        vec3 key_cam = texelFetch(uProbe, ivec2(3, 0), 0).rgb;
        vec3 sky_up = texelFetch(uProbe, ivec2(1, 0), 0).rgb;
        vec3 amb_top = sky_up * 0.55 + key_cam * 0.09;
        vec3 amb_bot = texelFetch(uProbe, ivec2(2, 0), 0).rgb * 0.55 + key_cam * 0.025 + uCityGlow;
        float cos_t = dot(rd, uLightDir);
        // dual-lobe phase: a strong forward peak (the silver lining) and a
        // little back-scatter
        float ph0 = mix(hg(cos_t, 0.82), hg(cos_t, -0.25), 0.25);

        float t = t0 + (t0 + C) * k * jitter;
        int lvl = 5, i = 0;
        vec2 gdir = rd.xz * (512.0 / uWMSize), g0 = (uCamWorld.xz - uAirOffset - uWMCenter) * (512.0 / uWMSize) + 256.0;
        vec2 inv = 1.0 / mix(gdir, vec2(1e-9), lessThan(abs(gdir), vec2(1e-9)));
        for (int guard = 0; guard < 400; ++guard) {
            ++guards;
            if (i >= uSteps || t >= t1 || T < 0.01) break;
            float dt = (t + C) * k;
            if (uSkip > 0.5) {
                float s = t + dt * 0.5;
                vec2 g = g0 + gdir * s;
                if (any(lessThan(g, vec2(0.0))) || any(greaterThanEqual(g, vec2(512.0)))) break;
                float as = altitude_of(rd * s);
                bool leapt = false;
#ifdef X_L0
                lvl = 0;
#endif
                for (int m = lvl; m >= 0; --m) {
                    float cs = float(1 << m);
                    vec2 cell = floor(g / cs);
                    vec2 ex = ((cell + step(0.0, gdir)) * cs - g0) * inv;
                    float te = max(min(min(ex.x, ex.y), t1 + dt), s);
                    float ae = altitude_of(rd * te), dl = te - s;
                    float lo = min(as, ae) - 12.0 - dl * dl / (8.0 * EARTH_R), hi = max(as, ae) + 12.0;
                    vec4 oc = texelFetch(uOcc, ivec2(cell), m);
                    if ((hi >= -oc.x && lo <= oc.y) || (hi >= -oc.z && lo <= oc.w)) continue;
#ifdef X_NOLEAP
                    lvl = min(m + 1, 6); break;
#endif
                    float n = max(ceil(log((te + C) / (s + C)) / lk - 0.001), 1.0);
#ifdef X_ONE
                    n = 1.0;
#endif
                    i += int(n);
#ifdef X_EXACT
                    for (int j = 0; j < int(n); ++j) t += (t + C) * k;
#else
                    t = (t + C) * exp(n * lk) - C;
#endif
#ifdef X_MISS
                    { float t9 = t, hq; for (int j = 0; j < int(n); ++j) { t9 = (t9 + C) / (1.0 + k) - C; if (cloud_density(rd * (t9 + (t9 + C) * k * 0.5), 0.0, hq) > 0.0) { xs.x += 1.0; float s9 = t9 + (t9 + C) * k * 0.5, a9 = altitude_of(rd * s9); vec2 g9 = g0 + gdir * s9; vec4 o9 = texelFetch(uOcc, ivec2(floor(g9)), 0); if ((a9 >= -o9.x && a9 <= o9.y) || (a9 >= -o9.z && a9 <= o9.w)) xs.y += 1.0; if (o9.y < -1e4) xs.w += 1.0; } } xs.z += n; }
#endif
                    lvl = min(m + 1, 6);
                    leapt = true;
                    break;
                }
#ifdef X_CHECK
                leapt = false;
#endif
                if (leapt) { continue; }
                lvl = 1;
            }
            vec3 p = rd * (t + dt * 0.5);
            float hf;
#ifndef X_HWLOD
            { float sc = t + dt * 0.5 + C;
              gLod = 0.0;
              gDx = (rd + nx.xyz) * (sc * exp(nx.w + float(i) * nk.x) - C) - p;
              gDy = (rd + ny.xyz) * (sc * exp(ny.w + float(i) * nk.y) - C) - p; }
#endif
            // the fine detail fades out with distance rather than stopping
            // at a line, which would ring the camera in a change of tone
#if defined(X_GY) && !defined(X_FULL)
            gSmall = max(t * 0.008, 6.0);              // eight pixels of a 1200-line screen
#endif
            float d = cloud_density(p, smoothstep(70000.0, 10000.0, t), hf);
            // and the deck itself thins away over the last quarter of the
            // march: stopping at the limit leaves its far edge as a hard
            // stepped line across the sky
            d *= smoothstep(uMaxDist, uMaxDist * 0.4, t);
            float rd_ = rain_density(p);
            // the one takes over from the other gradually
            if (painting) { float g = smoothstep(kNear, kFar, t); d *= g; rd_ *= g; }
            else if (uFarOn > 0.5) { float g = smoothstep(kFar, kNear, t); d *= g; rd_ *= g; }
#ifdef X_STAT
            { vec2 a2 = uCamWorld.xz + p.xz - uAirOffset; vec2 uv2 = (a2 - uWMCenter) / uWMSize + 0.5; vec4 w2 = weather_at(a2); float al = altitude_of(p);
              float lt = uLow0.x + (uLow0.y - uLow0.x) * (uLow0.w < 0.3 ? mix(0.55, 1.05, w2.g) : mix(0.35, 1.0, w2.g)); float lm = uMid0.x + (uMid0.y - uMid0.x) * (uMid0.w < 0.3 ? 0.95 : 0.87);
              bool e1 = w2.r >= 0.01 && al >= uLow0.x && al <= lt, e2 = uMid0.z > 0.0 && w2.b >= 0.01 && al >= uMid0.x && al <= lm;
              xs += vec4(1.0, (e1 || e2) ? 1.0 : 0.0, d > 0.0 ? 1.0 : 0.0, max(abs(uv2.x - 0.5), abs(uv2.y - 0.5)) > 0.5 ? 1.0 : 0.0); }
#endif
#ifdef X_COUNT
            xs.x += 1.0; if (d > 0.0) xs.z += 1.0;
#endif
            if (d > 0.0 || rd_ > 0.0) {
                float sigma = d * CLOUD_EXT + rd_;
                vec3 sunL = light_at(p);
                vec3 Ls = vec3(0.0);
                if (d > 0.0) {
#ifdef X_GY
                    // a point that hardly shows takes its light from the last that did
                    float shows = T * (1.0 - exp(-sigma * dt));
                    owed += shows;
                    if (last_od < 0.0 || owed > 0.07) { last_od = light_march(p, uLightDir); owed = 0.0; }
                    float od = last_od;
#else
                    float od = light_march(p, uLightDir);
#endif
                    // multiple scattering as a few octaves of fainter, wider,
                    // less absorbed single scattering (Wrenninge)
                    float a = 1.0, b = 1.0, c = 1.0, ms = 0.0;
                    for (int o = 0; o < 4; ++o) {
                        ms += b * mix(hg(cos_t * c, 0.82 * c), hg(cos_t * c, -0.25 * c), 0.25) * exp(-od * a);
                        a *= 0.25; b *= 0.7; c *= 0.5;
                    }
                    ms *= 1.6;
                    // powder: the dark edges of a sunlit heap
                    float powder = 1.0 - exp(-d * CLOUD_EXT * 120.0);
                    powder = mix(1.0, powder, saturate(0.5 - 0.5 * cos_t) * 0.8);
                    Ls = sunL * ms * powder;
                    // deeper in the layer it is darker: without that the
                    // crevices between cells fill with ambient and the deck
                    // flattens into an even field
                    Ls += mix(amb_bot, amb_top, saturate(hf * 1.2)) * (0.25 + 0.8 * hf * hf);
                } else {
                    // rain: grey, lit mostly by the sky
                    Ls = sunL * hg(cos_t, 0.4) * 0.15 + mix(amb_bot, amb_top, 0.5) * 0.5;
                }
                // lightning glows through the cloud around it
                if (uFlash > 0.0) {
                    float fd = length(p - uFlashRel);
                    Ls += vec3(0.75, 0.8, 1.0) * uFlash * 60.0 * exp(-fd / 1400.0);
                }
                // the aircraft's own lights, when it is inside the cloud
                for (int l = 0; l < 4; ++l) {
                    if (uPointPos[l].w <= 0.0) continue;
                    vec3 dl = p - uPointPos[l].xyz;
                    Ls += uPointCol[l] / (dot(dl, dl) + 30.0) * (1.0 / (4.0 * PI));
                }
                float st = exp(-sigma * dt);
                vec3 integ = Ls * (1.0 - st);          // (Ls*sigma) * (1-st)/sigma
                S += T * integ;
                float w = T * (1.0 - st);
                tw += w * t;
                ww += w;
                T *= st;
            }
            t += dt;
            ++i;
        }
    }
    if (painting) {
        frag = vec4(S, T);
        float a = 1.0 - T;
        fragDepth = ww > 0.0 ? vec4(a * 10000.0 / (tw / ww), a, 0.0, 1.0) : vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    // aerial perspective between the camera and the cloud
    if (ww > 0.0) {
        vec3 aS, aT;
        aerial(vUV, tw / ww, aS, aT);
        S = S * aT + aS * (1.0 - T);
    }
    float nearD = ww > 0.0 ? tw / ww : 0.0, nearA = 1.0 - T;
    if (uFarOn > 0.5 && T > 0.004) {
        float DA, DB;
        vec2 qa = pic_find(uPicDA, uPicEyeA, rd, DA), qb = pic_find(uPicDB, uPicEyeB, rd, DB);
        vec4 f = mix(pic_soft(uPicA, qa), pic_soft(uPicB, qb), uPicMix);
        float D = mix(DA, DB, uPicMix), seen = scene_t > 1e6 ? 1.0 : smoothstep(D * 0.96, D * 1.04, scene_t);
        f = mix(vec4(0.0, 0.0, 0.0, 1.0), f, seen);
        if (f.a < 0.9995) {
            vec3 aS, aT;
            aerial(vUV, D, aS, aT);
            S += T * (f.rgb * aT + aS * (1.0 - f.a));
            float w = T * (1.0 - f.a);
            tw += w * D; ww += w;
            T *= f.a;
        }
    }
    // cirrus sits behind the clouds when we are below it, in front above it
    if (cirrus_behind) {
        S += T * ci.rgb;
        T *= ci.a;
    } else {
        S = ci.rgb + ci.a * S;
        T *= ci.a;
    }
    frag = vec4(S, T);
    // where the cloud is along the ray, for the temporal pass to reproject by
    fragDepth = vec4(ww > 0.0 ? tw / ww : min(scene_t, 1e6), 0.0, 0.0, 1.0);
#ifdef X_SHOW
    if (uPass == 2.0) frag.rgb = mix(frag.rgb, vec3(0.5, 0.0, 0.0), 0.7);
#endif
#ifdef X_COUNT
    frag = vec4(xs.x, xs.z, float(guards), 1.0);
#endif
#if defined(X_STAT) || defined(X_MISS)
    frag = vec4(1.0, xs.yzw);
#endif
}
