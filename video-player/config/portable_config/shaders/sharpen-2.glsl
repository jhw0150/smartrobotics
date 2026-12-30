// 선명하게: 윤곽만 또렷하게 하고, 이미 강한 경계와 미세한 노이즈는 건드리지 않는다.
//!HOOK LUMA
//!BIND HOOKED
//!DESC 선명하게 (강하게)
#define STRENGTH 1.3

vec4 hook() {
    float c = HOOKED_texOff(vec2( 0.0,  0.0)).x;
    float n = HOOKED_texOff(vec2( 0.0, -1.0)).x;
    float s = HOOKED_texOff(vec2( 0.0,  1.0)).x;
    float w = HOOKED_texOff(vec2(-1.0,  0.0)).x;
    float e = HOOKED_texOff(vec2( 1.0,  0.0)).x;
    float lo = min(c, min(min(n, s), min(w, e)));
    float hi = max(c, max(max(n, s), max(w, e)));
    float range = hi - lo;
    float amount = STRENGTH * smoothstep(0.004, 0.04, range) * (1.0 - 0.7 * smoothstep(0.25, 0.75, range));
    float v = c + (c - 0.25 * (n + s + w + e)) * amount;
    float room = 0.15 * range; // 테두리에 흰 띠가 생기지 않게 제한한다
    return vec4(clamp(v, max(lo - room, 0.0), min(hi + room, 1.0)), 0.0, 0.0, 1.0);
}
