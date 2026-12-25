/* Keep variadic SPA POD construction and loop macros at their C ABI owner. */
#pragma once
#include <pipewire/pipewire.h>
#include <spa/param/video/raw.h>
#include <spa/buffer/meta.h>

struct pw_stream *wayspot_pw_source(struct pw_main_loop *loop, const char *name,
                                   const struct pw_stream_events *events, void *data);
int wayspot_pw_fd(struct pw_main_loop *loop);
int wayspot_pw_iterate(struct pw_main_loop *loop, int timeout_ms);
int wayspot_pw_connect(struct pw_stream *stream, uint32_t width, uint32_t height);
int wayspot_pw_buffers(struct pw_stream *stream, const struct spa_pod *format,
                      uint32_t width, uint32_t height, uint32_t stride, uint32_t bytes, bool cursor);
struct spa_meta_header *wayspot_pw_header(struct spa_buffer *buffer);
struct spa_meta *wayspot_pw_cursor(struct spa_buffer *buffer);
