// The weather map: a square of the sky around the aircraft, fixed to the
// moving air mass, saying how much of it the clouds may fill, how tall each
// tower gets, and where it rains. The 3D noise does the shapes; this decides
// where there is anything at all, so a 40% sky has clusters and clearings
// instead of an even sprinkle.
in vec2 vUV;
out vec4 frag;

uniform vec2  uWMCenter;
uniform float uWMSize;
uniform vec4  uLow0, uLow1, uMid0, uMid1;
uniform float uRain;
uniform float uSeedW;
uniform vec2  uShearDir;          // the wind: cloud streets line up with it

float wnoise(vec2 p) {
    vec2 i = floor(p), f = p - i;
    vec2 u = f * f * (3.0 - 2.0 * f);
    float a = hash2i(ivec2(i)), b = hash2i(ivec2(i) + ivec2(1, 0));
    float c = hash2i(ivec2(i) + ivec2(0, 1)), d = hash2i(ivec2(i) + ivec2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
float wfbm(vec2 p) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 5; ++i) { s += a * wnoise(p); p = mat2(0.8, 0.6, -0.6, 0.8) * p * 2.02; a *= 0.5; }
    return s;   // ~0..1
}
// distance to the nearest cell centre, for storm cells
float cells(vec2 p) {
    vec2 i = floor(p), f = p - i;
    float d = 9.0;
    for (int y = -1; y <= 1; ++y)
    for (int x = -1; x <= 1; ++x) {
        vec2 o = vec2(x, y);
        vec2 c = i + o;
        vec2 h = vec2(hash2i(ivec2(c)), hash2i(ivec2(c) + ivec2(71, 13)));
        // not every cell holds a storm
        float alive = step(0.35, hash2i(ivec2(c) + ivec2(5, 9)));
        d = min(d, length(o + h - f) + (1.0 - alive) * 9.0);
    }
    return d;
}

// The mesoscale: a deck is not an even field of cells. It gathers into
// patches and is ribbed by waves tens of kilometres long, which cross and
// interfere - thick where two crests meet, torn open where two troughs do.
// Without this a solid deck is one size of bump repeated to the horizon,
// which is what gives it away.
//
// Five trains, from 5 km to 70 km, each on its own heading and each bent by
// a slow noise so its crests wander and break rather than ruling the sky in
// straight lines.
float wave_field(vec2 air) {
    float s = 0.0, wsum = 0.0;
    for (int i = 0; i < 7; ++i) {
        float fi = float(i);
        uint sd = uint(i) * 7919u + uint(uSeedW * 13.0) + 31u;
        // no two trains alike: wavelengths from about 4 to 70 km, each
        // jittered off the ladder so they do not beat into a regular pattern
        float lam = 4200.0 * pow(1.52, fi) * (0.72 + 0.62 * hash1(sd + 3u));
        float ang = hash1(sd) * 6.2831853;
        vec2 d = vec2(cos(ang), sin(ang));
        // each train wanders - its crests bend and break - and comes and goes
        // over tens of kilometres, so none of them rules the whole sky and
        // nothing repeats
        float bend = (wnoise(air / (lam * 1.4) + fi * 3.7 + uSeedW) - 0.5) * 3.6;
        float amp = wnoise(air / (lam * 6.0) + fi * 11.3 + uSeedW * 0.3);
        amp *= amp;
        float ph = dot(air, d) / lam + bend;
        float w = (0.25 + 1.5 * amp) / (0.8 + fi * 0.28);
        s += w * (0.5 + 0.5 * sin(ph * 6.2831853));
        wsum += w;
    }
    return s / max(wsum, 1e-3);
}

float meso(vec2 air, float salt) {
    float patches = saturate(wfbm(air / 26000.0 + salt + uSeedW * 0.7) * 1.5 - 0.25);
    float waves = wave_field(air + salt * 1000.0);
    return saturate(mix(patches, waves, 0.6) * 1.3 - 0.15);
}

float coverage(vec2 air, float cover, float type, float scale_km, float salt) {
    if (cover <= 0.0) return 0.0;
    float s = scale_km * 1000.0;
    vec2 p = air / (s * 4.0) + salt + uSeedW;
    float n = wfbm(p);
    // clusters: the global cover shifts where the field is cut
    float spread = 0.22 + 0.25 * (1.0 - abs(cover * 2.0 - 1.0));
    float c = saturate(remap(n, 1.0 - cover - spread * 0.5, 1.0 - cover + spread * 0.5, 0.0, 1.0));
    c = mix(c, 1.0, smoothstep(0.85, 1.0, cover));
    // even an overcast deck thins in patches and tears open here and there
    c = saturate(c * (0.42 + 0.95 * meso(air, salt * 0.7 + 3.0)));
    // Heaped cloud stays a field of separate clouds. Where the map saturates
    // the shape noise fills every gap between neighbouring cells and they
    // run together into one mass tens of kilometres across, which is not
    // what a fair-weather sky looks like.
    float conv = smoothstep(0.35, 0.7, type);
    c = min(c, mix(1.0, 0.58, conv));
    if (type > 0.75) {
        // storms come as separate cells tens of kilometres apart
        float cellc = 1.0 - smoothstep(0.15, 0.55, cells(air / (s * 4.0) + salt));
        c = mix(c, max(cellc, c * 0.35), saturate((type - 0.75) * 4.0));
    }
    return c;
}

#ifdef X_GY
// --- clouds as The Graveyard builds them -------------------------------------
// Each cloud is its own: a handful of heads of cloud, one grown out of another,
// every one thrown with its own dice. What is kept here is how high they reach
// over each spot; the folds on them are cloud_fn.glsl's.

// A random wave over a random wave: trains of no common length or heading, the
// crests of each bent by two more. Nothing in it comes round again.
float waves(vec2 p, float len, float salt) {
    float v = 0.0, a = 1.0, all = 0.0, turn = salt * 1.71 + uSeedW;
    for (int i = 0; i < 6; ++i) {
        float fi = float(i), l = len * (0.78 + 0.44 * fract(sin(salt * 12.9 + fi * 78.2) * 43758.5));
        vec2 d = vec2(cos(turn), sin(turn)), e = vec2(-d.y, d.x);
        float bend = 1.7 * sin(dot(p, e) / (l * 1.37) * 6.2831853 + fi * 5.1 + salt)
                   + 1.3 * sin(dot(p, d * 0.6 + e * 0.8) / (l * 2.71) * 6.2831853 + fi * 2.3 - salt);
        v += a * sin(dot(p, d) / l * 6.2831853 + bend + fi * 1.9 + salt * 3.0);
        all += a, a *= 0.74, len *= 0.617, turn += 2.39996 + 0.31 * fi;
    }
    return v / all;
}
float smax(float a, float b, float k) { float h = saturate(0.5 + 0.5 * (a - b) / k); return mix(b, a, h) + k * h * (1.0 - h); }
// One field of clouds, L metres to each at the most: 0 .. 1, how high over the base.
// `stand` is L over the layer's depth: no head stands taller than it is wide
float heads(vec2 p, float L, float cover, float type, float stand, int salt) {
    float turn = float(salt) * 1.13 + 0.4;
    p = mat2(cos(turn), sin(turn), -sin(turn), cos(turn)) * p / L;
    vec2 c0 = floor(p);
    float top = 0.0;
    for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x) {
        ivec2 c = ivec2(c0) + ivec2(x, y);
        float grown = smoothstep(0.0, 0.30, cover * 1.08 - hash2i(c + ivec2(salt * 131, 7)));   // (it swells as the sky fills)
        if (grown <= 0.0) continue;
        vec2 at = vec2(c) + 0.12 + 0.76 * vec2(hash2i(c + ivec2(17, salt * 71)), hash2i(c * 3 + ivec2(salt * 37, 5))) - p;
        float R = (0.40 + 0.38 * hash2i(c + ivec2(salt * 53, 91))) * grown;
        if (dot(at, at) > R * R * 2.6) continue;
        float own = hash2i(c + ivec2(29, salt * 13)), tall = mix(mix(0.62, 1.0, own), mix(0.34, 1.0, own * own), smoothstep(0.35, 0.75, type)) * (0.55 + 0.45 * grown);
        for (int k = 0; k < 7; ++k) {
            float r1 = hash2i(c * 7 + ivec2(k, salt)), r2 = hash2i(c * 5 + ivec2(salt, k * 3 + 1)), a = float(k) * 2.39996 + 6.2831853 * own;
            vec2 h = at + (k == 0 ? vec2(0.0) : vec2(cos(a), sin(a)) * R * (0.34 + 0.52 * r1));
            float rad = R * (k == 0 ? 0.62 : mix(0.26, 0.52, r2)), high = tall * (k == 0 ? 1.0 : mix(0.34, 0.90, r2 * r1 + 0.3 * r1)), q = 1.0 - dot(h, h) / (rad * rad);
            high = min(high, rad * stand * 2.1 + 0.05);
            if (q > 0.0) top = smax(top, high * pow(q, 0.42), 0.05);
        }
    }
    return top;
}
float bodies(vec2 air, float cover, float type, float scale_km, float deep, float salt) {
    if (cover <= 0.0) return 0.0;
    float L = scale_km * 1600.0;
    // everything is carried about, by long waves and by short ones over them
    vec2 p = air + vec2(waves(air, 31000.0, salt + 1.0), waves(air, 27000.0, salt + 5.0)) * 5200.0;
    p += vec2(waves(p, L * 3.3, salt + 9.0), waves(p, L * 2.9, salt + 14.0)) * L * 0.42;
    float open_ = 4.0 * cover * (1.0 - cover);
    float c = saturate(cover + waves(p, 52000.0, salt + 21.0) * (0.10 + 0.45 * open_));
    int s = int(salt) * 3 + 1;
    float top = heads(p, L, c, type, L / deep, s);
    top = smax(top, heads(p + 911.0, L * 0.47, c * 0.60, type, L * 0.47 / deep, s + 1) * mix(0.72, 0.45, smoothstep(0.3, 0.8, type)), 0.05);
    // where the sky is nearly full they stand in a deck of their own making
    float fill = smoothstep(0.52, 0.88, c);
    if (fill > 0.0) {
        float roll = 0.5 + 0.5 * waves(p, L * 2.1, salt + 33.0), swell = 0.5 + 0.5 * waves(p, 17000.0, salt + 40.0);
        top = smax(top, fill * (0.26 + 0.24 * roll + 0.26 * swell), 0.10);
    }
    return saturate(top);
}
#endif
void main() {
    vec2 air = uWMCenter + (vUV - 0.5) * uWMSize;
#ifdef X_GY
    float low_ = uLow1.w > 0.5 ? 0.0 : bodies(air, uLow0.z, uLow0.w, uLow1.y, max(uLow0.y - uLow0.x, 1.0), 0.0), mid_ = bodies(air, uMid0.z, uMid0.w, uMid1.y, max(uMid0.y - uMid0.x, 1.0), 7.0);
    frag = vec4(low_, 0.0, mid_, uRain * smoothstep(0.30, 0.62, low_) * (0.8 + 0.2 * waves(air, 5000.0, 3.0)));
    return;
#endif
    float low = coverage(air, uLow0.z, uLow0.w, uLow1.y, 0.0);
    float mid = coverage(air, uMid0.z, uMid0.w, uMid1.y, 37.0);
    // How tall each cloud grows: cloud by cloud, and over the mesoscale too,
    // so whole stretches of the deck stand higher than their neighbours.
    float height = saturate(wfbm(air / (uLow1.y * 1000.0 * 2.5) + 91.0 + uSeedW) * 1.6 - 0.25);
    height = mix(height, meso(air, 17.0), 0.45);
    // Heaped cloud stands taller where it is thickest - but a flat layer
    // does not, and holding its top up was what made an overcast deck a
    // level plain with no relief at all.
    float conv = smoothstep(0.3, 0.7, uLow0.w);
    height = max(height, smoothstep(0.55, 1.0, low) * mix(0.12, 0.75, conv));
    // rain under the densest parts
    float rain = uRain * smoothstep(0.45, 0.85, low) * mix(0.6, 1.0, wnoise(air / 3000.0 + uSeedW));
    frag = vec4(low, height, mid, rain);
}
