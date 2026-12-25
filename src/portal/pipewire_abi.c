#include "pipewire_abi.h"

#include <errno.h>
#include <spa/param/buffers.h>
#include <spa/param/video/format-utils.h>
#include <spa/pod/builder.h>

struct pw_stream *wayspot_pw_source(struct pw_main_loop *loop, const char *name,
                                   const struct pw_stream_events *events, void *data)
{
    struct pw_properties *properties = pw_properties_new(
        PW_KEY_NODE_NAME, name, PW_KEY_MEDIA_TYPE, "Video",
        PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Screen",
        PW_KEY_MEDIA_CLASS, "Video/Source", PW_KEY_NODE_VIRTUAL, "true", NULL);
    if (properties == NULL)
        return NULL;
    return pw_stream_new_simple(pw_main_loop_get_loop(loop), name, properties, events, data);
}

int wayspot_pw_fd(struct pw_main_loop *loop)
{
    return pw_loop_get_fd(pw_main_loop_get_loop(loop));
}

int wayspot_pw_iterate(struct pw_main_loop *loop, int timeout_ms)
{
    return pw_loop_iterate(pw_main_loop_get_loop(loop), timeout_ms);
}

int wayspot_pw_connect(struct pw_stream *stream, uint32_t width, uint32_t height)
{
    uint64_t storage[64];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    const struct spa_video_info_raw shape = {
        .format = SPA_VIDEO_FORMAT_BGRx,
        .size = SPA_RECTANGLE(width, height),
        .framerate = SPA_FRACTION(30, 1),
    };
    const struct spa_pod *format = spa_format_video_raw_build(&b, SPA_PARAM_EnumFormat, &shape);
    if (format == NULL)
        return -ENOMEM;
    return pw_stream_connect(stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
        PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS, &format, 1);
}

int wayspot_pw_buffers(struct pw_stream *stream, const struct spa_pod *format,
                      uint32_t width, uint32_t height, uint32_t stride, uint32_t bytes, bool cursor)
{
    uint64_t storage[96];
    struct spa_video_info_raw shape = {0};
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    if (spa_format_video_raw_parse(format, &shape) < 0 ||
        shape.format != SPA_VIDEO_FORMAT_BGRx || shape.size.width != width || shape.size.height != height ||
        shape.framerate.num != 30 || shape.framerate.denom != 1)
        return -EINVAL;
    const struct spa_pod *params[3] = {
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
            SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(3, 2, 4),
            SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
            SPA_PARAM_BUFFERS_size, SPA_POD_Int((int32_t)bytes),
            SPA_PARAM_BUFFERS_stride, SPA_POD_Int((int32_t)stride),
            SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd))),
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
            SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
            SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header))),
    };
    if (params[0] == NULL || params[1] == NULL)
        return -ENOMEM;
    if (cursor) {
        const int32_t base = sizeof(struct spa_meta_cursor) + sizeof(struct spa_meta_bitmap);
        params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
            SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor),
            SPA_PARAM_META_size, SPA_POD_CHOICE_RANGE_Int(base + 256 * 256 * 4, base + 4, base + 1024 * 1024 * 4));
        if (params[2] == NULL) return -ENOMEM;
    }
    return pw_stream_update_params(stream, params, cursor ? 3 : 2);
}

struct spa_meta_header *wayspot_pw_header(struct spa_buffer *buffer)
{
    return spa_buffer_find_meta_data(buffer, SPA_META_Header, sizeof(struct spa_meta_header));
}

struct spa_meta *wayspot_pw_cursor(struct spa_buffer *buffer)
{
    return spa_buffer_find_meta(buffer, SPA_META_Cursor);
}
