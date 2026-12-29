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
    uint holdUS;
    uint elapsedUS;
    float horizontal;
    uint repeated;
    uint adaptive;
    float2 red, green, blue;
};

// Only hiddenUS suppresses correction. Remember recent changes even after
// an isolated edit has settled, so slower scrolling retains the full hold.
struct MotionTimer {
    uint hiddenUS;
    uint recentUS;
};

inline MotionTimer advance(MotionTimer timer, uint elapsedUS) {
    timer.hiddenUS -= min(timer.hiddenUS, elapsedUS);
    timer.recentUS -= min(timer.recentUS, elapsedUS);
    return timer;
}

// One 16x16 group covers a 32x32 tile. Compare all four samples per
// thread so a moving thin line cannot disappear into a downsampled average.
kernel void detectMotion(texture2d<float, access::read> source [[texture(0)]],
                         texture2d<float, access::read> previous [[texture(1)]],
                         constant Options &o [[buffer(0)]],
                         device MotionTimer *timers [[buffer(1)]],
                         uint2 group [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]],
                         uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint index = group.y * ((size.x + o.tileSize - 1) / o.tileSize) + group.x;
    if (o.elapsedUS == 0xffffffffu) {
        if (lane == 0) timers[index] = MotionTimer{o.holdUS, 0};
        return;
    }
    if (o.repeated) {
        if (lane == 0) timers[index] = advance(timers[index], o.elapsedUS);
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
        timers[index] = atomic_load_explicit(&changed, memory_order_relaxed) != 0
            ? MotionTimer{o.holdUS, 0} : advance(timers[index], o.elapsedUS);
    }
}

// A one-tile border keeps stale edges out of the next part of a moving image.
inline uint blockDelay(uint2 tile, uint2 grid, device const MotionTimer *timers) {
    uint2 lo = max(tile, uint2(1)) - 1;
    uint2 hi = min(tile + 1, grid - 1);
    uint hiddenUS = 0;
    for (uint y = lo.y; y <= hi.y; ++y)
        for (uint x = lo.x; x <= hi.x; ++x)
            hiddenUS = max(hiddenUS, timers[y * grid.x + x].hiddenUS);
    // The border clears only after its last moving neighbor settles.
    // Zero means visible. Keep the remaining delay in microseconds.
    return hiddenUS;
}

kernel void expandMotion(constant uint2 &grid [[buffer(0)]],
                         device const MotionTimer *timers [[buffer(1)]],
                         device uint *excluded [[buffer(2)]],
                         uint2 tile [[thread_position_in_grid]]) {
    if (any(tile >= grid)) return;
    excluded[tile.y * grid.x + tile.x] = blockDelay(tile, grid, timers);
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
                      device const uint *excluded) {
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
    float2 direction = sign(shift);
    float chroma = saturation(mid);
    float3 adjusted;
    if (!trims && (o.horizontal == 0 || o.offset == 0)) {
        // Both modes use the same three reads for the common single-axis case.
        float3 before = source.sample(s, p - direction).rgb;
        float3 after = source.sample(s, p + direction).rgb;
        chroma = max3(chroma, saturation(before), saturation(after));
        float amount = max(abs(shift.x), abs(shift.y)) * o.pixels;
        float3 neighbor(before.r, after.g, before.b);
        float3 scale = o.adaptive ? adaptiveScale(mid, neighbor) : float3(1);
        adjusted = mix(mid, neighbor, saturate(amount * scale));
    } else {
        float3 x = shift.x * float3(-1, 1, -1);
        float3 y = shift.y * float3(-1, 1, -1);
        if (o.adaptive) {
            float2 dx(direction.x, 0), dy(0, direction.y);
            float3 ax = source.sample(s, p - dx).rgb, bx = source.sample(s, p + dx).rgb;
            float3 ay = source.sample(s, p - dy).rgb, by = source.sample(s, p + dy).rgb;
            x *= adaptiveScale(mid, float3(ax.r, bx.g, ax.b));
            y *= adaptiveScale(mid, float3(ay.r, by.g, ay.b));
        }
        adjusted.r = sampleChannel(source, p, mid, 0, (float2(x.r, y.r) + o.red) * o.pixels, chroma);
        adjusted.g = sampleChannel(source, p, mid, 1, (float2(x.g, y.g) + o.green) * o.pixels, chroma);
        adjusted.b = sampleChannel(source, p, mid, 2, (float2(x.b, y.b) + o.blue) * o.pixels, chroma);
    }
    float mask = 1.f - smoothstep(.025f, .15f, chroma);
    float3 delta = abs(mid - adjusted);
    float change = max3(delta.x, delta.y, delta.z);
    mask *= smoothstep(.001f, .018f, change);
    if (mask < .001f) return pass;
    return float4(mix(mid, adjusted, mask), 1);
}

kernel void writeTrim(texture2d<float> source [[texture(0)]],
                      texture2d<float, access::write> dest [[texture(1)]],
                      constant Options &o [[buffer(0)]],
                      device const uint *excluded [[buffer(1)]],
                      uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= dest.get_width() || pos.y >= dest.get_height()) return;
    // Match rasterized fragment centers. The sRGB texture encodes linear RGB.
    dest.write(correct(float2(pos) + 0.5f, source, o, excluded), pos);
}

fragment float4 trim(float4 p [[position]], texture2d<float> source [[texture(0)]],
                     constant Options &o [[buffer(0)]],
                     device const uint *excluded [[buffer(1)]]) {
    return correct(p.xy, source, o, excluded);
}

// Each block has a single owner. Changed blocks advance their timers in
// scanBlocks, while clean blocks need only this one thread.
kernel void prepareScan(constant Options &o [[buffer(0)]],
                        device MotionTimer *timers [[buffer(1)]],
                        device const uchar *dirty [[buffer(2)]],
                        device ushort2 *blocks [[buffer(3)]],
                        device atomic_uint *count [[buffer(4)]],
                        constant uint2 &grid [[buffer(5)]],
                        uint2 group [[thread_position_in_grid]]) {
    if (any(group >= grid)) return;
    uint i = group.y * grid.x + group.x;
    if (o.repeated || !dirty[i]) {
        timers[i] = advance(timers[i], o.elapsedUS);
    } else {
        blocks[atomic_fetch_add_explicit(count, 1u, memory_order_relaxed)] = ushort2(group);
    }
}

// One 16x16 threadgroup samples 2x2 pixels per thread. Keep this in
// sync with MotionMask.tileSize on the CPU.
constant uint blockSide = 32;

inline uint blockColumns(uint width) {
    return (width + blockSide - 1) / blockSide;
}

// Only count cells inside the image. A thin sliver of the last block
// does not provide enough evidence to shorten the video hold.
inline bool looksLikeText(uint2 extent, uint flatCells) {
    uint2 cells = (extent + 1) / 2;
    uint validCells = cells.x * cells.y;
    return min(extent.x, extent.y) >= 4 && validCells >= 32 && flatCells * 2 >= validCells;
}

inline MotionTimer holdAfterChange(MotionTimer timer, bool text, uint2 textHolds, uint videoHold) {
    uint textDelay = timer.recentUS == 0 ? textHolds.x : textHolds.y;
    // A text edit must never cut short the video or startup hold.
    timer.hiddenUS = max(timer.hiddenUS, text ? textDelay : videoHold);
    timer.recentUS = textHolds.y;
    return timer;
}

// Live capture stores two position-sensitive sums per 32x32 block.
kernel void scanBlocks(texture2d<float, access::read> source [[texture(0)]],
                       constant Options &o [[buffer(0)]],
                       device MotionTimer *timers [[buffer(1)]],
                       device uint2 *history [[buffer(2)]],
                       device const uchar *dirty [[buffer(3)]],
                       constant uint2 &textHolds [[buffer(4)]],
                       device const ushort2 *blocks [[buffer(5)]],
                       constant uint &sparse [[buffer(6)]],
                       device const uint &count [[buffer(7)]],
                       uint2 gid [[threadgroup_position_in_grid]],
                       uint2 tid [[thread_position_in_threadgroup]],
                       uint simdIndex [[simdgroup_index_in_threadgroup]],
                       uint simdCount [[simdgroups_per_threadgroup]],
                       uint simdLane [[thread_index_in_simdgroup]],
                       uint simdWidth [[threads_per_simdgroup]],
                       uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint columns = blockColumns(size.x);
    if (sparse && gid.x >= count) return;
    uint2 group = sparse ? uint2(blocks[gid.x]) : gid;
    uint i = group.y * columns + group.x;
    if (!sparse && !dirty[i]) {
        if (lane == 0) timers[i] = advance(timers[i], o.elapsedUS);
        return;
    }

    uint2 sums = 0;
    uint3 low = 65535, high = 0;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 p = group * blockSide + tid * 2 + uint2(x, y);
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
    // Each SIMD group owns one slot. Reduce the group totals once, keeping
    // the same two integer sums and flat-cell count without contended atomics.
    threadgroup uint3 totals[256];
    if (simd_is_first()) totals[simdIndex] = uint3(sums, plain);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (simdIndex != 0) return;
    uint3 subtotal = 0;
    // The first SIMD group can contain nonconsecutive threadgroup indices.
    // Keep lane for pixel weighting, and use the local index for this sum.
    for (uint j = simdLane; j < simdCount; j += simdWidth) subtotal += totals[j];
    uint3 combined = simd_sum(subtotal);
    if (!simd_is_first()) return;

    uint2 next = combined.xy;
    if (o.elapsedUS == 0xffffffffu) {
        // No previous sample. Initialize without reading uninitialized history.
        timers[i] = MotionTimer{o.holdUS, 0};
    } else {
        MotionTimer timer = advance(timers[i], o.elapsedUS);
        if (any(next != history[i])) {
            uint2 extent = min(size - group * blockSide, uint2(blockSide));
            uint flat = combined.z;
            timer = holdAfterChange(timer, looksLikeText(extent, flat), textHolds, o.holdUS);
        }
        timers[i] = timer;
    }
    history[i] = next;
}

// Expand motion before selecting work. Coverage is zero for hidden blocks,
// one for empty blocks and two for blocks containing corrected pixels.
kernel void prepareInk(constant uint2 &grid [[buffer(0)]],
                       device const MotionTimer *timers [[buffer(1)]],
                       device uint *excluded [[buffer(2)]],
                       device uchar *coverage [[buffer(3)]],
                       constant uint &refreshWidth [[buffer(4)]],
                       device ushort2 *blocks [[buffer(5)]],
                       device atomic_uint *count [[buffer(6)]],
                       uint2 group [[thread_position_in_grid]]) {
    if (any(group >= grid)) return;
    uint i = group.y * grid.x + group.x;
    uint delay = blockDelay(group, grid, timers);
    excluded[i] = delay;
    if (delay) {
        coverage[i] = 0;
    } else if (group.x * blockSide < refreshWidth || coverage[i] == 0) {
        blocks[atomic_fetch_add_explicit(count, 1u, memory_order_relaxed)] = ushort2(group);
    }
}

#ifdef TIMER_EXPERIMENT
// On a repeat every timer ages by the same amount. A saturated subtraction
// commutes with the neighborhood maximum, so each lane owns both its writes.
kernel void prepareRepeat(constant uint2 &grid [[buffer(0)]],
                          device MotionTimer *timers [[buffer(1)]],
                          device uint *excluded [[buffer(2)]],
                          device uchar *coverage [[buffer(3)]],
                          constant uint &elapsedUS [[buffer(4)]],
                          device ushort2 *blocks [[buffer(5)]],
                          device atomic_uint *count [[buffer(6)]],
                          uint2 group [[thread_position_in_grid]]) {
    if (any(group >= grid)) return;
    uint i = group.y * grid.x + group.x;
    timers[i] = advance(timers[i], elapsedUS);
    uint delay = excluded[i] - min(excluded[i], elapsedUS);
    excluded[i] = delay;
    if (delay) {
        coverage[i] = 0;
    } else if (coverage[i] == 0) {
        blocks[atomic_fetch_add_explicit(count, 1u, memory_order_relaxed)] = ushort2(group);
    }
}
#endif

kernel void findInk(texture2d<float> source [[texture(0)]],
                    constant Options &o [[buffer(0)]],
                    device const uint *excluded [[buffer(1)]],
                    device uchar *coverage [[buffer(2)]],
                    device const ushort2 *blocks [[buffer(3)]],
                    device const uint &count [[buffer(4)]],
                    uint2 workers [[threadgroups_per_grid]],
                    uint2 slot [[threadgroup_position_in_grid]],
                    uint2 tid [[thread_position_in_threadgroup]],
                    uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(source.get_width(), source.get_height());
    uint columns = blockColumns(size.x);
    threadgroup atomic_uint ink;
    for (uint j = slot.x; j < count; j += workers.x) {
        uint2 group = uint2(blocks[j]);
        uint i = group.y * columns + group.x;
        if (lane == 0) atomic_store_explicit(&ink, 1u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        bool occupied = false;
        for (uint y = 0; y < 2; ++y) {
            for (uint x = 0; x < 2; ++x) {
                uint2 p = group * blockSide + tid * 2 + uint2(x, y);
                if (all(p < size) && correct(float2(p) + .5f, source, o, excluded).a > 0)
                    occupied = true;
            }
        }
        bool found = simd_any(occupied);
        if (simd_is_first() && found) atomic_store_explicit(&ink, 2u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane == 0) coverage[i] = uchar(atomic_load_explicit(&ink, memory_order_relaxed));
    }
}

// Run after coverage in an existing scan. One SIMD group checks a visible
// block and its one-pixel border. Both textures use the same BGRA8 mapping.
kernel void compareVisible(texture2d<float, access::read> oldFrame [[texture(0)]],
                           texture2d<float, access::read> newFrame [[texture(1)]],
                           device const uchar *coverage [[buffer(0)]],
                           device atomic_uint *changed [[buffer(1)]],
                           uint2 block [[threadgroup_position_in_grid]],
                           uint lane [[thread_index_in_threadgroup]]) {
    uint2 size(newFrame.get_width(), newFrame.get_height());
    if (coverage[block.y * blockColumns(size.x) + block.x] != 2) return;
    uint2 origin = block * blockSide;
    uint2 start = max(origin, uint2(1)) - 1;
    uint2 end = min(size, origin + blockSide + 1);
    bool different = false;
    for (uint x = start.x + lane; x < end.x; x += blockSide) {
        for (uint y = start.y; y < end.y; ++y) {
            uint2 p(x, y);
            different |= any(oldFrame.read(p) != newFrame.read(p));
        }
    }
    bool found = simd_any(different);
    if (simd_is_first() && found) atomic_store_explicit(changed, 1u, memory_order_relaxed);
}

// Always sample in global screen coordinates, including diagonal neighbors
// across tile boundaries. Only the output texture is cropped.
kernel void writeTile(texture2d<float> source [[texture(0)]],
                      texture2d<float, access::write> dest [[texture(1)]],
                      constant Options &o [[buffer(0)]],
                      device const uint *excluded [[buffer(1)]],
                      constant uint2 &origin [[buffer(2)]],
                      device const uchar *coverage [[buffer(3)]],
                      uint2 pos [[thread_position_in_grid]]) {
    if (pos.x >= dest.get_width() || pos.y >= dest.get_height()) return;
    uint2 pixel = origin + pos;
    uint block = (pixel.y / blockSide) * blockColumns(source.get_width()) + pixel.x / blockSide;
    // Recycled surfaces may still contain output from an unrelated tile.
    float4 color = float4(0);
    if (coverage[block] == 2) color = correct(float2(pixel) + .5f, source, o, excluded);
    dest.write(color, pos);
}
