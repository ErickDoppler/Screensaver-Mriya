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
// the layers themselves come from front.glsl: pick(air) first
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
float gy_thick(float body) { float s = saturate(body); return s * s * (1.9 - 0.9 * s); }
float gy_amp(float type) { return mix(0.95, 1.9, smoothstep(0.10, 0.60, type)); }
uniform sampler3D uVolNA, uVolFA, uVolNB, uVolFB;     // how deep in a head of cloud, near and fine, far and coarse; the old sky's, the new
uniform vec4 uVolCA, uVolHA, uVolCB, uVolHB;          // their middles; foot, height, metres of a fold
float vol_density(vec3 air3, float alt, float detail, bool new_) {
    vec4 H = new_ ? uVolHB : uVolHA, C = new_ ? uVolCB : uVolCA;
    float y = (alt - H.x) \/ H.y;
    if (y <= 0.0 || y >= 1.0) return 0.0;
    vec2 a = (air3.xz - C.xy) \/ 46080.0, b = (air3.xz - C.zw) \/ 184320.0;
    float e = smoothstep(0.42, 0.48, max(abs(a.x), abs(a.y))), body = 0.0;
    if (e < 1.0) body = new_ ? textureLod(uVolNB, vec3(a + 0.5, y), 0.0).r : textureLod(uVolNA, vec3(a + 0.5, y), 0.0).r;
    if (e > 0.0) body = mix(body, new_ ? textureLod(uVolFB, vec3(b + 0.5, y), 0.0).r : textureLod(uVolFA, vec3(b + 0.5, y), 0.0).r, e);
    if (body < -0.72) return 0.0;
    body += (billow(air3 \/ H.z + vec3(0.0, -uTime * 0.004, 0.0), folds(H.z, 5.5, mix(3.0, 5.0, detail))) - 0.62) * 2.0;
    return gy_thick(body) * smoothstep(0.0, 0.05, y) * smoothstep(1.0, 0.90, y);
}
\/\/ The heads of one sky, wherever they are: they are not cut at the line.
float heads_of(vec3 air3, float alt, vec4 l1, float size, float detail, bool new_) {
    return l1.w > 0.5 ? vol_density(air3, alt, detail, new_) * l1.x * clamp(330.0 \/ size, 0.14, 0.9) : 0.0;
}
float layer_density(vec3 air3, float alt, vec4 l0, vec4 l1, float top, float unused_, float detail) {
    if (l1.w > 0.5) return 0.0;                 // it stands in heads: see heads_of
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
// Density at a camera-relative point. `detail` 0 is the cheap version the
// light march uses; between 0 and 1 the fine erosion fades in.
float cloud_density(vec3 prel, float detail, out float hfrac) {
    float alt = altitude_of(prel);
    vec2 air = uCamWorld.xz + prel.xz - uAirOffset;
    pick(air);
    vec3 air3 = vec3(air.x, alt, air.y);
    { float big = gy_big(uLow0, uLow1), side = gy_side(uLow0, big);
      if (uLow1.w < 0.5 && side > 0.0 && alt > uLow0.x && alt < uLow0.y * 1.3) air += gy_bulge(air3, big) * side * smoothstep(0.0, 0.12, (alt - uLow0.x) / (uLow0.y - uLow0.x)); }
    vec4 w = weather_at(air);
    float d = layer_density(air3, alt, uLow0, uLow1, w.r, w.g, detail);
    d += heads_of(air3, alt, uLow1A, uVolHA.z, detail, false);
    if (uFront.w > 0.0) d += heads_of(air3, alt, uLow1B, uVolHB.z, detail, true);
    if (uMid0.z > 0.0)
        d += layer_density(air3 + vec3(5000.0, 0.0, 3000.0), alt, uMid0, uMid1, w.b, 0.8, detail);
    hfrac = saturate((alt - uLow0.x) / max(uLow0.y - uLow0.x, 1.0));
    return d;
}

// Rain (or snow) falling out of the base of the low layer: thin, grey,
// visible as curtains against the light.
float rain_density(vec3 prel) {
    if (max(uRainAB.x, uRainAB.y) <= 0.0) return 0.0;
    float alt = altitude_of(prel);
    vec2 air = uCamWorld.xz + prel.xz - uAirOffset;
    pick(air);
    if (uRain <= 0.0 || alt > uLow0.x + 200.0) return 0.0;
    // rain falls and the wind leans the shafts
    float lean = (uLow0.x - alt) * 0.25;
    vec4 w = weather_at(air + uShearDir * lean);
    float shaft = w.a * smoothstep(uLow0.x + 200.0, uLow0.x - 100.0, alt);
    float streak = texture(uNoiseBase, vec3(air.x / 2500.0, alt / 9000.0, air.y / 2500.0)).g;
    return shaft * mix(0.5, 1.2, streak) * 0.004;
}
