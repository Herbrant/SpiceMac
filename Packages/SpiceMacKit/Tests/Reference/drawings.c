/* Writes random drawing commands, as the SPICE server would send them, and what the software canvas
 * of spice-common makes of them. See build.sh.
 *
 * Each case is: category (4 characters), message type and size (32 bits each), message, pixels of
 * the surface. The surface starts from `background`, which comes first in the file. */
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#include "common/demarshallers.h"
#include "common/messages.h"
#include "common/sw_canvas.h"

enum { WIDTH = 48, HEIGHT = 40 };

static uint32_t seed = 1;
static uint32_t next(void) { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static int range(int low, int high) { return low + next() % (high - low + 1); }
static bool chance(int percent) { return range(1, 100) <= percent; }

/* ---- Message ---- */

static uint8_t body[1 << 16];
static uint32_t used;

static void raw(const void *data, size_t size) { memcpy(body + used, data, size); used += size; }
static void u8(uint8_t value) { raw(&value, 1); }
static void u16(uint16_t value) { raw(&value, 2); }
static void u32(uint32_t value) { raw(&value, 4); }
static void rect(int x, int y, int width, int height) { u32(y); u32(x); u32(y + height); u32(x + width); }
static void random_bytes(int count) { while (count--) u8(next()); }

/* A pointer is a position in the message, known when what it points to is written. */
static uint32_t pointer(void) { u32(0); return used - 4; }
static void point_here(uint32_t pointer) { memcpy(body + pointer, &used, 4); }

typedef struct { int x, y, width, height; } Box;

static Box random_box(void)
{
    Box box = {range(-6, WIDTH - 8), range(-6, HEIGHT - 8), range(1, 30), range(1, 30)};
    return box;
}

static void base(Box box, bool clipped)
{
    u32(0);
    rect(box.x, box.y, box.width, box.height);
    if (!clipped || chance(70)) { u8(0); return; }
    /* Rectangles of a region do not overlap. */
    u8(1);
    u32(2);
    int split = range(0, WIDTH);
    rect(range(-4, 6), range(-4, 10), split, range(4, HEIGHT));
    rect(split + 6, range(-4, 10), WIDTH, range(4, HEIGHT));
}

static void operation(void)
{
    static const int inversions[] = {0, 0, 1, 2, 4, 0x400, 0x401, 3, 6, 0x406};
    u16(8 << range(0, 6) | inversions[range(0, 9)]);
}

/* The reference stops at the ternary operations that do not depend on all three operands. */
static uint8_t ternary_operation(void)
{
    static const uint8_t missing[] = {
        0x00, 0x03, 0x05, 0x0a, 0x0c, 0x0f, 0x11, 0x22, 0x30, 0x33, 0x3c, 0x3f, 0x44, 0x50, 0x55, 0x5a,
        0x5f, 0x66, 0x77, 0x88, 0x99, 0xa0, 0xa5, 0xaa, 0xaf, 0xbb, 0xc0, 0xc3, 0xcc, 0xcf, 0xdd, 0xee,
        0xf0, 0xf3, 0xf5, 0xfa, 0xfc, 0xff
    };
    for (;;) {
        uint8_t code = next();
        if (!memchr(missing, code, sizeof(missing))) return code;
    }
}

enum { MONO_BE = 2, INDEXED4 = 4, INDEXED8 = 5, RGB16 = 6, RGB24 = 7, RGB32 = 8, RGBA = 9 };

static void image(int format, int width, int height)
{
    static uint64_t id = 1;
    static const int bits[] = {0, 1, 1, 4, 4, 8, 16, 24, 32, 32};
    int stride = (width * bits[format] + 31) / 32 * 4;
    bool premultiplied = format == RGBA;
    raw(&id, 8);
    id++;
    u8(0); u8(0);
    u32(width); u32(height);
    u8(format); u8(chance(50) ? 4 : 0);
    u32(width); u32(height); u32(stride);
    uint32_t palette = pointer();
    if (premultiplied) {
        for (int i = 0; i < width * height; i++) {
            int alpha = chance(20) ? 0 : chance(20) ? 255 : range(0, 255);
            for (int channel = 0; channel < 3; channel++) u8(range(0, alpha));
            u8(alpha);
        }
    } else random_bytes(stride * height);
    if (format <= INDEXED8) {
        int colors = 1 << bits[format];
        point_here(palette);
        raw(&id, 8);
        u16(colors);
        while (colors--) u32(next() & 0xFFFFFF);
    }
}

static int any_format(void)
{
    static const int formats[] = {MONO_BE, INDEXED4, INDEXED8, RGB16, RGB24, RGB32, RGB32, RGB32};
    return formats[range(0, 7)];
}

typedef struct { uint32_t pointer; int width, height; } Tile;

static Tile brush(int type, int maximum_origin)
{
    Tile tile = {0};
    u8(type);
    if (type == 1) u32(next() & 0xFFFFFF);
    if (type == 2) {
        tile.pointer = pointer();
        tile.width = range(1, 9);
        tile.height = range(1, 9);
        u32(range(-20, maximum_origin)); u32(range(-20, maximum_origin));
    }
    return tile;
}

static void finish_brush(Tile tile)
{
    if (!tile.pointer) return;
    point_here(tile.pointer);
    image(any_format(), tile.width, tile.height);
}

typedef struct { uint32_t pointer; int width, height; } Mask;

static Mask mask(Box box, int percent)
{
    Mask mask = {0};
    if (!chance(percent)) { u8(0); u32(0); u32(0); u32(0); return mask; }
    int x = range(0, 5), y = range(0, 5);
    u8(range(0, 1)); u32(x); u32(y);
    mask.pointer = pointer();
    /* Sometimes smaller than the drawing. */
    mask.width = box.width + x - (box.width > 4 && chance(20) ? 4 : 0);
    mask.height = box.height + y - (box.height > 4 && chance(20) ? 4 : 0);
    return mask;
}

static void finish_mask(Mask mask)
{
    if (!mask.pointer) return;
    point_here(mask.pointer);
    image(MONO_BE, mask.width, mask.height);
}

/* ---- Canvas ---- */

static uint32_t background[WIDTH * HEIGHT], pixels[WIDTH * HEIGHT];
static SpiceCanvas *canvas;
static gzFile output;

static void cache_put(SpiceImageCache *cache, uint64_t id, pixman_image_t *image) {}
static pixman_image_t *cache_get(SpiceImageCache *cache, uint64_t id) { return NULL; }
static SpiceCanvas *surface_get(SpiceImageSurfaces *surfaces, uint32_t id) { return NULL; }

static void finish(const char *category, uint32_t type)
{
    static spice_parse_channel_func_t parse;
    unsigned int maximum;
    if (!parse) parse = spice_get_server_channel_parser(SPICE_CHANNEL_DISPLAY, &maximum);
    size_t size;
    message_destructor_t destroy;
    uint8_t *message = parse(body, body + used, type, 2, &size, &destroy);
    if (!message) { fprintf(stderr, "%s: message refused\n", category); exit(1); }

    memcpy(pixels, background, sizeof(pixels));
#define DRAW(Type, name) { \
        SpiceMsgDisplay##Type *m = (void *)message; \
        canvas->ops->name(canvas, &m->base.box, &m->base.clip, &m->data); \
        break; }
    switch (type) {
    case SPICE_MSG_DISPLAY_DRAW_FILL: DRAW(DrawFill, draw_fill)
    case SPICE_MSG_DISPLAY_DRAW_OPAQUE: DRAW(DrawOpaque, draw_opaque)
    case SPICE_MSG_DISPLAY_DRAW_COPY: DRAW(DrawCopy, draw_copy)
    case SPICE_MSG_DISPLAY_DRAW_BLEND: DRAW(DrawBlend, draw_blend)
    case SPICE_MSG_DISPLAY_DRAW_BLACKNESS: DRAW(DrawBlackness, draw_blackness)
    case SPICE_MSG_DISPLAY_DRAW_WHITENESS: DRAW(DrawWhiteness, draw_whiteness)
    case SPICE_MSG_DISPLAY_DRAW_INVERS: DRAW(DrawInvers, draw_invers)
    case SPICE_MSG_DISPLAY_DRAW_ROP3: DRAW(DrawRop3, draw_rop3)
    case SPICE_MSG_DISPLAY_DRAW_STROKE: DRAW(DrawStroke, draw_stroke)
    case SPICE_MSG_DISPLAY_DRAW_TEXT: DRAW(DrawText, draw_text)
    case SPICE_MSG_DISPLAY_DRAW_TRANSPARENT: DRAW(DrawTransparent, draw_transparent)
    case SPICE_MSG_DISPLAY_DRAW_ALPHA_BLEND: DRAW(DrawAlphaBlend, draw_alpha_blend)
    default: abort();
    }
    destroy(message);

    gzwrite(output, category, 4);
    gzwrite(output, &type, 4);
    gzwrite(output, &used, 4);
    gzwrite(output, body, used);
    gzwrite(output, pixels, sizeof(pixels));
}

/* ---- Commands ---- */

static void fill(const char *category, int brush_type, int masked)
{
    used = 0;
    Box box = random_box();
    base(box, true);
    Tile tile = brush(brush_type, 20);
    operation();
    Mask m = mask(box, masked);
    finish_brush(tile);
    finish_mask(m);
    finish(category, SPICE_MSG_DISPLAY_DRAW_FILL);
}

static void constant(void)
{
    used = 0;
    Box box = random_box();
    base(box, true);
    finish_mask(mask(box, 50));
    finish("cnst", SPICE_MSG_DISPLAY_DRAW_BLACKNESS + range(0, 2));
}

enum Scaling { SAME_SIZE, NEAREST, SMOOTH };

/* Draws an image with all the commands that have one. */
static void copy(const char *category, uint32_t type, enum Scaling scaling, int masked, int brush_type)
{
    used = 0;
    Box box = random_box();
    base(box, true);
    uint8_t alpha = chance(30) ? 255 : range(1, 254);
    if (type == SPICE_MSG_DISPLAY_DRAW_ALPHA_BLEND) { u8(0); u8(alpha); }
    uint32_t source = pointer();
    /* At the border of the image, a smooth copy of the reference fades to black. */
    int border = scaling == SMOOTH;
    int x = range(border, 4), y = range(border, 4), width = box.width, height = box.height;
    if (scaling != SAME_SIZE) { width = range(2, 40); height = range(2, 40); }
    /* Here the reference rounds the origin to the pixels of the destination. */
    if (scaling != SAME_SIZE && type == SPICE_MSG_DISPLAY_DRAW_ROP3) x = y = 0;
    rect(x, y, width, height);
    Tile tile = {0};
    Mask m = {0};
    int format = any_format();
    uint32_t key = 0;
    if (type == SPICE_MSG_DISPLAY_DRAW_TRANSPARENT) {
        format = RGB32;
        key = used;
        u32(0); u32(0);
    } else if (type == SPICE_MSG_DISPLAY_DRAW_ALPHA_BLEND) {
        format = RGBA;
    } else {
        /* For the ternary operations, the reference goes out of the pattern when it starts after the box. */
        if (type == SPICE_MSG_DISPLAY_DRAW_OPAQUE) tile = brush(brush_type, 20);
        if (type == SPICE_MSG_DISPLAY_DRAW_ROP3) tile = brush(brush_type, -6);
        if (type == SPICE_MSG_DISPLAY_DRAW_ROP3) u8(ternary_operation());
        else if (scaling == SMOOTH) u16(8); /* Small differences would become large ones. */
        else operation();
        u8(scaling == SMOOTH ? 0 : 1);
        m = mask(box, masked);
    }
    point_here(source);
    uint32_t start = used;
    image(format, x + width + range(border, 3), y + height + range(border, 3));
    if (key) {
        /* Two colors, one of which is the key. */
        uint32_t colors[] = {next() & 0xFFFFFF, next() & 0xFFFFFF};
        memcpy(body + key, colors, 4);
        memcpy(body + key + 4, colors, 4);
        for (uint32_t i = start + 18 + 18; i < used; i += 4) memcpy(body + i, &colors[next() & 1], 4);
    }
    finish_brush(tile);
    finish_mask(m);
    finish(category, type);
}

static void path_point(bool subpixel)
{
    for (int limit = WIDTH; limit; limit = limit == WIDTH ? HEIGHT : 0)
        u32(range(-10, limit + 10) * 16 + (subpixel ? range(0, 15) : 0));
}

static void stroke(const char *category, bool subpixel, bool curve, int brush_type)
{
    used = 0;
    Box box = {range(-4, 4), range(-4, 4), WIDTH, HEIGHT};
    /* The reference draws wrong lines when more rectangles clip them. */
    base(box, false);
    uint32_t path = pointer();
    u8(0);
    Tile tile = brush(brush_type, 20);
    operation();
    u16(8);
    point_here(path);
    int count = range(1, 3);
    u32(count);
    for (int i = 0; i < count; i++) {
        u8(1 | (chance(40) ? 2 | 8 : 2) | (curve ? 16 : 0));
        int points = curve ? 1 + 3 * range(1, 2) : range(2, 6);
        u32(points);
        while (points--) path_point(subpixel);
    }
    finish_brush(tile);
    finish(category, SPICE_MSG_DISPLAY_DRAW_STROKE);
}

/* The reference starts the pattern of a character from the character, and ignores the flag of the
 * rows from top to bottom. */
static void text(const char *category, int bits, int background_brush)
{
    used = 0;
    Box box = {range(-4, 4), range(-4, 4), WIDTH, HEIGHT};
    base(box, true);
    uint32_t string = pointer();
    if (background_brush) { Box area = random_box(); rect(area.x, area.y, area.width, area.height); }
    else rect(0, 0, 0, 0);
    brush(1, 0);
    Tile back = brush(background_brush, 20);
    u16(8); u16(8);
    point_here(string);
    int count = range(1, 5);
    u16(count);
    u8(bits == 1 ? 1 : 2);
    for (int i = 0; i < count; i++) {
        int width = range(1, 12), height = range(1, 14);
        /* Where characters with 4 bits overlap, the reference does not keep the largest value. */
        u32(bits == 4 ? i * 15 : range(-4, WIDTH)); u32(range(0, HEIGHT));
        u32(range(-2, 2)); u32(range(-12, 0));
        u16(width); u16(height);
        random_bytes((width * bits + 7) / 8 * height);
    }
    finish_brush(back);
    finish(category, SPICE_MSG_DISPLAY_DRAW_TEXT);
}

int main(int argc, char **argv)
{
    if (argc != 2) { fprintf(stderr, "usage: drawings file\n"); return 2; }
    for (int i = 0; i < WIDTH * HEIGHT; i++) background[i] = i / WIDTH % 8 < 4 ? next() & 0xFFFFFF : (uint32_t)i * 77;

    static const SpiceImageCacheOps cache_ops = {
        cache_put, cache_get,
#ifdef SW_CANVAS_CACHE
        cache_put, cache_put, cache_get,
#endif
    };
    static const SpiceImageSurfacesOps surface_ops = {surface_get};
    SpiceImageCache cache = {&cache_ops};
    SpiceImageSurfaces surfaces = {&surface_ops};
    canvas = canvas_create_for_data(
        WIDTH, HEIGHT, SPICE_SURFACE_FMT_32_xRGB, (uint8_t *)pixels, WIDTH * 4, &cache, &surfaces, NULL, NULL, NULL);

    output = gzopen(argv[1], "wb9");
    if (!output) { perror(argv[1]); return 1; }
    gzwrite(output, background, sizeof(background));
    enum { ROUNDS = 25 };
    for (int i = 0; i < ROUNDS; i++) {
        fill("fill", 1, 0);
        fill("fila", range(1, 2), 100);
        fill("tile", 2, 0);
        constant();
        copy("copy", SPICE_MSG_DISPLAY_DRAW_COPY, SAME_SIZE, 0, 0);
        copy("cpym", SPICE_MSG_DISPLAY_DRAW_COPY, SAME_SIZE, 100, 0);
        copy("blnd", SPICE_MSG_DISPLAY_DRAW_BLEND, SAME_SIZE, 30, 0);
        copy("near", SPICE_MSG_DISPLAY_DRAW_COPY, NEAREST, 30, 0);
        copy("smth", SPICE_MSG_DISPLAY_DRAW_COPY, SMOOTH, 0, 0);
        copy("opaq", SPICE_MSG_DISPLAY_DRAW_OPAQUE, SAME_SIZE, 30, range(1, 2));
        copy("rop3", SPICE_MSG_DISPLAY_DRAW_ROP3, SAME_SIZE, 30, range(1, 2));
        copy("rop3", SPICE_MSG_DISPLAY_DRAW_ROP3, SAME_SIZE, 0, range(1, 2));
        copy("rpsc", SPICE_MSG_DISPLAY_DRAW_ROP3, NEAREST, 0, range(1, 2));
        copy("trns", SPICE_MSG_DISPLAY_DRAW_TRANSPARENT, SAME_SIZE, 0, 0);
        copy("trsc", SPICE_MSG_DISPLAY_DRAW_TRANSPARENT, NEAREST, 0, 0);
        copy("alph", SPICE_MSG_DISPLAY_DRAW_ALPHA_BLEND, SAME_SIZE, 0, 0);
        copy("alsc", SPICE_MSG_DISPLAY_DRAW_ALPHA_BLEND, NEAREST, 0, 0);
        stroke("line", false, false, 1);
        stroke("linx", true, false, range(1, 2));
        stroke("curv", true, true, 1);
        text("txt1", 1, range(0, 2));
        text("txt4", 4, range(0, 2));
        /* Not with 8 bits: the reference reads the wrong row, and says that nobody tried it. */
    }
    gzclose(output);
    return 0;
}
