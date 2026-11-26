#include <cuda_runtime.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Code = std::int16_t;
using Clock = std::chrono::steady_clock;
constexpr int block_threads = 128, max_taps = 64, max_samples = 65536;
constexpr int warmups = 3, trials = 9;
constexpr int output_offset = max_taps + max_samples;

void check_cuda(cudaError_t status, const char *operation) {
    if (status != cudaSuccess)
        throw std::runtime_error(std::string(operation) + ": " + cudaGetErrorString(status));
}

#define CUDA_CHECK(call) check_cuda((call), #call)

__device__ Code quantize(std::int64_t sum) {
    const std::int64_t magnitude = sum < 0 ? -sum : sum;
    std::int64_t rounded = magnitude >> 15;
    const int remainder = magnitude & 32767;
    if (remainder > 16384 || (remainder == 16384 && (rounded & 1)))
        ++rounded;
    if (sum < 0)
        rounded = -rounded;
    return static_cast<Code>(rounded > 32767 ? 32767 : rounded < -32768 ? -32768 : rounded);
}

template<int T>
__global__ void fir(const Code *input, Code *output, int n) {
    const Code *samples = input + T;
    const int lane = threadIdx.x;
    const int i = blockIdx.x * block_threads + lane;
    if constexpr (T == 1) {
        if (i < n)
            output[i] = quantize(static_cast<int>(samples[i]) * input[0]);
    } else {
        __shared__ Code window[block_threads + T - 1];
        __shared__ Code coefficients[T];
        window[lane + T - 1] = i < n ? samples[i] : 0;
        if (lane < T - 1) {
            const int halo = i - (T - 1);
            window[lane] = halo >= 0 ? samples[halo] : 0;
        }
        if (lane < T)
            coefficients[lane] = input[lane];
        __syncthreads();
        if (i < n) {
            std::int64_t sum = 0;
            #pragma unroll
            for (int tap = 0; tap < T; ++tap)
                sum += static_cast<int>(window[lane + T - 1 - tap]) * coefficients[tap];
            output[i] = quantize(sum);
        }
    }
}

template<int T>
void launch(const Code *input, Code *output, int n, int blocks, cudaStream_t stream) {
    fir<T><<<blocks, block_threads, 0, stream>>>(input, output, n);
    CUDA_CHECK(cudaGetLastError());
}

using Launch = void (*)(const Code *, Code *, int, int, cudaStream_t);
Launch kernel(std::uint32_t t) {
    switch (t) {
        case 1: return launch<1>;
        case 8: return launch<8>;
        case 16: return launch<16>;
        case 32: return launch<32>;
        case 64: return launch<64>;
        default: throw std::runtime_error("Illegal tap count");
    }
}

struct Workspace {
    Code *host = nullptr, *device = nullptr;
    cudaStream_t stream = nullptr;
    cudaEvent_t start = nullptr, stop = nullptr;

    void allocate() {
        constexpr auto bytes = (output_offset + max_samples) * sizeof(Code);
        CUDA_CHECK(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
        CUDA_CHECK(cudaEventCreate(&start));
        CUDA_CHECK(cudaEventCreate(&stop));
        CUDA_CHECK(cudaMallocHost(reinterpret_cast<void **>(&host), bytes));
        CUDA_CHECK(cudaMalloc(reinterpret_cast<void **>(&device), bytes));
    }
    ~Workspace() {
        if (stream) cudaStreamSynchronize(stream);
        if (device) cudaFree(device);
        if (host) cudaFreeHost(host);
        if (stop) cudaEventDestroy(stop);
        if (start) cudaEventDestroy(start);
        if (stream) cudaStreamDestroy(stream);
    }

    Code *observed() const { return host + output_offset; }
    void wait() const { CUDA_CHECK(cudaStreamSynchronize(stream)); }
    void upload(int values) const {
        CUDA_CHECK(cudaMemcpyAsync(device, host, values * sizeof(Code),
                                   cudaMemcpyHostToDevice, stream));
    }
    void download(int samples) const {
        CUDA_CHECK(cudaMemcpyAsync(observed(), device + output_offset, samples * sizeof(Code),
                                   cudaMemcpyDeviceToHost, stream));
        wait();
    }
    void poison_output(int samples, int byte) const {
        CUDA_CHECK(cudaMemsetAsync(device + output_offset, byte, samples * sizeof(Code), stream));
        wait();
    }
};

void identify(const std::string &expected_uuid) {
    int count, selected, runtime, driver;
    CUDA_CHECK(cudaGetDeviceCount(&count));
    if (count != 1)
        throw std::runtime_error("Expected exactly one visible CUDA device, got " + std::to_string(count));
    CUDA_CHECK(cudaGetDevice(&selected));
    cudaDeviceProp properties{};
    CUDA_CHECK(cudaGetDeviceProperties(&properties, selected));
    std::string uuid = "GPU-";
    constexpr char hex[] = "0123456789abcdef";
    int i = 0;
    for (unsigned char byte : properties.uuid.bytes) {
        if (i == 4 || i == 6 || i == 8 || i == 10)
            uuid += '-';
        uuid += hex[byte >> 4];
        uuid += hex[byte & 15];
        ++i;
    }
    if (uuid != expected_uuid)
        throw std::runtime_error("CUDA selected " + uuid + ", expected " + expected_uuid);
    CUDA_CHECK(cudaRuntimeGetVersion(&runtime));
    CUDA_CHECK(cudaDriverGetVersion(&driver));
    std::cout << uuid << '\t' << properties.major << '\t' << properties.minor << '\t'
              << runtime << '\t' << driver << '\t' << CUDART_VERSION << '\t'
              << properties.name << std::endl;
}

template<typename T>
void read(std::istream &input, T *data, std::size_t count) {
    if (!input.read(reinterpret_cast<char *>(data), static_cast<std::streamsize>(count * sizeof(T))))
        throw std::runtime_error("Truncated input/oracle file");
}

void write(std::ostream &output, const Code *data, int count) {
    if (!output.write(reinterpret_cast<const char *>(data), count * sizeof(Code)))
        throw std::runtime_error("Cannot write observed bytes");
}
}  // namespace

int main(int argc, char **argv) {
    try {
        if (argc != 5)
            throw std::runtime_error("Require input, oracle, output and expected GPU UUID");
        const std::uint16_t one = 1;
        if (*reinterpret_cast<const unsigned char *>(&one) != 1)
            throw std::runtime_error("The fixture and observed output require a little-endian host");
        identify(argv[4]);

        std::ifstream input(argv[1], std::ios::binary), oracle(argv[2], std::ios::binary);
        std::ofstream output(argv[3], std::ios::binary | std::ios::trunc);
        if (!input || !oracle || !output)
            throw std::runtime_error("Cannot open input, oracle or output");
        char magic[8];
        read(input, magic, 8);
        if (std::memcmp(magic, "BILLET1\0", sizeof(magic)))
            throw std::runtime_error("Incorrect input magic");
        std::uint32_t cases;
        read(input, &cases, 1);
        if (!cases || cases > 256)
            throw std::runtime_error("Illegal case count");

        Workspace work;
        work.allocate();
        std::vector<Code> want(max_samples);
        std::cout << "case,taps,samples,blocks,threads_per_block,trial,compute_ns,copy_inclusive_ns\n";
        for (std::uint32_t id = 0; id < cases; ++id) {
            std::uint32_t t, count;
            read(input, &t, 1);
            read(input, &count, 1);
            const auto fir_once = kernel(t);
            if (!count || count > max_samples)
                throw std::runtime_error("Illegal sample count");
            const int n = static_cast<int>(count), values = n + static_cast<int>(t);
            const int blocks = (n + block_threads - 1) / block_threads;
            read(input, work.host, values);
            read(oracle, want.data(), n);
            auto compute = [&] { fir_once(work.device, work.device + output_offset, n, blocks, work.stream); };
            auto compare = [&](const char *boundary, int trial) {
                if (std::memcmp(want.data(), work.observed(), n * sizeof(Code)) != 0) {
                    const auto mismatch = std::mismatch(want.data(), want.data() + n, work.observed());
                    write(output, work.observed(), n);
                    output.flush();
                    throw std::runtime_error("Case " + std::to_string(id) + " " + boundary + " trial " +
                        std::to_string(trial) + " sample " + std::to_string(mismatch.first - want.data()) +
                        " expected " + std::to_string(*mismatch.first) + " observed " +
                        std::to_string(*mismatch.second));
                }
            };
            work.upload(values);
            work.wait();
            for (int trial = -warmups; trial < trials; ++trial) {
                // Different poisons expose skipped stores without timing the reset or the byte checks.
                work.poison_output(n, 0x5a);
                CUDA_CHECK(cudaEventRecord(work.start, work.stream));
                compute();
                CUDA_CHECK(cudaEventRecord(work.stop, work.stream));
                CUDA_CHECK(cudaEventSynchronize(work.stop));
                float compute_ms;
                CUDA_CHECK(cudaEventElapsedTime(&compute_ms, work.start, work.stop));
                work.download(n);
                compare("compute", trial);

                work.poison_output(n, 0xa5);
                const auto begin = Clock::now();
                work.upload(values);
                compute();
                work.download(n);
                const auto end = Clock::now();
                compare("copy-inclusive", trial);
                if (trial >= 0)
                    std::cout << id << ',' << t << ',' << n << ',' << blocks << ',' << block_threads
                              << ',' << trial << ',' << std::llround(compute_ms * 1.0e6) << ','
                              << std::chrono::duration_cast<std::chrono::nanoseconds>(end - begin).count()
                              << '\n';
            }
            write(output, work.observed(), n);
        }
        if (input.peek() != EOF || oracle.peek() != EOF || input.bad() || oracle.bad())
            throw std::runtime_error("Trailing input/oracle bytes or read error");
        output.close();
        std::cout.flush();
        if (!output || !std::cout)
            throw std::runtime_error("Failed to finish output");
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "matched_gpu: " << error.what() << '\n';
        return 1;
    }
}
