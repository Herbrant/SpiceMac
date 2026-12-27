#include <metal_stdlib>
using namespace metal;

// Surfaces are r32Uint textures holding 0xAARRGGBB, so that the bitwise raster operations of SPICE
// work on whole pixels. They are shown through a bgra8Unorm view of the same memory.

// Must match `CopyMode` in Pipelines.swift.
enum CopyMode : uint { copy_put = 0, copy_rop = 1, copy_key = 2, copy_blend = 3 };

constant uint copy_mode [[function_constant(0)]];
constant bool copy_scaled [[function_constant(1)]];

// Must match the structures in Pipelines.swift.

// Rows of an image in a buffer, which can go from the bottom to the top.
struct ImageLayout {
    int2 size;
    int first;  // Position of the upper left pixel.
    int stride; // From a row to the one below.
};

struct FillParameters {
    int2 origin;
    uint color;
    uint operation;
};

struct CopyParameters {
    int2 origin;       // Destination of the first thread: the corner of the clipped rectangle.
    int2 box_origin;   // Corner before clipping.
    int2 source_origin;
    int2 source_step;  // Pixels of the image for each one of the destination, in 1/65536.
    ImageLayout image;
    uint operation;
    uint key;
    uint alpha;
    uint smooth;
    uint added_bits;   // Set in every pixel of the image: makes opaque one without alpha.
};

enum CoverageMode : uint { coverage_none = 0, coverage_count = 1, coverage_blend = 2 };

struct CombineParameters {
    CopyParameters copy;
    ImageLayout tile;
    int2 tile_origin;
    int2 coverage_origin;
    int2 coverage_size;
    uint color;
    uint has_source;
    uint has_tile;
    uint coverage_mode;
    uint coverage_inverted;
};

struct VideoParameters {
    int2 origin;
    int2 box_origin;
    int2 box_size;
    float luma_scale;
    float luma_offset;
    float4 chroma;     // Red from V, green from U and V, blue from U.
    uint flipped;
};

// `operation` is the truth table of `RasterOperation`.
static uint combine(uint brush, uint source, uint destination, uint operation) {
    uint result = 0;
    if (operation & 1 << 0) result |= ~brush & ~source & ~destination;
    if (operation & 1 << 1) result |= ~brush & ~source & destination;
    if (operation & 1 << 2) result |= ~brush & source & ~destination;
    if (operation & 1 << 3) result |= ~brush & source & destination;
    if (operation & 1 << 4) result |= brush & ~source & ~destination;
    if (operation & 1 << 5) result |= brush & ~source & destination;
    if (operation & 1 << 6) result |= brush & source & ~destination;
    if (operation & 1 << 7) result |= brush & source & destination;
    return result;
}

kernel void spice_fill(texture2d<uint, access::read_write> surface [[texture(0)]],
                       constant FillParameters &parameters [[buffer(0)]],
                       uint2 thread_position [[thread_position_in_grid]]) {
    uint2 position = uint2(int2(thread_position) + parameters.origin);
    uint destination = surface.read(position).r;
    surface.write(uint4(combine(parameters.color, 0, destination, parameters.operation)), position);
}

static uint fetch(device const uint *image, constant ImageLayout &layout, int2 position) {
    position = clamp(position, int2(0), layout.size - 1);
    return image[layout.first + position.y * layout.stride + position.x];
}

// Position in the image, in 1/65536, of the center of a pixel. Exact, so that the result is the same
// as the one of pixman, the library that guests and other clients use.
static long2 scaled_position(constant CopyParameters &parameters, int2 offset) {
    return (long2(parameters.source_origin) << 16)
        + (((long2(offset) * 2 + 1) * long2(parameters.source_step) + 1) >> 1);
}

static uint sample_smooth(device const uint *image, constant CopyParameters &parameters, int2 offset) {
    long2 position = scaled_position(parameters, offset) - 0x8000;
    int2 base = int2(position >> 16);
    float2 weight = float2(position & 0xFFFF) / 65536;
    constant ImageLayout &layout = parameters.image;
    float4 top = mix(unpack_unorm4x8_to_float(fetch(image, layout, base)),
                     unpack_unorm4x8_to_float(fetch(image, layout, base + int2(1, 0))), weight.x);
    float4 bottom = mix(unpack_unorm4x8_to_float(fetch(image, layout, base + int2(0, 1))),
                        unpack_unorm4x8_to_float(fetch(image, layout, base + int2(1, 1))), weight.x);
    return pack_float_to_unorm4x8(mix(top, bottom, weight.y));
}

static uint sample_image(device const uint *image, constant CopyParameters &parameters, int2 offset, bool scaled) {
    uint result;
    if (!scaled) {
        result = fetch(image, parameters.image, parameters.source_origin + offset);
    } else if (parameters.smooth) {
        result = sample_smooth(image, parameters, offset);
    } else {
        result = fetch(image, parameters.image, int2((scaled_position(parameters, offset) - 1) >> 16));
    }
    return result | parameters.added_bits;
}

// Channels from 0 to 255, alpha last.
static uint4 channels(uint pixel) { return uint4(pixel, pixel >> 8, pixel >> 16, pixel >> 24) & 0xFF; }

static uint pack(uint4 value) { return value.x | value.y << 8 | value.z << 16 | value.w << 24; }

// Product of values from 0 to 255 that stand for 0 to 1, rounded to the nearest.
static uint4 scale_bytes(uint4 value, uint factor) {
    value = value * factor + 0x80;
    return (value + (value >> 8)) >> 8;
}

kernel void spice_copy(texture2d<uint, access::read_write> surface [[texture(0)]],
                       device const uint *image [[buffer(0)]],
                       constant CopyParameters &parameters [[buffer(1)]],
                       uint2 thread_position [[thread_position_in_grid]]) {
    int2 position = int2(thread_position) + parameters.origin;
    uint source = sample_image(image, parameters, position - parameters.box_origin, copy_scaled);

    if (copy_mode == copy_put) {
        surface.write(uint4(source), uint2(position));
        return;
    }
    if (copy_mode == copy_key) {
        if (((source ^ parameters.key) & 0xFFFFFF) != 0) surface.write(uint4(source), uint2(position));
        return;
    }
    uint destination = surface.read(uint2(position)).r;
    if (copy_mode == copy_rop) {
        surface.write(uint4(combine(0, source, destination, parameters.operation)), uint2(position));
        return;
    }
    // Premultiplied source over destination.
    uint4 color = scale_bytes(channels(source), parameters.alpha);
    uint4 result = color + scale_bytes(channels(destination), 255 - color.a);
    surface.write(uint4(pack(min(result, 255u))), uint2(position));
}

// The general case, for what recent guests seldom use: any combination of image, brush, mask and
// ternary operation, lines and text.
kernel void spice_combine(texture2d<uint, access::read_write> surface [[texture(0)]],
                          device const uint *image [[buffer(0)]],
                          constant CombineParameters &parameters [[buffer(1)]],
                          device const uint *tile [[buffer(2)]],
                          device const uchar *coverage_map [[buffer(3)]],
                          uint2 thread_position [[thread_position_in_grid]]) {
    constant CopyParameters &copy = parameters.copy;
    int2 position = int2(thread_position) + copy.origin;

    uint coverage = 1;
    if (parameters.coverage_mode != coverage_none) {
        int2 offset = position - parameters.coverage_origin;
        if (any(offset < 0) || any(offset >= parameters.coverage_size)) return;
        coverage = coverage_map[offset.y * parameters.coverage_size.x + offset.x] ^ parameters.coverage_inverted;
        if (coverage == 0) return;
    }
    uint source = 0;
    if (parameters.has_source) {
        source = sample_image(image, copy, position - copy.box_origin, any(copy.source_step != 0x10000));
    }
    uint brush = parameters.color;
    if (parameters.has_tile) {
        int2 offset = (position - parameters.tile_origin) % parameters.tile.size;
        brush = fetch(tile, parameters.tile, select(offset, offset + parameters.tile.size, offset < 0));
    }
    uint destination = surface.read(uint2(position)).r;
    uint result = destination;
    if (parameters.coverage_mode == coverage_blend) {
        result = pack(scale_bytes(channels(brush), coverage) + scale_bytes(channels(destination), 255 - coverage));
    } else {
        for (uint i = 0; i < coverage; i++) result = combine(brush, source, result, copy.operation);
    }
    surface.write(uint4(result), uint2(position));
}

// Draws a video frame made of a luma plane and a smaller one with the two chroma channels.
kernel void spice_video(texture2d<uint, access::write> surface [[texture(0)]],
                        texture2d<float> luma [[texture(1)]],
                        texture2d<float> chroma [[texture(2)]],
                        constant VideoParameters &parameters [[buffer(0)]],
                        uint2 thread_position [[thread_position_in_grid]]) {
    constexpr sampler filter(filter::linear, address::clamp_to_edge);
    int2 position = int2(thread_position) + parameters.origin;
    float2 coordinate = (float2(position - parameters.box_origin) + 0.5) / float2(parameters.box_size);
    if (parameters.flipped) coordinate.y = 1 - coordinate.y;
    float y = (luma.sample(filter, coordinate).r - parameters.luma_offset) * parameters.luma_scale;
    float2 uv = chroma.sample(filter, coordinate).rg - 128.0 / 255;
    float3 color = y + float3(parameters.chroma.x * uv.y, dot(parameters.chroma.yz, uv), parameters.chroma.w * uv.x);
    // The surface holds blue in the lowest byte.
    surface.write(uint4(pack_float_to_unorm4x8(float4(saturate(color.bgr), 1))), uint2(position));
}

// Copies a rectangle of a surface to a buffer, so that it can be drawn on the same surface.
kernel void spice_capture(texture2d<uint, access::read> surface [[texture(0)]],
                          device uint *image [[buffer(0)]],
                          constant int4 &rectangle [[buffer(1)]],
                          uint2 thread_position [[thread_position_in_grid]]) {
    uint2 position = thread_position + uint2(rectangle.xy);
    image[thread_position.y * uint(rectangle.z) + thread_position.x] = surface.read(position).r;
}

struct PresentVertex {
    float4 position [[position]];
    float2 coordinate;
};

// `area` is the visible part of the surface in texture coordinates: origin, then size.
vertex PresentVertex spice_present_vertex(uint index [[vertex_id]], constant float4 &area [[buffer(0)]]) {
    float2 corner = float2(index & 1, index >> 1);
    PresentVertex result;
    result.position = float4(corner.x * 2 - 1, 1 - corner.y * 2, 0, 1);
    result.coordinate = area.xy + corner * area.zw;
    return result;
}

fragment float4 spice_present_fragment(PresentVertex in [[stage_in]],
                                       texture2d<float> surface [[texture(0)]],
                                       sampler filter [[sampler(0)]]) {
    return float4(surface.sample(filter, in.coordinate).rgb, 1);
}
