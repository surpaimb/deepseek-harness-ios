#import "DSHFFmpeg.h"

#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavfilter/version.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libavutil/intreadwrite.h>
#include <libavutil/opt.h>
#include <libavutil/parseutils.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <time.h>

extern int dsh_ffprobe_projection(AVFormatContext *format, bool streams, bool container, bool chapters, bool json, char **result);

static const int64_t maxInputBytes = 32 * 1024 * 1024;
static const int64_t maxVideoPixels = 4096 * 4096;
static const int maxFrameSide = 960;
static const int64_t maxTranscodeBytes = 16 * 1024 * 1024;
static const int64_t maxTranscodeMilliseconds = 15000;
static const int maxTranscodeFrames = 900;
static const int maxTranscodeAudioPackets = 4096;
static const int transcodeSampleRate = 48000;
static const int maxWAVMilliseconds = 60000;
static const int maxClipStartMilliseconds = 300000;
static const int operationSeconds = 10;

@implementation DSHFFmpegCancellation {
    atomic_bool _cancelled;
}

- (instancetype)init {
    if ((self = [super init])) atomic_init(&_cancelled, false);
    return self;
}

- (void)cancel { atomic_store(&_cancelled, true); }
- (BOOL)isCancelled { return atomic_load(&_cancelled); }
@end

typedef struct {
    const uint8_t *bytes;
    int64_t size;
    int64_t position;
    uint64_t deadline;
    void *cancellation;
} MediaSource;

typedef struct {
    MediaSource source;
    AVIOContext *io;
    AVFormatContext *format;
} MediaInput;

static BOOL stopped(MediaSource *source) {
    DSHFFmpegCancellation *token = (__bridge DSHFFmpegCancellation *)source->cancellation;
    return token.isCancelled || clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= source->deadline;
}

static int interrupted(void *opaque) { return stopped(opaque); }

static int readMedia(void *opaque, uint8_t *buffer, int length) {
    MediaSource *source = opaque;
    if (stopped(source)) return AVERROR_EXIT;
    int64_t remaining = source->size - source->position;
    if (remaining == 0) return AVERROR_EOF;
    length = (int)FFMIN(length, remaining);
    memcpy(buffer, source->bytes + source->position, (size_t)length);
    source->position += length;
    return length;
}

static int64_t seekMedia(void *opaque, int64_t offset, int whence) {
    MediaSource *source = opaque;
    if (stopped(source)) return AVERROR_EXIT;
    switch (whence & ~AVSEEK_FORCE) {
        case AVSEEK_SIZE: return source->size;
        case SEEK_CUR: if (offset < -source->position || offset > source->size - source->position) return AVERROR(EINVAL);
                       offset += source->position; break;
        case SEEK_END: if (offset < -source->size || offset > 0) return AVERROR(EINVAL);
                       offset += source->size; break;
        case SEEK_SET: break;
        default: return AVERROR(EINVAL);
    }
    if (offset < 0 || offset > source->size) return AVERROR(EINVAL);
    return source->position = offset;
}

static int denyNestedInput(AVFormatContext *format, AVIOContext **io, const char *url, int flags, AVDictionary **options) {
    (void)format;
    (void)io;
    (void)url;
    (void)flags;
    (void)options;
    return AVERROR(EACCES);
}

static void closeMedia(MediaInput *media) {
    avformat_close_input(&media->format);
    if (media->io) av_freep(&media->io->buffer);
    avio_context_free(&media->io);
}

static uint64_t mediaDeadline(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + (uint64_t)operationSeconds * NSEC_PER_SEC;
}

static int openMediaBefore(MediaInput *media, NSData *input, DSHFFmpegCancellation *cancellation, uint64_t deadline) {
    if (input.length == 0) return AVERROR(EINVAL);
    if (input.length > (NSUInteger)maxInputBytes) return AVERROR(EFBIG);
    media->source = (MediaSource){
        .bytes = input.bytes,
        .size = (int64_t)input.length,
        .deadline = deadline,
        .cancellation = (__bridge void *)cancellation
    };
    if (stopped(&media->source)) return AVERROR_EXIT;

    const int bufferSize = 32 * 1024;
    uint8_t *buffer = av_malloc(bufferSize);
    if (!buffer) return AVERROR(ENOMEM);
    media->io = avio_alloc_context(buffer, bufferSize, 0, &media->source, readMedia, NULL, seekMedia);
    if (!media->io) {
        av_free(buffer);
        return AVERROR(ENOMEM);
    }
    media->format = avformat_alloc_context();
    if (!media->format) return AVERROR(ENOMEM);
    media->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    media->format->pb = media->io;
    media->format->io_open = denyNestedInput;
    media->format->max_streams = 32;
    media->format->max_probe_packets = 1024;
    media->format->max_index_size = 2 * 1024 * 1024;
    media->format->probesize = 2 * 1024 * 1024;
    media->format->format_whitelist = av_strdup("mov,wav,mp3,flac");
    if (!media->format->format_whitelist) return AVERROR(ENOMEM);
    media->format->interrupt_callback = (AVIOInterruptCB){interrupted, &media->source};

    int status = avformat_open_input(&media->format, NULL, NULL, NULL);
    return status < 0 ? status : avformat_find_stream_info(media->format, NULL);
}

static int openMedia(MediaInput *media, NSData *input, DSHFFmpegCancellation *cancellation) {
    return openMediaBefore(media, input, cancellation, mediaDeadline());
}

static void setMediaError(NSError **error, int status) {
    if (!error) return;
    char message[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(status, message, sizeof(message));
    *error = [NSError errorWithDomain:@"org.dshruntime.ffmpeg" code:status
                             userInfo:@{NSLocalizedDescriptionKey: @(message)}];
}

typedef int (^FrameHandler)(AVFrame *frame, AVRational timeBase);
typedef int (^PacketHandler)(AVPacket *packet);

static int readFramesAndPackets(MediaInput *input, enum AVMediaType type, int streamIndex,
                                PacketHandler otherPacket, FrameHandler handler) {
    const AVCodec *decoder = NULL;
    int stream = av_find_best_stream(input->format, type, streamIndex, -1, &decoder, 0);
    if (stream < 0) return stream;

    AVCodecContext *context = avcodec_alloc_context3(decoder);
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    int status = AVERROR(ENOMEM);
    if (!context || !packet || !frame) goto finish;

    status = avcodec_parameters_to_context(context, input->format->streams[stream]->codecpar);
    if (status < 0) goto finish;
    context->pkt_timebase = input->format->streams[stream]->time_base;
    context->max_pixels = maxVideoPixels;
    context->max_samples = 1 << 20;
    context->thread_count = 2;
    status = avcodec_open2(context, decoder, NULL);
    if (status < 0) goto finish;

    for (BOOL draining = NO; !draining;) {
        if (stopped(&input->source)) {
            status = AVERROR_EXIT;
            break;
        }
        status = av_read_frame(input->format, packet);
        if (status == AVERROR_EOF) draining = YES;
        else if (status < 0) break;
        if (!draining && packet->stream_index != stream) {
            status = otherPacket ? otherPacket(packet) : 0;
            av_packet_unref(packet);
            if (status != 0) break;
            continue;
        }
        status = avcodec_send_packet(context, draining ? NULL : packet);
        av_packet_unref(packet);
        if (status < 0) break;
        while (!stopped(&input->source) && (status = avcodec_receive_frame(context, frame)) >= 0) {
            status = handler(frame, context->pkt_timebase);
            av_frame_unref(frame);
            if (status != 0) goto finish;
        }
        if (stopped(&input->source)) {
            status = AVERROR_EXIT;
            break;
        }
        if (status != AVERROR(EAGAIN) && status != AVERROR_EOF) break;
        status = 0;
    }

finish:
    av_frame_free(&frame);
    av_packet_free(&packet);
    avcodec_free_context(&context);
    return status;
}

static int audioStreamAt(AVFormatContext *format, NSInteger ordinal) {
    for (unsigned i = 0; i < format->nb_streams; i++) {
        if (format->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && ordinal-- == 0) return (int)i;
    }
    return AVERROR_STREAM_NOT_FOUND;
}

typedef enum { VideoScale, VideoCrop, VideoPad, VideoTranspose, VideoHorizontalFlip, VideoVerticalFlip, VideoFPS } VideoFilterKind;

static const char *const transposeDirections[] = {"cclock_flip", "clock", "cclock", "clock_flip"};

typedef struct {
    VideoFilterKind kind;
    int width, height, x, y;
    int direction;
    unsigned int rgb;
    AVRational rate;
} VideoFilter;

typedef struct {
    VideoFilter filters[4];
    NSUInteger count;
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVFrame *output;
    int inputWidth, inputHeight, inputFormat;
} VideoFilterChain;

static int filterNumber(NSString *value) {
    if (!value.length || value.length > 4) return -1;
    int result = 0;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar digit = [value characterAtIndex:i];
        if (digit < '0' || digit > '9') return -1;
        result = result * 10 + digit - '0';
    }
    return result;
}

static AVRational outputFrameRate(NSString *value) {
    if (value.length <= 2) {
        int integer = filterNumber(value);
        if (integer >= 1 && integer <= 60) return (AVRational){integer, 1};
    } else if ([value isEqualToString:@"24000/1001"]) return (AVRational){24000, 1001};
    else if ([value isEqualToString:@"30000/1001"]) return (AVRational){30000, 1001};
    else if ([value isEqualToString:@"60000/1001"]) return (AVRational){60000, 1001};
    return (AVRational){0, 1};
}

static int transposeDirection(NSString *value) {
    const int count = sizeof(transposeDirections) / sizeof(transposeDirections[0]);
    if (value.length == 1) {
        int number = filterNumber(value);
        return number >= 0 && number < count ? number : -1;
    }
    for (int i = 0; i < count; i++) {
        if ([value isEqualToString:@(transposeDirections[i])]) return i;
    }
    return -1;
}

static BOOL paddingColor(NSString *value, unsigned int *rgb) {
    const char *text = value.UTF8String;
    if (!text || value.length < 1 || value.length > 32 || strlen(text) != value.length) return NO;
    const char *hex = text[0] == '#' ? text + 1 : strncmp(text, "0x", 2) == 0 ? text + 2 : NULL;
    if (hex) {
        if (strlen(hex) != 6 || strspn(hex, "0123456789ABCDEFabcdef") != 6) return NO;
    } else if (strspn(text, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz") != value.length ||
               [value caseInsensitiveCompare:@"random"] == NSOrderedSame ||
               [value caseInsensitiveCompare:@"bikeshed"] == NSOrderedSame) {
        return NO;
    }
    uint8_t color[4];
    if (av_parse_color(color, text, (int)value.length, NULL) < 0 || color[3] != UINT8_MAX) return NO;
    *rgb = ((unsigned int)color[0] << 16) | ((unsigned int)color[1] << 8) | color[2];
    return YES;
}

static BOOL parseVideoFilter(NSString *specification, VideoFilterChain *chain) {
    if (!specification) return YES;
    if (!specification.length || specification.length > 192) return NO;
    NSArray<NSString *> *clauses = [specification componentsSeparatedByString:@","];
    if (clauses.count > sizeof(chain->filters) / sizeof(chain->filters[0])) return NO;
    for (NSString *clause in clauses) {
        VideoFilter option = {0};
        if ([clause isEqualToString:@"hflip"]) option.kind = VideoHorizontalFlip;
        else if ([clause isEqualToString:@"vflip"]) option.kind = VideoVerticalFlip;
        else {
            NSArray<NSString *> *assignment = [clause componentsSeparatedByString:@"="];
            if (assignment.count != 2) return NO;
            if ([assignment[0] isEqualToString:@"transpose"]) {
                option.kind = VideoTranspose;
                option.direction = transposeDirection(assignment[1]);
                if (option.direction < 0) return NO;
            } else {
                BOOL crop = [assignment[0] isEqualToString:@"crop"];
                BOOL pad = [assignment[0] isEqualToString:@"pad"];
                if (!crop && !pad && ![assignment[0] isEqualToString:@"scale"]) return NO;
                NSArray<NSString *> *dimensions = [assignment[1] componentsSeparatedByString:@":"];
                NSUInteger count = dimensions.count;
                if (count != (crop || pad ? 4 : 2) && !(pad && count == 5)) return NO;
                option.kind = crop ? VideoCrop : pad ? VideoPad : VideoScale;
                option.width = filterNumber(dimensions[0]);
                option.height = filterNumber(dimensions[1]);
                int limit = crop ? 4096 : maxFrameSide;
                if (option.width < 2 || option.width > limit || option.height < 2 || option.height > limit) return NO;
                if (crop || pad) {
                    option.x = filterNumber(dimensions[2]);
                    option.y = filterNumber(dimensions[3]);
                    if (option.x < 0 || option.x >= limit || option.y < 0 || option.y >= limit) return NO;
                }
                if (pad && (option.x >= option.width || option.y >= option.height ||
                            (count == 5 && !paddingColor(dimensions[4], &option.rgb)))) return NO;
            }
        }
        chain->filters[chain->count++] = option;
    }
    return YES;
}

// Predict the spatial changes before opening the muxer, so leading audio does not have to wait for a video packet.
static int videoFilterDimensions(const VideoFilterChain *chain, AVFrame *dimensions) {
    if (chain->count == 0) return 0;
    if (dimensions->width < 2 || dimensions->height < 2 || dimensions->width > 4096 || dimensions->height > 4096) {
        return AVERROR(EFBIG);
    }
    for (NSUInteger i = 0; i < chain->count; i++) {
        VideoFilter filter = chain->filters[i];
        switch (filter.kind) {
            case VideoHorizontalFlip:
            case VideoVerticalFlip:
            case VideoFPS:
                continue;
            case VideoTranspose: {
                const int width = dimensions->width;
                dimensions->width = dimensions->height;
                dimensions->height = width;
                if (dimensions->sample_aspect_ratio.num > 0 && dimensions->sample_aspect_ratio.den > 0) {
                    dimensions->sample_aspect_ratio = av_inv_q(dimensions->sample_aspect_ratio);
                }
                continue;
            }
            case VideoCrop:
                if (filter.x > dimensions->width - filter.width || filter.y > dimensions->height - filter.height) {
                    return AVERROR(EINVAL);
                }
                break;
            case VideoPad:
                if (dimensions->width > filter.width - filter.x || dimensions->height > filter.height - filter.y) {
                    return AVERROR(EINVAL);
                }
                break;
            case VideoScale:
                dimensions->sample_aspect_ratio = av_mul_q(dimensions->sample_aspect_ratio, (AVRational){
                    dimensions->width * filter.height, dimensions->height * filter.width
                });
                break;
        }
        dimensions->width = filter.width;
        dimensions->height = filter.height;
    }
    return 0;
}

static int openVideoFilters(VideoFilterChain *chain, const AVFrame *frame, AVRational timeBase) {
    AVFrame dimensions = {.width = frame->width, .height = frame->height,
                          .sample_aspect_ratio = frame->sample_aspect_ratio};
    int status = videoFilterDimensions(chain, &dimensions);
    if (status < 0) return status;
    chain->graph = avfilter_graph_alloc();
    chain->output = av_frame_alloc();
    if (!chain->graph || !chain->output) return AVERROR(ENOMEM);
    chain->graph->nb_threads = 1;
    const AVFilter *source = avfilter_get_by_name("buffer");
    if (!source) return AVERROR_FILTER_NOT_FOUND;
    chain->source = avfilter_graph_alloc_filter(chain->graph, source, "input");
    AVBufferSrcParameters *parameters = av_buffersrc_parameters_alloc();
    if (!chain->source || !parameters) {
        av_free(parameters);
        return AVERROR(ENOMEM);
    }
    parameters->format = chain->inputFormat = frame->format;
    parameters->width = chain->inputWidth = frame->width;
    parameters->height = chain->inputHeight = frame->height;
    parameters->sample_aspect_ratio = frame->sample_aspect_ratio;
    parameters->time_base = timeBase;
    parameters->color_space = frame->colorspace;
    parameters->color_range = frame->color_range;
#if LIBAVFILTER_VERSION_INT >= AV_VERSION_INT(12, 5, 100)
    parameters->chroma_location = frame->chroma_location;
#endif
    status = av_buffersrc_parameters_set(chain->source, parameters);
    av_free(parameters);
    if (status < 0) return status;
    status = avfilter_init_str(chain->source, NULL);
    if (status < 0) return status;
    AVFilterContext *previous = chain->source;
    AVFilterContext *pads[sizeof(chain->filters) / sizeof(chain->filters[0])] = {0};
    for (NSUInteger i = 0; i < chain->count; i++) {
        VideoFilter filter = chain->filters[i];
        const char *name = NULL;
        char arguments[80] = {0};
        switch (filter.kind) {
            case VideoScale:
                name = "scale";
                snprintf(arguments, sizeof(arguments), "w=%d:h=%d", filter.width, filter.height);
                break;
            case VideoCrop:
                name = "crop";
                snprintf(arguments, sizeof(arguments), "w=%d:h=%d:x=%d:y=%d:exact=1",
                         filter.width, filter.height, filter.x, filter.y);
                break;
            case VideoPad:
                name = "pad";
                snprintf(arguments, sizeof(arguments), "w=%d:h=%d:x=%d:y=%d:color=0x%06x",
                         filter.width, filter.height, filter.x, filter.y, filter.rgb);
                break;
            case VideoTranspose:
                name = "transpose";
                snprintf(arguments, sizeof(arguments), "dir=%s", transposeDirections[filter.direction]);
                break;
            case VideoHorizontalFlip: name = "hflip"; break;
            case VideoVerticalFlip: name = "vflip"; break;
            case VideoFPS:
                name = "fps";
                snprintf(arguments, sizeof(arguments), "fps=%d/%d:eof_action=pass", filter.rate.num, filter.rate.den);
                break;
        }
        AVFilterContext *next = NULL;
        status = avfilter_graph_create_filter(&next, avfilter_get_by_name(name), NULL,
                                              *arguments ? arguments : NULL, NULL, chain->graph);
        if (status < 0) return status;
        status = avfilter_link(previous, 0, next, 0);
        if (status < 0) return status;
        if (filter.kind == VideoPad) pads[i] = next;
        previous = next;
    }
    status = avfilter_graph_create_filter(&chain->sink, avfilter_get_by_name("buffersink"), "output", NULL, NULL, chain->graph);
    if (status < 0) return status;
    status = avfilter_link(previous, 0, chain->sink, 0);
    if (status < 0) return status;
    status = avfilter_graph_config(chain->graph, NULL);
    if (status < 0) return status;
    for (NSUInteger i = 0; i < chain->count; i++) {
        if (!pads[i]) continue;
        VideoFilter filter = chain->filters[i];
        const AVFilterLink *input = pads[i]->inputs[0];
        const AVPixFmtDescriptor *format = av_pix_fmt_desc_get(input->format);
        if (!format) return AVERROR(EINVAL);
        // FFmpeg aligns canvas sizes and offsets to chroma subsampling. Require an exact layout.
        int horizontalMask = (1 << format->log2_chroma_w) - 1;
        int verticalMask = (1 << format->log2_chroma_h) - 1;
        if (((filter.width | filter.x | input->w) & horizontalMask) ||
            ((filter.height | filter.y | input->h) & verticalMask)) return AVERROR(EINVAL);
    }
    return 0;
}

static int submitFilterFrame(VideoFilterChain *chain, AVFrame *input, AVRational timeBase) {
    if (!chain->graph) {
        int status = openVideoFilters(chain, input, timeBase);
        if (status < 0) return status;
    }
    if (input->width != chain->inputWidth || input->height != chain->inputHeight || input->format != chain->inputFormat) {
        return AVERROR_INPUT_CHANGED;
    }
    return av_buffersrc_add_frame_flags(chain->source, input, AV_BUFFERSRC_FLAG_KEEP_REF);
}

static int filterVideoFrame(VideoFilterChain *chain, AVFrame **frame, AVRational timeBase) {
    if (!chain->count) return 0;
    AVFrame *input = *frame;
    int status = submitFilterFrame(chain, input, timeBase);
    if (status < 0) return status;
    av_frame_unref(chain->output);
    status = av_buffersink_get_frame(chain->sink, chain->output);
    if (status < 0) return status;
    chain->output->best_effort_timestamp = input->best_effort_timestamp;
    chain->output->duration = input->duration;
    *frame = chain->output;
    return 0;
}

static void closeVideoFilters(VideoFilterChain *chain) {
    av_frame_free(&chain->output);
    avfilter_graph_free(&chain->graph);
}

static NSData *encodePNG(AVFrame *original, int *status) {
    const AVCodec *encoder = avcodec_find_encoder(AV_CODEC_ID_PNG);
    if (!encoder) {
        *status = AVERROR_ENCODER_NOT_FOUND;
        return nil;
    }
    AVFrame *rgb = av_frame_alloc();
    AVCodecContext *context = avcodec_alloc_context3(encoder);
    AVPacket *packet = av_packet_alloc();
    struct SwsContext *scale = NULL;
    NSData *result = nil;
    *status = AVERROR(ENOMEM);
    if (!rgb || !context || !packet) goto finish;

    double ratio = fmin(1.0, (double)maxFrameSide / FFMAX(original->width, original->height));
    context->width = rgb->width = FFMAX(1, (int)(original->width * ratio));
    context->height = rgb->height = FFMAX(1, (int)(original->height * ratio));
    context->pix_fmt = rgb->format = AV_PIX_FMT_RGB24;
    context->time_base = (AVRational){1, 1};
    *status = avcodec_open2(context, encoder, NULL);
    if (*status < 0) goto finish;

    *status = av_frame_get_buffer(rgb, 0);
    if (*status < 0) goto finish;
    scale = sws_getContext(original->width, original->height, original->format,
                           rgb->width, rgb->height, rgb->format, SWS_BILINEAR, NULL, NULL, NULL);
    if (!scale) {
        *status = AVERROR(EINVAL);
        goto finish;
    }
    *status = sws_scale_frame(scale, rgb, original);
    if (*status < 0) goto finish;
    rgb->pts = 0;
    *status = avcodec_send_frame(context, rgb);
    if (*status < 0) goto finish;
    *status = avcodec_receive_packet(context, packet);
    if (*status < 0) goto finish;
    result = [NSData dataWithBytes:packet->data length:(NSUInteger)packet->size];

finish:
    sws_freeContext(scale);
    av_packet_free(&packet);
    avcodec_free_context(&context);
    av_frame_free(&rgb);
    return result;
}

typedef struct {
    int framesToSkip;
    int frameLimit;
    int bytesPerFrame;
    BOOL stopAtLimit;
} AudioClip;

static BOOL audioClipComplete(const AudioClip *clip, NSData *pcm) {
    return clip->stopAtLimit && pcm.length == (NSUInteger)clip->frameLimit * clip->bytesPerFrame;
}

static int appendAudio(SwrContext *resample, NSMutableData *pcm, AudioClip *clip,
                       const uint8_t *const *input, int inputCount) {
    int samples = swr_get_out_samples(resample, inputCount);
    if (samples < 0) return samples;
    if (samples > 1 << 20) return AVERROR(EFBIG);
    if (samples == 0) return 0;
    uint8_t *buffer = av_malloc_array((size_t)samples, clip->bytesPerFrame);
    if (!buffer) return AVERROR(ENOMEM);
    int converted = swr_convert(resample, &buffer, samples, input, inputCount);
    if (converted > 0) {
        const int skipped = FFMIN(clip->framesToSkip, converted);
        clip->framesToSkip -= skipped;
        const int available = converted - skipped;
        const int remaining = clip->frameLimit - (int)(pcm.length / clip->bytesPerFrame);
        if (!clip->stopAtLimit && available > remaining) {
            converted = AVERROR(EFBIG);
        } else if (available > 0 && remaining > 0) {
            [pcm appendBytes:buffer + (size_t)skipped * clip->bytesPerFrame
                      length:(NSUInteger)FFMIN(available, remaining) * clip->bytesPerFrame];
        }
    }
    av_free(buffer);
    return converted;
}

static int configureAudioGain(SwrContext *resample, int channels, double volume) {
    if (volume == 1.0) return 0;
    // Keep the intermediate mix in floating point so amplification saturates only at the PCM output.
    int status = av_opt_set_sample_fmt(resample, "internal_sample_fmt", AV_SAMPLE_FMT_FLTP, 0);
    if (status < 0) return status;
    if (volume == 0.0) {
        // A rematrix_volume of zero selects the default matrix. Explicit zero coefficients mute the output.
        const double muted[2 * 8] = {0};
        return swr_set_matrix(resample, muted, channels);
    }
    return av_opt_set_double(resample, "rematrix_volume", volume, 0);
}

static NSData *encodeWAV(NSMutableData *pcm, int sampleRate, int channels) {
    const int bytesPerFrame = channels * sizeof(int16_t);
    uint8_t bytes[44] = {0};
    memcpy(bytes, "RIFF", 4);
    AV_WL32(bytes + 4, (uint32_t)pcm.length + 36);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    AV_WL32(bytes + 16, 16);
    AV_WL16(bytes + 20, 1);
    AV_WL16(bytes + 22, channels);
    AV_WL32(bytes + 24, sampleRate);
    AV_WL32(bytes + 28, sampleRate * bytesPerFrame);
    AV_WL16(bytes + 32, bytesPerFrame);
    AV_WL16(bytes + 34, 8 * sizeof(int16_t));
    memcpy(bytes + 36, "data", 4);
    AV_WL32(bytes + 40, (uint32_t)pcm.length);
    NSMutableData *result = [NSMutableData dataWithBytes:bytes length:sizeof(bytes)];
    [result appendData:pcm];
    return [result copy];
}

typedef struct {
    AVCodecContext *decoder;
    AVCodecContext *encoder;
    SwrContext *resample;
    AVAudioFifo *fifo;
    AVFrame *decoded;
    AVFrame *converted;
    AVFrame *encoded;
    AVChannelLayout inputLayout;
    int sampleRate;
    int sampleFormat;
    int64_t sourceStart;
    int64_t sourceSamples;
    int64_t start;
    int64_t written;
} AudioTranscode;

typedef struct {
    int64_t startMilliseconds;
    int64_t durationMilliseconds;
    BOOL videoComplete;
    BOOL audioComplete;
} VideoWindow;

typedef struct {
    int64_t pts;
    int64_t duration;
    AVRational timeBase;
} VideoFrameTiming;

typedef struct {
    VideoFilterChain filters;
    int64_t start;
    int64_t lastInputPTS;
    int64_t end;
} VideoCadence;

typedef struct {
    MediaSource *source;
    void *data;
    int64_t position;
    AVIOContext *io;
    AVFormatContext *format;
    AVCodecContext *encoder;
    AVStream *stream;
    const AVStream *sourceAudio;
    AVStream *audio;
    DSHFFmpegAudioMode audioMode;
    AudioTranscode audioTranscode;
    VideoWindow window;
    VideoCadence cadence;
    AVFrame *frame;
    AVPacket *packet;
    struct SwsContext *scale;
    AVRational sourceTimeBase;
    AVRational sourceFrameRate;
    AVRational frameRate;
    int64_t originTimestamp;
    int64_t originPTS;
    int64_t lastPTS;
    int64_t commonOrigin;
    int64_t packetBytes;
    int64_t submittedVideoEnd;
    int frameCount;
    int audioPackets;
} VideoOutput;

static BOOL videoWindowComplete(const VideoOutput *output) {
    return output->window.videoComplete && (!output->sourceAudio || output->window.audioComplete);
}

static void setVideoOrigin(VideoOutput *output, int64_t origin) {
    output->commonOrigin = av_sat_add64(origin, output->window.startMilliseconds * 1000);
}

static int writeVideo(void *opaque, const uint8_t *buffer, int length) {
    VideoOutput *output = opaque;
    if (stopped(output->source)) return AVERROR_EXIT;
    if (length < 0 || length > maxTranscodeBytes - output->position) return AVERROR(EFBIG);
    NSMutableData *data = (__bridge NSMutableData *)output->data;
    NSUInteger end = (NSUInteger)(output->position + length);
    if (end > data.length) [data setLength:end];
    [data replaceBytesInRange:NSMakeRange((NSUInteger)output->position, (NSUInteger)length) withBytes:buffer];
    output->position += length;
    return length;
}

static int64_t seekVideo(void *opaque, int64_t offset, int whence) {
    VideoOutput *output = opaque;
    if (stopped(output->source)) return AVERROR_EXIT;
    int64_t size = (int64_t)[(__bridge NSData *)output->data length];
    int64_t origin;
    switch (whence & ~AVSEEK_FORCE) {
        case AVSEEK_SIZE: return size;
        case SEEK_SET: origin = 0; break;
        case SEEK_CUR: origin = output->position; break;
        case SEEK_END: origin = size; break;
        default: return AVERROR(EINVAL);
    }
    if (offset < -origin || offset > size - origin) return AVERROR(EINVAL);
    return output->position = origin + offset;
}

static void closeVideo(VideoOutput *output) {
    AudioTranscode *audio = &output->audioTranscode;
    av_channel_layout_uninit(&audio->inputLayout);
    av_frame_free(&audio->decoded);
    av_frame_free(&audio->converted);
    av_frame_free(&audio->encoded);
    av_audio_fifo_free(audio->fifo);
    swr_free(&audio->resample);
    avcodec_free_context(&audio->decoder);
    avcodec_free_context(&audio->encoder);
    sws_freeContext(output->scale);
    av_packet_free(&output->packet);
    av_frame_free(&output->frame);
    avcodec_free_context(&output->encoder);
    avformat_free_context(output->format);
    if (output->io) av_freep(&output->io->buffer);
    avio_context_free(&output->io);
    closeVideoFilters(&output->cadence.filters);
}

static const char *videoEncoderName(DSHFFmpegVideoCodec codec) {
    switch (codec) {
        case DSHFFmpegVideoCodecMPEG4: return "mpeg4";
        case DSHFFmpegVideoCodecH264: return "h264_videotoolbox";
        case DSHFFmpegVideoCodecHEVC: return "hevc_videotoolbox";
    }
    return NULL;
}

static int openAudioEncoder(VideoOutput *output) {
    AudioTranscode *audio = &output->audioTranscode;
    const AVCodecParameters *source = output->sourceAudio->codecpar;
    const AVCodec *decoder = avcodec_find_decoder(source->codec_id);
    if (!decoder) return AVERROR_DECODER_NOT_FOUND;
    const AVCodec *encoder = avcodec_find_encoder(AV_CODEC_ID_AAC);
    if (!encoder) return AVERROR_ENCODER_NOT_FOUND;
    audio->decoder = avcodec_alloc_context3(decoder);
    audio->encoder = avcodec_alloc_context3(encoder);
    audio->decoded = av_frame_alloc();
    audio->converted = av_frame_alloc();
    audio->encoded = av_frame_alloc();
    if (!audio->decoder || !audio->encoder || !audio->decoded || !audio->encoded || !audio->converted) return AVERROR(ENOMEM);

    int status = avcodec_parameters_to_context(audio->decoder, source);
    if (status < 0) return status;
    audio->decoder->pkt_timebase = output->sourceAudio->time_base;
    audio->decoder->max_samples = 1 << 20;
    audio->decoder->thread_count = 1;
    status = avcodec_open2(audio->decoder, decoder, NULL);
    if (status < 0) return status;

    AVCodecContext *context = audio->encoder;
    av_channel_layout_default(&context->ch_layout, source->ch_layout.nb_channels == 1 ? 1 : 2);
    context->sample_rate = transcodeSampleRate;
    context->sample_fmt = AV_SAMPLE_FMT_FLTP;
    context->time_base = (AVRational){1, transcodeSampleRate};
    context->profile = AV_PROFILE_AAC_LOW;
    context->bit_rate = 64000 * context->ch_layout.nb_channels;
    context->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    status = avcodec_open2(context, encoder, NULL);
    if (status < 0) return status;
    if (context->frame_size <= 0 || context->frame_size > transcodeSampleRate) return AVERROR_INVALIDDATA;
    audio->fifo = av_audio_fifo_alloc(context->sample_fmt, context->ch_layout.nb_channels, context->frame_size);
    if (!audio->fifo) return AVERROR(ENOMEM);
    AVFrame *frame = audio->encoded;
    frame->format = context->sample_fmt;
    frame->sample_rate = context->sample_rate;
    frame->nb_samples = context->frame_size;
    status = av_channel_layout_copy(&frame->ch_layout, &context->ch_layout);
    if (status < 0) return status;
    status = av_frame_get_buffer(frame, 0);
    if (status < 0) return status;
    output->audio->time_base = context->time_base;
    return avcodec_parameters_from_context(output->audio->codecpar, context);
}

static AVRational videoOutputTimeBase(const VideoOutput *output) {
    const int numerator = output->frameRate.num;
    // An exact cadence and millisecond clip boundaries share a timescale small enough for MPEG-4 Part 2.
    int scale = output->cadence.filters.count ? 1000 * numerator / (int)av_gcd(1000, numerator) : 1000;
    return (AVRational){1, scale};
}

static int openMemoryMP4(VideoOutput *output) {
    int status = avformat_alloc_output_context2(&output->format, NULL, "mp4", NULL);
    if (status < 0) return status;

    const int bufferSize = 32 * 1024;
    uint8_t *buffer = av_malloc(bufferSize);
    if (!buffer) return AVERROR(ENOMEM);
    output->io = avio_alloc_context(buffer, bufferSize, 1, output, NULL, writeVideo, seekVideo);
    if (!output->io) {
        av_free(buffer);
        return AVERROR(ENOMEM);
    }
    output->format->pb = output->io;
    output->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    output->format->io_open = denyNestedInput;
    output->format->interrupt_callback = (AVIOInterruptCB){interrupted, output->source};
    return 0;
}

static int openVideo(VideoOutput *output, AVFrame *input, DSHFFmpegVideoCodec codec) {
    const char *name = videoEncoderName(codec);
    const AVCodec *encoder = name ? avcodec_find_encoder_by_name(name) : NULL;
    if (!encoder) return AVERROR_ENCODER_NOT_FOUND;
    if (input->width < 2 || input->height < 2) return AVERROR_INVALIDDATA;
    int status = openMemoryMP4(output);
    if (status < 0) return status;
    output->stream = avformat_new_stream(output->format, NULL);
    output->encoder = avcodec_alloc_context3(encoder);
    output->frame = av_frame_alloc();
    output->packet = av_packet_alloc();
    if (!output->stream || !output->encoder || !output->frame || !output->packet) return AVERROR(ENOMEM);

    AVCodecContext *context = output->encoder;
    double ratio = fmin(1.0, (double)maxFrameSide / FFMAX(input->width, input->height));
    context->width = output->frame->width = FFMAX(2, (int)(input->width * ratio) & ~1);
    context->height = output->frame->height = FFMAX(2, (int)(input->height * ratio) & ~1);
    context->pix_fmt = output->frame->format = AV_PIX_FMT_YUV420P;
    context->time_base = videoOutputTimeBase(output);
    context->framerate = output->frameRate;
    context->sample_aspect_ratio = input->sample_aspect_ratio.num > 0 && input->sample_aspect_ratio.den > 0
        ? input->sample_aspect_ratio : (AVRational){1, 1};
    context->bit_rate = 1800000;
    context->gop_size = 30;
    context->max_b_frames = 0;
    context->thread_count = 2;
    if (output->window.durationMilliseconds || output->cadence.filters.count) context->flags |= AV_CODEC_FLAG_FRAME_DURATION;
    if (output->format->oformat->flags & AVFMT_GLOBALHEADER) context->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    status = avcodec_open2(context, encoder, NULL);
    if (status < 0) return status;
    status = avcodec_parameters_from_context(output->stream->codecpar, context);
    if (status < 0) return status;
    if (codec == DSHFFmpegVideoCodecHEVC) output->stream->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
    output->stream->time_base = context->time_base;
    output->stream->avg_frame_rate = output->frameRate;
    status = av_frame_get_buffer(output->frame, 0);
    if (status < 0) return status;
    if (output->sourceAudio) {
        output->audio = avformat_new_stream(output->format, NULL);
        if (!output->audio) return AVERROR(ENOMEM);
        if (output->audioMode == DSHFFmpegAudioModeEncodeAAC) {
            status = openAudioEncoder(output);
        } else {
            status = avcodec_parameters_copy(output->audio->codecpar, output->sourceAudio->codecpar);
            output->audio->codecpar->codec_tag = 0;
            output->audio->time_base = output->sourceAudio->time_base;
        }
        if (status < 0) return status;
        output->format->avoid_negative_ts = AVFMT_AVOID_NEG_TS_DISABLED;
    }
    return avformat_write_header(output->format, NULL);
}

static int muxVideoOutputPacket(VideoOutput *output, AVPacket *packet, AVRational timeBase, const AVStream *stream) {
    if (stopped(output->source)) return AVERROR_EXIT;
    if (packet->size <= 0 || packet->size > maxTranscodeBytes - output->packetBytes) return AVERROR(EFBIG);
    if (stream == output->audio && output->audioPackets >= maxTranscodeAudioPackets) return AVERROR(EFBIG);
    output->packetBytes += packet->size;
    av_packet_rescale_ts(packet, timeBase, stream->time_base);
    packet->stream_index = stream->index;
    packet->pos = -1;
    int status = av_interleaved_write_frame(output->format, packet);
    if (status >= 0 && stream == output->audio) output->audioPackets++;
    return status;
}

static int writeEncodedMedia(VideoOutput *output, AVCodecContext *encoder, const AVStream *stream, AVFrame *frame) {
    if (stopped(output->source)) return AVERROR_EXIT;
    int status = avcodec_send_frame(encoder, frame);
    if (status < 0) return status;
    while (!stopped(output->source)) {
        status = avcodec_receive_packet(encoder, output->packet);
        if (status == AVERROR(EAGAIN) || status == AVERROR_EOF) return 0;
        if (status < 0) return status;
        AVPacket *packet = output->packet;
        if (stream == output->stream) {
            if (packet->duration <= 0) packet->duration = av_rescale_q(1, av_inv_q(output->frameRate), encoder->time_base);
            if (output->window.durationMilliseconds || output->cadence.filters.count) {
                // VideoToolbox can omit the supplied frame duration. In particular, cap its last packet at actual EOF.
                const int64_t limit = output->submittedVideoEnd;
                if (packet->pts < 0 || packet->pts >= limit) return AVERROR_INVALIDDATA;
                packet->duration = FFMIN(packet->duration, limit - packet->pts);
            }
        } else if (encoder == output->audioTranscode.encoder && packet->duration > 0) {
            size_t size = 0;
            const uint8_t *skip = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size);
            if (skip && size >= 10 && AV_RL32(skip) == 0 && AV_RL32(skip + 4) > 0) {
                // The AAC encoder already shortened this packet's duration. Store it directly in MP4's sample table.
                av_packet_side_data_remove(packet->side_data, &packet->side_data_elems, AV_PKT_DATA_SKIP_SAMPLES);
            }
        }
        status = muxVideoOutputPacket(output, packet, encoder->time_base, stream);
        if (status < 0) return status;
    }
    return AVERROR_EXIT;
}

static int videoFrameInWindow(VideoOutput *output, const AVFrame *frame, VideoFrameTiming *timing) {
    if (output->window.videoComplete) return 0;
    if (frame->best_effort_timestamp == AV_NOPTS_VALUE) return AVERROR_INVALIDDATA;
    const int64_t start = av_rescale_q(frame->best_effort_timestamp, output->sourceTimeBase, AV_TIME_BASE_Q);
    const int64_t offset = av_sat_sub64(start, output->commonOrigin);
    const int64_t limit = output->window.durationMilliseconds * 1000;
    if (offset >= limit) {
        output->window.videoComplete = YES;
        return 0;
    }
    const int64_t duration = frame->duration > 0 ? av_rescale_q(frame->duration, output->sourceTimeBase, AV_TIME_BASE_Q)
                                                 : av_rescale_q(1, av_inv_q(output->sourceFrameRate), AV_TIME_BASE_Q);
    const int64_t end = av_sat_add64(offset, FFMAX(1, duration));
    if (end <= 0) return 0;
    const AVRational milliseconds = {1, 1000};
    timing->pts = av_rescale_q(FFMAX(offset, 0), AV_TIME_BASE_Q, milliseconds);
    timing->duration = av_rescale_q(FFMIN(end, limit), AV_TIME_BASE_Q, milliseconds) - timing->pts;
    timing->timeBase = milliseconds;
    return timing->duration > 0 ? 1 : 0;
}

static int encodeVideoFrame(VideoOutput *output, AVFrame *input, DSHFFmpegVideoCodec codec, const VideoFrameTiming *timing) {
    if (output->frameCount >= maxTranscodeFrames) return AVERROR(EFBIG);
    if (!output->format) {
        int status = openVideo(output, input, codec);
        if (status < 0) return status;
    }
    AVFrame *frame = output->frame;
    AVRational timeBase = output->encoder->time_base;
    int64_t interval = av_rescale_q(1, av_inv_q(output->frameRate), timeBase);
    int64_t pts = output->frameCount ? output->lastPTS + interval : 0;
    if (timing) {
        pts = av_rescale_q(timing->pts, timing->timeBase, timeBase);
        if (output->frameCount && pts <= output->lastPTS) return AVERROR_INVALIDDATA;
    } else if (output->sourceAudio) {
        if (input->best_effort_timestamp == AV_NOPTS_VALUE) return AVERROR_INVALIDDATA;
        int64_t timestamp = av_rescale_q(input->best_effort_timestamp, output->sourceTimeBase, AV_TIME_BASE_Q);
        int64_t relative = av_sat_sub64(timestamp, output->commonOrigin);
        if (relative < 0) return AVERROR_INVALIDDATA;
        if (relative >= maxTranscodeMilliseconds * 1000) return AVERROR(EFBIG);
        pts = av_rescale_q(relative, AV_TIME_BASE_Q, timeBase);
        if (output->frameCount) pts = FFMAX(output->lastPTS + 1, pts);
    } else if (input->best_effort_timestamp != AV_NOPTS_VALUE) {
        int64_t timestamp = av_rescale_q(input->best_effort_timestamp, output->sourceTimeBase, timeBase);
        if (output->originTimestamp == AV_NOPTS_VALUE) {
            output->originTimestamp = timestamp;
            output->originPTS = pts;
        } else {
            const int64_t offset = av_sat_sub64(timestamp, output->originTimestamp);
            if (offset > maxTranscodeMilliseconds || offset < -maxTranscodeMilliseconds) return AVERROR_INVALIDDATA;
            pts = FFMAX(output->lastPTS + 1, output->originPTS + offset);
        }
    }
    int64_t duration = interval;
    if (timing) duration = av_rescale_q(timing->duration, timing->timeBase, timeBase);
    else if (input->duration > 0) duration = av_rescale_q(input->duration, output->sourceTimeBase, timeBase);
    int64_t limit = av_rescale_q(maxTranscodeMilliseconds, (AVRational){1, 1000}, timeBase);
    if (pts >= limit || duration > limit - pts) return AVERROR(EFBIG);

    int status = av_frame_make_writable(frame);
    if (status < 0) return status;
    output->scale = sws_getCachedContext(output->scale, input->width, input->height, input->format,
                                         frame->width, frame->height, frame->format, SWS_BILINEAR, NULL, NULL, NULL);
    if (!output->scale) return AVERROR(ENOMEM);
    status = sws_scale_frame(output->scale, frame, input);
    if (status < 0) return status;
    frame->pts = pts;
    frame->duration = FFMAX(1, duration);
    frame->sample_aspect_ratio = output->encoder->sample_aspect_ratio;
    if (timing) output->submittedVideoEnd = frame->pts + frame->duration;
    status = writeEncodedMedia(output, output->encoder, output->stream, frame);
    if (status >= 0) {
        output->lastPTS = pts;
        output->frameCount++;
    }
    return status;
}

static int drainCadence(VideoOutput *output, DSHFFmpegVideoCodec codec) {
    VideoCadence *cadence = &output->cadence;
    AVFrame *frame = cadence->filters.output;
    const AVRational sinkTimeBase = av_buffersink_get_time_base(cadence->filters.sink);
    const AVRational timeBase = videoOutputTimeBase(output);
    const int64_t origin = av_rescale_q(cadence->start, AV_TIME_BASE_Q, timeBase);
    const int64_t end = av_rescale_q(cadence->end, AV_TIME_BASE_Q, timeBase);
    while (!stopped(output->source)) {
        av_frame_unref(frame);
        int status = av_buffersink_get_frame(cadence->filters.sink, frame);
        if (status == AVERROR(EAGAIN) || status == AVERROR_EOF) return 0;
        if (status < 0) return status;
        if (frame->pts == AV_NOPTS_VALUE || frame->pts < 0 || frame->duration <= 0) return AVERROR_INVALIDDATA;
        int64_t pts = origin + av_rescale_q(frame->pts, sinkTimeBase, timeBase);
        if (pts >= end) continue;
        VideoFrameTiming timing = {.pts = pts, .timeBase = timeBase,
            .duration = FFMIN(end - pts, av_rescale_q(frame->duration, sinkTimeBase, timeBase))};
        status = encodeVideoFrame(output, frame, codec, &timing);
        if (status < 0) return status;
    }
    return AVERROR_EXIT;
}

static int submitCadenceFrame(VideoOutput *output, AVFrame *frame, DSHFFmpegVideoCodec codec, const VideoFrameTiming *clip) {
    VideoCadence *cadence = &output->cadence;
    int64_t start, duration;
    if (clip) {
        start = av_rescale_q(clip->pts, clip->timeBase, AV_TIME_BASE_Q);
        duration = av_rescale_q(clip->duration, clip->timeBase, AV_TIME_BASE_Q);
    } else {
        if (frame->best_effort_timestamp == AV_NOPTS_VALUE) return AVERROR_INVALIDDATA;
        int64_t pts = av_rescale_q(frame->best_effort_timestamp, output->sourceTimeBase, AV_TIME_BASE_Q);
        if (!cadence->filters.graph && !output->sourceAudio) output->commonOrigin = pts;
        start = av_sat_sub64(pts, output->commonOrigin);
        duration = frame->duration > 0 ? av_rescale_q(frame->duration, output->sourceTimeBase, AV_TIME_BASE_Q)
                                      : av_rescale_q(1, av_inv_q(output->sourceFrameRate), AV_TIME_BASE_Q);
    }
    const int64_t limit = maxTranscodeMilliseconds * 1000;
    if (start < 0 || duration <= 0 || (cadence->filters.graph && start < cadence->lastInputPTS)) return AVERROR_INVALIDDATA;
    if (start >= limit || duration > limit - start) return AVERROR(EFBIG);
    if (!cadence->filters.graph) cadence->start = start;
    cadence->lastInputPTS = start;
    cadence->end = FFMAX(cadence->end, start + duration);
    // Run the FPS grid from the first video frame so leading audio does not acquire duplicate video.
    frame->pts = start - cadence->start;
    frame->duration = duration;
    frame->time_base = AV_TIME_BASE_Q;
    int status = submitFilterFrame(&cadence->filters, frame, AV_TIME_BASE_Q);
    return status < 0 ? status : drainCadence(output, codec);
}

static int finishCadence(VideoOutput *output, DSHFFmpegVideoCodec codec) {
    VideoCadence *cadence = &output->cadence;
    if (!cadence->filters.graph) return 0;
    int status = av_buffersrc_close(cadence->filters.source, cadence->end - cadence->start, 0);
    return status < 0 ? status : drainCadence(output, codec);
}

static int copyAACPacket(VideoOutput *output, AVPacket *packet) {
    const AVStream *source = output->sourceAudio;
    if (packet->stream_index != source->index) return 0;
    if (packet->pts == AV_NOPTS_VALUE || packet->dts == AV_NOPTS_VALUE || packet->duration <= 0) return AVERROR_INVALIDDATA;
    int64_t origin = av_rescale_q(output->commonOrigin, AV_TIME_BASE_Q, source->time_base);
    packet->pts = av_sat_sub64(packet->pts, origin);
    packet->dts = av_sat_sub64(packet->dts, origin);
    int64_t limit = av_rescale_q(maxTranscodeMilliseconds, (AVRational){1, 1000}, source->time_base);
    int64_t preroll = av_rescale_q(1, (AVRational){1, 1}, source->time_base);
    if (packet->pts < -preroll || packet->dts < -preroll) return AVERROR_INVALIDDATA;
    if (packet->pts >= limit || packet->dts >= limit || packet->duration > limit - FFMAX(packet->pts, packet->dts)) {
        return AVERROR(EFBIG);
    }
    return muxVideoOutputPacket(output, packet, source->time_base, output->audio);
}

static int writeAACFrames(VideoOutput *output, BOOL drain) {
    AudioTranscode *audio = &output->audioTranscode;
    AVFrame *frame = audio->encoded;
    int available;
    while ((available = av_audio_fifo_size(audio->fifo)) > 0 && (drain || available >= audio->encoder->frame_size)) {
        if (stopped(output->source)) return AVERROR_EXIT;
        int status = av_frame_make_writable(frame);
        if (status < 0) return status;
        frame->nb_samples = FFMIN(available, audio->encoder->frame_size);
        if (av_audio_fifo_read(audio->fifo, (void **)frame->extended_data, frame->nb_samples) != frame->nb_samples) {
            return AVERROR_INVALIDDATA;
        }
        frame->pts = audio->start + audio->written;
        frame->duration = frame->nb_samples;
        status = writeEncodedMedia(output, audio->encoder, output->audio, frame);
        if (status < 0) return status;
        audio->written += frame->nb_samples;
    }
    return 0;
}

static int resampleAndQueueAAC(VideoOutput *output, const uint8_t *const *data, int samples) {
    if (stopped(output->source)) return AVERROR_EXIT;
    AudioTranscode *audio = &output->audioTranscode;
    int outputSamples = swr_get_out_samples(audio->resample, samples);
    if (outputSamples <= 0) return outputSamples;
    const BOOL clipped = output->window.durationMilliseconds != 0;
    const int64_t duration = clipped ? output->window.durationMilliseconds : maxTranscodeMilliseconds;
    const int64_t limit = duration * transcodeSampleRate / 1000;
    const int64_t remaining = limit - audio->start - audio->written - av_audio_fifo_size(audio->fifo);
    // Finish a requested clip exactly. With no edit, detect audio that exceeds the full output limit.
    if (clipped && remaining <= 0) return 0;
    outputSamples = (int)FFMIN(outputSamples, remaining + (clipped ? 0 : 1));
    AVFrame *frame = audio->converted;
    frame->format = audio->encoder->sample_fmt;
    frame->sample_rate = transcodeSampleRate;
    frame->nb_samples = outputSamples;
    int status = av_channel_layout_copy(&frame->ch_layout, &audio->encoder->ch_layout);
    if (status >= 0) status = av_frame_get_buffer(frame, 0);
    if (status >= 0) status = swr_convert(audio->resample, frame->extended_data, outputSamples, data, samples);
    if (status > remaining) status = AVERROR(EFBIG);
    if (status > 0 && av_audio_fifo_write(audio->fifo, (void *const *)frame->extended_data, status) != status) {
        status = AVERROR(ENOMEM);
    }
    av_frame_unref(frame);
    if (status <= 0) return status;
    int encoded = writeAACFrames(output, NO);
    return encoded < 0 ? encoded : status;
}

static int convertAudioFrame(VideoOutput *output, AVFrame *frame) {
    if (output->window.audioComplete) return 0;
    AudioTranscode *audio = &output->audioTranscode;
    AVRational timeBase = output->sourceAudio->time_base;
    AVRational sampleTimeBase = {1, frame->sample_rate};
    if (frame->best_effort_timestamp == AV_NOPTS_VALUE || frame->sample_rate < 8000 || frame->sample_rate > 192000 ||
        frame->nb_samples <= 0 || frame->nb_samples > 65536 || frame->ch_layout.nb_channels < 1 ||
        frame->ch_layout.nb_channels > 8 || !av_channel_layout_check(&frame->ch_layout)) return AVERROR_INVALIDDATA;

    int64_t timestamp = av_rescale_q(frame->best_effort_timestamp, timeBase, sampleTimeBase);
    int samples = frame->nb_samples;
    int skipped = 0;
    BOOL sourceEnded = NO;
    const AVStream *source = output->sourceAudio;
    if (source->duration > 0) {
        int64_t end = av_sat_add64(source->start_time, source->duration);
        int64_t remaining = av_rescale_q(av_sat_sub64(end, frame->best_effort_timestamp), timeBase, sampleTimeBase);
        if (remaining <= 0) return 0;
        sourceEnded = remaining <= samples;
        samples = (int)FFMIN(samples, remaining);
    }

    const BOOL clipped = output->window.durationMilliseconds != 0;
    int64_t clipStart = 0;
    if (clipped) {
        const int64_t end = av_sat_add64(output->commonOrigin, output->window.durationMilliseconds * 1000);
        clipStart = av_rescale_q_rnd(output->commonOrigin, AV_TIME_BASE_Q, sampleTimeBase, AV_ROUND_UP);
        const int64_t clipEnd = av_rescale_q_rnd(end, AV_TIME_BASE_Q, sampleTimeBase, AV_ROUND_UP);
        const int64_t last = av_sat_add64(timestamp, samples);
        output->window.audioComplete = last >= clipEnd || sourceEnded;
        if (last <= clipStart || timestamp >= clipEnd) return 0;
        skipped = (int)FFMAX(0, av_sat_sub64(clipStart, timestamp));
        timestamp += skipped;
        samples = (int)FFMIN(samples - skipped, av_sat_sub64(clipEnd, timestamp));
    }
    if (!audio->resample) {
        if (clipped) {
            audio->start = av_rescale_q(av_sat_sub64(timestamp, clipStart), sampleTimeBase, audio->encoder->time_base);
        } else {
            int64_t microseconds = av_rescale_q(frame->best_effort_timestamp, timeBase, AV_TIME_BASE_Q);
            int64_t relative = av_sat_sub64(microseconds, output->commonOrigin);
            if (relative < 0) return AVERROR_INVALIDDATA;
            if (relative >= maxTranscodeMilliseconds * 1000) return AVERROR(EFBIG);
            audio->start = av_rescale_q(relative, AV_TIME_BASE_Q, audio->encoder->time_base);
        }
        audio->sourceStart = timestamp;
        audio->sampleRate = frame->sample_rate;
        audio->sampleFormat = frame->format;
        int status = av_channel_layout_copy(&audio->inputLayout, &frame->ch_layout);
        if (status < 0) return status;
        status = swr_alloc_set_opts2(&audio->resample, &audio->encoder->ch_layout, audio->encoder->sample_fmt,
                                     transcodeSampleRate, &audio->inputLayout, frame->format, frame->sample_rate, 0, NULL);
        if (status < 0) return status;
        status = swr_init(audio->resample);
        if (status < 0) return status;
    } else if (audio->sampleRate != frame->sample_rate || audio->sampleFormat != frame->format ||
               av_channel_layout_compare(&audio->inputLayout, &frame->ch_layout) != 0) {
        return AVERROR_INPUT_CHANGED;
    }

    // Permit demuxer timestamp quantization without accumulating drift or joining discontinuous samples.
    int64_t tolerance = FFMAX(1, av_rescale_q_rnd(1, timeBase, sampleTimeBase, AV_ROUND_UP));
    int64_t offset = av_sat_sub64(av_sat_sub64(timestamp, audio->sourceStart), audio->sourceSamples);
    if (offset < -tolerance || offset > tolerance) return AVERROR_INVALIDDATA;
    audio->sourceSamples += samples;
    const int64_t limit = maxTranscodeMilliseconds * transcodeSampleRate / 1000;
    if (!clipped && av_rescale_rnd(audio->sourceSamples, transcodeSampleRate, frame->sample_rate, AV_ROUND_UP) > limit - audio->start) {
        return AVERROR(EFBIG);
    }
    const uint8_t *const *data = (const uint8_t *const *)frame->extended_data;
    const uint8_t *trimmed[8];
    if (skipped) {
        const int sampleSize = av_get_bytes_per_sample(frame->format);
        if (sampleSize <= 0) return AVERROR_INVALIDDATA;
        const BOOL planar = av_sample_fmt_is_planar(frame->format);
        const int channels = frame->ch_layout.nb_channels;
        const int planes = planar ? channels : 1;
        const size_t skipBytes = (size_t)skipped * sampleSize * (planar ? 1 : channels);
        for (int i = 0; i < planes; i++) trimmed[i] = frame->extended_data[i] + skipBytes;
        data = trimmed;
    }
    int status = resampleAndQueueAAC(output, data, samples);
    return status < 0 ? status : 0;
}

static int decodeAudioForAAC(VideoOutput *output, AVPacket *packet) {
    if (packet && (packet->stream_index != output->sourceAudio->index || output->window.audioComplete)) return 0;
    AudioTranscode *audio = &output->audioTranscode;
    int status = avcodec_send_packet(audio->decoder, packet);
    if (status < 0) return status;
    while (!stopped(output->source)) {
        status = avcodec_receive_frame(audio->decoder, audio->decoded);
        if (status == AVERROR(EAGAIN) || status == AVERROR_EOF) return 0;
        if (status < 0) return status;
        status = convertAudioFrame(output, audio->decoded);
        av_frame_unref(audio->decoded);
        if (status < 0) return status;
    }
    return AVERROR_EXIT;
}

static int finishAAC(VideoOutput *output) {
    int status = decodeAudioForAAC(output, NULL);
    if (status < 0) return status;
    AudioTranscode *audio = &output->audioTranscode;
    if (!audio->resample || !audio->sourceSamples) return AVERROR_INVALIDDATA;
    do {
        status = resampleAndQueueAAC(output, NULL, 0);
    } while (status > 0);
    if (status < 0) return status;
    status = writeAACFrames(output, YES);
    return status < 0 ? status : writeEncodedMedia(output, audio->encoder, output->audio, NULL);
}

static const AVStream *firstAudioStream(AVFormatContext *input, DSHFFmpegAudioMode mode) {
    for (unsigned int i = 0; i < input->nb_streams; i++) {
        const AVStream *stream = input->streams[i];
        if (stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO &&
            (mode == DSHFFmpegAudioModeEncodeAAC || stream->codecpar->codec_id == AV_CODEC_ID_AAC)) return stream;
    }
    return NULL;
}

static int openVideoWithAudio(VideoOutput *output, const AVStream *video, DSHFFmpegVideoCodec codec,
                              const VideoFilterChain *filters) {
    const AVStream *audio = output->sourceAudio;
    if (video->start_time == AV_NOPTS_VALUE || audio->start_time == AV_NOPTS_VALUE ||
        video->time_base.num <= 0 || video->time_base.den <= 0 || audio->time_base.num <= 0 || audio->time_base.den <= 0 ||
        (output->audioMode == DSHFFmpegAudioModeCopyAAC &&
         (audio->codecpar->sample_rate <= 0 || audio->codecpar->extradata_size <= 0))) return AVERROR_INVALIDDATA;
    int64_t videoStart = av_rescale_q(video->start_time, video->time_base, AV_TIME_BASE_Q);
    int64_t audioStart = av_rescale_q(audio->start_time, audio->time_base, AV_TIME_BASE_Q);
    setVideoOrigin(output, FFMIN(videoStart, audioStart));
    AVFrame dimensions = {.width = video->codecpar->width, .height = video->codecpar->height,
                          .sample_aspect_ratio = video->sample_aspect_ratio};
    int status = videoFilterDimensions(filters, &dimensions);
    return status < 0 ? status : openVideo(output, &dimensions, codec);
}

typedef struct {
    const AVStream *video;
    const AVStream *audio;
} ConcatStreams;

typedef struct {
    const AVStream *source;
    AVStream *destination;
    int64_t firstPTS;
    int64_t nextPTS;
    BOOL started;
    BOOL skippedPrimer;
} ConcatTrack;

static int concatStreams(const AVFormatContext *format, BOOL preserveAAC, ConcatStreams *streams) {
    if (strncmp(format->iformat->name, "mov,", 4) != 0) return AVERROR_INVALIDDATA;
    for (unsigned index = 0; index < format->nb_streams; index++) {
        const AVStream *stream = format->streams[index];
        const AVCodecParameters *parameters = stream->codecpar;
        if (parameters->codec_type == AVMEDIA_TYPE_VIDEO) {
            if (streams->video || stream->disposition & AV_DISPOSITION_ATTACHED_PIC) return AVERROR_INVALIDDATA;
            streams->video = stream;
        } else if (preserveAAC && parameters->codec_type == AVMEDIA_TYPE_AUDIO) {
            if (streams->audio || parameters->codec_id != AV_CODEC_ID_AAC || parameters->profile != AV_PROFILE_AAC_LOW ||
                parameters->sample_rate < 8000 || parameters->sample_rate > 48000 ||
                parameters->ch_layout.nb_channels < 1 || parameters->ch_layout.nb_channels > 2 ||
                stream->time_base.num != 1 || stream->time_base.den != parameters->sample_rate) return AVERROR_INVALIDDATA;
            streams->audio = stream;
        }
    }
    if (!streams->video) return AVERROR_STREAM_NOT_FOUND;
    const AVCodecParameters *video = streams->video->codecpar;
    if (!((video->codec_id == AV_CODEC_ID_H264 && video->codec_tag == MKTAG('a', 'v', 'c', '1')) ||
          (video->codec_id == AV_CODEC_ID_MPEG4 && video->codec_tag == MKTAG('m', 'p', '4', 'v'))) ||
        video->video_delay || video->format != AV_PIX_FMT_YUV420P ||
        video->width < 2 || video->height < 2 || video->width > maxFrameSide || video->height > maxFrameSide ||
        streams->video->time_base.num != 1 || streams->video->time_base.den < 1 ||
        streams->video->time_base.den > 1000000) return AVERROR_INVALIDDATA;
    return 0;
}

static BOOL compatibleConcatTrack(const AVStream *first, const AVStream *second) {
    if (!first || !second) return first == second;
    const AVCodecParameters *a = first->codecpar;
    const AVCodecParameters *b = second->codecpar;
    if (av_cmp_q(first->time_base, second->time_base) || a->codec_id != b->codec_id || a->codec_tag != b->codec_tag ||
        a->profile != b->profile || a->level != b->level || a->extradata_size <= 0 || a->extradata_size > 65536 ||
        a->extradata_size != b->extradata_size || a->nb_coded_side_data || b->nb_coded_side_data ||
        memcmp(a->extradata, b->extradata, (size_t)a->extradata_size) != 0) return NO;
    if (a->codec_type == AVMEDIA_TYPE_AUDIO) {
        return a->sample_rate == b->sample_rate && !av_channel_layout_compare(&a->ch_layout, &b->ch_layout);
    }
    return a->width == b->width && a->height == b->height && !av_cmp_q(a->sample_aspect_ratio, b->sample_aspect_ratio) &&
        a->color_range == b->color_range && a->color_primaries == b->color_primaries && a->color_trc == b->color_trc &&
        a->color_space == b->color_space && a->chroma_location == b->chroma_location && a->field_order == b->field_order;
}

static int copyConcatStream(VideoOutput *output, const AVStream *source, AVStream **destination) {
    *destination = avformat_new_stream(output->format, NULL);
    if (!*destination) return AVERROR(ENOMEM);
    int status = avcodec_parameters_copy((*destination)->codecpar, source->codecpar);
    if (status < 0) return status;
    (*destination)->time_base = source->time_base;
    (*destination)->avg_frame_rate = source->avg_frame_rate;
    (*destination)->sample_aspect_ratio = source->sample_aspect_ratio;
    return 0;
}

static BOOL skipConcatAACPrimer(ConcatTrack *track, AVPacket *packet) {
    if (track->started || track->skippedPrimer || packet->pts != -1024 || packet->dts != -1024 ||
        packet->duration != 1024 || packet->side_data_elems != 1) return NO;
    size_t size = 0;
    const uint8_t *skip = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size);
    if (!skip || size < 10 || AV_RL32(skip) != 1024 || AV_RL32(skip + 4) != 0) return NO;
    track->skippedPrimer = YES;
    return YES;
}

static int muxConcatPacket(VideoOutput *output, ConcatTrack *track, AVPacket *packet,
                           int64_t offset, AVRational offsetBase) {
    BOOL audio = track->destination == output->audio;
    AVRational inputBase = track->source->time_base;
    const AVRational milliseconds = {1, 1000};
    if (packet->flags & AV_PKT_FLAG_CORRUPT) return AVERROR_INVALIDDATA;
    if (audio && skipConcatAACPrimer(track, packet)) return 0;
    if (packet->pts < 0 || packet->pts != packet->dts || packet->duration <= 0 ||
        packet->side_data_elems || packet->flags & AV_PKT_FLAG_DISCARD ||
        av_compare_ts(packet->pts, inputBase, maxClipStartMilliseconds, milliseconds) > 0 ||
        av_compare_ts(packet->duration, inputBase, maxTranscodeMilliseconds, milliseconds) > 0 ||
        (audio && packet->duration != 1024)) return AVERROR_INVALIDDATA;
    if (!track->started) {
        if (!audio && !(packet->flags & AV_PKT_FLAG_KEY)) return AVERROR_INVALIDDATA;
        track->firstPTS = track->nextPTS = packet->pts;
        track->started = YES;
    }
    if (packet->pts != track->nextPTS) return AVERROR_INVALIDDATA;
    track->nextPTS += packet->duration;
    int64_t offsetInTrack = av_rescale_q(offset, offsetBase, inputBase);
    if (av_compare_ts(offset, offsetBase, offsetInTrack, inputBase)) return AVERROR_INVALIDDATA;
    packet->pts = packet->dts = offsetInTrack + packet->pts - track->firstPTS;
    if (av_compare_ts(packet->pts + packet->duration, inputBase, maxTranscodeMilliseconds, milliseconds) > 0 ||
        (!audio && output->frameCount >= maxTranscodeFrames)) return AVERROR(EFBIG);
    AVRational destinationBase = track->destination->time_base;
    if (av_compare_ts(packet->pts, inputBase, av_rescale_q(packet->pts, inputBase, destinationBase), destinationBase) ||
        av_compare_ts(packet->duration, inputBase, av_rescale_q(packet->duration, inputBase, destinationBase), destinationBase))
        return AVERROR_INVALIDDATA;
    int status = muxVideoOutputPacket(output, packet, inputBase, track->destination);
    if (status >= 0 && !audio) output->frameCount++;
    return status;
}

static int appendConcatClip(VideoOutput *output, MediaInput *input, const ConcatStreams *streams,
                            int64_t *videoOffset) {
    ConcatTrack video = {.source = streams->video, .destination = output->stream};
    ConcatTrack audio = {.source = streams->audio, .destination = output->audio};
    AVRational videoBase = streams->video->time_base;
    int status = 0;
    while (!stopped(&input->source)) {
        status = av_read_frame(input->format, output->packet);
        if (status < 0) break;
        if (output->packet->stream_index == streams->video->index) {
            status = muxConcatPacket(output, &video, output->packet, *videoOffset, videoBase);
        } else if (streams->audio && output->packet->stream_index == streams->audio->index) {
            status = muxConcatPacket(output, &audio, output->packet, *videoOffset, videoBase);
        }
        av_packet_unref(output->packet);
        if (status < 0) return status;
    }
    if (stopped(&input->source)) return AVERROR_EXIT;
    if (status != AVERROR_EOF) return status;
    if (!video.started) return AVERROR_STREAM_NOT_FOUND;
    int64_t span = video.nextPTS - video.firstPTS;
    if (streams->audio && (!audio.started || av_compare_ts(video.firstPTS, videoBase, audio.firstPTS, streams->audio->time_base) ||
                          av_compare_ts(span, videoBase, audio.nextPTS - audio.firstPTS, streams->audio->time_base)))
        return AVERROR_INVALIDDATA;
    *videoOffset += span;
    return 0;
}

@implementation DSHFFmpegProcessor

+ (NSString *)ffmpegVersion { return @(av_version_info()); }
+ (NSString *)ffmpegLicense { return @(avcodec_license()); }

+ (NSData *)concatMP4:(NSData *)first following:(NSData *)second preserveAAC:(BOOL)preserveAAC
          cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    MediaInput clips[2] = {0};
    ConcatStreams streams[2] = {0};
    NSMutableData *bytes = [NSMutableData data];
    VideoOutput output = {.source = &clips[0].source, .data = (__bridge void *)bytes};
    int status = AVERROR(EFBIG);
    uint64_t deadline = mediaDeadline();
    int64_t offset = 0;
    if (second.length > (NSUInteger)maxInputBytes || first.length > (NSUInteger)maxInputBytes - second.length) goto finish;
    status = openMediaBefore(&clips[0], first, cancellation, deadline);
    if (status < 0) goto finish;
    status = openMediaBefore(&clips[1], second, cancellation, deadline);
    if (status < 0) goto finish;
    for (int index = 0; index < 2; index++) {
        status = concatStreams(clips[index].format, preserveAAC, &streams[index]);
        if (status < 0) goto finish;
    }
    if (!compatibleConcatTrack(streams[0].video, streams[1].video) ||
        !compatibleConcatTrack(streams[0].audio, streams[1].audio)) {
        status = AVERROR_INVALIDDATA;
        goto finish;
    }
    status = openMemoryMP4(&output);
    if (status >= 0) status = copyConcatStream(&output, streams[0].video, &output.stream);
    if (status >= 0 && streams[0].audio) status = copyConcatStream(&output, streams[0].audio, &output.audio);
    if (status < 0) goto finish;
    output.packet = av_packet_alloc();
    if (!output.packet) {
        status = AVERROR(ENOMEM);
        goto finish;
    }
    status = avformat_write_header(output.format, NULL);
    for (int index = 0; status >= 0 && index < 2; index++) {
        status = appendConcatClip(&output, &clips[index], &streams[index], &offset);
    }
    if (status >= 0) status = av_write_trailer(output.format);
    if (status >= 0 && output.io->error < 0) status = output.io->error;
finish:
    closeVideo(&output);
    closeMedia(&clips[0]);
    closeMedia(&clips[1]);
    if (status < 0) {
        setMediaError(error, status);
        return nil;
    }
    return [bytes copy];
}

+ (NSString *)commandProbe:(NSData *)input sections:(DSHFFmpegProbeSections)sections json:(BOOL)json
               cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    const DSHFFmpegProbeSections allowed = DSHFFmpegProbeSectionsStreams | DSHFFmpegProbeSectionsFormat |
        DSHFFmpegProbeSectionsChapters;
    if (!sections || (sections & ~allowed)) {
        setMediaError(error, AVERROR(EINVAL));
        return nil;
    }
    __attribute__((objc_precise_lifetime)) NSData *ownedInput = [input copy];
    __attribute__((objc_precise_lifetime)) DSHFFmpegCancellation *token = cancellation;
    MediaInput media = {0};
    int status = openMedia(&media, ownedInput, token);
    char *text = NULL;
    NSString *result = nil;
    if (status >= 0 && stopped(&media.source)) status = AVERROR_EXIT;
    if (status >= 0) {
        av_freep(&media.format->url);
        media.format->url = av_strdup("workspace-input");
        status = media.format->url
            ? dsh_ffprobe_projection(media.format, sections & DSHFFmpegProbeSectionsStreams,
                                     sections & DSHFFmpegProbeSectionsFormat,
                                     sections & DSHFFmpegProbeSectionsChapters, json, &text)
            : AVERROR(ENOMEM);
    }
    if (status >= 0 && stopped(&media.source)) status = AVERROR_EXIT;
    if (status >= 0 && text) result = [NSString stringWithUTF8String:text];
    if (!result) setMediaError(error, status < 0 ? status : AVERROR_INVALIDDATA);
    av_free(text);
    closeMedia(&media);
    return result;
}

+ (NSDictionary<NSString *, id> *)probe:(NSData *)input cancellation:(DSHFFmpegCancellation *)cancellation
                                  error:(NSError **)error {
    __attribute__((objc_precise_lifetime)) NSData *ownedInput = [input copy];
    __attribute__((objc_precise_lifetime)) DSHFFmpegCancellation *token = cancellation;
    MediaInput media = {0};
    int status = openMedia(&media, ownedInput, token);
    NSDictionary *result = nil;
    if (status >= 0 && !stopped(&media.source)) {
        NSMutableArray *tracks = [NSMutableArray array];
        for (unsigned int index = 0; index < media.format->nb_streams; index++) {
            const AVCodecParameters *track = media.format->streams[index]->codecpar;
            const char *kind = av_get_media_type_string(track->codec_type);
            NSMutableDictionary *description = [@{
                @"index": @(index),
                @"kind": kind ? @(kind) : @"unknown",
                @"codec": @(avcodec_get_name(track->codec_id)),
            } mutableCopy];
            if (track->codec_type == AVMEDIA_TYPE_AUDIO) {
                description[@"sampleRate"] = @(track->sample_rate);
                description[@"channels"] = @(track->ch_layout.nb_channels);
            } else if (track->codec_type == AVMEDIA_TYPE_VIDEO) {
                description[@"width"] = @(track->width);
                description[@"height"] = @(track->height);
            }
            const AVStream *stream = media.format->streams[index];
            if (stream->start_time != AV_NOPTS_VALUE) {
                description[@"startSeconds"] = @(stream->start_time * av_q2d(stream->time_base));
            }
            if (stream->duration != AV_NOPTS_VALUE) {
                description[@"durationSeconds"] = @(stream->duration * av_q2d(stream->time_base));
            }
            [tracks addObject:description];
        }
        NSMutableDictionary *description = [@{@"format": @(media.format->iformat->name),
                                              @"tracks": tracks} mutableCopy];
        if (media.format->duration != AV_NOPTS_VALUE) {
            description[@"durationSeconds"] = @((double)media.format->duration / AV_TIME_BASE);
        }
        result = [description copy];
    } else {
        setMediaError(error, status < 0 ? status : AVERROR_EXIT);
    }
    closeMedia(&media);
    return result;
}

+ (NSData *)firstFramePNG:(NSData *)input cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self firstFramePNG:input videoFilter:nil cancellation:cancellation error:error];
}

+ (BOOL)acceptsVideoFilter:(NSString *)videoFilter {
    VideoFilterChain filters = {0};
    return parseVideoFilter(videoFilter, &filters);
}

+ (NSData *)firstFramePNG:(NSData *)input videoFilter:(NSString *)videoFilter
             cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self videoFramePNG:input atMilliseconds:0 videoFilter:videoFilter cancellation:cancellation error:error];
}

+ (NSData *)videoFramePNG:(NSData *)input atMilliseconds:(NSInteger)startMilliseconds
              videoFilter:(NSString *)videoFilter cancellation:(DSHFFmpegCancellation *)cancellation
                     error:(NSError **)error {
    VideoFilterChain *filters = &(VideoFilterChain){0};
    if (startMilliseconds < 0 || startMilliseconds > maxClipStartMilliseconds || !parseVideoFilter(videoFilter, filters)) {
        setMediaError(error, AVERROR(EINVAL));
        return nil;
    }
    __attribute__((objc_precise_lifetime)) NSData *ownedInput = [input copy];
    __attribute__((objc_precise_lifetime)) DSHFFmpegCancellation *token = cancellation;
    MediaInput media = {0};
    __block NSData *result = nil;
    int status = openMedia(&media, ownedInput, token);
    if (status >= 0) {
        const int64_t offset = (int64_t)startMilliseconds * 1000;
        const int64_t inputStart = media.format->start_time;
        if (startMilliseconds && inputStart > INT64_MAX - offset) status = AVERROR_INVALIDDATA;
        __block int64_t firstVideoPTS = AV_NOPTS_VALUE;
        if (status >= 0) status = readFramesAndPackets(&media, AVMEDIA_TYPE_VIDEO, -1, nil, ^int(AVFrame *frame, AVRational timeBase) {
            if (startMilliseconds) {
                int64_t pts = frame->best_effort_timestamp;
                if (pts == AV_NOPTS_VALUE || timeBase.num <= 0 || timeBase.den <= 0) return AVERROR_INVALIDDATA;
                int64_t target = offset;
                if (inputStart != AV_NOPTS_VALUE) {
                    target += inputStart;
                } else {
                    if (firstVideoPTS == AV_NOPTS_VALUE) firstVideoPTS = pts;
                    pts = av_sat_sub64(pts, firstVideoPTS);
                }
                if (av_compare_ts(pts, timeBase, target, AV_TIME_BASE_Q) < 0) return 0;
            }
            int filterStatus = filterVideoFrame(filters, &frame, timeBase);
            if (filterStatus < 0) return filterStatus;
            int encodeStatus;
            result = encodePNG(frame, &encodeStatus);
            return result ? 1 : encodeStatus;
        });
        if (stopped(&media.source)) status = AVERROR_EXIT;
    }
    closeVideoFilters(filters);
    closeMedia(&media);
    if (status < 0 || !result) {
        setMediaError(error, status < 0 ? status : AVERROR_INVALIDDATA);
        return nil;
    }
    return result;
}

+ (NSData *)extractMonoWAV:(NSData *)input cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self extractMonoWAV:input startMilliseconds:0 durationMilliseconds:0 volume:1.0
                     cancellation:cancellation error:error];
}

+ (NSData *)extractMonoWAV:(NSData *)input startMilliseconds:(NSInteger)startMilliseconds
       durationMilliseconds:(NSInteger)durationMilliseconds volume:(double)volume
               cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self extractWAV:input audioTrack:-1 sampleRate:16000 channels:1 startMilliseconds:startMilliseconds
       durationMilliseconds:durationMilliseconds volume:volume cancellation:cancellation error:error];
}

+ (NSData *)extractWAV:(NSData *)input audioTrack:(NSInteger)audioTrack sampleRate:(NSInteger)outputSampleRate
              channels:(NSInteger)channels startMilliseconds:(NSInteger)startMilliseconds
   durationMilliseconds:(NSInteger)durationMilliseconds volume:(double)volume
           cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    if (audioTrack < -1 || audioTrack > 31 || outputSampleRate < 8000 || outputSampleRate > 48000 ||
        (channels != 1 && channels != 2) || startMilliseconds < 0 || startMilliseconds > maxClipStartMilliseconds ||
        durationMilliseconds < 0 || durationMilliseconds > maxWAVMilliseconds || !isfinite(volume) || volume < 0 || volume > 4) {
        setMediaError(error, AVERROR(EINVAL));
        return nil;
    }
    const int clipStart = (int)av_rescale(startMilliseconds, outputSampleRate, 1000);
    AudioClip *clip = &(AudioClip){
        .framesToSkip = clipStart,
        .frameLimit = durationMilliseconds
            ? (int)av_rescale(startMilliseconds + durationMilliseconds, outputSampleRate, 1000) - clipStart
            : (int)av_rescale(maxWAVMilliseconds, outputSampleRate, 1000),
        .bytesPerFrame = (int)channels * sizeof(int16_t),
        .stopAtLimit = durationMilliseconds != 0,
    };
    __attribute__((objc_precise_lifetime)) NSData *ownedInput = [input copy];
    __attribute__((objc_precise_lifetime)) DSHFFmpegCancellation *token = cancellation;
    MediaInput media = {0};
    __block SwrContext *resample = NULL;
    __block AVChannelLayout inputLayout = {0};
    __block int sampleRate = 0;
    __block int sampleFormat = 0;
    NSMutableData *pcm = [NSMutableData data];
    int status = openMedia(&media, ownedInput, token);
    int stream = -1;
    if (status >= 0 && audioTrack >= 0) {
        stream = audioStreamAt(media.format, audioTrack);
        if (stream < 0) status = stream;
    }
    if (status >= 0) {
        status = readFramesAndPackets(&media, AVMEDIA_TYPE_AUDIO, stream, nil, ^int(AVFrame *frame, __unused AVRational timeBase) {
            if (frame->ch_layout.nb_channels < 1 || frame->ch_layout.nb_channels > 8 ||
                frame->sample_rate < 8000 || frame->sample_rate > 192000) return AVERROR_INVALIDDATA;
            if (!resample) {
                AVChannelLayout outputLayout = {0};
                av_channel_layout_default(&outputLayout, (int)channels);
                int conversion = av_channel_layout_copy(&inputLayout, &frame->ch_layout);
                if (conversion < 0) return conversion;
                sampleRate = frame->sample_rate;
                sampleFormat = frame->format;
                conversion = swr_alloc_set_opts2(&resample, &outputLayout, AV_SAMPLE_FMT_S16, (int)outputSampleRate,
                                                  &inputLayout, sampleFormat, sampleRate, 0, NULL);
                if (conversion < 0) return conversion;
                conversion = configureAudioGain(resample, inputLayout.nb_channels, volume);
                if (conversion < 0) return conversion;
                conversion = swr_init(resample);
                if (conversion < 0) return conversion;
            } else if (sampleRate != frame->sample_rate || sampleFormat != frame->format ||
                       av_channel_layout_compare(&inputLayout, &frame->ch_layout)) {
                return AVERROR_INVALIDDATA;
            }
            int conversion = appendAudio(resample, pcm, clip, (const uint8_t *const *)frame->extended_data, frame->nb_samples);
            return conversion < 0 ? conversion : audioClipComplete(clip, pcm);
        });

        if (status == 0 && resample) {
            do {
                status = stopped(&media.source) ? AVERROR_EXIT : appendAudio(resample, pcm, clip, NULL, 0);
            } while (status > 0 && !audioClipComplete(clip, pcm));
        }
        if (stopped(&media.source)) status = AVERROR_EXIT;
    }
    closeMedia(&media);
    swr_free(&resample);
    av_channel_layout_uninit(&inputLayout);
    if (status < 0 || pcm.length == 0) {
        setMediaError(error, status < 0 ? status : AVERROR_INVALIDDATA);
        return nil;
    }
    return encodeWAV(pcm, (int)outputSampleRate, (int)channels);
}

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec
                  cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self transcodeVideoMP4:input codec:codec preserveAAC:NO cancellation:cancellation error:error];
}

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec preserveAAC:(BOOL)preserveAAC
                  cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self transcodeVideoMP4:input codec:codec audioMode:preserveAAC ? DSHFFmpegAudioModeCopyAAC : DSHFFmpegAudioModeVideoOnly
                      cancellation:cancellation error:error];
}

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec audioMode:(DSHFFmpegAudioMode)audioMode
                  cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self transcodeVideoMP4:input codec:codec audioMode:audioMode videoFilter:nil cancellation:cancellation error:error];
}

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec audioMode:(DSHFFmpegAudioMode)audioMode
                    videoFilter:(NSString *)videoFilter cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self transcodeVideoMP4:input codec:codec audioMode:audioMode videoFilter:videoFilter
                startMilliseconds:0 durationMilliseconds:0 cancellation:cancellation error:error];
}

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec audioMode:(DSHFFmpegAudioMode)audioMode
                    videoFilter:(NSString *)videoFilter startMilliseconds:(NSInteger)startMilliseconds
            durationMilliseconds:(NSInteger)durationMilliseconds
                    cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    return [self transcodeVideoMP4:input codec:codec audioMode:audioMode videoFilter:videoFilter videoFrameRate:nil
                 startMilliseconds:startMilliseconds durationMilliseconds:durationMilliseconds cancellation:cancellation error:error];
}

+ (BOOL)acceptsVideoFrameRate:(NSString *)rate { return outputFrameRate(rate).num > 0; }

+ (NSData *)transcodeVideoMP4:(NSData *)input codec:(DSHFFmpegVideoCodec)codec audioMode:(DSHFFmpegAudioMode)audioMode
                    videoFilter:(NSString *)videoFilter videoFrameRate:(NSString *)videoFrameRate
               startMilliseconds:(NSInteger)startMilliseconds durationMilliseconds:(NSInteger)durationMilliseconds
                    cancellation:(DSHFFmpegCancellation *)cancellation error:(NSError **)error {
    const AVRational requestedRate = outputFrameRate(videoFrameRate);
    if ((audioMode != DSHFFmpegAudioModeVideoOnly && audioMode != DSHFFmpegAudioModeCopyAAC &&
         audioMode != DSHFFmpegAudioModeEncodeAAC) ||
        (videoFrameRate && !requestedRate.num) ||
        startMilliseconds < 0 || startMilliseconds > maxClipStartMilliseconds ||
        durationMilliseconds < 0 || durationMilliseconds > maxTranscodeMilliseconds ||
        (startMilliseconds && !durationMilliseconds) || (durationMilliseconds && audioMode == DSHFFmpegAudioModeCopyAAC)) {
        setMediaError(error, AVERROR(EINVAL));
        return nil;
    }
    VideoFilterChain *filters = &(VideoFilterChain){0};
    if (!parseVideoFilter(videoFilter, filters)) {
        setMediaError(error, AVERROR(EINVAL));
        return nil;
    }
    __attribute__((objc_precise_lifetime)) NSData *ownedInput = [input copy];
    __attribute__((objc_precise_lifetime)) DSHFFmpegCancellation *token = cancellation;
    __attribute__((objc_precise_lifetime)) NSMutableData *bytes = [NSMutableData data];
    MediaInput media = {0};
    VideoOutput *output = &(VideoOutput){.source = &media.source, .data = (__bridge void *)bytes,
        .audioMode = audioMode, .originTimestamp = AV_NOPTS_VALUE,
        .window = {.startMilliseconds = startMilliseconds, .durationMilliseconds = durationMilliseconds}};
    int status = openMedia(&media, ownedInput, token);
    const AVCodec *selectedDecoder = NULL;
    if (status >= 0) status = av_find_best_stream(media.format, AVMEDIA_TYPE_VIDEO, -1, -1, &selectedDecoder, 0);
    if (status >= 0) {
        AVStream *stream = media.format->streams[status];
        output->sourceTimeBase = stream->time_base;
        output->sourceFrameRate = av_guess_frame_rate(media.format, stream, NULL);
        if (output->sourceFrameRate.num <= 0 || output->sourceFrameRate.den <= 0 ||
            av_cmp_q(output->sourceFrameRate, (AVRational){1, 1}) < 0 || av_cmp_q(output->sourceFrameRate, (AVRational){60, 1}) > 0) {
            output->sourceFrameRate = (AVRational){30, 1};
        }
        output->frameRate = output->sourceFrameRate;
        if (requestedRate.num) {
            output->frameRate = requestedRate;
            output->cadence.filters.count = 1;
            output->cadence.filters.filters[0] = (VideoFilter){.kind = VideoFPS, .rate = requestedRate};
        }
        PacketHandler otherPacket = nil;
        if (audioMode != DSHFFmpegAudioModeVideoOnly) {
            output->sourceAudio = firstAudioStream(media.format, audioMode);
            if (output->sourceAudio) {
                status = openVideoWithAudio(output, stream, codec, filters);
                otherPacket = ^int(AVPacket *packet) {
                    int result = audioMode == DSHFFmpegAudioModeCopyAAC ? copyAACPacket(output, packet) : decodeAudioForAAC(output, packet);
                    return result < 0 ? result : videoWindowComplete(output);
                };
            } else {
                NSString *message = audioMode == DSHFFmpegAudioModeCopyAAC ? @"This media does not contain an AAC audio track."
                                                                         : @"This media does not contain an audio track.";
                if (error) *error = [NSError errorWithDomain:@"org.dshruntime.ffmpeg" code:AVERROR_STREAM_NOT_FOUND
                    userInfo:@{NSLocalizedDescriptionKey: message}];
                closeMedia(&media);
                return nil;
            }
        } else if (durationMilliseconds) {
            if (stream->start_time == AV_NOPTS_VALUE || stream->time_base.num <= 0 || stream->time_base.den <= 0) {
                status = AVERROR_INVALIDDATA;
            } else {
                setVideoOrigin(output, av_rescale_q(stream->start_time, stream->time_base, AV_TIME_BASE_Q));
            }
        }
        if (status >= 0) {
            status = readFramesAndPackets(&media, AVMEDIA_TYPE_VIDEO, -1, otherPacket, ^int(AVFrame *frame, AVRational timeBase) {
                VideoFrameTiming timing = {0};
                if (durationMilliseconds) {
                    int selected = videoFrameInWindow(output, frame, &timing);
                    if (selected < 0) return selected;
                    if (selected == 0) return videoWindowComplete(output);
                }
                int filterStatus = filterVideoFrame(filters, &frame, timeBase);
                if (filterStatus < 0) return filterStatus;
                const VideoFrameTiming *clip = durationMilliseconds ? &timing : NULL;
                int result = requestedRate.num ? submitCadenceFrame(output, frame, codec, clip)
                                               : encodeVideoFrame(output, frame, codec, clip);
                return result < 0 ? result : videoWindowComplete(output);
            });
        }
        if (status >= 0 && requestedRate.num) status = finishCadence(output, codec);
        if (status >= 0) status = output->frameCount ? writeEncodedMedia(output, output->encoder, output->stream, NULL) : AVERROR_INVALIDDATA;
        if (status >= 0 && audioMode == DSHFFmpegAudioModeEncodeAAC) status = finishAAC(output);
        if (status >= 0 && output->sourceAudio && output->audioPackets == 0) status = AVERROR_INVALIDDATA;
        if (status >= 0) status = av_write_trailer(output->format);
        if (status >= 0 && output->io->error < 0) status = output->io->error;
        if (stopped(&media.source)) status = AVERROR_EXIT;
    }
    closeVideoFilters(filters);
    closeVideo(output);
    closeMedia(&media);
    if (status < 0) {
        setMediaError(error, status);
        return nil;
    }
    return [bytes copy];
}

@end
