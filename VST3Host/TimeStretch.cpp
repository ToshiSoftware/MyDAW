// Time stretching and pitch shifting for audio clips that follow the tempo
// or have their pitch changed (see Sources/Audio/ClipStretching.swift). Signalsmith Stretch does the
// work; this drives it along a curve of source positions.

#include "signalsmith-stretch/signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <memory>
#include <vector>

namespace {

/// Reads a source faster or slower by `ratio`, which raises or lowers its
/// pitch exactly (windowed sinc). Frames must be asked for in order.
class PitchReader {
public:
    PitchReader(int channelCount, double ratio) : ratio(ratio), history(channelCount), pointers(channelCount) {
        // Above the new Nyquist frequency nothing may stay.
        const double cutoff = 0.96 * std::min(1.0, 1 / ratio);
        halfWidth = int(std::ceil(zeroCrossings / cutoff));
        taps = (2 * halfWidth + 7) / 8 * 8;
        table.resize(size_t(phases + 1) * taps);
        const double scale = bessel(beta);
        for (int phase = 0; phase <= phases; ++phase) {
            float* row = &table[size_t(phase) * taps];
            double sum = 0;
            for (int tap = 0; tap < 2 * halfWidth; ++tap) {
                const double x = tap - (halfWidth - 1) - double(phase) / phases;
                const double u = x / halfWidth, angle = pi * x * cutoff;
                const double window = std::abs(u) < 1 ? bessel(beta * std::sqrt(1 - u * u)) / scale : 0;
                row[tap] = float((angle == 0 ? 1 : std::sin(angle) / angle) * window);
                sum += row[tap];
            }
            for (int tap = 0; tap < taps; ++tap) row[tap] = float(row[tap] / sum);
        }
    }

    /// `read(start, frames, channels)` gives source frames; false: stop.
    template <class Read>
    bool operator()(int64_t start, int frames, float* const* outputs, Read&& read) {
        const int64_t from = int64_t(std::floor(double(start) * ratio)) - (halfWidth - 1);
        const int64_t to = int64_t(std::floor(double(start + frames - 1) * ratio)) - (halfWidth - 1) + taps;
        if (!hold(from, to, read)) return false;
        for (int frame = 0; frame < frames; ++frame) {
            const double position = double(start + frame) * ratio;
            const double whole = std::floor(position);
            const double phase = (position - whole) * phases;
            const int row = std::min(int(phase), phases - 1);
            const float mix = float(phase - row);
            const float* a = &table[size_t(row) * taps];
            const float* b = a + taps;
            const size_t offset = size_t(int64_t(whole) - (halfWidth - 1) - first);
            for (size_t c = 0; c < history.size(); ++c) {
                const float* x = &history[c][offset];
                float sums[8] = {};
                for (int tap = 0; tap < taps; tap += 8) {
                    for (int lane = 0; lane < 8; ++lane) {
                        sums[lane] += x[tap + lane] * (a[tap + lane] + (b[tap + lane] - a[tap + lane]) * mix);
                    }
                }
                float sum = 0;
                for (float value : sums) sum += value;
                outputs[c][frame] = sum;
            }
        }
        return true;
    }

private:
    static constexpr double pi = 3.14159265358979323846, beta = 9;
    static constexpr int zeroCrossings = 48, phases = 1024;
    const double ratio;
    int halfWidth, taps;
    std::vector<float> table;
    /// Source frames from `first` on.
    std::vector<std::vector<float>> history;
    std::vector<float*> pointers;
    int64_t first = 0;

    static double bessel(double x) {
        double sum = 1, term = 1;
        for (int k = 1; k < 40; ++k) {
            term *= x * x / 4 / k / k;
            sum += term;
        }
        return sum;
    }

    template <class Read>
    bool hold(int64_t from, int64_t to, Read&& read) {
        const int64_t held = first + int64_t(history[0].size());
        const int64_t dropped = std::min(from, held) - first;
        const bool continues = !history[0].empty() && from >= first;
        for (auto& channel : history) {
            if (continues) channel.erase(channel.begin(), channel.begin() + dropped);
            else channel.clear();
        }
        first = continues ? first + dropped : from;
        // A gap is read along with the rest.
        const int64_t next = first + int64_t(history[0].size());
        if (next >= to) return true;
        for (size_t c = 0; c < history.size(); ++c) {
            const size_t size = history[c].size();
            history[c].resize(size + size_t(to - next));
            pointers[c] = history[c].data() + size;
        }
        return read(next, int(to - next), pointers.data());
    }
};

}

extern "C" {

/// The source frame heard at output frame `frame`; it only ever rises.
typedef double (*MyDAWStretchPosition)(void* context, double frame);
/// Fills `frames` source frames from `start` (silence outside the source).
/// 0: stop.
typedef int32_t (*MyDAWStretchRead)(void* context, int64_t start, int32_t frames, float* const* channels);
/// Takes the next output frames. 0: stop.
typedef int32_t (*MyDAWStretchWrite)(void* context, const float* const* channels, int32_t frames);

/// 1 when all of `outputFrames` were written. `formantBase`: the pitch of
/// the source in Hz to keep its formants by, 0 to let them move along.
int32_t MyDAWStretchRender(int32_t channelCount, double sampleRate, int64_t outputFrames, double semitones, double formantBase, void* context,
                           MyDAWStretchPosition position, MyDAWStretchRead read, MyDAWStretchWrite write) {
    if (channelCount < 1 || !(sampleRate > 0) || outputFrames < 1) return 0;
    try {
        // A fixed seed: the same clip always gives the same file.
        signalsmith::stretch::SignalsmithStretch<float> stretch(1);
        stretch.presetDefault(channelCount, float(sampleRate));
        // Resampling changes the pitch, stretching brings back the length.
        // The library's own transposing leaves low notes up to 20 cents off.
        const double ratio = std::pow(2, semitones / 12);
        std::unique_ptr<PitchReader> resample;
        if (semitones != 0) {
            resample = std::make_unique<PitchReader>(channelCount, ratio);
            if (formantBase > 0) {
                stretch.setFormantFactor(float(1 / ratio));
                // Its own search for the base breaks up steady tones.
                stretch.setFormantBase(float(formantBase * ratio / sampleRate));
            }
        }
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
            if (frames == 0) return true;
            const auto source = [&](int64_t start, int frames, float* const* channels) {
                return read(context, start, frames, channels) != 0;
            };
            return resample ? (*resample)(start, frames, inputs.data(), source) : source(start, frames, inputs.data());
        };
        const auto place = [&](double frame) { return position(context, frame) / ratio; };

        const double first = place(0);
        const double rate = (place(1000) - first) / 1000;
        int64_t in = std::llround(first);
        const int seek = stretch.outputSeekLength(float(rate));
        if (!readInput(in, seek)) return 0;
        stretch.outputSeek(inputs, seek);
        in += seek;
        for (int64_t done = 0; done < outputFrames; done += block) {
            const int frames = int(std::min<int64_t>(block, outputFrames - done));
            const int64_t to = std::max(in, int64_t(std::llround(place(double(done + frames + outputLatency)))) + inputLatency);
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
