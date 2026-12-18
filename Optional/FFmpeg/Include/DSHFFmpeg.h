#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DSHFFmpegCancellation : NSObject
- (void)cancel;
@property(nonatomic, readonly, getter=isCancelled) BOOL cancelled;
@end

typedef NS_ENUM(NSInteger, DSHFFmpegVideoCodec) {
    DSHFFmpegVideoCodecMPEG4,
    DSHFFmpegVideoCodecH264,
    DSHFFmpegVideoCodecHEVC,
};

typedef NS_ENUM(NSInteger, DSHFFmpegAudioMode) {
    DSHFFmpegAudioModeVideoOnly,
    DSHFFmpegAudioModeCopyAAC,
    DSHFFmpegAudioModeEncodeAAC,
};

typedef NS_OPTIONS(NSUInteger, DSHFFmpegProbeSections) {
    DSHFFmpegProbeSectionsStreams = 1 << 0,
    DSHFFmpegProbeSectionsFormat = 1 << 1,
    DSHFFmpegProbeSectionsChapters = 1 << 2,
};

/// In-process FFmpeg operations on host-selected media buffers. Call off the main thread.
@interface DSHFFmpegProcessor : NSObject
@property(class, nonatomic, readonly) NSString *ffmpegVersion;
@property(class, nonatomic, readonly) NSString *ffmpegLicense;
+ (nullable NSDictionary<NSString *, id> *)probe:(NSData *)input
                                   cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                          error:(NSError **)error;
/// Runs the upstream ffprobe stream, format and chapter writers on anonymous input with bounded text output.
+ (nullable NSString *)commandProbe:(NSData *)input
                           sections:(DSHFFmpegProbeSections)sections
                               json:(BOOL)json
                       cancellation:(nullable DSHFFmpegCancellation *)cancellation
                              error:(NSError **)error;
+ (nullable NSData *)firstFramePNG:(NSData *)input
                     cancellation:(nullable DSHFFmpegCancellation *)cancellation
                            error:(NSError **)error;
/// Accepts up to four comma-separated scale, crop, pad, transpose, hflip, and vflip filters with literal bounds.
+ (BOOL)acceptsVideoFilter:(NSString *)videoFilter;
+ (nullable NSData *)firstFramePNG:(NSData *)input
                       videoFilter:(nullable NSString *)videoFilter
                      cancellation:(nullable DSHFFmpegCancellation *)cancellation
                             error:(NSError **)error;
/// Exports the first decoded frame at or after a position relative to the input start.
/// Zero preserves first-frame behavior. A nonzero time requires valid presentation timestamps.
+ (nullable NSData *)videoFramePNG:(NSData *)input
                    atMilliseconds:(NSInteger)startMilliseconds
                        videoFilter:(nullable NSString *)videoFilter
                       cancellation:(nullable DSHFFmpegCancellation *)cancellation
                              error:(NSError **)error;
+ (nullable NSData *)extractMonoWAV:(NSData *)input
                      cancellation:(nullable DSHFFmpegCancellation *)cancellation
                             error:(NSError **)error;
/// Trims decoded audio relative to its first sample. Zero duration reads through the end within the existing WAV limit.
+ (nullable NSData *)extractMonoWAV:(NSData *)input
                  startMilliseconds:(NSInteger)startMilliseconds
               durationMilliseconds:(NSInteger)durationMilliseconds
                             volume:(double)volume
                       cancellation:(nullable DSHFFmpegCancellation *)cancellation
                              error:(NSError **)error;
/// Exports PCM16 in mono or stereo at 8–48 kHz. A track of -1 selects the default stream; 0–31 selects an audio ordinal.
/// Time is relative to that track's first decoded sample. Zero duration reads to EOF with a 60-second limit.
+ (nullable NSData *)extractWAV:(NSData *)input
                      audioTrack:(NSInteger)audioTrack
                      sampleRate:(NSInteger)sampleRate
                        channels:(NSInteger)channels
               startMilliseconds:(NSInteger)startMilliseconds
            durationMilliseconds:(NSInteger)durationMilliseconds
                          volume:(double)volume
                    cancellation:(nullable DSHFFmpegCancellation *)cancellation
                           error:(NSError **)error;
/// Produces a video-only MP4 using the requested encoder. A registered VideoToolbox encoder may be unavailable on this device.
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
/// Optionally copies the first AAC track while preserving its offset relative to video.
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                          preserveAAC:(BOOL)preserveAAC
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
/// EncodeAAC decodes the first audio track to bounded 48 kHz AAC-LC alongside the video.
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                            audioMode:(DSHFFmpegAudioMode)audioMode
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                            audioMode:(DSHFFmpegAudioMode)audioMode
                          videoFilter:(nullable NSString *)videoFilter
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
/// Cuts a timestamped MP4 window using video-only or newly encoded AAC audio. Pass zero for both times to use the entire input.
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                            audioMode:(DSHFFmpegAudioMode)audioMode
                          videoFilter:(nullable NSString *)videoFilter
                    startMilliseconds:(NSInteger)startMilliseconds
                 durationMilliseconds:(NSInteger)durationMilliseconds
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
/// Validates an integer 1–60 or a supported NTSC fraction for the MP4 output rate.
+ (BOOL)acceptsVideoFrameRate:(NSString *)rate;
+ (nullable NSData *)transcodeVideoMP4:(NSData *)input
                                codec:(DSHFFmpegVideoCodec)codec
                            audioMode:(DSHFFmpegAudioMode)audioMode
                          videoFilter:(nullable NSString *)videoFilter
                       videoFrameRate:(nullable NSString *)videoFrameRate
                    startMilliseconds:(NSInteger)startMilliseconds
                 durationMilliseconds:(NSInteger)durationMilliseconds
                         cancellation:(nullable DSHFFmpegCancellation *)cancellation
                                error:(NSError **)error;
/// Remuxes two compatible, non-reordered MP4 clips in order. Retained AAC tracks must align with their video clips.
+ (nullable NSData *)concatMP4:(NSData *)first
                     following:(NSData *)second
                   preserveAAC:(BOOL)preserveAAC
                  cancellation:(nullable DSHFFmpegCancellation *)cancellation
                         error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
