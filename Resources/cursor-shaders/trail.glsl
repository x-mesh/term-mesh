// term-mesh cursor effect: a smear from the previous cursor position to the
// current one, in the cursor's color. Its tail slides into the cursor and
// fades out over TRAIL_SECONDS. A move shorter than MIN_DISTANCE cursor
// heights (typing, including a two-cell wide character) draws nothing, or
// every keystroke would flash a block over the cell just typed.
const float TRAIL_SECONDS = 0.25;
const float TRAIL_OPACITY = 0.55;
const float MIN_DISTANCE = 1.5;

float sdSegmentBox(vec2 p, vec2 a, vec2 b, vec2 halfSize) {
    vec2 ab = b - a;
    float h = clamp(dot(p - a, ab) / max(dot(ab, ab), 1.0), 0.0, 1.0);
    vec2 d = abs(p - (a + ab * h)) - halfSize;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
}

vec2 cursorCenter(vec4 c) {
    return c.xy + vec2(c.z, -c.w) * 0.5;
}

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec4 base = texture(iChannel0, fragCoord / iResolution.xy);
    float age = (iTime - iTimeCursorChange) / TRAIL_SECONDS;
    vec2 from = cursorCenter(iPreviousCursor);
    vec2 to = cursorCenter(iCurrentCursor);
    if (age >= 1.0 || iPreviousCursor.z <= 0.0
        || distance(from, to) < iCurrentCursor.w * MIN_DISTANCE) {
        fragColor = base;
        return;
    }
    float slide = 1.0 - (1.0 - age) * (1.0 - age) * (1.0 - age);
    vec2 tail = mix(from, to, slide);
    vec2 halfSize = iCurrentCursor.zw * 0.5;
    float d = sdSegmentBox(fragCoord, tail, to, halfSize);
    float inside = 1.0 - smoothstep(0.0, 1.5, d);
    float alpha = inside * (1.0 - age) * TRAIL_OPACITY;
    fragColor = vec4(mix(base.rgb, iCurrentCursorColor.rgb, alpha), base.a);
}
