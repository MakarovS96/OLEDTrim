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
    uint tileSize;     // Zero for calibration and single-frame probes
    uint holdMS;
    uint elapsedMS;
};

// One 16x16 group covers a 32x32 tile. Compare all four samples per
// thread so a moving thin line cannot disappear into a downsampled average.
kernel void detectMotion(texture2d<float, access::read> source [[texture(0)]],
                         texture2d<float, access::read> previous [[texture(1)]],
                         constant Options &o [[buffer(0)]],
                         device uint *remaining [[buffer(1)]],
                         uint2 group [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]],
                         uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint index = group.y * ((size.x + o.tileSize - 1) / o.tileSize) + group.x;
    if (o.elapsedMS == 0xffffffffu) {
        if (lane == 0) remaining[index] = o.holdMS;
        return;
    }
    threadgroup atomic_uint changed;
    if (lane == 0) atomic_store_explicit(&changed, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    bool moved = false;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pos = group * o.tileSize + tid * 2 + uint2(x, y);
            if (all(pos < size)) {
                float3 delta = abs(source.read(pos).rgb - previous.read(pos).rgb);
                moved |= any(delta > .001f);
            }
        }
    }
    bool anyMoved = simd_any(moved);
    if (simd_is_first() && anyMoved) atomic_store_explicit(&changed, 1u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0) {
        uint age = remaining[index];
        remaining[index] = atomic_load_explicit(&changed, memory_order_relaxed) != 0
            ? o.holdMS : age - min(age, o.elapsedMS);
    }
}

// A one-tile border keeps stale edges out of the next part of a moving image.
inline bool moving(uint2 pos, uint2 size, uint side, device const uint *remaining) {
    uint2 grid = (size + side - 1) / side;
    uint2 tile = pos / side;
    uint2 lo = max(tile, uint2(1)) - 1;
    uint2 hi = min(tile + 1, grid - 1);
    for (uint y = lo.y; y <= hi.y; ++y)
        for (uint x = lo.x; x <= hi.x; ++x)
            if (remaining[y * grid.x + x]) return true;
    return false;
}

inline float saturation(float3 rgb) {
    // A dark red stroke has little absolute chroma in linear light, but is
    // still saturated. Use a floor near black to ignore quantization noise.
    float peak = max3(rgb.r, rgb.g, rgb.b);
    return (peak - min3(rgb.r, rgb.g, rgb.b)) / max(peak, .02f);
}

fragment float4 trim(float4 p [[position]], texture2d<float> source [[texture(0)]],
                     constant Options &o [[buffer(0)]],
                     device const uint *remaining [[buffer(1)]]) {
    // Both textures are sRGB-transfer Display P3. Interpolate in linear light.
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float3 mid = source.sample(s, p.xy).rgb;
    float4 pass = o.overlay > 0 ? float4(0) : float4(mid, 1);
    if (o.offset == 0 || (o.split > 0 && p.x < source.get_width() * .5f)) return pass;
    if (o.tileSize && moving(uint2(p.xy), uint2(source.get_width(), source.get_height()),
                             o.tileSize, remaining)) return pass;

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
