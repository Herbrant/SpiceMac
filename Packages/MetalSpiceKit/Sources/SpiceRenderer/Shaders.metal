#include <metal_stdlib>
using namespace metal;

// Surfaces are r32Uint textures holding 0xAARRGGBB, so that the bitwise raster operations of SPICE
// work on whole pixels. They are shown through a bgra8Unorm view of the same memory.

// Must match `CopyMode` in Pipelines.swift.
enum CopyMode : uint { copy_put = 0, copy_rop = 1, copy_key = 2, copy_blend = 3 };

constant uint copy_mode [[function_constant(0)]];
constant bool copy_scaled [[function_constant(1)]];

// Must match the structures in Pipelines.swift.
struct FillParameters {
    int2 origin;
    uint color;
    uint operation;
};

struct CopyParameters {
    int2 origin;       // Destination of the first thread: the corner of the clipped rectangle.
    int2 box_origin;   // Destination rectangle before clipping.
    int2 box_size;
    int2 source_origin;
    int2 source_size;
    int2 image_size;
    uint operation;
    uint key;
    uint alpha;
    uint smooth;
};

// Bits of `RasterOperation`.
constant uint invert_source = 1 << 0 | 1 << 1;
constant uint invert_destination = 1 << 2;

static uint combine(uint source, uint destination, uint operation) {
    if (operation & invert_source) source = ~source;
    if (operation & invert_destination) destination = ~destination;
    uint result = source;
    if (operation & 1 << 4) result = source | destination;
    else if (operation & 1 << 5) result = source & destination;
    else if (operation & 1 << 6) result = source ^ destination;
    else if (operation & 1 << 7) result = 0;
    else if (operation & 1 << 8) result = ~0u;
    else if (operation & 1 << 9) result = ~destination;
    return operation & 1 << 10 ? ~result : result;
}

kernel void spice_fill(texture2d<uint, access::read_write> surface [[texture(0)]],
                       constant FillParameters &parameters [[buffer(0)]],
                       uint2 thread_position [[thread_position_in_grid]]) {
    uint2 position = uint2(int2(thread_position) + parameters.origin);
    uint destination = surface.read(position).r;
    surface.write(uint4(combine(parameters.color, destination, parameters.operation)), position);
}

static uint fetch(device const uint *image, constant CopyParameters &parameters, int2 position) {
    position = clamp(position, int2(0), parameters.image_size - 1);
    return image[position.y * parameters.image_size.x + position.x];
}

static uint sample_smooth(device const uint *image, constant CopyParameters &parameters, int2 offset) {
    float2 scale = float2(parameters.source_size) / float2(parameters.box_size);
    float2 position = float2(parameters.source_origin) + (float2(offset) + 0.5) * scale - 0.5;
    int2 base = int2(floor(position));
    float2 weight = position - float2(base);
    float4 top = mix(unpack_unorm4x8_to_float(fetch(image, parameters, base)),
                     unpack_unorm4x8_to_float(fetch(image, parameters, base + int2(1, 0))), weight.x);
    float4 bottom = mix(unpack_unorm4x8_to_float(fetch(image, parameters, base + int2(0, 1))),
                        unpack_unorm4x8_to_float(fetch(image, parameters, base + int2(1, 1))), weight.x);
    return pack_float_to_unorm4x8(mix(top, bottom, weight.y));
}

kernel void spice_copy(texture2d<uint, access::read_write> surface [[texture(0)]],
                       device const uint *image [[buffer(0)]],
                       constant CopyParameters &parameters [[buffer(1)]],
                       uint2 thread_position [[thread_position_in_grid]]) {
    int2 position = int2(thread_position) + parameters.origin;
    int2 offset = position - parameters.box_origin;
    uint source;
    if (!copy_scaled) {
        source = fetch(image, parameters, parameters.source_origin + offset);
    } else if (parameters.smooth) {
        source = sample_smooth(image, parameters, offset);
    } else {
        source = fetch(image, parameters,
                       parameters.source_origin + offset * parameters.source_size / parameters.box_size);
    }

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
        surface.write(uint4(combine(source, destination, parameters.operation)), uint2(position));
        return;
    }
    // Premultiplied source over destination.
    float4 color = unpack_unorm4x8_to_float(source) * (float(parameters.alpha) / 255);
    float4 result = color + unpack_unorm4x8_to_float(destination) * (1 - color.a);
    surface.write(uint4(pack_float_to_unorm4x8(result)), uint2(position));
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
