#include <metal_stdlib>
using namespace metal;

vertex float4 cover(uint id [[vertex_id]]) {
    const float2 v[] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
    return float4(v[id], 0, 1);
}

struct Options {
    float offset;      // Signed displacement of each group in physical panel pixels
    float pixels;      // Number of backing samples per physical pixel
    float overlay;     // Zero in calibration, one for a transparent live layer
    float split;       // Pass through the left half of the display
};

inline float chroma(float3 rgb) {
    return max3(rgb.r, rgb.g, rgb.b) - min3(rgb.r, rgb.g, rgb.b);
}

fragment float4 trim(float4 p [[position]], texture2d<float> source [[texture(0)]],
                     constant Options &o [[buffer(0)]]) {
    // Both textures are sRGB-transfer Display P3. Interpolate in linear light.
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float3 mid = source.sample(s, p.xy).rgb;
    float4 pass = o.overlay > 0 ? float4(0) : float4(mid, 1);
    if (o.offset == 0 || (o.split > 0 && p.x < source.get_width() * .5f)) return pass;

    // For magenta on top, delay R/B down the image, advance G upward.
    float2 d = float2(0, o.offset * o.pixels);
    float3 upper = source.sample(s, p.xy - d).rgb;
    float3 lower = source.sample(s, p.xy + d).rgb;
    float3 adjusted = float3(upper.r, lower.g, upper.b);
    // Limit correction to neutral edges. Flat regions, saturated UI, and areas
    // without a vertical transition stay on the original desktop.
    float c = max3(chroma(upper), chroma(mid), chroma(lower));
    float mask = 1.f - smoothstep(.025f, .15f, c);
    float3 delta = abs(mid - adjusted);
    float change = max3(delta.x, delta.y, delta.z);
    mask *= smoothstep(.001f, .018f, change);
    if (mask < .001f) return pass;
    return float4(mix(mid, adjusted, mask), 1);
}
