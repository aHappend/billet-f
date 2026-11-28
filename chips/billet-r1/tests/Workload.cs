using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class BilletRetrievalWorkload
{
    private const string Protocol = "softreg-readback/v1";
    private const ulong Magic = 0x42494c4c45545231UL;
    private const uint AddressLimit = 0x76000000U;
    private const int ResultBytes = 144;
    private const double RoleClockHz = 100000000.0;
    private const int LegacyRoleStatusGpr = 70;
    private const int LegacyDdrStatusGpr = 73;
    private const ulong StatusErrorMask = 0xFF00UL;
    private const ulong RequestError = 0x0200UL;

    [DataContract] private sealed class Envelope
    {
        [DataMember(IsRequired = true)] public int schema { get; set; }
        [DataMember(IsRequired = true)] public string workload_protocol { get; set; }
        [DataMember(IsRequired = true)] public InputRun[] runs { get; set; }
    }

    [DataContract] private sealed class InputRun
    {
        [DataMember(IsRequired = true)] public InputVector[] vectors { get; set; }
    }

    [DataContract] private sealed class InputVector
    {
        [DataMember(IsRequired = true)] public string id { get; set; }
        [DataMember(IsRequired = true)] public Inputs inputs { get; set; }
    }

    [DataContract] private sealed class Inputs
    {
        [DataMember(IsRequired = true)] public int dimensions { get; set; }
        [DataMember(IsRequired = true)] public int rows { get; set; }
        [DataMember(IsRequired = true)] public uint signature_base { get; set; }
        [DataMember(IsRequired = true)] public uint descriptor_base { get; set; }
        [DataMember(IsRequired = true)] public string signature_b64 { get; set; }
        [DataMember(IsRequired = true)] public string descriptor_b64 { get; set; }
        [DataMember(IsRequired = true)] public Step[] steps { get; set; }
    }

    [DataContract] private sealed class Step
    {
        [DataMember(IsRequired = true)] public string query_signature_b64 { get; set; }
        [DataMember(IsRequired = true)] public string query_int4_b64 { get; set; }
        [DataMember(IsRequired = true)] public ushort query_scale { get; set; }
        [DataMember(IsRequired = true)] public uint mask { get; set; }
        [DataMember(IsRequired = true)] public Patch[] reload { get; set; }
    }

    [DataContract] private sealed class Patch
    {
        [DataMember(IsRequired = true)] public string plane { get; set; }
        [DataMember(IsRequired = true)] public uint offset { get; set; }
        [DataMember(IsRequired = true)] public string data_b64 { get; set; }
    }

    [DataContract] private sealed class Observation
    {
        [DataMember] public string Utc;
        [DataMember] public string Operation;
        [DataMember] public int Register;
        [DataMember] public string ValueHex;
    }

    [DataContract] private sealed class Transaction
    {
        [DataMember] public int scan_index;
        [DataMember] public long cycles;
        [DataMember] public long ddr_beats;
        [DataMember] public long ddr_bursts;
        [DataMember] public long longest_score_streak;
        [DataMember] public long combined_non_candidate_cycles;
        [DataMember] public double rows_per_second;
        [DataMember] public double physical_scan_ms;
        [DataMember] public double reload_ms;
        [DataMember] public double query_ms;
        [DataMember] public double readback_ms;
        [DataMember] public int reloaded_beats;
        [DataMember] public string clean_status;
        [DataMember] public string terminal_status;
    }

    [DataContract] private sealed class VectorTrace
    {
        [DataMember] public string id;
        [DataMember] public long cycles;
        [DataMember] public string output_hex;
        [DataMember] public int initial_load_beats;
        [DataMember] public double initial_load_ms;
        [DataMember] public double host_end_to_end_ms;
        [DataMember] public List<Transaction> transactions = new List<Transaction>();
    }

    [DataContract] private sealed class RunTrace
    {
        [DataMember] public List<VectorTrace> vectors = new List<VectorTrace>();
    }

    [DataContract] private sealed class Trace
    {
        [DataMember] public string workload_protocol = Protocol;
        [DataMember] public bool passed;
        [DataMember] public bool hardware_access;
        [DataMember] public string run_identity;
        [DataMember] public string device_path;
        [DataMember] public string input_sha256;
        [DataMember] public string expected_magic;
        [DataMember] public string observed_magic;
        [DataMember] public int comparisons;
        [DataMember] public int mismatches = 0;
        [DataMember] public string comparison_scope = "Complete device readbacks; Runtime compares each with the independent oracle";
        [DataMember] public List<Observation> observations = new List<Observation>();
        [DataMember] public List<RunTrace> runs = new List<RunTrace>();
    }

    private sealed class Registers : IDisposable
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
            IntPtr security, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool DeviceIoControl(SafeFileHandle device, uint command, IntPtr input,
            uint inputSize, [Out] byte[] output, uint outputSize, out uint returned, IntPtr overlapped);

        private readonly SafeFileHandle device;
        private readonly IntPtr bar;

        public Registers(string path)
        {
            Require(IntPtr.Size == 8 && BitConverter.IsLittleEndian, "64-bit little-endian owner required");
            Require(path != null && path.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase),
                "Managed PCIe interface path required");
            device = CreateFileW(path, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
            if (device.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                device.Dispose();
                throw new Win32Exception(error, "Unable to open admitted PCIe interface");
            }
            try
            {
                byte[] response = new byte[16];
                uint returned;
                if (!DeviceIoControl(device, 0xB0B28004U, IntPtr.Zero, 0U, response, 16U, out returned, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "BAR0 mapping failed");
                long pointer = BitConverter.ToInt64(response, 0);
                Require(returned == 16 && pointer != 0 && (pointer & 7) == 0, "Invalid 64-bit BAR0 mapping");
                bar = new IntPtr(pointer);
            }
            catch
            {
                device.Dispose();
                throw;
            }
        }

        public static int NativeOffset(int index) { return 0x800000 + 8*index; }

        public static int LegacyOffset(int index)
        {
            Require(index == LegacyRoleStatusGpr || index == LegacyDdrStatusGpr, "Unexpected legacy startup GPR");
            // The fitted legacy decoder uses [15:8] for the GPR and [7:4] for interpretation 3.
            return (index << 8) | 0x30;
        }

        public ulong Read(int index)
        {
            Thread.MemoryBarrier();
            ulong value = unchecked((ulong)Marshal.ReadInt64(IntPtr.Add(bar, NativeOffset(index))));
            Thread.MemoryBarrier();
            return value;
        }

        public uint ReadLegacyGpr(int index)
        {
            int offset = LegacyOffset(index);
            Thread.MemoryBarrier();
            uint value = unchecked((uint)Marshal.ReadInt32(IntPtr.Add(bar, offset)));
            Thread.MemoryBarrier();
            return value;
        }

        public void Write(int index, ulong value)
        {
            Thread.MemoryBarrier();
            Marshal.WriteInt64(IntPtr.Add(bar, NativeOffset(index)), unchecked((long)value));
            Thread.MemoryBarrier();
        }

        public void Dispose() { device.Dispose(); }
    }

    private static void Require(bool condition, string message)
    {
        if (!condition)
            throw new InvalidDataException(message);
    }

    private static string Hex(ulong value) { return "0x" + value.ToString("x16", CultureInfo.InvariantCulture); }
    private static string Hex(byte[] value) { return BitConverter.ToString(value).Replace("-", "").ToLowerInvariant(); }

    private static byte[] Decode(string value, int size)
    {
        byte[] bytes = Convert.FromBase64String(value);
        Require(bytes.Length == size && Convert.ToBase64String(bytes) == value, "Invalid plane/query/patch encoding");
        return bytes;
    }

    private static int SignatureBeats(Inputs input)
    {
        return input.dimensions == 512 ? input.rows : (input.rows+1)/2;
    }

    private static int DescriptorBeats(Inputs input) { return (input.rows+3)/4; }

    private static Envelope Parse(byte[] bytes)
    {
        Require(bytes.Length <= 16*1024*1024, "Staged input exceeds managed JSON bound");
        Envelope envelope;
        using (var stream = new MemoryStream(bytes, false))
            envelope = (Envelope)new DataContractJsonSerializer(typeof(Envelope)).ReadObject(stream);
        Require(envelope.schema == 1 && envelope.workload_protocol == Protocol &&
            envelope.runs != null && envelope.runs.Length == 3, "Wrong managed workload envelope");
        foreach (InputRun run in envelope.runs)
        {
            Require(run.vectors != null && run.vectors.Length == 12, "Wrong per-run vector count");
            var ids = new HashSet<string>();
            foreach (InputVector vector in run.vectors)
            {
                Inputs input = vector.inputs;
                Require(!String.IsNullOrEmpty(vector.id) && ids.Add(vector.id) && input != null &&
                    (input.dimensions == 256 || input.dimensions == 512) &&
                    input.rows >= 2048 && input.rows <= 8193 &&
                    input.steps != null && (input.steps.Length == 1 || input.steps.Length == 2),
                    "Invalid physical vector: " + vector.id);
                int signatureSize = SignatureBeats(input)*64, descriptorSize = DescriptorBeats(input)*64;
                Require(input.signature_base != 0 && input.descriptor_base != 0 &&
                    (input.signature_base & 63U) == 0 && (input.descriptor_base & 63U) == 0 &&
                    (ulong)input.signature_base + (ulong)signatureSize <= input.descriptor_base &&
                    (ulong)input.descriptor_base + (ulong)descriptorSize <= AddressLimit,
                    "Invalid DDR ranges: " + vector.id);
                Decode(input.signature_b64, signatureSize);
                Decode(input.descriptor_b64, descriptorSize);
                for (int i = 0; i < input.steps.Length; i++)
                {
                    Step step = input.steps[i];
                    Decode(step.query_signature_b64, 64);
                    Decode(step.query_int4_b64, 256);
                    Require(step.reload != null && (step.reload.Length > 0) == (i > 0), "Invalid reload order");
                    foreach (Patch patch in step.reload)
                    {
                        int size = patch.plane == "signature" ? signatureSize :
                                   patch.plane == "descriptor" ? descriptorSize : 0;
                        Require(size != 0 && (patch.offset & 63U) == 0 && patch.offset < size, "Invalid patch address");
                        Decode(patch.data_b64, 64);
                    }
                }
            }
        }
        return envelope;
    }

    private static void Observe(Trace trace, string operation, int index, ulong value)
    {
        trace.observations.Add(new Observation { Utc = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture),
            Operation = operation, Register = index, ValueHex = Hex(value) });
    }

    private sealed class StartupReadTrace
    {
        // The managed owner caps combined stdout and stderr; reserve space for the result and errors.
        private const int DetailedReadLimit = 4096;
        private const ulong ReadinessMask = 0x0DUL; // Busy, DDR-ready, DMA-ready.
        private int reads;
        private ulong previousAfter;
        private bool anomalous;

        public bool HasPreexistingRequestError { get; private set; }

        private void Log(int index, string register, string detail)
        {
            Console.Error.WriteLine(String.Format(CultureInfo.InvariantCulture,
                "billet-r1-startup/v1 read={0} word={1} register={2} {3}", reads, index, register, detail));
            Console.Error.Flush();
        }

        public ulong Read(Registers reg, int index, string register)
        {
            return Read(reg, index, register, null, null);
        }

        private ulong Read(Registers reg, int index, string register, string phase, int? gpr)
        {
            bool detailed = ++reads <= DetailedReadLimit;
            string access = phase == null ? "" : String.Format(CultureInfo.InvariantCulture,
                " phase={0} route={1} bar_offset=0x{2:x6} width={3}{4}", phase,
                gpr.HasValue ? "legacy-gpr" : "native-role",
                gpr.HasValue ? Registers.LegacyOffset(gpr.Value) : Registers.NativeOffset(index),
                gpr.HasValue ? 32 : 64,
                gpr.HasValue ? " gpr=" + gpr.Value.ToString(CultureInfo.InvariantCulture) : "");
            if (detailed)
                Log(index, register, "event=attempt" + access);
            else if (reads == DetailedReadLimit + 1)
                Log(index, register, "event=detail_limit subsequent_poll_attempts_and_values_omitted=true");

            ulong value;
            bool completed = false;
            try
            {
                value = gpr.HasValue ? reg.ReadLegacyGpr(gpr.Value) : reg.Read(index);
                completed = true;
            }
            finally
            {
                if (!completed)
                    Log(index, register, "event=fault" + access);
            }
            if (detailed)
                Log(index, register, "event=value value=" + Hex(value) + access);
            return value;
        }

        private static bool IsStatusSample(ulong value)
        {
            // Zero can also be the fitted BAR decoder's timeout response.
            return value != 0 && (value & ~0xFF1FUL) == 0;
        }

        private static bool IsRequestErrorCompletion(ulong value)
        {
            return (value & (StatusErrorMask | 0x13UL)) == (RequestError | 2UL); // Done, idle, no result.
        }

        public bool RejectStatus(ulong value)
        {
            return value != 0 && (!IsStatusSample(value) ||
                ((value & StatusErrorMask) != 0 &&
                 !(HasPreexistingRequestError && IsRequestErrorCompletion(value))));
        }

        public ulong ReadBracket(Registers reg, int index, string register)
        {
            Read(reg, index, register, "before", LegacyDdrStatusGpr);
            ulong before = Read(reg, index, register, "before", LegacyRoleStatusGpr);
            ulong native = Read(reg, index, register, "target", null);
            ulong after = Read(reg, index, register, "after", LegacyRoleStatusGpr);
            Read(reg, index, register, "after", LegacyDdrStatusGpr);

            bool beforeValid = IsStatusSample(before), afterValid = IsStatusSample(after);
            ulong beforeError = before & StatusErrorMask, afterError = after & StatusErrorMask;
            // These are host observations after device open; PCIe/Role strobes are not observable here.
            if (index == 0 && beforeValid && IsRequestErrorCompletion(before))
            {
                HasPreexistingRequestError = true;
                Log(index, register, "event=preexisting_at_first_gpr70_sample");
            }
            if (beforeValid && beforeError == 0 && afterValid && afterError == RequestError)
            {
                Log(index, register, "event=err_request_read_correlated_not_causal");
                anomalous = true;
            }
            if (IsStatusSample(previousAfter) && (previousAfter & StatusErrorMask) == 0 &&
                beforeValid && beforeError == RequestError)
            {
                Log(index, register, "event=err_request_between_brackets");
                anomalous = true;
            }
            if (!beforeValid || !afterValid)
                Log(index, register, "event=ambiguous_gpr70_status");
            anomalous |= !beforeValid || !afterValid || RejectStatus(before) || RejectStatus(after);
            previousAfter = after;

            if (index == 2)
            {
                if (!IsStatusSample(native))
                    Log(index, register, "event=ambiguous_native_status");
                ulong beforeReady = before & ReadinessMask;
                if (beforeValid && afterValid && beforeReady == (after & ReadinessMask) &&
                    (native & ReadinessMask) != beforeReady)
                {
                    Log(index, register, "event=stable_gpr70_role_status_readback_discrepancy");
                    anomalous = true;
                }
            }
            return native;
        }

        public void RequireConsistentReadback()
        {
            Require(!anomalous, "Startup status was anomalous or inconclusive; see retained stderr");
        }

        public void ReportTerminalStatus(ulong status, string outcome)
        {
            if (reads > DetailedReadLimit)
                Log(2, "ddr-status", "event=terminal outcome=" + outcome + " value=" + Hex(status));
        }
    }

    private static ulong WaitStatus(Registers reg, ulong expected, ulong mask, int timeoutMs, string operation,
        bool waitLink, StartupReadTrace startup = null)
    {
        long start = Stopwatch.GetTimestamp();
        ulong status;
        bool firstPoll = true;
        do
        {
            if (startup == null)
                status = reg.Read(2);
            else if (firstPoll)
                status = startup.ReadBracket(reg, 2, "ddr-status");
            else
                status = startup.Read(reg, 2, "ddr-status");
            if ((startup != null ? startup.RejectStatus(status) : (status & StatusErrorMask) != 0) ||
                (!waitLink && (status & 4UL) == 0))
            {
                if (startup != null) startup.ReportTerminalStatus(status, "status_error");
                throw new InvalidDataException(operation + " reported Role status " + Hex(status));
            }
            if (firstPoll && startup != null)
                startup.RequireConsistentReadback();
            firstPoll = false;
            if ((status & mask) == expected)
            {
                if (startup != null) startup.ReportTerminalStatus(status, "ready");
                return status;
            }
        } while (ElapsedMs(start) < timeoutMs);
        if (startup != null) startup.ReportTerminalStatus(status, "timeout");
        throw new TimeoutException(operation + " did not retire: " + Hex(status));
    }

    private static double ElapsedMs(long start)
    {
        return (Stopwatch.GetTimestamp() - start) * 1000.0 / Stopwatch.Frequency;
    }

    private static ulong ClearCompletion(Registers reg)
    {
        // A fast command may finish before the first poll. Clear and observe the old done latch first.
        reg.Write(3, 4);
        return WaitStatus(reg, 4, 0x17, 1000, "clear old completion", false);
    }

    private static ulong Command(Registers reg, ulong command, out ulong clean)
    {
        clean = ClearCompletion(reg);
        reg.Write(3, command);
        return WaitStatus(reg, command == 2 ? 0x16UL : 6UL, 0x17, 1000,
            command == 2 ? "scan" : "staged DDR write", false);
    }

    private static ulong Load(Registers reg, uint address, byte[] data)
    {
        ulong terminal = 0, ignored;
        for (int offset = 0; offset < data.Length; offset += 64)
        {
            reg.Write(9, address + (uint)offset);
            for (int word = 0; word < 8; word++)
                reg.Write(16+word, BitConverter.ToUInt64(data, offset+word*8));
            terminal = Command(reg, 1, out ignored);
        }
        return terminal;
    }

    private static VectorTrace RunVector(Registers reg, Trace trace, InputVector vector)
    {
        Inputs input = vector.inputs;
        int sigBeats = SignatureBeats(input), descBeats = DescriptorBeats(input);
        long start = Stopwatch.GetTimestamp();
        var result = new VectorTrace { id = vector.id, initial_load_beats = sigBeats + descBeats };
        Load(reg, input.signature_base, Decode(input.signature_b64, sigBeats*64));
        ulong loaded = Load(reg, input.descriptor_base, Decode(input.descriptor_b64, descBeats*64));
        result.initial_load_ms = ElapsedMs(start);
        Observe(trace, "read", 2, loaded);
        byte[] output = new byte[input.steps.Length * ResultBytes];
        for (int i = 0; i < input.steps.Length; i++)
        {
            Step step = input.steps[i];
            long reloadStart = Stopwatch.GetTimestamp();
            foreach (Patch patch in step.reload)
            {
                uint planeBase = patch.plane == "signature" ? input.signature_base : input.descriptor_base;
                Load(reg, planeBase+patch.offset, Decode(patch.data_b64, 64));
            }
            double reloadMs = ElapsedMs(reloadStart);
            long queryStart = Stopwatch.GetTimestamp();
            byte[] signature = Decode(step.query_signature_b64, 64), weights = Decode(step.query_int4_b64, 256);
            reg.Write(4, input.signature_base);
            reg.Write(5, input.descriptor_base);
            reg.Write(6, (ulong)input.rows);
            reg.Write(7, ((ulong)step.query_scale << 16) | (input.dimensions == 512 ? 1UL : 0UL));
            reg.Write(8, step.mask);
            for (int word = 0; word < 8; word++)
                reg.Write(32+word, BitConverter.ToUInt64(signature, word*8));
            for (int word = 0; word < 32; word++)
                reg.Write(64+word, BitConverter.ToUInt64(weights, word*8));
            ulong clean;
            ulong terminal = Command(reg, 2, out clean);
            double queryMs = ElapsedMs(queryStart);
            long readbackStart = Stopwatch.GetTimestamp();
            int begin = i*ResultBytes;
            for (int word = 0; word < ResultBytes/8; word++)
            {
                ulong value = reg.Read(128+word);
                Buffer.BlockCopy(BitConverter.GetBytes(value), 0, output, begin+8*word, 8);
            }
            ulong cycles = reg.Read(12), beats = reg.Read(13), bursts = reg.Read(14), streak = reg.Read(15);
            double readbackMs = ElapsedMs(readbackStart);
            int expectedBursts = (input.rows+127)/128 + (sigBeats+31)/32;
            bool fullBankRequired = vector.id.Contains("_dense_") || vector.id.Contains("_ties_");
            Require(cycles >= (ulong)input.rows && beats == (ulong)(sigBeats+descBeats) &&
                bursts == (ulong)expectedBursts && bursts < beats && streak <= (ulong)input.rows &&
                streak >= (fullBankRequired ? 128UL : 1UL),
                String.Format(CultureInfo.InvariantCulture,
                    "{0} scan {1} native counters: cycles={2}, beats={3}, bursts={4}, streak={5}",
                    vector.id, i, cycles, beats, bursts, streak));
            Require(BitConverter.ToUInt32(output, begin+4) == input.rows &&
                BitConverter.ToUInt32(output, begin+12) == 0, vector.id + " invalid completion header");
            result.cycles += checked((long)cycles);
            result.transactions.Add(new Transaction { scan_index = i, cycles = checked((long)cycles),
                ddr_beats = (long)beats, ddr_bursts = (long)bursts, longest_score_streak = (long)streak,
                combined_non_candidate_cycles = checked((long)cycles) - input.rows,
                rows_per_second = input.rows * RoleClockHz / cycles, physical_scan_ms = cycles * 1000.0 / RoleClockHz,
                reload_ms = reloadMs, query_ms = queryMs, readback_ms = readbackMs, reloaded_beats = step.reload.Length,
                clean_status = Hex(clean), terminal_status = Hex(terminal) });
            Observe(trace, "read", 2, terminal);
            Observe(trace, "read", 12, cycles);
            Observe(trace, "read", 13, beats);
            Observe(trace, "read", 14, bursts);
            Observe(trace, "read", 15, streak);
            Observe(trace, "read", 128, BitConverter.ToUInt64(output, begin));
        }
        result.host_end_to_end_ms = ElapsedMs(start);
        result.output_hex = Hex(output);
        return result;
    }

    public static string Run(byte[] staged, string inputSha, string expectedMagic, string runIdentity, string path)
    {
        Require(String.Equals(expectedMagic, Hex(Magic), StringComparison.OrdinalIgnoreCase), "Wrong admitted Role magic");
        Envelope envelope = Parse(staged);
        Trace trace = new Trace { run_identity = runIdentity, device_path = path, input_sha256 = inputSha,
                                  expected_magic = Hex(Magic) };
        using (var reg = new Registers(path))
        {
            var startup = new StartupReadTrace();
            ulong observed = startup.ReadBracket(reg, 0, "magic");
            ulong abi = startup.ReadBracket(reg, 1, "abi");
            Require(observed == Magic && abi == 1, "Wrong Role magic or ABI: " + Hex(observed) + " / " + Hex(abi));
            trace.observed_magic = Hex(observed);
            Observe(trace, "read", 0, observed);
            Observe(trace, "read", 1, abi);
            Observe(trace, "read", 2, WaitStatus(reg, 4, 5, 10000, "DDR-ready", true, startup));
            if (startup.HasPreexistingRequestError)
                Observe(trace, "read", 2, ClearCompletion(reg));
            foreach (InputRun run in envelope.runs)
            {
                var seen = new RunTrace();
                foreach (InputVector vector in run.vectors)
                {
                    seen.vectors.Add(RunVector(reg, trace, vector));
                    trace.comparisons++;
                }
                trace.runs.Add(seen);
            }
        }
        trace.hardware_access = true;
        trace.passed = true;
        using (var stream = new MemoryStream())
        {
            new DataContractJsonSerializer(typeof(Trace)).WriteObject(stream, trace);
            return Encoding.UTF8.GetString(stream.ToArray());
        }
    }
}
