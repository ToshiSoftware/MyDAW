// Time stretching that keeps the pitch, for audio clips that follow the
// tempo (see Sources/Audio/ClipStretching.swift). Signalsmith Stretch does the
// work; this drives it along a curve of source positions.

#include "signalsmith-stretch/signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

extern "C" {

/// The source frame heard at output frame `frame`; it only ever rises.
typedef double (*MyDAWStretchPosition)(void* context, double frame);
/// Fills `frames` source frames from `start` (silence outside the source).
/// 0: stop.
typedef int32_t (*MyDAWStretchRead)(void* context, int64_t start, int32_t frames, float* const* channels);
/// Takes the next output frames. 0: stop.
typedef int32_t (*MyDAWStretchWrite)(void* context, const float* const* channels, int32_t frames);

/// 1 when all of `outputFrames` were written.
int32_t MyDAWStretchRender(int32_t channelCount, double sampleRate, int64_t outputFrames, void* context,
                           MyDAWStretchPosition position, MyDAWStretchRead read, MyDAWStretchWrite write) {
    if (channelCount < 1 || !(sampleRate > 0) || outputFrames < 1) return 0;
    try {
        // A fixed seed: the same clip always gives the same file.
        signalsmith::stretch::SignalsmithStretch<float> stretch(1);
        stretch.presetDefault(channelCount, float(sampleRate));
        const int inputLatency = stretch.inputLatency();
        const int outputLatency = stretch.outputLatency();

        std::vector<std::vector<float>> input(channelCount), output(channelCount);
        std::vector<float*> inputs(channelCount), outputs(channelCount);
        const int block = 256;
        for (int c = 0; c < channelCount; ++c) {
            output[c].resize(block);
            outputs[c] = output[c].data();
        }
        auto readInput = [&](int64_t start, int frames) {
            for (int c = 0; c < channelCount; ++c) {
                if (int(input[c].size()) < frames) input[c].resize(frames);
                inputs[c] = input[c].data();
            }
            return frames == 0 || read(context, start, frames, inputs.data()) != 0;
        };

        const double first = position(context, 0);
        const double rate = (position(context, 1000) - first) / 1000;
        int64_t in = std::llround(first);
        const int seek = stretch.outputSeekLength(float(rate));
        if (!readInput(in, seek)) return 0;
        stretch.outputSeek(inputs, seek);
        in += seek;
        for (int64_t done = 0; done < outputFrames; done += block) {
            const int frames = int(std::min<int64_t>(block, outputFrames - done));
            const int64_t to = std::max(in, int64_t(std::llround(position(context, double(done + frames + outputLatency)))) + inputLatency);
            if (!readInput(in, int(to - in))) return 0;
            stretch.process(inputs, int(to - in), outputs, frames);
            in = to;
            if (!write(context, outputs.data(), frames)) return 0;
        }
        return 1;
    } catch (...) {
        return 0;
    }
}

}
