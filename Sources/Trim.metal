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
    uint adaptive;
    float2 red, green, blue;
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

// Green supplies about 69% of linear Display P3 luminance. Move it less
// while preserving the nominal channel separation. Fade back to symmetric
// sampling at strong edges to limit peak channel differences.
inline float3 adaptiveScale(float3 mid, float3 neighbor) {
    float3 delta = abs(neighbor - mid);
    float edge = max3(delta.r, delta.g, delta.b);
    constexpr float greenWeight = 247089.f / 357200.f;
    float bias = (2.f * greenWeight - 1.f) * (1.f - smoothstep(.50f, .92f, edge));
    return float3(1.f + bias, 1.f - bias, 1.f + bias);
}

// Independent RGB offsets can cross the center. Inspect each original
// sample for saturation before bilinear interpolation, including diagonals.
inline float sampleChannel(texture2d<float> source, float2 p, float3 mid, uint channel,
                           float2 shift, thread float &chroma) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float2 direction = sign(shift);
    float2 weight = saturate(abs(shift));
    float3 diagonal = source.sample(s, p + direction).rgb;
    chroma = max(chroma, saturation(diagonal));
    if (shift.x == 0 || shift.y == 0)
        return mix(mid[channel], diagonal[channel], max(weight.x, weight.y));
    float3 x = source.sample(s, p + float2(direction.x, 0)).rgb;
    float3 y = source.sample(s, p + float2(0, direction.y)).rgb;
    chroma = max3(chroma, saturation(x), saturation(y));
    return mix(mix(mid[channel], x[channel], weight.x),
               mix(y[channel], diagonal[channel], weight.x), weight.y);
}

inline float4 correct(float2 p, texture2d<float> source, constant Options &o,
                      device const uchar *excluded) {
    // Both textures are sRGB-transfer Display P3. Interpolate in linear light.
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    bool trims = any(o.red != 0.f) || any(o.green != 0.f) || any(o.blue != 0.f);
    bool skip = (!trims && o.offset == 0 && o.horizontal == 0) || (o.split > 0 && p.x < source.get_width() * .5f);
    if (o.tileSize) {
        uint2 tile = uint2(p.xy) / o.tileSize;
        uint stride = (source.get_width() + o.tileSize - 1) / o.tileSize;
        skip |= excluded[tile.y * stride + tile.x] != 0;
    }
    if (skip) return o.overlay > 0 ? float4(0) : float4(source.sample(s, p.xy).rgb, 1);
    float3 mid = source.sample(s, p.xy).rgb;
    float4 pass = o.overlay > 0 ? float4(0) : float4(mid, 1);

    float2 shift = float2(o.horizontal, o.offset);
    float2 d = sign(shift);
    float c = saturation(mid);
    float3 adjusted;
    if (!trims && (o.horizontal == 0 || o.offset == 0)) {
        // Both modes use the same three reads for the common single-axis case.
        float3 a = source.sample(s, p - d).rgb;
        float3 b = source.sample(s, p + d).rgb;
        c = max3(c, saturation(a), saturation(b));
        float amount = max(abs(shift.x), abs(shift.y)) * o.pixels;
        float3 neighbor(a.r, b.g, a.b);
        float3 scale = o.adaptive ? adaptiveScale(mid, neighbor) : float3(1);
        adjusted = mix(mid, neighbor, saturate(amount * scale));
    } else {
        float3 x = shift.x * float3(-1, 1, -1);
        float3 y = shift.y * float3(-1, 1, -1);
        if (o.adaptive) {
            float2 dx(d.x, 0), dy(0, d.y);
            float3 ax = source.sample(s, p - dx).rgb, bx = source.sample(s, p + dx).rgb;
            float3 ay = source.sample(s, p - dy).rgb, by = source.sample(s, p + dy).rgb;
            x *= adaptiveScale(mid, float3(ax.r, bx.g, ax.b));
            y *= adaptiveScale(mid, float3(ay.r, by.g, ay.b));
        }
        adjusted.r = sampleChannel(source, p, mid, 0, (float2(x.r, y.r) + o.red) * o.pixels, c);
        adjusted.g = sampleChannel(source, p, mid, 1, (float2(x.g, y.g) + o.green) * o.pixels, c);
        adjusted.b = sampleChannel(source, p, mid, 2, (float2(x.b, y.b) + o.blue) * o.pixels, c);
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
                    constant uint &refreshWidth [[buffer(3)]],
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
        bool reuse = group.x * 32 >= refreshWidth && coverage[i] != 0;
        atomic_store_explicit(&ink, reuse ? 3u : 1u, memory_order_relaxed);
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
