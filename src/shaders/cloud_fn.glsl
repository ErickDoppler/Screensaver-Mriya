// Cloud density: shared by the cloud march, the cloud-shadow map and the
// probe. Positions are camera-relative metres; the earth curves away under
// them, so a point's altitude is its distance from the earth's centre, not
// its y.

uniform sampler3D uNoiseBase;     // 128^3 Perlin-Worley + Worley fbm
uniform sampler3D uNoiseDetail;   // 32^3 Worley fbm
uniform sampler2D uWeatherMap;    // R low cover, G low height, B mid cover, A rain

uniform vec2  uAirOffset;         // how far the air mass has drifted
uniform vec2  uWMCenter;          // weather map centre, air-mass metres
uniform float uWMSize;            // weather map side, metres
uniform vec4  uLow0, uLow1;       // base, top, cover, type | density, scale km, erosion, -
uniform vec4  uMid0, uMid1;
uniform float uRain;              // rain / snow intensity, 0..1
uniform float uTime;
uniform vec2  uShearDir;          // where the anvils are blown

const float CLOUD_EXT = 0.045;    // extinction per metre at density 1

// How far the sample moves to the next pixel across and up, metres. The mip
// level comes from these, not from the hardware: rays that leap do not keep
// step with their neighbours.
vec3 gDx = vec3(0.0), gDy = vec3(0.0);
float gLod = -1.0;            // below 0: the hardware decides
vec4 noise_base(vec3 q, vec3 per_m) {
    if (gLod < 0.0) return texture(uNoiseBase, q);
    vec3 a = gDx * per_m * 128.0, b = gDy * per_m * 128.0;
    return textureLod(uNoiseBase, q, gLod + 0.5 * log2(max(max(dot(a, a), dot(b, b)), 1e-8)));
}
vec3 noise_detail(vec3 q, vec3 per_m) {
    if (gLod < 0.0) return texture(uNoiseDetail, q).rgb;
    vec3 a = gDx * per_m * 32.0, b = gDy * per_m * 32.0;
    return textureLod(uNoiseDetail, q, gLod + 0.5 * log2(max(max(dot(a, a), dot(b, b)), 1e-8))).rgb;
}

float altitude_of(vec3 prel) {
    vec3 c = prel + vec3(0.0, EARTH_R + uCamWorld.y, 0.0);
    return length(c) - EARTH_R;
}

vec4 weather_at(vec2 air) {
    vec2 uv = (air - uWMCenter) / uWMSize + 0.5;
    vec4 w = texture(uWeatherMap, uv);
    // past the edge of the map the weather fades to its average, so a
    // horizon at 300 km never shows the square
    vec2 e = abs(uv - 0.5) * 2.0;
    float fade = 1.0 - smoothstep(0.85, 1.0, max(e.x, e.y));
    return w * fade;
}

// Value noise with a quintic fall-off, so its slope is continuous. The
// weather map cannot serve here: it is bilinear, and the kink in its slope at
// every texel boundary shears the cloud field into facets a few hundred
// metres across - the stair-stepping on a tower's flank.
float cn2(vec2 p) {
#ifdef X_CN
    return textureLod(uWeatherMap, p * 0.01, 0.0).r;
#endif
    vec2 i = floor(p), f = p - i;
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = hash2i(ivec2(i)), b = hash2i(ivec2(i) + ivec2(1, 0));
    float c = hash2i(ivec2(i) + ivec2(0, 1)), d = hash2i(ivec2(i) + ivec2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// Vertical profile of a layer. h: 0 at the base, 1 at the top.
// type 0 stratus, 0.5 cumulus, 1 cumulonimbus.
float height_profile(float h, float type) {
    float stratus = smoothstep(0.0, 0.12, h) * (1.0 - smoothstep(0.5, 1.0, h));
    float cumulus = smoothstep(0.0, 0.1, h) * (1.0 - smoothstep(0.3, 1.0, h));
    float cb      = smoothstep(0.0, 0.05, h) * (1.0 - smoothstep(0.9, 1.0, h));
    float a = saturate(type * 2.0), b = saturate(type * 2.0 - 1.0);
    return mix(mix(stratus, cumulus, a), cb, b);
}

#ifdef X_GY
// --- clouds as The Graveyard builds them -------------------------------------
// The map says how high the heads reach; the ridges of the noise, folded up into
// heaps, make cloud of them. (After The Graveyard, Copyright (c) 2026 Andrii
// Kamlyk, MIT License.) uNoiseDetail holds its dice here.
float dice(vec3 p) { vec3 f = floor(p), w = p - f; return textureLod(uNoiseDetail, (f + w * w * (3.0 - 2.0 * w) + 0.5) / 64.0, 0.0).x; }
const mat3 kAslant = mat3(0.00, 0.80, 0.60, -0.80, 0.36, -0.48, -0.60, -0.48, 0.64);
// How small a fold is worth working out: metres, from how far off it is seen.
// 0: only the cloud's body; below 0: nobody has said, and `detail` decides.
float gSmall = -1.0;
float folds(float widest, float most, float otherwise) {
    if (gSmall < 0.0) return otherwise;
    if (gSmall == 0.0) return 0.0;
    return clamp(1.0 + log(widest / gSmall) * 1.3745, 0.0, most);      // each is 2.07 times finer than the last
}
float billow(vec3 p, float fine) {
#ifdef X_NOB
    return 0.5;
#endif
    if (fine <= 0.0) return 0.5;                                           // what they come to on the whole
    // bent by a wave over a wave, and turned aslant each time: no lattice left to see
    // (gently: bent harder than this the folds are drawn out into hairs)
    p += 0.26 * sin(p.yzx * 1.13 + 1.2 * sin(p.zxy * 0.47 + vec3(0.0, 2.1, 4.2))) + 0.07 * sin(p.zxy * 2.63 + 1.1 * sin(p.xyz * 0.83));
    float s = 0.0, a = 0.5, all = 0.0;
    for (int i = 0; i < 6; ++i) {
        float w = saturate(fine - float(i));
        s += a * (w > 0.0 ? mix(0.5, 1.0 - abs(2.0 * dice(p) - 1.0), w) : 0.5);
        all += a, p = kAslant * p * 2.07 + 17.1, a *= 0.52;
    }
    return s / all;
}
float gy_big(vec4 l0, vec4 l1) { return clamp(min((l0.y - l0.x) * 0.50, l1.y * 1600.0 * 0.34), 120.0, 2600.0); }
// How far its sides bulge: a tall cloud is billows all the way up, not a curtain.
float gy_side(vec4 l0, float big) { return big * 0.80 * smoothstep(0.35, 0.8, l0.w); }
vec2 gy_bulge(vec3 air3, float big) {
    vec3 q = air3 / (big * 0.95) + 5.3;
    q += 0.4 * sin(q.yzx * 1.27 + 1.5 * sin(q.zxy * 0.61));
    vec3 z = kAslant * q * 2.3 + 9.1;
    return clamp((vec2(dice(q), dice(q + 23.7)) - 0.5) * 1.45 + (vec2(dice(z), dice(z + 31.1)) - 0.5) * 0.7, -1.0, 1.0);
}
// From the edge in, thin at first: a cloud has no skin. `body` is how deep in it is.
#ifndef X_SOFT
#define X_SOFT 1.45
#endif
float gy_thick(float body) { float s = saturate(body * X_SOFT); return s * s * (1.9 - 0.9 * s); }
float gy_amp(float type) { return mix(0.95, 1.9, smoothstep(0.10, 0.60, type)); }
uniform sampler3D uVolN, uVolF;     // how deep in a head of cloud, near and fine, far and coarse
uniform vec4 uVolC, uVolH;          // their middles; foot, height, metres of a fold
float vol_density(vec3 air3, float alt, float detail) {
    float y = (alt - uVolH.x) / uVolH.y;
    if (y <= 0.0 || y >= 1.0) return 0.0;
    vec2 a = (air3.xz - uVolC.xy) / 46080.0, b = (air3.xz - uVolC.zw) / 184320.0;
    float e = smoothstep(0.42, 0.48, max(abs(a.x), abs(a.y))), body = 0.0;
    if (e < 1.0) body = textureLod(uVolN, vec3(a + 0.5, y), 0.0).r;
    if (e > 0.0) body = mix(body, textureLod(uVolF, vec3(b + 0.5, y), 0.0).r, e);
    if (body < -0.72) return 0.0;
    body += (billow(air3 / uVolH.z + vec3(0.0, -uTime * 0.004, 0.0), folds(uVolH.z, 5.5, mix(3.0, 5.0, detail))) - 0.62) * 2.0;
    return gy_thick(body) * smoothstep(0.0, 0.05, y) * smoothstep(1.0, 0.90, y);
}
float layer_density(vec3 air3, float alt, vec4 l0, vec4 l1, float top, float unused_, float detail) {
    if (l1.w > 0.5) return vol_density(air3, alt, detail) * l1.x * clamp(330.0 / uVolH.z, 0.14, 0.9);
    float H = l0.y - l0.x, u = (alt - l0.x) / H;
    if (top < 0.03 || u < 0.0 || u > 1.5) return 0.0;
    float big = gy_big(l0, l1), amp = gy_amp(l0.w) * mix(0.45, 1.0, smoothstep(0.06, 0.40, top)), body = min((top - u) * H / big, 1.1);
    if (body < -0.40 * amp) return 0.0;
    vec3 q = air3;
    q.xz += uShearDir * u * u * big * 0.8;                       // it leans with the wind
    q = q / (big * 1.15) + vec3(0.0, -uTime * 0.003, 0.0);      // and boils upward
    body += (billow(q, folds(big * 1.15, 5.5, mix(3.0, 5.5, detail))) - 0.60) * amp;
    float d = gy_thick(body) * smoothstep(0.0, 0.08, u) * smoothstep(0.03, 0.20, top);
    return d * l1.x * clamp(320.0 / big, 0.18, 1.6);
}
#else
// `detail` is how much of the fine erosion to apply, 0 to 1: a hard switch
// between on and off draws a visible ring round the camera where the tone
// changes, so it is faded with distance instead.
float layer_density(vec3 air3, float alt, vec4 l0, vec4 l1, float cover_map,
                    float height_map, float detail) {
    float base = l0.x, top = l0.y, type = l0.w;
    // each cloud reaches its own height: cumulus towers do not end flat
    // Each cloud reaches its own height - a flat layer included: held to one
    // level, a deck's top is a dead flat ceiling and the eye reads it at once.
    float local_top = base + (top - base) * (type < 0.3 ? mix(0.55, 1.05, height_map)
                                                        : mix(0.35, 1.0, height_map));
    if (alt < base || alt > local_top || cover_map < 0.01) return 0.0;
    float h = (alt - base) / max(local_top - base, 1.0);
    float scale = l1.y * 3000.0;
    // The noise the shapes come from is a texture that repeats every `scale`
    // metres, and across a deck tens of kilometres wide that grid of
    // identical clumps is what the eye picks out. Sliding the lookup about
    // breaks the grid.
    //
    // A flat layer gets it everywhere. Heaped cloud does not: dragging a
    // tower sideways bends it against the wind and shows as steps down its
    // flank. It gets the plain lookup, and the drag only in occasional
    // regions - where a mass of air is rising or sinking, and the cloud in it
    // is twisted and sheared.
    // Two drags, and they do different jobs.
    //
    // The slow one, over tens of kilometres, every layer gets. It slides the
    // tile about bodily - whole clouds move together, nothing is sheared, no
    // tower leans - and that alone is enough to kill the repeat in big
    // heaped masses.
    vec2 qs = air3.xz / (scale * 9.0);
    air3.xz += (vec2(cn2(qs), cn2(qs + 3.1)) - 0.5) * scale * 1.7;
    //
    // The quick one makes the swirls. A flat layer gets it everywhere.
    // Heaped cloud would be bent against the wind by it, so it only comes in
    // where a mass of air is rising or sinking, and gently.
    float flatness = 1.0 - smoothstep(0.22, 0.5, type);
    vec2 q = air3.xz / (scale * 2.4);
    float region = cn2(q * 0.42 + 11.3);
    float updraught = smoothstep(0.60, 0.88, region) + smoothstep(0.40, 0.12, region);
    float amt = mix(min(updraught, 1.0) * 0.45, 1.0, flatness);
    if (amt > 0.001) {
        vec2 w2 = vec2(cn2(q), cn2(q + 5.7)) - 0.5;
        air3.xz += w2 * scale * 1.15 * amt;
    }

    // anvils: the tops of storms spread out and are blown downwind
    float anvil = smoothstep(0.62, 0.95, h) * saturate(type * 3.0 - 2.0);
    air3.xz += uShearDir * h * h * 4000.0 * saturate(type * 2.0 - 1.0);
    float cover = saturate(cover_map + anvil * 0.45);

    // The vertical is sampled finer than the horizontal: a shallow layer
    // spans only a fraction of a noise cell, so its top comes out as a smooth
    // height field - gravel seen from above - instead of billowing.
    vec4 n = noise_base(vec3(air3.x, air3.y * 1.7, air3.z) / scale, vec3(1.0, 1.7, 1.0) / scale);
    float lowfreq = n.g * 0.625 + n.b * 0.25 + n.a * 0.125;
    float shape = saturate(remap(n.r, lowfreq - 1.0, 1.0, 0.0, 1.0));
    // the tops heave: each cell reaches its own height
    shape *= height_profile(saturate(h * (1.0 + (0.55 - n.g) * 0.7)), type);
    // coverage cuts the field where it is thin; once, not twice, or a 40%
    // sky erodes to nothing
    shape = saturate(remap(shape, 1.0 - cover, 1.0, 0.0, 1.0));
    if (shape <= 0.0) return 0.0;
    if (detail > 0.001) {
        // The detail texture is its own tile, a tenth of the shape's, so it
        // repeats every few hundred metres: close to, that grid is plain to
        // see as a corduroy across the cloud. It gets its own drag, over a
        // few kilometres, which breaks it without smearing anything.
        vec3 dp = air3 / (scale * 0.11) + vec3(0.0, uTime * 0.004, 0.0);
        vec2 dq = air3.xz / (scale * 0.55);
        dp.xz += (vec2(cn2(dq), cn2(dq + 9.3)) - 0.5) * 1.1;
        vec3 dn = noise_detail(dp, vec3(1.0 / (scale * 0.11)));
        float dfbm = dn.r * 0.625 + dn.g * 0.25 + dn.b * 0.125;
        // wispy underneath, cauliflower on top
        float mod_ = mix(dfbm, 1.0 - dfbm, saturate(h * 6.0));
        shape = saturate(remap(shape, mod_ * l1.z * 1.2 * detail, 1.0, 0.0, 1.0));
    }
    return shape * l1.x * 2.2;
}

#endif
// Density at a camera-relative point. `detail` 0 is the cheap version the
// light march uses; between 0 and 1 the fine erosion fades in.
float cloud_density(vec3 prel, float detail, out float hfrac) {
    float alt = altitude_of(prel);
    vec2 air = uCamWorld.xz + prel.xz - uAirOffset;
    vec3 air3 = vec3(air.x, alt, air.y);
#ifdef X_GY
    { float big = gy_big(uLow0, uLow1), side = gy_side(uLow0, big);
      if (uLow1.w < 0.5 && side > 0.0 && alt > uLow0.x && alt < uLow0.y * 1.3) air += gy_bulge(air3, big) * side * smoothstep(0.0, 0.12, (alt - uLow0.x) / (uLow0.y - uLow0.x)); }
#endif
    vec4 w = weather_at(air);
    float d = layer_density(air3, alt, uLow0, uLow1, w.r, w.g, detail);
    if (uMid0.z > 0.0)
        d += layer_density(air3 + vec3(5000.0, 0.0, 3000.0), alt, uMid0, uMid1, w.b, 0.8, detail);
    hfrac = saturate((alt - uLow0.x) / max(uLow0.y - uLow0.x, 1.0));
    return d;
}

// Rain (or snow) falling out of the base of the low layer: thin, grey,
// visible as curtains against the light.
float rain_density(vec3 prel) {
    if (uRain <= 0.0) return 0.0;
    float alt = altitude_of(prel);
    if (alt > uLow0.x + 200.0) return 0.0;
    vec2 air = uCamWorld.xz + prel.xz - uAirOffset;
    // rain falls and the wind leans the shafts
    float lean = (uLow0.x - alt) * 0.25;
    vec4 w = weather_at(air + uShearDir * lean);
    float shaft = w.a * smoothstep(uLow0.x + 200.0, uLow0.x - 100.0, alt);
    float streak = texture(uNoiseBase, vec3(air.x / 2500.0, alt / 9000.0, air.y / 2500.0)).g;
    return shaft * mix(0.5, 1.2, streak) * 0.004;
}
