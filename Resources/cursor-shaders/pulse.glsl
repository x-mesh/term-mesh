// term-mesh cursor effect: a ring that grows out of the cursor after it
// moves, in the cursor's color, gone after PULSE_SECONDS.
const float PULSE_SECONDS = 0.35;
const float PULSE_REACH = 14.0;
const float PULSE_OPACITY = 0.6;

float sdBox(vec2 p, vec2 center, vec2 halfSize) {
    vec2 d = abs(p - center) - halfSize;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
}

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec4 base = texture(iChannel0, fragCoord / iResolution.xy);
    float age = (iTime - iTimeCursorChange) / PULSE_SECONDS;
    if (age >= 1.0) {
        fragColor = base;
        return;
    }
    vec2 center = iCurrentCursor.xy + vec2(iCurrentCursor.z, -iCurrentCursor.w) * 0.5;
    float d = sdBox(fragCoord, center, iCurrentCursor.zw * 0.5);
    float radius = age * PULSE_REACH;
    float ring = 1.0 - smoothstep(0.0, 2.0, abs(d - radius));
    float alpha = ring * (1.0 - age) * PULSE_OPACITY * step(0.0, d);
    fragColor = vec4(mix(base.rgb, iCurrentCursorColor.rgb, alpha), base.a);
}
