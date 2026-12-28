// The terrain's height function. src/terrain.c carries a line-for-line C copy
// (the flight model needs the ground's height for the soft floor and terrain
// following), so any change here has to be made there too.
//
// World x/z in metres, heights in metres above sea level. Everything is
// integer-hashed value noise: a sin() hash falls apart at the half a million
// metres the flight reaches, an integer one does not care.

uniform vec4 uT0;   // base elevation, continent amplitude, continent scale km, hill amplitude
uniform vec4 uT1;   // hill scale km, mountain amplitude, mountain scale km, mountain mask low
uniform vec4 uT2;   // mountain mask high, river strength, river scale km, dune amplitude
uniform vec4 uT3;   // snow line, tree line, biome, seed
uniform vec4 uT4;   // field size km, forest cover, town density, snow cover
uniform vec4 uT5;   // while scenery changes: the biome coming, how far it has come
uniform vec4 uU0, uU1, uU2, uU3, uU4;   // and the coming ground's own uT0..uT4

uint thash(int x, int y, uint seed) {
    uint h = (uint(x) * 0x27d4eb2du) ^ (uint(y) * 0x165667b1u) ^ seed;
    h = (h ^ (h >> 15u)) * 0x85ebca6bu;
    h = (h ^ (h >> 13u)) * 0xc2b2ae35u;
    return h ^ (h >> 16u);
}
#ifdef X_OLDHASH
float thval(int x, int y, uint s) { return float(thash(x, y, s) >> 8u) * (2.0 / 16777216.0) - 1.0; }
#else
// The lattice's random values, kept: 1024 x 1024, tiling, each seed starting
// somewhere else in it. src/terrain.c reads the same table.
uniform sampler2D uLattice;
ivec2 tstart(uint s) { uint h = s * 0x9E3779B9u; h ^= h >> 15u; return ivec2(int(h & 1023u), int((h >> 10u) & 1023u)); }
// a cell's own random number, 0..1
float thash2(ivec2 p) { return texelFetch(uLattice, p & 1023, 0).r * 0.5 + 0.5; }
#define hash2i thash2
#endif

// Value noise in [-1, 1] and its gradient.
vec3 tnoised(vec2 p, uint s) {
    vec2 i = floor(p);
    vec2 f = p - i;
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    vec2 du = 30.0 * f * f * (f * (f - 2.0) + 1.0);
    int ix = int(i.x), iy = int(i.y);
#ifdef X_OLDHASH
    float a = thval(ix, iy, s), b = thval(ix + 1, iy, s);
    float c = thval(ix, iy + 1, s), d = thval(ix + 1, iy + 1, s);
#else
    vec4 q = textureGather(uLattice, (vec2((ivec2(ix, iy) + tstart(s)) & 1023) + 1.0) / 1024.0);
    float a = q.w, b = q.z, c = q.x, d = q.y;
#endif
    float k1 = b - a, k2 = c - a, k3 = a - b - c + d;
    return vec3(a + k1 * u.x + k2 * u.y + k3 * u.x * u.y,
                du * vec2(k1 + k3 * u.y, k2 + k3 * u.x));
}
float tnoise(vec2 p, uint s) { return tnoised(p, s).x; }

const mat2 TROT = mat2(0.8, 0.6, -0.6, 0.8);

// Plain fbm, a fixed number of octaves, roughly [-1, 1].
float tfbm(vec2 p, int oct, uint s) {
    float sum = 0.0, amp = 0.5;
    for (int i = 0; i < oct; ++i) {
        sum += amp * tnoise(p, s + uint(i) * 7919u);
        p = TROT * p * 2.03;
        amp *= 0.5;
    }
    return sum;
}

// Weight of an octave of the given wavelength when nothing finer than
// minWave (metres) can be seen: 1 well above it, fading to 0 at it.
float toct(float wave, float minWave) { return clamp(wave / minWave - 1.0, 0.0, 1.0); }

// Band-limited fbm: octaves finer than minWave are dropped, smoothly.
float tfbm_lim(vec2 p, float scale_m, int oct, uint s, float minWave) {
    float sum = 0.0, amp = 0.5, wave = scale_m;
    for (int i = 0; i < oct; ++i) {
        float w = toct(wave, minWave);
        if (w <= 0.0) break;
        sum += amp * w * tnoise(p, s + uint(i) * 7919u);
        p = TROT * p * 2.0;
        wave *= 0.5;
        amp *= 0.5;
    }
    return sum;
}

// Mountains: fbm whose octaves are damped where the slope so far is steep,
// which is what gives ridges and valleys that read as eroded rather than as
// noise. Roughly [0, 1].
float tmountain(vec2 p, float scale_m, uint s, float minWave) {
    float sum = 0.0, amp = 0.5, wave = scale_m;
    vec2 d = vec2(0.0);
    for (int i = 0; i < 11; ++i) {
        float w = toct(wave, minWave);
        if (w <= 0.0) break;
        vec3 n = tnoised(p, s + uint(i) * 104729u);
        // ridged: fold the noise so the crests are sharp
        float r = 1.0 - abs(n.x);
        // the fold's slope, with its sign eased across the crest: a hard
        // sign flips the slope there, and every finer octave, eroded by the
        // slope so far, would jump - a step in the ground along each crest,
        // and in high ranges a cliff (the same in terrain.c)
        vec2 g = -(n.x / (abs(n.x) + 0.08)) * n.yz;
        d += g * amp;
        sum += w * amp * r * r / (1.0 + dot(d, d) * 1.4);
        p = TROT * p * 2.0;
        wave *= 0.5;
        amp *= 0.5;
    }
    return sum;
}

float height_one(vec2 xz, float minWave, vec4 T0, vec4 T1, vec4 T2) {
    uint seed = uint(uT3.w);
    float h = T0.x;
    // continents and basins
    float cscale = T0.z * 1000.0;
    h += T0.y * tfbm_lim(xz / cscale, cscale, 6, seed + 11u, minWave);
    // mountain ranges, only where the mask says there is a range
    if (T1.y > 0.0) {
        float mscale = T1.z * 1000.0;
        float mask = smoothstep(T1.w, T2.x, tfbm(xz / (mscale * 5.0) + 17.3, 3, seed + 23u));
        if (mask > 0.0) {
            // one range is not the next: a slow, very large field lifts some
            // and holds others down, so a distant skyline is a run of
            // different ranges rather than one crumpled pattern repeated
            // (the same in terrain.c)
            float relief = 0.55 + 0.95 * saturate(tfbm(xz / (mscale * 2.7) + 41.7, 3, seed + 29u) * 0.9 + 0.5);
            h += T1.y * mask * relief * tmountain(xz / mscale, mscale, seed + 31u, minWave);
        }
    }
    // rolling hills
    float hscale = T1.x * 1000.0;
    h += T0.w * tfbm_lim(xz / hscale + 5.1, hscale, 7, seed + 41u, minWave);
    // dunes: long crests with a steep lee side, bent by the wind
    if (T2.w > 0.0 && minWave < 900.0) {
        vec2 q = xz / 700.0;
        q += 0.9 * vec2(tnoise(q * 0.21, seed + 51u), tnoise(q * 0.21 + 7.7, seed + 52u));
        float crest = abs(tnoise(q * vec2(1.0, 0.33), seed + 53u));
        float dune = pow(1.0 - crest, 3.0) * toct(700.0, minWave);
        h += T2.w * dune * smoothstep(-0.2, 0.4, tnoise(xz / 9000.0, seed + 54u));
    }
    // rivers: the zero lines of a warped noise, cut down to the water where
    // the land is low enough for a river to wander
    if (T2.y > 0.0) {
        float rscale = T2.z * 1000.0;
        vec2 q = xz / rscale;
        q += 0.55 * vec2(tfbm(q * 1.7 + 3.1, 3, seed + 61u), tfbm(q * 1.7 + 9.2, 3, seed + 62u));
        float r = abs(tnoise(q, seed + 63u));
        float width = 0.012 * T2.y;
        float bank = smoothstep(width, width * 5.0, r);
        float low = smoothstep(900.0, 300.0, h);
        h = mix(h, mix(-6.0, h, bank), low);
    }
    return h;
}

// While the scenery changes, the heights of the old ground and the new are
// blended - never their parameters (see terrain.h).
float terrain_height(vec2 xz, float minWave) {
    float h = height_one(xz, minWave, uT0, uT1, uT2);
    if (uT5.y > 0.0) h = mix(h, height_one(xz, minWave, uU0, uU1, uU2), uT5.y);
    return h;
}

// --- the height and its slope at once ----------------------------------------
// The slope comes out of the same noise as the height, so a normal costs one
// evaluation and not three. Only the mountains, whose octaves lean on each
// other's slopes, and the dunes are still sampled either side.
vec3 tfbm_lim_g(vec2 p, float scale_m, int oct, uint s, float minWave) {
    vec3 sum = vec3(0.0);
    float amp = 0.5, wave = scale_m;
    mat2 J = mat2(1.0);
    for (int i = 0; i < oct; ++i) {
        float w = toct(wave, minWave);
        if (w <= 0.0) break;
        vec3 n = tnoised(p, s + uint(i) * 7919u);
        sum += amp * w * vec3(n.x, n.yz * J);
        p = TROT * p * 2.0;
        J = TROT * J * 2.0;
        wave *= 0.5;
        amp *= 0.5;
    }
    return sum;
}
vec3 tfbm_g(vec2 p, int oct, uint s) {
    vec3 sum = vec3(0.0);
    float amp = 0.5;
    mat2 J = mat2(1.0);
    for (int i = 0; i < oct; ++i) {
        vec3 n = tnoised(p, s + uint(i) * 7919u);
        sum += amp * vec3(n.x, n.yz * J);
        p = TROT * p * 2.03;
        J = TROT * J * 2.03;
        amp *= 0.5;
    }
    return sum;
}
float tdune(vec2 xz, float minWave, vec4 T2) {
    uint seed = uint(uT3.w);
    vec2 q = xz / 700.0;
    q += 0.9 * vec2(tnoise(q * 0.21, seed + 51u), tnoise(q * 0.21 + 7.7, seed + 52u));
    float crest = abs(tnoise(q * vec2(1.0, 0.33), seed + 53u));
    float dune = pow(1.0 - crest, 3.0) * toct(700.0, minWave);
    return T2.w * dune * smoothstep(-0.2, 0.4, tnoise(xz / 9000.0, seed + 54u));
}
// x: the height; yz: how much it rises over `e` metres east and north
vec3 height_one_g(vec2 xz, float minWave, float e, vec4 T0, vec4 T1, vec4 T2) {
    uint seed = uint(uT3.w);
    vec3 up = vec3(1.0, e, e);
    float cscale = T0.z * 1000.0;
    vec3 H = vec3(T0.x, 0.0, 0.0)
           + T0.y * tfbm_lim_g(xz / cscale, cscale, 6, seed + 11u, minWave) * vec3(1.0, vec2(e / cscale));
    if (T1.y > 0.0) {
        float ms = T1.z * 1000.0;
        vec3 f = tfbm_g(xz / (ms * 5.0) + 17.3, 3, seed + 23u);
        float t = saturate((f.x - T1.w) / (T2.x - T1.w));
        if (t > 0.0) {
            float mask = t * t * (3.0 - 2.0 * t);
            vec2 dmask = 6.0 * t * (1.0 - t) / (T2.x - T1.w) * f.yz * (e / (ms * 5.0));
            vec3 g = tfbm_g(xz / (ms * 2.7) + 41.7, 3, seed + 29u);
            float rr = g.x * 0.9 + 0.5;
            float relief = 0.55 + 0.95 * saturate(rr);
            vec2 drelief = (rr > 0.0 && rr < 1.0) ? 0.95 * 0.9 * g.yz * (e / (ms * 2.7)) : vec2(0.0);
            vec2 p = xz / ms;
            float m0 = tmountain(p, ms, seed + 31u, minWave);
            vec2 dm = vec2(tmountain(p + vec2(e / ms, 0.0), ms, seed + 31u, minWave),
                           tmountain(p + vec2(0.0, e / ms), ms, seed + 31u, minWave)) - m0;
            H += T1.y * vec3(mask * relief * m0, (dmask * relief + mask * drelief) * m0 + mask * relief * dm);
        }
    }
    float hs = T1.x * 1000.0;
    H += T0.w * tfbm_lim_g(xz / hs + 5.1, hs, 7, seed + 41u, minWave) * vec3(1.0, vec2(e / hs));
    if (T2.w > 0.0 && minWave < 900.0) {
        float d0 = tdune(xz, minWave, T2);
        H += vec3(d0, tdune(xz + vec2(e, 0.0), minWave, T2) - d0, tdune(xz + vec2(0.0, e), minWave, T2) - d0);
    }
    if (T2.y > 0.0) {
        float lt = saturate((H.x - 900.0) / -600.0);
        if (lt > 0.0) {
            float rs = T2.z * 1000.0;
            vec2 q = xz / rs;
            vec3 a = tfbm_g(q * 1.7 + 3.1, 3, seed + 61u), b = tfbm_g(q * 1.7 + 9.2, 3, seed + 62u);
            vec3 n = tnoised(q + 0.55 * vec2(a.x, b.x), seed + 63u);
            vec2 dn = n.yz + 0.55 * 1.7 * (n.y * a.yz + n.z * b.yz);
            float width = 0.012 * T2.y, bt = saturate((abs(n.x) - width) / (width * 4.0));
            float bank = bt * bt * (3.0 - 2.0 * bt);
            vec2 dbank = 6.0 * bt * (1.0 - bt) / (width * 4.0) * sign(n.x) * dn * (e / rs);
            dbank = clamp(dbank, -bank, 1.0 - bank);        // no steeper than the pixel can hold
            float low = lt * lt * (3.0 - 2.0 * lt);
            vec2 dlow = 6.0 * lt * (1.0 - lt) / -600.0 * H.yz;
            float cut = mix(-6.0, H.x, bank);
            vec2 dcut = H.yz * bank + (H.x + 6.0) * dbank;
            H = vec3(mix(H.x, cut, low), mix(H.yz, dcut, low) + (cut - H.x) * dlow);
        }
    }
    return H;
}
vec3 terrain_height_g(vec2 xz, float minWave, float e) {
    vec3 H = height_one_g(xz, minWave, e, uT0, uT1, uT2);
    if (uT5.y > 0.0) H = mix(H, height_one_g(xz, minWave, e, uU0, uU1, uU2), uT5.y);
    return H;
}
