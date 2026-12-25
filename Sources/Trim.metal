#include <metal_stdlib>
using namespace metal;

vertex float4 cover(uint id [[vertex_id]]) {
    const float2 v[] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
    return float4(v[id], 0, 1);
}

struct Options {
    float offset;      // Vertical shift in screen points
    float pixels;      // Backing samples per point, shared by preview and capture
    float overlay;     // Zero in calibration, one for a transparent live layer
    float split;       // Pass through the left half of the display
    uint tileSize;     // Zero for calibration and single-frame probes
    uint holdMS;
    uint elapsedMS;
    float horizontal;
    uint repeated;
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
    if (o.repeated) {
        if (lane == 0) remaining[index] -= min(remaining[index], o.elapsedMS);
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
kernel void expandMotion(constant uint2 &grid [[buffer(0)]],
                         device const uint *remaining [[buffer(1)]],
                         device uchar *excluded [[buffer(2)]],
                         uint2 tile [[thread_position_in_grid]]) {
    if (any(tile >= grid)) return;
    uint2 lo = max(tile, uint2(1)) - 1;
    uint2 hi = min(tile + 1, grid - 1);
    uint age = 0;
    for (uint y = lo.y; y <= hi.y; ++y)
        for (uint x = lo.x; x <= hi.x; ++x)
            age |= remaining[y * grid.x + x];
    excluded[tile.y * grid.x + tile.x] = age != 0;
}

inline float saturation(float3 rgb) {
    // A dark red stroke has little absolute chroma in linear light, but is
    // still saturated. Use a floor near black to ignore quantization noise.
    float peak = max3(rgb.r, rgb.g, rgb.b);
    return (peak - min3(rgb.r, rgb.g, rgb.b)) / max(peak, .02f);
}

inline float4 correct(float2 p, texture2d<float> source, constant Options &o,
                      device const uchar *excluded) {
    // Both textures are sRGB-transfer Display P3. Interpolate in linear light.
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    bool skip = (o.offset == 0 && o.horizontal == 0) || (o.split > 0 && p.x < source.get_width() * .5f);
    if (o.tileSize) {
        uint2 tile = uint2(p.xy) / o.tileSize;
        uint stride = (source.get_width() + o.tileSize - 1) / o.tileSize;
        skip |= excluded[tile.y * stride + tile.x] != 0;
    }
    if (skip) return o.overlay > 0 ? float4(0) : float4(source.sample(s, p.xy).rgb, 1);
    float3 mid = source.sample(s, p.xy).rgb;
    float4 pass = o.overlay > 0 ? float4(0) : float4(mid, 1);

    // Inspect the original neighbors before interpolation. Mixing a saturated
    // stroke with a black background first can make it look almost neutral.
    float2 shift = float2(o.horizontal, o.offset);
    float2 d = sign(shift);
    float2 amount = saturate(abs(shift) * o.pixels);
    float3 a = source.sample(s, p.xy - d).rgb;
    float3 b = source.sample(s, p.xy + d).rgb;
    float c = max3(saturation(a), saturation(mid), saturation(b));
    float3 adjusted;
    if (o.horizontal == 0 || o.offset == 0) {
        adjusted = mix(mid, float3(a.r, b.g, a.b), max(amount.x, amount.y));
    } else {
        // Bilinear interpolation for combined axes. Protect every sampled
        // neighbor, including the diagonal, before mixing any channels.
        float3 ax = source.sample(s, p.xy - float2(d.x, 0)).rgb;
        float3 bx = source.sample(s, p.xy + float2(d.x, 0)).rgb;
        float3 ay = source.sample(s, p.xy - float2(0, d.y)).rgb;
        float3 by = source.sample(s, p.xy + float2(0, d.y)).rgb;
        c = max3(c, max(saturation(ax), saturation(bx)), max(saturation(ay), saturation(by)));
        float3 x = mix(mid, float3(ax.r, bx.g, ax.b), amount.x);
        float3 xy = mix(float3(ay.r, by.g, ay.b), float3(a.r, b.g, a.b), amount.x);
        adjusted = mix(x, xy, amount.y);
    }
    float mask = 1.f - smoothstep(.025f, .15f, c);
    float3 delta = abs(mid - adjusted);
    float change = max3(delta.x, delta.y, delta.z);
    mask *= smoothstep(.001f, .018f, change);
    if (mask < .001f) return pass;
    return float4(mix(mid, adjusted, mask), 1);
}

kernel void writeTrim(texture2d<float> source [[texture(0)]],
                      texture2d<float, access::write> dest [[texture(1)]],
                      constant Options &o [[buffer(0)]],
                      device const uchar *excluded [[buffer(1)]],
                      uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= dest.get_width() || pos.y >= dest.get_height()) return;
    // Match rasterized fragment centers. The sRGB texture encodes linear RGB.
    dest.write(correct(float2(pos) + 0.5f, source, o, excluded), pos);
}

fragment float4 trim(float4 p [[position]], texture2d<float> source [[texture(0)]],
                     constant Options &o [[buffer(0)]],
                     device const uchar *excluded [[buffer(1)]]) {
    return correct(p.xy, source, o, excluded);
}

// Live capture stores two position-sensitive sums per 32x32 block. The first
// frame is always hidden. A repeated frame only advances the hold timer.
kernel void scanBlocks(texture2d<float, access::read> source [[texture(0)]],
                       constant Options &o [[buffer(0)]],
                       device uint *remaining [[buffer(1)]],
                       device uint2 *history [[buffer(2)]],
                       device const uchar *dirty [[buffer(3)]],
                       constant uint &textHoldMS [[buffer(4)]],
                       uint2 group [[threadgroup_position_in_grid]],
                       uint2 tid [[thread_position_in_threadgroup]],
                       uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint i = group.y * ((size.x + 31) / 32) + group.x;
    // Clean blocks keep advancing their timers without reading the source.
    if (o.repeated || !dirty[i]) {
        if (lane == 0) remaining[i] -= min(remaining[i], o.elapsedMS);
        return;
    }

    threadgroup atomic_uint first, second, plainCells;
    if (lane == 0) {
        atomic_store_explicit(&first, 0u, memory_order_relaxed);
        atomic_store_explicit(&second, 0u, memory_order_relaxed);
        atomic_store_explicit(&plainCells, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint2 sums = 0;
    uint3 low = 65535, high = 0;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 p = group * 32 + tid * 2 + uint2(x, y);
            if (all(p < size)) {
                uint3 rgb = uint3(source.read(p).rgb * 65535.f + .5f);
                low = min(low, rgb);
                high = max(high, rgb);
                uint value = rgb.r + 65537u * rgb.g + 16777619u * rgb.b;
                uint position = lane * 4 + y * 2 + x + 1;
                // Unweighted averages lose narrow strokes moving inside a block.
                uint v = value ^ (position * 0x9e3779b9u);
                v = (v ^ (v >> 16)) * 0x85ebca6bu;
                sums += uint2(v, (v ^ (v >> 13)) * (2 * position + 1));
            }
        }
    }
    sums = simd_sum(sums);
    // Require spatially uniform cells. A dark video gradient can have very
    // little channel variation even though its neighboring pixels differ.
    bool neutral = max3(high.r, high.g, high.b) - min3(high.r, high.g, high.b) <= 196u;
    uint plain = simd_sum(uint(neutral && all(low == high)));
    if (simd_is_first()) {
        atomic_fetch_add_explicit(&plainCells, plain, memory_order_relaxed);
        atomic_fetch_add_explicit(&first, sums.x, memory_order_relaxed);
        atomic_fetch_add_explicit(&second, sums.y, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0) {
        uint2 next(atomic_load_explicit(&first, memory_order_relaxed),
                   atomic_load_explicit(&second, memory_order_relaxed));
        if (o.elapsedMS == 0xffffffffu) {
            remaining[i] = o.holdMS;
        } else {
            uint age = remaining[i] - min(remaining[i], o.elapsedMS);
            if (any(next != history[i])) {
                bool text = atomic_load_explicit(&plainCells, memory_order_relaxed) >= 128;
                // Never shorten a longer hold that is already in progress.
                age = max(age, text ? textHoldMS : o.holdMS);
            }
            remaining[i] = age;
        }
        history[i] = next;
    }
}

// One byte per block. Zero means moving, one is stationary and clear, two
// contains corrected pixels. A changed neighbor also invalidates the block
// because expandMotion includes a one-block border around all motion.
kernel void findInk(texture2d<float> source [[texture(0)]],
                    constant Options &o [[buffer(0)]],
                    device const uchar *excluded [[buffer(1)]],
                    device uchar *coverage [[buffer(2)]],
                    constant uint &refresh [[buffer(3)]],
                    uint2 group [[threadgroup_position_in_grid]],
                    uint2 tid [[thread_position_in_threadgroup]],
                    uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint i = group.y * ((size.x + 31) / 32) + group.x;
    if (excluded[i]) {
        if (lane == 0) coverage[i] = 0;
        return;
    }
    threadgroup atomic_uint ink;
    if (lane == 0) {
        // Broadcast the decision before updating coverage in place.
        atomic_store_explicit(&ink, !refresh && coverage[i] ? 3u : 1u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (atomic_load_explicit(&ink, memory_order_relaxed) == 3u) return;
    bool occupied = false;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 p = group * 32 + tid * 2 + uint2(x, y);
            if (all(p < size) && correct(float2(p) + .5f, source, o, excluded).a > 0)
                occupied = true;
        }
    }
    bool found = simd_any(occupied);
    if (simd_is_first() && found) atomic_store_explicit(&ink, 2u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0) coverage[i] = uchar(atomic_load_explicit(&ink, memory_order_relaxed));
}

// Always sample in global screen coordinates, including diagonal neighbors
// across tile boundaries. Only the output texture is cropped.
kernel void writeTile(texture2d<float> source [[texture(0)]],
                      texture2d<float, access::write> dest [[texture(1)]],
                      constant Options &o [[buffer(0)]],
                      device const uchar *excluded [[buffer(1)]],
                      constant uint2 &origin [[buffer(2)]],
                      uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= dest.get_width() || pos.y >= dest.get_height()) return;
    dest.write(correct(float2(origin + pos) + .5f, source, o, excluded), pos);
}
