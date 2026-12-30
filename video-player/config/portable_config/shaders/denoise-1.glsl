// 노이즈 제거: 비슷한 밝기의 이웃끼리만 평균을 내어 윤곽은 남기고 잡티를 줄인다.
//!HOOK LUMA
//!BIND HOOKED
//!DESC 노이즈 제거 (약하게)
#define RANGE 0.03

vec4 hook() {
    float c = HOOKED_texOff(vec2(0.0)).x;
    float sum = 0.0;
    float total = 0.0;
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            vec2 o = vec2(float(x), float(y));
            float v = HOOKED_texOff(o).x;
            float d = (v - c) / RANGE;
            float k = exp(-dot(o, o) / 4.5 - 0.5 * d * d);
            sum += v * k;
            total += k;
        }
    }
    return vec4(sum / total, 0.0, 0.0, 1.0);
}
