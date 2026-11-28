using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class BilletObservation
{
    public string Utc { get; set; }
    public string Operation { get; set; }
    public int Index { get; set; }
    public string ValueHex { get; set; }
    public int Attempts { get; set; }
}

public sealed class BilletVectorResult
{
    public string id { get; set; }
    public ulong cycles { get; set; }
    public long wall_ticks { get; set; }
    public long stopwatch_hz { get; set; }
    public int mmio_transactions { get; set; }
    public BilletObservation[] transactions { get; set; }
    public BilletJobResult[] jobs { get; set; }
    public string output_hex { get; set; }
}

public sealed class BilletPhase
{
    public ushort[] Coefficients { get; private set; }
    public ushort[] Samples { get; private set; }

    public BilletPhase(ushort[] coefficients, ushort[] samples)
    {
        Coefficients = coefficients;
        Samples = samples;
    }
}

public sealed class BilletJobResult
{
    public int samples { get; set; }
    public ulong cycles { get; set; }
    public long wall_ticks { get; set; }
    public int mmio_transactions { get; set; }
    public ulong ddr_beats { get; set; }
    public ulong pcie_beats { get; set; }
    public ulong first_error { get; set; }
}

public sealed class BilletBoard : IDisposable
{
    private const ulong Magic = 0x42494c4c45544631UL;
    private const ulong Version = 0x0002000000024246UL;
    private const int Base = 0x800000;
    private const uint MapBar0 = 0xB0B28004U;
    private const int MaxVectorObservations = 64;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle device, uint command, IntPtr input,
        uint inputSize, [Out] byte[] output, uint outputSize, out uint returned, IntPtr overlapped);

    private readonly SafeFileHandle device;
    private readonly IntPtr bar;
    private readonly Stopwatch time = Stopwatch.StartNew();
    private readonly List<BilletObservation> summary = new List<BilletObservation>();
    private List<BilletObservation> current;
    private bool disposed;
    private int transactions;

    public string ObservedMagic { get; private set; }
    public BilletObservation[] Observations { get { return summary.ToArray(); } }

    public BilletBoard(string devicePath, string expectedMagic)
    {
        if (IntPtr.Size != 8 || !BitConverter.IsLittleEndian)
            throw new PlatformNotSupportedException("Billet-F1 MMIO requires 64-bit little-endian Windows");
        if (!String.Equals(expectedMagic, Hex(Magic), StringComparison.Ordinal))
            throw new ArgumentException("Expected magic does not select BILLET-F1");
        if (String.IsNullOrEmpty(devicePath) ||
            !devicePath.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Missing Runtime-selected PCIe device interface");
        device = CreateFileW(devicePath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
        if (device.IsInvalid)
        {
            int error = Marshal.GetLastWin32Error();
            device.Dispose();
            throw new Win32Exception(error, "Cannot open the selected PCIe device");
        }
        try
        {
            uint returned;
            var response = new byte[16];
            if (!DeviceIoControl(device, MapBar0, IntPtr.Zero, 0U, response, 16U, out returned, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "BAR0 mapping IOCTL failed");
            long pointer = BitConverter.ToInt64(response, 0);
            if (returned != 16 || pointer == 0 || (pointer & 7) != 0)
                throw new InvalidOperationException("Invalid BAR0 mapping response");
            bar = new IntPtr(pointer);
            Identify();
        }
        catch
        {
            device.Dispose();
            throw;
        }
    }

    private static string Hex(ulong value)
    {
        return "0x" + value.ToString("x16", CultureInfo.InvariantCulture);
    }

    private IntPtr Address(int index)
    {
        if (disposed || index < 0 || index >= (1 << 18) || time.ElapsedMilliseconds >= 150000)
            throw new InvalidOperationException("Invalid, retired or expired MMIO access");
        return IntPtr.Add(bar, checked(Base + 8 * index));
    }

    private void Record(string operation, int index, ulong value, int attempts)
    {
        if (current != null && current.Count >= MaxVectorObservations)
            throw new InvalidOperationException("Representative transaction budget exceeded");
        var item = new BilletObservation
        {
            Utc = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture),
            Operation = operation, Index = index, ValueHex = Hex(value), Attempts = attempts
        };
        if (summary.Count < 32)
            summary.Add(item);
        if (current != null)
            current.Add(item);
    }

    private ulong Read(int index, bool log = true)
    {
        IntPtr address = Address(index);
        Thread.MemoryBarrier();
        ulong value = unchecked((ulong)Marshal.ReadInt64(address));
        Thread.MemoryBarrier();
        transactions++;
        if (log)
            Record("read", index, value, 1);
        return value;
    }

    private void Write(int index, ulong value, bool log = true)
    {
        IntPtr address = Address(index);
        Thread.MemoryBarrier();
        Marshal.WriteInt64(address, unchecked((long)value));
        Thread.MemoryBarrier();
        transactions++;
        if (log)
            Record("write", index, value, 1);
    }

    private void Identify()
    {
        ObservedMagic = Hex(Read(0));
        if (ObservedMagic != Hex(Magic) || Read(1) != Version)
            throw new InvalidOperationException("Mapped device does not report the BILLET-F1 identity");
    }

    private ulong Poll(ulong mask, ulong expected, bool log = true)
    {
        long end = time.ElapsedMilliseconds + 1500;
        ulong status = 0;
        for (int attempt = 1; attempt <= 1500 && time.ElapsedMilliseconds < end; attempt++)
        {
            status = Read(2, false);
            if ((status & 4UL) != 0)
                throw new InvalidOperationException("Role error " + Hex(Read(15)) + ", status " + Hex(status));
            if ((status & mask) == expected)
            {
                if (log)
                    Record("read", 2, status, attempt);
                return status;
            }
            if (attempt > 16)
                Thread.Sleep(1);
            else
                Thread.SpinWait(32);
        }
        throw new TimeoutException("Role status " + Hex(status) + " did not reach " + Hex(expected));
    }

    public BilletVectorResult Run(string id, BilletPhase[] phases)
    {
        if (String.IsNullOrEmpty(id) || phases == null || phases.Length < 1 || phases.Length > 2)
            throw new ArgumentException("Invalid Billet-F1 workload vector");
        int samples = 0;
        foreach (BilletPhase phase in phases)
        {
            if (phase == null || phase.Coefficients == null || phase.Coefficients.Length != 32 ||
                phase.Samples == null || phase.Samples.Length < 1 || phase.Samples.Length > 16384)
                throw new ArgumentException("Invalid Billet-F1 phase");
            samples += phase.Samples.Length;
        }

        current = new List<BilletObservation>();
        int first = transactions;
        try
        {
            Identify();
            Write(3, 2);  // Reset the role job, FIR history and both banks, not the board.
            Poll(0xFFUL, 0x20UL);
            Identify();
            var output = new StringBuilder(4 * samples);
            var jobs = new BilletJobResult[phases.Length];
            ulong cycles = 0;
            long elapsed = 0;
            // Each committed bank starts a job; the already consumed history survives the next commit.
            for (int i = 0; i < phases.Length; i++)
            {
                jobs[i] = RunJob(phases[i], output);
                cycles += jobs[i].cycles;
                elapsed += jobs[i].wall_ticks;
            }
            return new BilletVectorResult
            {
                id = id, cycles = cycles, wall_ticks = elapsed, stopwatch_hz = Stopwatch.Frequency,
                mmio_transactions = transactions - first, transactions = current.ToArray(),
                jobs = jobs, output_hex = output.ToString()
            };
        }
        finally
        {
            current = null;
        }
    }

    private BilletJobResult RunJob(BilletPhase phase, StringBuilder output)
    {
        int first = transactions;
        for (int i = 0; i < phase.Coefficients.Length; i++)
        {
            bool log = i == 0 || i == phase.Coefficients.Length - 1;
            Poll(0x20UL, 0x20UL, log);
            Write(9, ((ulong)i << 16) | phase.Coefficients[i], log);
        }
        Poll(0xC0UL, 0xC0UL);
        Write(3, 8);
        Poll(0x60UL, 0x20UL);
        int count = phase.Samples.Length;
        Write(4, (ulong)count);
        if (Read(4) != (ulong)count)
            throw new InvalidOperationException("SoftReg job descriptor was not latched");

        long start = Stopwatch.GetTimestamp();
        Write(3, 1);
        for (int i = 0; i < count; i++)
        {
            bool log = i == 0 || i == count / 2 || i == count - 1;
            Poll(0x15UL, 0x11UL, log);
            Write(10, phase.Samples[i], log);
            ulong status = Poll(0x0FUL, 0x09UL, log);
            if ((status >> 32) != (ulong)i)
                throw new InvalidOperationException("Role changed its completion count before consumption");
            ulong value = Read(11, log);
            ushort code = (ushort)(value & 0xFFFFUL);
            ulong extended = unchecked((ulong)(long)(short)code);
            if (extended != value)
                throw new InvalidOperationException("Role did not sign extend the observed result");
            output.Append((code & 255).ToString("x2", CultureInfo.InvariantCulture));
            output.Append((code >> 8).ToString("x2", CultureInfo.InvariantCulture));
        }
        ulong done = Poll(7, 2);
        long elapsed = Stopwatch.GetTimestamp() - start;
        ulong cycles = Read(12);
        ulong ddrBeats = Read(13);
        ulong pcieBeats = Read(14);
        ulong firstError = Read(15);
        if ((done >> 32) != (ulong)count || elapsed <= 0 || cycles < 33UL * (ulong)count ||
            ddrBeats != 0 || pcieBeats != 0 || firstError != 0)
            throw new InvalidOperationException("SoftReg completion counters do not match the job");
        return new BilletJobResult
        {
            samples = count, cycles = cycles, wall_ticks = elapsed, mmio_transactions = transactions - first,
            ddr_beats = ddrBeats, pcie_beats = pcieBeats, first_error = firstError
        };
    }

    public void Dispose()
    {
        disposed = true;
        device.Dispose();
    }
}
