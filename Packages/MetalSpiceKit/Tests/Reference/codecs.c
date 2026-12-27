/* Writes the codec fixtures with the encoders of the SPICE server. See build.sh.
 *
 * With `bench` it measures instead the reference QUIC decoder on a large image. */
#include <glib.h>
#include <lz4.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>

#include "common/quic.h"
#include "glz-encoder.h"

/* Same as `Pattern` in the Swift tests. */
enum { WIDTH = 199, HEIGHT = 120 };

static uint32_t pattern(int x, int row)
{
    int y = row >= 80 ? row - 80 : row;
    if (y < 20) return 0x80336699;
    if (y < 40) return 0xFF000000 | (uint32_t)(x % 16) * 0x0F0705;
    uint32_t value = (uint32_t)(y * WIDTH + x) * 2654435761u;
    return value ^ (value >> 15);
}

static uint16_t rgb555(uint32_t p) { return (p >> 19 & 31) << 10 | (p >> 11 & 31) << 5 | (p >> 3 & 31); }

/* Tightly packed pixels; `bytes` for each one. `shift` moves the picture, as when scrolling. */
static uint8_t *picture(int bytes, bool bottom_up, int shift)
{
    uint8_t *result = malloc(WIDTH * HEIGHT * bytes), *out = result;
    for (int row = 0; row < HEIGHT; row++) {
        for (int x = 0; x < WIDTH; x++, out += bytes) {
            uint32_t p = pattern(x, ((bottom_up ? HEIGHT - 1 - row : row) + shift) % HEIGHT);
            uint16_t p16 = rgb555(p);
            if (bytes == 1) *out = p;
            else memcpy(out, bytes == 2 ? (void *)&p16 : (void *)&p, bytes);
        }
    }
    return result;
}

static const char *directory;

static void save(const char *name, const void *data, size_t size, const char *mode)
{
    char *path = g_build_filename(directory, name, NULL);
    FILE *file = fopen(path, mode);
    if (!file || fwrite(data, 1, size, file) != size) { perror(path); exit(1); }
    fclose(file);
    g_free(path);
}

/* ---- QUIC ---- */

G_GNUC_NORETURN static void quic_error(QuicUsrContext *usr, const char *format, ...) { puts(format); exit(1); }
static void quic_note(QuicUsrContext *usr, const char *format, ...) {}
static void *quic_malloc(QuicUsrContext *usr, int size) { return malloc(size); }
static void quic_free(QuicUsrContext *usr, void *pointer) { free(pointer); }
static int quic_more_space(QuicUsrContext *usr, uint32_t **words, int rows) { return 0; }
static int quic_more_lines(QuicUsrContext *usr, uint8_t **lines) { return 0; }

static QuicUsrContext quic_context = {
    quic_error, quic_note, quic_note, quic_malloc, quic_free, quic_more_space, quic_more_lines,
};

static size_t encode_quic(QuicImageType type, int bytes, uint8_t *pixels, int width, int height, uint32_t **out)
{
    QuicContext *quic = quic_create(&quic_context);
    size_t words = width * height * 2 + 1024;
    *out = malloc(words * 4);
    int used = quic_encode(quic, type, width, height, pixels, height, width * bytes, *out, words);
    if (used <= 0) quic_error(NULL, "quic_encode");
    quic_destroy(quic);
    return used * 4;
}

static void quic(const char *name, QuicImageType type, int bytes)
{
    uint32_t *out;
    size_t size = encode_quic(type, bytes, picture(bytes, false, 0), WIDTH, HEIGHT, &out);
    save(name, out, size, "wb");
}

/* ---- GLZ ---- */

typedef struct { GlzEncoderUsrContext base; uint8_t *lines; int rows; } GlzContext;

G_GNUC_NORETURN static void glz_error(GlzEncoderUsrContext *usr, const char *format, ...) { puts(format); exit(1); }
static void glz_note(GlzEncoderUsrContext *usr, const char *format, ...) {}
static void *glz_malloc(GlzEncoderUsrContext *usr, int size) { return malloc(size); }
static void glz_free(GlzEncoderUsrContext *usr, void *pointer) { free(pointer); }
static int glz_more_lines(GlzEncoderUsrContext *usr, uint8_t **lines) { return 0; }
static int glz_more_space(GlzEncoderUsrContext *usr, uint8_t **space) { return 0; }
static void glz_free_image(GlzEncoderUsrContext *usr, GlzUsrImageContext *image) {}

/* One dictionary for a sequence of images. The window holds three of them, so that the oldest ones
 * leave it. Each image is stored after its length. */
static void glz(void)
{
    static const struct { LzImageType type; int bytes; bool bottom_up; int shift; } images[] = {
        {LZ_IMAGE_TYPE_RGB32, 4, false, 0}, {LZ_IMAGE_TYPE_RGB32, 4, false, 7},
        {LZ_IMAGE_TYPE_RGBA, 4, false, 0},  {LZ_IMAGE_TYPE_RGB32, 4, true, 7},
        {LZ_IMAGE_TYPE_RGBA, 4, false, 13}, {LZ_IMAGE_TYPE_RGB16, 2, false, 0},
        {LZ_IMAGE_TYPE_RGB16, 2, true, 3},  {LZ_IMAGE_TYPE_PLT8, 1, false, 0},
        {LZ_IMAGE_TYPE_PLT8, 1, false, 40}, {LZ_IMAGE_TYPE_RGB24, 3, false, 0},
    };
    GlzContext context = {{glz_error, glz_note, glz_note, glz_malloc, glz_free, glz_more_lines,
                           glz_more_space, glz_free_image}};
    GlzEncDictContext *dictionary = glz_enc_dictionary_create(WIDTH * HEIGHT * 3, 1, &context.base);
    GlzEncoderContext *encoder = glz_encoder_create(0, dictionary, &context.base);
    save("sequence.glz", "", 0, "wb");
    for (size_t i = 0; i < G_N_ELEMENTS(images); i++) {
        size_t capacity = WIDTH * HEIGHT * 6;
        uint8_t *out = malloc(capacity);
        GlzEncDictImageContext *image;
        uint32_t size = glz_encode(
            encoder, images[i].type, WIDTH, HEIGHT, !images[i].bottom_up,
            picture(images[i].bytes, images[i].bottom_up, images[i].shift), HEIGHT, WIDTH * images[i].bytes,
            out, capacity, NULL, &image);
        save("sequence.glz", &size, 4, "ab");
        save("sequence.glz", out, size, "ab");
        if (i == 0) {
            uLongf packed = compressBound(size);
            uint8_t *zlib = malloc(packed + 4);
            memcpy(zlib, &size, 4);
            if (compress2(zlib + 4, &packed, out, size, 3) != Z_OK) glz_error(NULL, "compress2");
            save("rgb32.zglz", zlib, packed + 4, "wb");
        }
    }
}

/* ---- LZ4 ---- */

/* Like lz4_encode of the server: blocks that refer to the previous ones. */
static void lz4(const char *name, int format, int bytes, bool bottom_up)
{
    uint8_t *pixels = picture(bytes, bottom_up, 0);
    uint8_t *out = malloc(WIDTH * HEIGHT * 5), *now = out;
    *now++ = !bottom_up;
    *now++ = format;
    LZ4_stream_t *stream = LZ4_createStream();
    for (int row = 0; row < HEIGHT; row += 50) {
        int size = MIN(50, HEIGHT - row) * WIDTH * bytes;
        int packed = LZ4_compress_fast_continue(
            stream, (char *)pixels + row * WIDTH * bytes, (char *)now + 4, size, LZ4_compressBound(size), 1);
        uint32_t length = GUINT32_TO_BE(packed);
        memcpy(now, &length, 4);
        now += 4 + packed;
    }
    save(name, out, now - out, "wb");
}

/* ---- Speed of the reference decoder ---- */

/* `path` holds 1920 x 1080 pixels as BGRA. Writes the QUIC image next to it. */
static void bench(const char *path)
{
    enum { W = 1920, H = 1080, ROUNDS = 20 };
    uint8_t *pixels = malloc(W * H * 4);
    FILE *file = fopen(path, "rb");
    if (!file || fread(pixels, 4, W * H, file) != W * H) { perror(path); exit(1); }
    uint32_t *out;
    size_t size = encode_quic(QUIC_IMAGE_TYPE_RGB32, 4, pixels, W, H, &out);
    char *name = g_strconcat(path, ".quic", NULL);
    directory = "/";
    save(name, out, size, "wb");
    QuicContext *quic = quic_create(&quic_context);
    clock_t start = clock();
    for (int i = 0; i < ROUNDS; i++) {
        QuicImageType type;
        int width, height;
        quic_decode_begin(quic, out, size / 4, &type, &width, &height);
        quic_decode(quic, QUIC_IMAGE_TYPE_RGB32, pixels, W * 4);
    }
    printf("%s: %zu kB, reference decoder %.2f ms\n", path, size / 1024,
           (clock() - start) * 1000.0 / CLOCKS_PER_SEC / ROUNDS);
}

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "bench")) { bench(argv[2]); return 0; }
    if (argc != 2) { fprintf(stderr, "usage: codecs directory | codecs bench pixels.bgra\n"); return 2; }
    directory = argv[1];
    quic("rgb32.quic", QUIC_IMAGE_TYPE_RGB32, 4);
    quic("rgba.quic", QUIC_IMAGE_TYPE_RGBA, 4);
    quic("rgb24.quic", QUIC_IMAGE_TYPE_RGB24, 3);
    quic("rgb16.quic", QUIC_IMAGE_TYPE_RGB16, 2);
    glz();
    lz4("rgb32.lz4", 8, 4, false);
    lz4("rgb32-bottom-up.lz4", 8, 4, true);
    lz4("rgba.lz4", 9, 4, false);
    lz4("rgb24.lz4", 7, 3, false);
    lz4("rgb16.lz4", 6, 2, false);
    return 0;
}
