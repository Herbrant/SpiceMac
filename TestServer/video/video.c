/* Draws a video on a fake display device: four still quarters of known colors, and a bar that moves
 * over noise. The SPICE server notices the video and sends it as a stream.
 *
 * usage: video codecs, e.g. gstreamer:h264 or spice:mjpeg */
#include <config.h>

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "test-display-base.h"

enum { WIDTH = 1280, HEIGHT = 720, FRAMES_PER_SECOND = 30 };

static const uint32_t colors[] = {0xC02020, 0x20B040, 0x2040D0, 0xE0E0E0};

/* SPICE 0.15.2 crashes when a client connects in the middle of a video, even the one of the client
 * before. So the video starts with the client, and the program ends with it: the container starts
 * it again. */
static int connected;
static void client_connected(Test *test) { connected = 1; }
static void channel_event(int event, SpiceChannelEventInfo *info)
{
    /* The callback of the display device for this is not called until the next client. */
    if (event == SPICE_CHANNEL_EVENT_DISCONNECTED && info->type == SPICE_CHANNEL_MAIN) _exit(0);
}

static void draw_frame(Test *test, Command *command)
{
    static int count;
    if (!connected) {
        command->command = PATH_PROGRESS; /* Draws nothing. */
        return;
    }
    command->command = SIMPLE_DRAW_BITMAP;
    CommandDrawBitmap *draw = &command->bitmap;
    uint32_t *pixels = malloc(WIDTH * HEIGHT * 4);
    int bar = count++ * 8 % WIDTH;
    for (int y = 0; y < HEIGHT; y++) {
        for (int x = 0; x < WIDTH; x++) {
            uint32_t color = colors[(y >= HEIGHT / 2) * 2 + (x >= WIDTH / 2)];
            if (y >= HEIGHT / 2 - 60 && y < HEIGHT / 2 + 60) color = (rand() & 0x1F1F1F) + 0x404040;
            if (abs(y - HEIGHT / 2) < 40 && x >= bar && x < bar + 80) color = 0xFFFF00;
            pixels[y * WIDTH + x] = color;
        }
    }
    draw->surface_id = 0;
    draw->bbox = (QXLRect){.top = 0, .left = 0, .bottom = HEIGHT, .right = WIDTH};
    draw->num_clip_rects = 0;
    draw->bitmap = (uint8_t *)pixels;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    SpiceCoreInterface *core = basic_event_loop_init();
    core->channel_event = channel_event;
    Test *test = test_new(core);
    spice_server_set_streaming_video(test->server, SPICE_STREAM_VIDEO_ALL);
    if (spice_server_set_video_codecs(test->server, argv[1])) return 2;
    test_add_display_interface(test);

    /* The commands start again from the first one after the last. */
    enum { COUNT = 100000 };
    Command *commands = calloc(COUNT, sizeof(Command));
    commands[0].command = DESTROY_PRIMARY;
    commands[1].command = CREATE_PRIMARY;
    commands[1].create_primary.width = WIDTH;
    commands[1].create_primary.height = HEIGHT;
    for (int i = 2; i < COUNT; i++) {
        commands[i].command = SIMPLE_DRAW_BITMAP;
        commands[i].cb = draw_frame;
    }
    test_set_command_list(test, commands, COUNT);
    test->on_client_connected = client_connected;
    test->wakeup_ms = 1000 / FRAMES_PER_SECOND;
    basic_event_loop_mainloop();
    return 0;
}
