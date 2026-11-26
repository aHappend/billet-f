#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <omp.h>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Code = std::int16_t;
using Clock = std::chrono::steady_clock;
constexpr int warmups = 3, trials = 9;

template<typename T>
void read(std::istream &in, T *data, std::size_t count) {
    if (!in.read(reinterpret_cast<char *>(data), static_cast<std::streamsize>(count * sizeof(T))))
        throw std::runtime_error("Truncated input/oracle file");
}

Code quantize(std::int64_t sum) {
    std::int64_t q = sum / 32768, r = sum % 32768;
    if (r > 16384 || (r == 16384 && q % 2))
        ++q;
    if (r < -16384 || (r == -16384 && q % 2))
        --q;
    return static_cast<Code>(std::clamp<std::int64_t>(q, -32768, 32767));
}

template<int T>
Code sample(const Code *window, const Code *reversed) {
    std::int64_t sum = 0;
    #pragma omp simd reduction(+:sum)
    for (int j = 0; j < T; ++j)
        sum += static_cast<std::int64_t>(window[j]) * reversed[j];
    return quantize(sum);
}

template<int T>
__attribute__((noinline)) void compute(const Code *padded, const Code *reversed, Code *out,
                                       int n, int threads) {
    if (threads > 1) {
        #pragma omp parallel for schedule(static) num_threads(threads)
        for (int i = 0; i < n; ++i)
            out[i] = sample<T>(padded + i, reversed);
    } else {
        for (int i = 0; i < n; ++i)
            out[i] = sample<T>(padded + i, reversed);
    }
}

using Kernel = void (*)(const Code *, const Code *, Code *, int, int);
Kernel kernel(std::uint32_t t) {
    switch (t) {
        case 1: return compute<1>;
        case 8: return compute<8>;
        case 16: return compute<16>;
        case 32: return compute<32>;
        case 64: return compute<64>;
        default: throw std::runtime_error("Illegal tap count");
    }
}
}  // namespace

int main(int argc, char **argv) {
    try {
        if (argc != 5)
            throw std::runtime_error("Require input, oracle, output and CPU worker count");
        const int threads = std::stoi(argv[4]);
        if (threads < 1 || threads > 4)
            throw std::runtime_error("Illegal CPU worker count");
        omp_set_dynamic(0);
        int observed_workers = 0;
        #pragma omp parallel num_threads(threads)
        {
            #pragma omp single
            observed_workers = omp_get_num_threads();
        }
        if (observed_workers != threads)
            throw std::runtime_error("OpenMP worker count differs from the requested count");
        std::ifstream input(argv[1], std::ios::binary), oracle(argv[2], std::ios::binary);
        std::ofstream output(argv[3], std::ios::binary | std::ios::trunc);
        if (!input || !oracle || !output)
            throw std::runtime_error("Cannot open input, oracle or output");
        char magic[8];
        read(input, magic, 8);
        if (std::memcmp(magic, "BILLET1\0", 8))
            throw std::runtime_error("Incorrect input magic");
        std::uint32_t cases;
        read(input, &cases, 1);
        if (!cases || cases > 256)
            throw std::runtime_error("Illegal case count");
        std::cout << "case,taps,samples,threads,trial,compute_ns,copy_inclusive_ns\n";
        for (std::uint32_t id = 0; id < cases; ++id) {
            std::uint32_t t, n;
            read(input, &t, 1);
            read(input, &n, 1);
            Kernel fir = kernel(t);
            if (!n || n > 65536)
                throw std::runtime_error("Illegal sample count");
            std::vector<Code> c(t), s(n), want(n), staged_c(t), staged_x(n + t - 1), y(n), received(n);
            read(input, c.data(), t);
            read(input, s.data(), n);
            read(oracle, want.data(), n);
            auto stage = [&] {
                std::reverse_copy(c.begin(), c.end(), staged_c.begin());
                std::copy(s.begin(), s.end(), staged_x.begin() + (t - 1));
            };
            const int workers = n >= 4096 ? threads : 1;
            auto compute_once = [&] { fir(staged_x.data(), staged_c.data(), y.data(), n, workers); };
            auto compare = [&](const std::vector<Code> &actual, const char *phase, int trial) {
                const auto it = std::mismatch(actual.begin(), actual.end(), want.begin());
                if (it.first != actual.end())
                    throw std::runtime_error("Case " + std::to_string(id) + " " + phase + " trial " +
                        std::to_string(trial) + " sample " + std::to_string(it.first - actual.begin()) +
                        " expected " + std::to_string(*it.second) + " observed " + std::to_string(*it.first));
            };
            stage();
            for (int trial = -warmups; trial < trials; ++trial) {
                const auto k0 = Clock::now();
                compute_once();
                const auto k1 = Clock::now();
                compare(y, "compute", trial);
                const auto e0 = Clock::now();
                stage();
                compute_once();
                std::copy(y.begin(), y.end(), received.begin());
                const auto e1 = Clock::now();
                compare(received, "copy-inclusive", trial);
                if (trial >= 0)
                    std::cout << id << ',' << t << ',' << n << ',' << workers << ',' << trial << ','
                              << std::chrono::duration_cast<std::chrono::nanoseconds>(k1-k0).count()
                              << ','
                              << std::chrono::duration_cast<std::chrono::nanoseconds>(e1-e0).count()
                              << '\n';
            }
            output.write(reinterpret_cast<const char *>(received.data()), n * sizeof(Code));
            if (!output)
                throw std::runtime_error("Cannot write observed bytes");
        }
        if (input.peek() != EOF || oracle.peek() != EOF)
            throw std::runtime_error("Trailing input/oracle bytes");
        output.close();
        if (!output || !std::cout)
            throw std::runtime_error("Failed to finish output");
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "matched_cpu: " << error.what() << '\n';
        return 1;
    }
}
