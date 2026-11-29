#include <algorithm>
#include <cstdint>
#include <vector>

#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT
#endif

// A 32-bit unsigned sum preserves its low 24 bits at every OSP boundary.
// C++20 defines the signed right shift as division rounded toward minus infinity.
static void accumulate(std::uint32_t* sums, const std::int16_t* weights, int input, int lanes) {
    for (int lane = 0; lane < lanes; ++lane) {
        sums[lane] += static_cast<std::uint32_t>((input * weights[lane]) >> 6);
    }
}

extern "C" EXPORT void dsip_conv(const std::int16_t* images, const std::int16_t* weights,
                                std::uint32_t* output, int batch, int channels, int height,
                                int width, int filters, int kernel, int stride, int pad, int groups) {
    const int out_h = (height + 2 * pad - kernel) / stride + 1;
    const int out_w = (width + 2 * pad - kernel) / stride + 1;
    const int channels_per_group = channels / groups;
    const int lanes = filters / groups;
    std::vector<std::uint32_t> sums(lanes);

    for (int image = 0; image < batch; ++image) {
        for (int group = 0; group < groups; ++group) {
            for (int y = 0; y < out_h; ++y) {
                for (int x = 0; x < out_w; ++x) {
                    std::fill(sums.begin(), sums.end(), 0);
                    for (int c = 0; c < channels_per_group; ++c) {
                        const int channel = group * channels_per_group + c;
                        const auto* plane = images + (image * channels + channel) * height * width;
                        for (int ky = std::max(0, pad - y * stride);
                             ky < kernel && y * stride - pad + ky < height; ++ky) {
                            for (int kx = std::max(0, pad - x * stride);
                                 kx < kernel && x * stride - pad + kx < width; ++kx) {
                                const int iy = y * stride - pad + ky;
                                const int ix = x * stride - pad + kx;
                                const int input = plane[iy * width + ix];
                                if (input == 0) continue;
                                const auto* taps = weights + ((channel * kernel + ky) * kernel + kx) * lanes;
                                accumulate(sums.data(), taps, input, lanes);
                            }
                        }
                    }
                    for (int lane = 0; lane < lanes; ++lane) {
                        const int filter = group * lanes + lane;
                        output[((image * filters + filter) * out_h + y) * out_w + x] = sums[lane];
                    }
                }
            }
        }
    }
}

extern "C" EXPORT void dsip_fc(const std::int16_t* input, const std::int16_t* weights,
                              std::uint32_t* output, int batch, int features, int neurons) {
    for (int image = 0; image < batch; ++image) {
        auto* sums = output + image * neurons;
        std::fill_n(sums, neurons, 0);
        for (int feature = 0; feature < features; ++feature) {
            const int value = input[image * features + feature];
            if (value != 0) accumulate(sums, weights + feature * neurons, value, neurons);
        }
    }
}
