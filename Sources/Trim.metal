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

inline float saturation(float3 rgb) {
    // A dark red stroke has little absolute chroma in linear light, but is
    // still saturated. Use a floor near black to ignore quantization noise.
    float peak = max3(rgb.r, rgb.g, rgb.b);
    return (peak - min3(rgb.r, rgb.g, rgb.b)) / max(peak, .02f);
}

fragment float4 trim(float4 p [[position]], texture2d<float> source [[texture(0)]],
                     constant Options &o [[buffer(0)]]) {
    // Both textures are sRGB-transfer Display P3. Interpolate in linear light.
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float3 mid = source.sample(s, p.xy).rgb;
    float4 pass = o.overlay > 0 ? float4(0) : float4(mid, 1);
    if (o.offset == 0 || (o.split > 0 && p.x < source.get_width() * .5f)) return pass;

    // Inspect the original neighbors before interpolation. Mixing a saturated
    // stroke with a black background first can make it look almost neutral.
    float2 d = float2(0, o.offset > 0 ? 1.f : -1.f);
    float3 upper = source.sample(s, p.xy - d).rgb;
    float3 lower = source.sample(s, p.xy + d).rgb;
    float c = max3(saturation(upper), saturation(mid), saturation(lower));
    float mask = 1.f - smoothstep(.025f, .15f, c);
    // For magenta on top, delay R/B down the image, advance G upward.
    // The slider reaches 0.35 physical pixels, at most 0.7 texels at 2x.
    float amount = saturate(abs(o.offset) * o.pixels);
    float3 adjusted = mix(mid, float3(upper.r, lower.g, upper.b), amount);
    float3 delta = abs(mid - adjusted);
    float change = max3(delta.x, delta.y, delta.z);
    mask *= smoothstep(.001f, .018f, change);
    if (mask < .001f) return pass;
    return float4(mix(mid, adjusted, mask), 1);
}
