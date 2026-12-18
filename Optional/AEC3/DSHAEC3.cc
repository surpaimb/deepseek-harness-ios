#include "DSHAEC3.h"

#include <array>
#include <memory>

#include "api/audio/audio_processing.h"

struct DSHAEC3 {
    explicit DSHAEC3(int32_t rate) : stream(rate, 1), processing(webrtc::AudioProcessingBuilder().Create()) {}

    const webrtc::StreamConfig stream;
    rtc::scoped_refptr<webrtc::AudioProcessing> processing;

    int initialize() {
        webrtc::ProcessingConfig layout;
        for (auto &channel : layout.streams) channel = stream;
        return processing->Initialize(layout);
    }
};

DSHAEC3 *dsh_aec3_create(int32_t sample_rate) {
    if (sample_rate != 16000 && sample_rate != 32000 && sample_rate != 48000) return nullptr;
    try {
        auto processor = std::make_unique<DSHAEC3>(sample_rate);
        if (!processor->processing) return nullptr;
        webrtc::AudioProcessing::Config config;
        config.echo_canceller.enabled = true;
        config.echo_canceller.mobile_mode = false;
        processor->processing->ApplyConfig(config);
        if (processor->initialize() != webrtc::AudioProcessing::kNoError) return nullptr;
        return processor.release();
    } catch (...) {
        return nullptr;
    }
}

void dsh_aec3_destroy(DSHAEC3 *processor) { delete processor; }

int32_t dsh_aec3_reset(DSHAEC3 *processor) {
    if (!processor) return DSH_AEC3_INVALID_ARGUMENT;
    try {
        return processor->initialize() == webrtc::AudioProcessing::kNoError ? DSH_AEC3_OK : DSH_AEC3_PROCESSING_FAILED;
    } catch (...) {
        return DSH_AEC3_PROCESSING_FAILED;
    }
}

int32_t dsh_aec3_process(DSHAEC3 *processor,
                        const int16_t *render, size_t render_count,
                        const int16_t *capture, size_t capture_count,
                        int16_t *output, size_t output_count,
                        int32_t delay_ms) {
    if (!processor || !render || !capture || !output || delay_ms < 0 || delay_ms > 500) return DSH_AEC3_INVALID_ARGUMENT;
    const auto &stream = processor->stream;
    const size_t count = stream.num_samples();
    if (render_count != count || capture_count != count || output_count != count) return DSH_AEC3_INVALID_ARGUMENT;
    try {
        std::array<int16_t, 480> unused_render;
        if (processor->processing->ProcessReverseStream(render, stream, stream, unused_render.data()) != webrtc::AudioProcessing::kNoError ||
            processor->processing->set_stream_delay_ms(delay_ms) != webrtc::AudioProcessing::kNoError ||
            processor->processing->ProcessStream(capture, stream, stream, output) != webrtc::AudioProcessing::kNoError) {
            return DSH_AEC3_PROCESSING_FAILED;
        }
        return DSH_AEC3_OK;
    } catch (...) {
        return DSH_AEC3_PROCESSING_FAILED;
    }
}
