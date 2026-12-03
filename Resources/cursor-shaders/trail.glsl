// term-mesh cursor effect: a short smear from the previous cursor position
// to the current one, in the cursor's color, fading out over TRAIL_SECONDS.
const float TRAIL_SECONDS = 0.25;
const float TRAIL_OPACITY = 0.55;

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
    if (age >= 1.0 || iPreviousCursor.z <= 0.0) {
        fragColor = base;
        return;
    }
    vec2 from = cursorCenter(iPreviousCursor);
    vec2 to = cursorCenter(iCurrentCursor);
    vec2 halfSize = iCurrentCursor.zw * 0.5;
    float d = sdSegmentBox(fragCoord, from, to, halfSize);
    float inside = 1.0 - smoothstep(0.0, 1.5, d);
    float fade = (1.0 - age) * (1.0 - age);
    float alpha = inside * fade * TRAIL_OPACITY;
    fragColor = vec4(mix(base.rgb, iCurrentCursorColor.rgb, alpha), base.a);
}
