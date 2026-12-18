#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>

/* Reuse the pinned ffprobe stream, format and chapter rendering functions. The process entry
 * and its parser, logging, file opens and exit paths are unreachable and stripped. */
#define main dsh_unused_ffprobe_main
#define fflush(stream) ((void)0)
#include "fftools/ffprobe.c"
#undef fflush
#undef main

int dsh_ffprobe_projection(AVFormatContext *format, bool streams, bool container, bool chapters, bool json, char **result);

int dsh_ffprobe_projection(AVFormatContext *format, bool streams, bool container, bool chapters, bool json, char **result) {
    if (format->nb_streams > 32) return AVERROR(EFBIG);
    if (chapters && format->nb_chapters > 128) return AVERROR(EFBIG);
    AVBPrint buffer;
    AVTextWriterContext *writer = NULL;
    AVTextFormatContext *text = NULL;
    av_bprint_init(&buffer, 512, 256 * 1024 + 1);
    int status = avtextwriter_create_buffer(&writer, &buffer);
    if (status < 0) goto finish;
    AVTextFormatOptions options = { .show_optional_fields = SHOW_OPTIONAL_FIELDS_AUTO };
    const AVTextFormatter *formatter = json ? &avtextformatter_json : &avtextformatter_default;
    status = avtext_context_open(&text, formatter, writer, NULL, sections, FF_ARRAY_ELEMS(sections), options, NULL);
    if (status < 0) goto finish;

    /* These upstream functions read counters even without a packet/frame scan.
     * Own the projection's static state for one call and publish no process state. */
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    uint64_t counts[32] = {0};
    nb_streams_frames = counts;
    nb_streams_packets = counts;
    show_private_data = 0;
    InputFile input = { .fmt_ctx = format };
    avtext_print_section_header(text, NULL, SECTION_ID_ROOT);
    if (streams) {
        avtext_print_section_header(text, NULL, SECTION_ID_STREAMS);
        for (unsigned index = 0; index < format->nb_streams; index++) {
            InputStream stream = { .st = format->streams[index] };
            status = show_stream(text, format, (int)index, &stream, 0);
            if (status < 0) break;
        }
        avtext_print_section_footer(text);
    }
    if (status >= 0 && chapters) {
        do_show_chapter_tags = 1;
        status = show_chapters(text, &input);
        do_show_chapter_tags = 0;
    }
    if (status >= 0 && container) status = show_format(text, &input);
    avtext_print_section_footer(text);
    nb_streams_frames = NULL;
    nb_streams_packets = NULL;
    pthread_mutex_unlock(&lock);

finish:
    avtextwriter_context_close(&writer);
    avtext_context_close(&text);
    if (!av_bprint_is_complete(&buffer)) status = AVERROR(EFBIG);
    if (status < 0) {
        av_bprint_finalize(&buffer, NULL);
        return status;
    }
    return av_bprint_finalize(&buffer, result);
}
