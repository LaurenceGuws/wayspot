/* Independent opt-in PipeWire consumer. Never linked into Wayspot.
 * Checks the actual negotiated buffer metadata, not producer state.
 */
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <spa/param/buffers.h>
#include <spa/buffer/meta.h>
#include <spa/pod/builder.h>
#include <inttypes.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

struct witness {
    struct pw_main_loop *loop;
    struct pw_stream *stream;
    uint32_t width, height, limit, count;
    bool metadata, tiny, failed, received;
    uint64_t sequence;
    int64_t pts;
};

static void fail(struct witness *w, const char *reason)
{
    fprintf(stderr, "CURSOR_CONSUMER_REFUSED %s\n", reason);
    w->failed = true;
    pw_main_loop_quit(w->loop);
}

static uint64_t hash_byte(uint64_t hash, uint8_t byte)
{
    return (hash ^ byte) * UINT64_C(1099511628211);
}

static void format_changed(void *data, uint32_t id, const struct spa_pod *format)
{
    struct witness *w = data;
    if (id != SPA_PARAM_Format || format == NULL)
        return;
    struct spa_video_info_raw raw = {0};
    if (spa_format_video_raw_parse(format, &raw) < 0 ||
        raw.format != SPA_VIDEO_FORMAT_BGRx ||
        raw.size.width != w->width || raw.size.height != w->height) {
        fail(w, "format"); return;
    }
    uint64_t storage[96];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    const struct spa_pod *params[3] = {
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
            SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(3, 2, 4),
            SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
            SPA_PARAM_BUFFERS_size, SPA_POD_Int((int32_t)(w->width * w->height * 4)),
            SPA_PARAM_BUFFERS_stride, SPA_POD_Int((int32_t)(w->width * 4)),
            SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd))),
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
            SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
            SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header))),
    };
    if (w->metadata) {
        const int32_t base = sizeof(struct spa_meta_cursor) + sizeof(struct spa_meta_bitmap);
        if (w->tiny)
            params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
                SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor), SPA_PARAM_META_size, SPA_POD_Int(base + 4));
        else
            params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
                SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor),
                SPA_PARAM_META_size, SPA_POD_CHOICE_RANGE_Int(base + 256 * 256 * 4, base + 4, base + 1024 * 1024 * 4));
    }
    if (params[0] == NULL || params[1] == NULL || (w->metadata && params[2] == NULL) ||
        pw_stream_update_params(w->stream, params, w->metadata ? 3 : 2) < 0)
        fail(w, "parameters");
}

static bool check_buffer(struct witness *w, struct spa_buffer *b)
{
    if (!b || b->n_datas != 1 || !b->datas)
        return false;
    const struct spa_data *plane = &b->datas[0];
    if (!plane->data || !plane->chunk || plane->chunk->stride != (int32_t)(w->width * 4) ||
        plane->chunk->size != w->width * w->height * 4 ||
        plane->chunk->offset > plane->maxsize || plane->chunk->size > plane->maxsize - plane->chunk->offset)
        return false;
    uint64_t rgb = UINT64_C(14695981039346656037);
    const uint8_t *screen = (const uint8_t *)plane->data + plane->chunk->offset;
    for (uint32_t i = 0; i < w->width * w->height; i++)
        for (unsigned channel = 0; channel < 3; channel++)
            rgb = hash_byte(rgb, screen[i * 4 + channel]);
    struct spa_meta_header *h = spa_buffer_find_meta_data(b, SPA_META_Header, sizeof(*h));
    if (!h || (w->received && (h->seq <= w->sequence || h->pts <= w->pts)))
        return false;
    w->sequence = h->seq;
    w->pts = h->pts;
    w->received = true;
    struct spa_meta *meta = spa_buffer_find_meta(b, SPA_META_Cursor);
    if (!w->metadata) {
        if (meta && meta->data && meta->size >= sizeof(struct spa_meta_cursor) &&
            ((struct spa_meta_cursor *)meta->data)->id != 0)
            return false;
        printf("{\"seq\":%" PRIu64 ",\"pts\":%" PRId64 ",\"rgb\":\"%016" PRIx64 "\",\"cursor\":null}\n", h->seq, h->pts, rgb);
        return true;
    }
    if (!meta || !meta->data || meta->size < sizeof(struct spa_meta_cursor))
        return false;
    const struct spa_meta_cursor *cursor = meta->data;
    if (cursor->id == 0) {
        /* Hidden buffers cannot carry leftover bitmap bytes or coordinates. */
        for (size_t i = 0; i < meta->size; i++)
            if (((const uint8_t *)meta->data)[i] != 0)
                return false;
        printf("{\"seq\":%" PRIu64 ",\"pts\":%" PRId64 ",\"rgb\":\"%016" PRIx64 "\",\"cursor\":{\"id\":0,\"capacity\":%u}}\n", h->seq, h->pts, rgb, meta->size);
        return true;
    }
    if (cursor->bitmap_offset != sizeof(*cursor) ||
        meta->size < cursor->bitmap_offset + sizeof(struct spa_meta_bitmap))
        return false;
    const struct spa_meta_bitmap *bitmap = (const void *)((const uint8_t *)meta->data + cursor->bitmap_offset);
    if (bitmap->format != SPA_VIDEO_FORMAT_BGRA || bitmap->size.width == 0 || bitmap->size.height == 0 ||
        bitmap->size.width > 1024 || bitmap->size.height > 1024 ||
        bitmap->stride != (int32_t)(bitmap->size.width * 4) || bitmap->offset != sizeof(*bitmap))
        return false;
    const size_t offset = cursor->bitmap_offset + bitmap->offset;
    const size_t size = (size_t)bitmap->stride * bitmap->size.height;
    if (offset > meta->size || size > meta->size - offset)
        return false;
    const uint8_t *pixels = (const uint8_t *)meta->data + offset;
    uint64_t image = UINT64_C(14695981039346656037);
    uint32_t transparent = 0, partial = 0, opaque = 0;
    for (size_t i = 0; i < size; i += 4) {
        uint8_t a = pixels[i+3];
        if (pixels[i] > a || pixels[i+1] > a || pixels[i+2] > a)
            return false;
        if (a == 0) transparent++;
        else if (a == 255) opaque++;
        else partial++;
        for (unsigned j = 0; j < 4; j++) image = hash_byte(image, pixels[i+j]);
    }
    printf("{\"seq\":%" PRIu64 ",\"pts\":%" PRId64 ",\"rgb\":\"%016" PRIx64 "\","
           "\"cursor\":{\"id\":%u,\"x\":%d,\"y\":%d,\"hx\":%d,\"hy\":%d,"
           "\"width\":%u,\"height\":%u,\"stride\":%d,\"bitmap_offset\":%u,\"offset\":%u,"
           "\"capacity\":%u,\"bitmap\":\"%016" PRIx64 "\",\"transparent\":%u,\"partial\":%u,\"opaque\":%u}}\n",
           h->seq,h->pts,rgb,cursor->id,cursor->position.x,cursor->position.y,cursor->hotspot.x,cursor->hotspot.y,
           bitmap->size.width,bitmap->size.height,bitmap->stride,cursor->bitmap_offset,bitmap->offset,meta->size,image,transparent,partial,opaque);
    return true;
}

static void process(void *data)
{
    struct witness *w = data;
    struct pw_buffer *b;
    while ((b = pw_stream_dequeue_buffer(w->stream)) != NULL) {
        bool ok = check_buffer(w, b->buffer);
        if (pw_stream_queue_buffer(w->stream, b) < 0 || !ok) {
            fail(w, "buffer or metadata"); return;
        }
        fflush(stdout);
        w->count++;
        if (w->limit && w->count >= w->limit) {
            pw_main_loop_quit(w->loop); return;
        }
    }
}

static void state_changed(void *data, enum pw_stream_state old,
                          enum pw_stream_state state, const char *error)
{
    (void)old;
    struct witness *w = data;
    if (state == PW_STREAM_STATE_ERROR) fail(w, error ? error : "stream");
}

static const struct pw_stream_events events = {
    PW_VERSION_STREAM_EVENTS,
    .param_changed = format_changed,
    .process = process,
    .state_changed = state_changed,
};

static void stop(void *data, int signal_number)
{
    (void)signal_number;
    pw_main_loop_quit(((struct witness *)data)->loop);
}

static uint32_t number(const char *s, uint32_t max)
{
    char *end = NULL;
    errno = 0;
    unsigned long value = strtoul(s, &end, 10);
    if (errno || !end || *end || value > max) exit(2);
    return (uint32_t)value;
}

int main(int argc, char **argv)
{
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    const char *pipewire = getenv("PIPEWIRE_RUNTIME_DIR");
    if (argc != 6 || !runtime || !pipewire || strcmp(runtime, pipewire) ||
        (!strstr(runtime, "/wayspot-cast-portal-proof.") && !strstr(runtime, "/wayspot-pw-proof.")) ||
        getenv("PIPEWIRE_REMOTE")) {
        fprintf(stderr, "private cursor consumer required\n"); return 2;
    }
    uint32_t node = number(argv[1], UINT32_MAX-1);
    struct witness w = { .width = number(argv[2],4096), .height = number(argv[3],4096),
                         .limit = number(argv[5],1000), .metadata = !strcmp(argv[4],"metadata") || !strcmp(argv[4],"tiny"),
                         .tiny = !strcmp(argv[4],"tiny") };
    if (!node || !w.width || !w.height || (!w.metadata && strcmp(argv[4],"pixels"))) return 2;
    pw_init(NULL,NULL);
    w.loop = pw_main_loop_new(NULL);
    if (!w.loop) return 2;
    w.stream = pw_stream_new_simple(pw_main_loop_get_loop(w.loop), "wayspot-independent-cursor-consumer",
        pw_properties_new(PW_KEY_NODE_NAME,"wayspot-independent-cursor-consumer",PW_KEY_MEDIA_TYPE,"Video",PW_KEY_MEDIA_CATEGORY,"Capture",PW_KEY_MEDIA_ROLE,"Screen",NULL), &events, &w);
    if (!w.stream) return 2;
    uint64_t storage[64];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(storage,sizeof(storage));
    struct spa_video_info_raw raw = {.format=SPA_VIDEO_FORMAT_BGRx,.size=SPA_RECTANGLE(w.width,w.height),.framerate=SPA_FRACTION(30,1)};
    const struct spa_pod *param = spa_format_video_raw_build(&builder,SPA_PARAM_EnumFormat,&raw);
    if (!param || pw_stream_connect(w.stream,PW_DIRECTION_INPUT,node,PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS,&param,1) < 0)
        return 2;
    pw_loop_add_signal(pw_main_loop_get_loop(w.loop),SIGINT,stop,&w);
    pw_loop_add_signal(pw_main_loop_get_loop(w.loop),SIGTERM,stop,&w);
    pw_main_loop_run(w.loop);
    pw_stream_destroy(w.stream);
    pw_main_loop_destroy(w.loop);
    pw_deinit();
    if (w.failed || !w.received || (w.limit && w.count < w.limit)) return 2;
    printf("CURSOR_CONSUMER_PASS %u\n",w.count);
    return 0;
}
