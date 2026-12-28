// Two skies at once. When the weather changes, the new one comes in behind a
// front that crosses the sky: ahead of it still stands the old. Each spot
// belongs to one of them; pick() says which. Heaped clouds are not cut by the
// line: each belongs whole to one sky, and is put only in that sky's tables.
uniform vec4  uLow0A, uLow1A, uMid0A, uMid1A;   // base, top, cover, type | density, scale km, erosion, stands in heads
uniform vec4  uLow0B, uLow1B, uMid0B, uMid1B;
uniform vec2  uRainAB;            // rain / snow intensity, 0..1
uniform vec4  uFront;             // which way it goes, where the line is (air-mass metres), its measure: 0 there is none
vec4  uLow0, uLow1, uMid0, uMid1; // the sky at the spot last picked
float uRain;
bool  gNew;
void pick(vec2 air) {
    gNew = false;
    if (uFront.w > 0.0) {
        float x = (dot(air, uFront.xy) - uFront.z) / uFront.w;
        // a ragged line, not a ruled one
        x += 0.17 * sin(air.x * 0.00031 + 2.0 * sin(air.y * 0.00013)) + 0.17 * sin(air.y * 0.00027 + 1.7 * sin(air.x * 0.00017) + 1.3);
        gNew = x < 0.0;
    }
    if (gNew) { uLow0 = uLow0B; uLow1 = uLow1B; uMid0 = uMid0B; uMid1 = uMid1B; uRain = uRainAB.y; }
    else      { uLow0 = uLow0A; uLow1 = uLow1A; uMid0 = uMid0A; uMid1 = uMid1A; uRain = uRainAB.x; }
}
