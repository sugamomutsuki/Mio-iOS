// Headless regression probe for the actual MPVKit libmpv/libass binaries.
#if __has_include(<Libmpv/client.h>)
#include <Libmpv/client.h>
#elif __has_include(<Libmpv/mpv/client.h>)
#include <Libmpv/mpv/client.h>
#else
#include <mpv/client.h>
#endif
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void fail(const char *message) {
    fprintf(stderr, "PlaybackSmoke: %s\n", message);
    exit(EXIT_FAILURE);
}

static void check(int status, const char *operation) {
    if (status < 0) {
        fprintf(stderr, "PlaybackSmoke: %s: %s\n", operation, mpv_error_string(status));
        exit(EXIT_FAILURE);
    }
}

static int sized = 0;

enum Opening { FOREGROUND, BACKGROUND_AUDIO, BACKGROUND_VIDEO_ONLY };

static void wait_for_restart(mpv_handle *ctx, enum Opening opening) {
    int64_t deadline = mpv_get_time_us(ctx) + 10000000;
    while (mpv_get_time_us(ctx) < deadline) {
        mpv_event *e = mpv_wait_event(ctx, 0.2);
        if (e->event_id == MPV_EVENT_HOOK) {
            uint64_t hook = ((mpv_event_hook *)e->data)->id;
            int64_t w = 0, h = 0;
            check(mpv_get_property(ctx, "track-list/0/demux-w", MPV_FORMAT_INT64, &w), "width before VO");
            check(mpv_get_property(ctx, "track-list/0/demux-h", MPV_FORMAT_INT64, &h), "height before VO");
            if (w != 320 || h != 180 || sized) fail("invalid preloaded dimensions");
            if (opening == BACKGROUND_VIDEO_ONLY) {
                char *count = mpv_get_property_string(ctx, "track-list/count");
                if (!count || strcmp(count, "1")) fail("expected only the video track");
                mpv_free(count);
                // Simulate returning to the foreground with the preloaded hook
                // still held. Allowing selection with vid=no would end the file.
                check(mpv_set_property_string(ctx, "vid", "auto"), "restore video before selection");
            }
            sized = 1;
            check(mpv_hook_continue(ctx, hook), "continue after sizing");
            continue;
        }
        if (e->event_id == MPV_EVENT_PLAYBACK_RESTART) {
            if (!sized) fail("frame presented before sizing");
            return;
        }
        if (e->event_id == MPV_EVENT_END_FILE || e->event_id == MPV_EVENT_SHUTDOWN)
            fail("unexpected end of playback");
    }
    fail("timeout waiting for playback restart");
}

static const mpv_node *field(const mpv_node *map, const char *key, mpv_format type) {
    if (map->format != MPV_FORMAT_NODE_MAP) fail("expected a screenshot map");
    mpv_node_list *list = map->u.list;
    for (int i = 0; i < list->num; ++i) {
        if (!strcmp(key, list->keys[i]) && list->values[i].format == type)
            return &list->values[i];
    }
    fail("missing screenshot field");
    return NULL;
}

typedef struct {
    int red, green;
    double center_x;
    int ink_rows[3];
    uint64_t glyphs[3][100];
} Marks;

static Marks screenshot(mpv_handle *ctx, const char *mode) {
    mpv_node image = {0};
    const char *args[] = {"screenshot-raw", mode, "rgba", NULL};
    check(mpv_command_ret(ctx, args, &image), mode);
    const int64_t width = field(&image, "w", MPV_FORMAT_INT64)->u.int64;
    const int64_t height = field(&image, "h", MPV_FORMAT_INT64)->u.int64;
    const int64_t stride = field(&image, "stride", MPV_FORMAT_INT64)->u.int64;
    const mpv_byte_array *bytes = field(&image, "data", MPV_FORMAT_BYTE_ARRAY)->u.ba;
    if (width != 320 || height != 180 || stride < 4 * width || !bytes || !bytes->data ||
        (size_t)stride > bytes->size / height)
        fail("unexpected screenshot geometry");
    Marks marks = {0};
    for (int y = 0; y < height; ++y) {
        const unsigned char *row = (const unsigned char *)bytes->data + y * stride;
        for (int x = 0; x < width; ++x) {
            const unsigned char *p = row + x * 4;
            if (y < 80 && p[0] > 140 && p[1] < 85 && p[2] < 85) {
                marks.red++;
                marks.center_x += x;
            }
            if (y >= 80 && p[1] > 120 && p[0] < 100 && p[2] < 100) marks.green++;
            // Each 64-pixel window is centred on an identically styled glyph.
            if (y >= 80 && p[2] > 110 && p[0] < 100 && p[1] < 100) {
                const int centers[] = {40, 104, 264};
                for (int i = 0; i < 3; ++i) {
                    int column = x - centers[i] + 32;
                    if (column < 0 || column >= 64) continue;
                    uint64_t *mask = &marks.glyphs[i][y - 80];
                    if (!*mask) marks.ink_rows[i]++;
                    *mask |= UINT64_C(1) << column;
                }
            }
        }
    }
    if (marks.red) marks.center_x /= marks.red;
    mpv_free_node_contents(&image);
    return marks;
}

static int has_subtitles(const Marks *marks) {
    return marks->red || marks->green || marks->ink_rows[0] ||
           marks->ink_rows[1] || marks->ink_rows[2];
}

static void probe(mpv_handle *ctx, const char *seconds, double expected_x) {
    const char *seek[] = {"seek", seconds, "absolute+exact", NULL};
    check(mpv_command(ctx, seek), "seek");
    wait_for_restart(ctx, FOREGROUND);
    double pos;
    check(mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &pos), "time-pos");
    if (!isfinite(pos) || fabs(pos - atof(seconds)) > 0.15) fail("incorrect seek time");
    Marks plain = screenshot(ctx, "video");
    Marks styled = screenshot(ctx, "subtitles");
    printf("t=%.3f  plain(red=%d green=%d)  ASS(red=%d green=%d x=%.1f)\n",
           pos, plain.red, plain.green, styled.red, styled.green, styled.center_x);
    if (has_subtitles(&plain)) fail("unsubtitled image contains ASS graphics");
    if (expected_x < 0) {
        if (has_subtitles(&styled)) fail("expired subtitles still visible");
    } else {
        // A missing font can produce three visible but identical boxes. Check
        // the short stroke of 一 and the distinct masks of 简 and 繁.
        const int *rows = styled.ink_rows;
        printf("CJK ink rows: 一=%d 简=%d 繁=%d\n", rows[0], rows[1], rows[2]);
        if (rows[0] < 1 || rows[0] > 9 || rows[1] < 15 || rows[2] < 15 ||
            !memcmp(styled.glyphs[1], styled.glyphs[2], sizeof styled.glyphs[1]))
            fail("missing or repeated fallback CJK glyphs");
        if (styled.green < 16) fail("styled green text missing");
        if (styled.red < 500 || fabs(styled.center_x - expected_x) > 14)
            fail("animated ASS drawing missing or misplaced");
    }
}

static int flag(mpv_handle *ctx, const char *key) {
    int value = 0;
    check(mpv_get_property(ctx, key, MPV_FORMAT_FLAG, &value), key);
    return value;
}

static void restore_video(mpv_handle *ctx) {
    if (flag(ctx, "track-list/0/selected") || !flag(ctx, "track-list/1/selected"))
        fail("expected audio-only playback in the background");
    check(mpv_set_property_string(ctx, "vid", "auto"), "restore video in foreground");
    // Reattaching a video track to running audio need not restart playback.
    // Wait for real decoded parameters and a running clock, then verify pixels.
    int64_t deadline = mpv_get_time_us(ctx) + 5000000;
    int configured = 0;
    double first = -1;
    while (mpv_get_time_us(ctx) < deadline) {
        mpv_event *e = mpv_wait_event(ctx, 0.05);
        if (e->event_id == MPV_EVENT_END_FILE || e->event_id == MPV_EVENT_SHUTDOWN)
            fail("unexpected end while restoring video");
        if (e->event_id == MPV_EVENT_VIDEO_RECONFIG) configured = 1;
        int64_t w = 0, h = 0;
        double now = 0;
        if (!configured ||
            mpv_get_property(ctx, "video-params/w", MPV_FORMAT_INT64, &w) < 0 ||
            mpv_get_property(ctx, "video-params/h", MPV_FORMAT_INT64, &h) < 0 ||
            mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &now) < 0 || !isfinite(now))
            continue;
        if (w != 320 || h != 180) fail("wrong dimensions after restoring video");
        if (first < 0) first = now;
        if (now - first < 0.25) continue;
        if (!flag(ctx, "track-list/0/selected") || flag(ctx, "pause"))
            fail("restored video did not keep playing");
        screenshot(ctx, "video");
        puts("Background handoff: audio advanced, video metadata and decoded pixels restored");
        return;
    }
    fail("timeout restoring video after audio-only playback");
}

// Reuse the same player across handoffs. Exercise mpv's real EOF pause,
// old output teardown, paused load and unpause, with no physical audio device.
static void advance(mpv_handle *ctx, const char *next, enum Opening opening) {
    const char *seek[] = {"seek", "3.5", "absolute+exact", NULL};
    check(mpv_command(ctx, seek), "seek near end");
    wait_for_restart(ctx, FOREGROUND);
    check(mpv_set_property_string(ctx, "pause", "no"), "play to end");
    int64_t deadline = mpv_get_time_us(ctx) + 5000000;
    while (!flag(ctx, "eof-reached") || !flag(ctx, "pause")) {
        if (mpv_get_time_us(ctx) > deadline) fail("no EOF pause");
        mpv_wait_event(ctx, 0.05);
    }
    const char *stop[] = {"stop", NULL};
    check(mpv_command(ctx, stop), "close old file");
    deadline = mpv_get_time_us(ctx) + 5000000;
    while (mpv_wait_event(ctx, 0.05)->event_id != MPV_EVENT_END_FILE) {
        if (mpv_get_time_us(ctx) > deadline) fail("old file did not close");
    }
    sized = 0;
    check(mpv_set_property_string(ctx, "pause", "yes"), "load paused");
    check(mpv_set_property_string(ctx, "vid", opening == FOREGROUND ? "auto" : "no"), "set video policy");
    const char *load[] = {"loadfile", next, "replace", NULL};
    check(mpv_command(ctx, load), "open next file");
    wait_for_restart(ctx, opening);
    if (!flag(ctx, "pause") || !flag(ctx, "audio-exclusive")) fail("lost playback options");
    if (opening == BACKGROUND_VIDEO_ONLY) {
        if (!flag(ctx, "track-list/0/selected")) fail("video-only file lost its track");
        screenshot(ctx, "video");
        puts("Video-only handoff: deferred selection yielded a decoded frame");
    } else {
        char *ao = mpv_get_property_string(ctx, "current-ao");
        if (!ao || strcmp(ao, "null")) fail("test audio output was not opened");
        mpv_free(ao);
    }
    double start = 0, now = 0;
    check(mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &start), "new start");
    if (!isfinite(start) || fabs(start) > 0.15) fail("expected start of new file");
    check(mpv_set_property_string(ctx, "pause", "no"), "start next file");
    deadline = mpv_get_time_us(ctx) + 5000000;
    do {
        if (mpv_get_time_us(ctx) > deadline) fail("next file stayed on its first frame");
        mpv_wait_event(ctx, 0.05);
        check(mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &now), "advancing clock");
    } while (now - start < 0.25);
    if (!isfinite(now) || flag(ctx, "pause")) fail("new file paused unexpectedly");
    printf("Handoff: %.3f -> %.3f seconds, playing\n", start, now);
    if (opening == BACKGROUND_AUDIO) restore_video(ctx);
}

int main(int argc, char **argv) {
    if (argc != 6) fail("expected two AV clips, one video-only clip, ASS and font directory");
    alarm(45);
    mpv_handle *ctx = mpv_create();
    if (!ctx) fail("mpv_create failed");
    const char *settings[][2] = {
        {"config", "no"}, {"load-scripts", "no"}, {"terminal", "yes"},
        {"msg-level", "all=warn"}, {"vo", "null"}, {"hwdec", "no"},
        {"ao", "null"}, {"audio-exclusive", "yes"}, {"keep-open-pause", "yes"},
        {"pause", "yes"}, {"screenshot-sw", "yes"},
        {"keepaspect", "no"}, {"sub-auto", "no"}, {"sid", "no"}, {"secondary-sid", "no"},
        {"keep-open", "yes"}, {"access-references", "no"}, {"autoload-files", "no"},
        {"secondary-sub-ass-override", "no"},
        {"sub-font", "Noto Sans CJK SC"}, {"sub-font-provider", "auto"},
        {"sub-ass-override", "no"}, {"embeddedfonts", "yes"}
    };
    for (size_t i = 0; i < sizeof(settings) / sizeof(*settings); ++i)
        check(mpv_set_option_string(ctx, settings[i][0], settings[i][1]), settings[i][0]);
    check(mpv_initialize(ctx), "initialize");
    check(mpv_set_property_string(ctx, "sub-fonts-dir", argv[3]), "sub-fonts-dir");
    check(mpv_hook_add(ctx, 4, "on_preloaded", 0), "watch dimensions before video configuration");
    const char *load[] = {"loadfile", argv[1], "replace", NULL};
    check(mpv_command(ctx, load), "loadfile");
    wait_for_restart(ctx, FOREGROUND);
    // Mirror the iPhone runtime: add an external track after the first frame
    // and select its SID only after checking the path in the track list.
    const char *attach[] = {"sub-add", argv[2], "auto", "Mio", NULL};
    check(mpv_command(ctx, attach), "sub-add");
    char *count = mpv_get_property_string(ctx, "track-list/count");
    char *path = mpv_get_property_string(ctx, "track-list/2/external-filename");
    char *sid = mpv_get_property_string(ctx, "track-list/2/id");
    if (!count || atoi(count) != 3 || !path || strcmp(path, argv[2]) || !sid)
        fail("subtitle track not found after sub-add");
    check(mpv_set_property_string(ctx, "sid", sid), "select external ASS");
    mpv_free(count);
    mpv_free(path);
    mpv_free(sid);
    // The 36px-wide vector starts at x=20 and moves 80 px/s for three seconds.
    probe(ctx, "0.5", 78);
    probe(ctx, "2.5", 238);
    probe(ctx, "3.5", -1);
    probe(ctx, "0.5", 78);
    advance(ctx, argv[4], FOREGROUND);
    advance(ctx, argv[1], FOREGROUND);
    advance(ctx, argv[4], BACKGROUND_AUDIO);
    advance(ctx, argv[5], BACKGROUND_VIDEO_ONLY);
    mpv_terminate_destroy(ctx);
    puts("PlaybackSmoke passed: decoded frame, styled text, CJK fallback, moving ASS drawing, end time, backward seek.");
    return EXIT_SUCCESS;
}
