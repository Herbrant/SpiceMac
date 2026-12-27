/* Writes the codec fixtures with the encoders of the SPICE server. See build.sh.
 *
 * With `bench` it writes instead recordings of a large picture, to measure the client. */
#include <glib.h>
#include <lz4.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>

#include "common/lz.h"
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

/* ---- Recordings to measure the client ---- */

G_GNUC_NORETURN static void lz_error(LzUsrContext *usr, const char *format, ...) { puts(format); exit(1); }
static void lz_note(LzUsrContext *usr, const char *format, ...) {}
static void *lz_malloc(LzUsrContext *usr, int size) { return malloc(size); }
static void lz_free(LzUsrContext *usr, void *pointer) { free(pointer); }
static int lz_more_space(LzUsrContext *usr, uint8_t **space) { return 0; }
static int lz_more_lines(LzUsrContext *usr, uint8_t **lines) { return 0; }

enum { W = 1920, H = 1080 };

static GString *message;
static void byte(uint8_t value) { g_string_append_len(message, (char *)&value, 1); }
static void word(uint32_t value) { g_string_append_len(message, (char *)&value, 4); }

static void write_message(FILE *file, uint16_t type)
{
    uint32_t size = message->len;
    fwrite(&type, 2, 1, file);
    fwrite(&size, 4, 1, file);
    fwrite(message->str, 1, size, file);
    g_string_truncate(message, 0);
}

/* A session that shows one picture, in the format of the Benchmark tool. */
static void record(const char *path, const char *name, int image_type, const void *data, uint32_t size)
{
    char *output = g_strconcat(path, ".", name, NULL);
    FILE *file = fopen(output, "wb");
    if (!file) { perror(output); exit(1); }
    message = g_string_new(NULL);
    word(0); word(W); word(H); word(32); word(1);
    write_message(file, 314); /* Create the surface. */
    write_message(file, 0);
    word(0); word(0); word(0); word(H); word(W); byte(0); /* Base. */
    word(21 + 4 + 16 + 2 + 1 + 13);
    word(0); word(0); word(H); word(W);
    byte(8); byte(0); byte(1); /* Put, nearest. */
    for (int i = 0; i < 13; i++) byte(0);
    word(1); word(0); byte(image_type); byte(0); word(W); word(H);
    word(size);
    g_string_append_len(message, data, size);
    write_message(file, 304); /* Copy. */
    write_message(file, 0);
    fclose(file);
    printf("%s: %u kB\n", output, size / 1024);
}

/* `path` holds 1920 x 1080 pixels as BGRA. Writes a recording for each codec next to it, and
 * measures the reference QUIC decoder. */
static void bench(const char *path)
{
    uint8_t *pixels = malloc(W * H * 4), *out = malloc(W * H * 6);
    FILE *file = fopen(path, "rb");
    if (!file || fread(pixels, 4, W * H, file) != W * H) { perror(path); exit(1); }

    LzUsrContext lz_context = {lz_error, lz_note, lz_note, lz_malloc, lz_free, lz_more_space, lz_more_lines};
    int size = lz_encode(lz_create(&lz_context), LZ_IMAGE_TYPE_RGB32, W, H, true, pixels, H, W * 4, out, W * H * 6);
    record(path, "lz", 101, out, size);

    GlzContext context = {{glz_error, glz_note, glz_note, glz_malloc, glz_free, glz_more_lines, glz_more_space,
                           glz_free_image}};
    GlzEncoderContext *glz = glz_encoder_create(0, glz_enc_dictionary_create(4 << 20, 1, &context.base), &context.base);
    GlzEncDictImageContext *image;
    size = glz_encode(glz, LZ_IMAGE_TYPE_RGB32, W, H, true, pixels, H, W * 4, out, W * H * 6, NULL, &image);
    record(path, "glz", 102, out, size);

    uint8_t *packed = malloc(LZ4_compressBound(W * H * 4) + 6);
    packed[0] = 1;
    packed[1] = 8;
    size = LZ4_compress_default((char *)pixels, (char *)packed + 6, W * H * 4, LZ4_compressBound(W * H * 4));
    uint32_t length = GUINT32_TO_BE(size);
    memcpy(packed + 2, &length, 4);
    record(path, "lz4", 109, packed, size + 6);

    uint32_t *words;
    size = encode_quic(QUIC_IMAGE_TYPE_RGB32, 4, pixels, W, H, &words);
    record(path, "quic", 1, words, size);
    QuicContext *quic = quic_create(&quic_context);
    enum { ROUNDS = 20 };
    clock_t start = clock();
    for (int i = 0; i < ROUNDS; i++) {
        QuicImageType type;
        int width, height;
        quic_decode_begin(quic, words, size / 4, &type, &width, &height);
        quic_decode(quic, QUIC_IMAGE_TYPE_RGB32, pixels, W * 4);
    }
    printf("reference QUIC decoder: %.2f ms\n", (clock() - start) * 1000.0 / CLOCKS_PER_SEC / ROUNDS);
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
