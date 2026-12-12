using System.IO.MemoryMappedFiles;
using System.Runtime.Versioning;
using System.Runtime.InteropServices;

namespace PhoneCam.Receiver;

// Port of OBS shared-memory-queue.c (writer side):
// https://github.com/obsproject/obs-studio/blob/master/shared/obs-shared-memory-queue/shared-memory-queue.c
[SupportedOSPlatform("windows")]
public sealed unsafe class ObsVirtualCamera : IDisposable
{
    private const string MapName = "OBSVirtualCamVideo";
    private const uint FrameHeaderSize = 32;

    private readonly MemoryMappedFile _mmf;
    private readonly MemoryMappedViewAccessor _view;
    private readonly byte* _base;
    private readonly uint _width;
    private readonly uint _height;
    private readonly uint _frameBytes;
    private readonly ulong _interval100ns;
    private readonly long _qpcFreq;
    private uint _writeIdx;

    [DllImport("kernel32.dll")]
    private static extern long QueryPerformanceCounter(out long lpPerformanceCount);

    [DllImport("kernel32.dll")]
    private static extern long QueryPerformanceFrequency(out long lpFrequency);

    public ObsVirtualCamera(uint width, uint height, double fps)
    {
        _width = width;
        _height = height;
        _frameBytes = width * height * 3 / 2; // NV12
        _interval100ns = (ulong)(10000000.0 / fps);
        QueryPerformanceFrequency(out _qpcFreq);

        try
        {
            using var existing = MemoryMappedFile.OpenExisting(MapName);
            // mirrors video_queue_create()'s "fail if already in use" check
            throw new InvalidOperationException(
                $"Shared memory '{MapName}' already exists. " +
                "If OBS is running with Virtual Camera started, stop it there (the receiver acts as the producer).");
        }
        catch (FileNotFoundException)
        {
            // free to create
        }

        uint headerSize = 80; // sizeof(queue_header) with natural alignment, verified against C layout below
        uint size = Align(headerSize, 32);
        uint[] offsets = new uint[3];
        for (int i = 0; i < 3; i++)
        {
            offsets[i] = size;
            size = Align(size + _frameBytes + FrameHeaderSize, 32);
        }

        _mmf = MemoryMappedFile.CreateOrOpen(MapName, size);
        _view = _mmf.CreateViewAccessor(0, size, MemoryMappedFileAccess.ReadWrite);
        _view.SafeMemoryMappedViewHandle.AcquirePointer(ref _base);

        WriteU32(0, 0);                       // write_idx
        WriteU32(4, 0);                       // read_idx
        WriteU32(8, 1 /*STARTING*/);          // state
        WriteU32(12, offsets[0]);
        WriteU32(16, offsets[1]);
        WriteU32(20, offsets[2]);
        WriteU32(24, 0);                      // type = video
        WriteU32(28, _width);                 // cx
        WriteU32(32, _height);                // cy
        WriteU64(40, _interval100ns);         // interval
        _writeIdx = 0;
    }

    private static uint Align(uint size, uint align) => (size + align - 1) & ~(align - 1);

    private void WriteU32(uint offset, uint value) => *(uint*)(_base + offset) = value;
    private void WriteU64(uint offset, ulong value) => *(ulong*)(_base + offset) = value;

    private ulong TimestampNs()
    {
        QueryPerformanceCounter(out long c);
        return (ulong)((double)c * 1_000_000_000.0 / _qpcFreq);
    }

    /// frame must be NV12, exactly Width*Height*3/2 bytes, tightly packed.
    public void WriteNv12(ReadOnlySpan<byte> frame)
    {
        uint inc = ++_writeIdx;
        uint idx = inc % 3;
        uint offset = *(uint*)(_base + 12 + idx * 4);

        *(ulong*)(_base + offset) = TimestampNs();
        byte* dst = _base + offset + FrameHeaderSize;
        fixed (byte* src = frame)
        {
            Buffer.MemoryCopy(src, dst, _frameBytes, _frameBytes);
        }

        WriteU32(0, inc);    // write_idx
        WriteU32(4, inc);    // read_idx
        WriteU32(8, 2);      // state = READY
    }

    // Diagnostics: read back the header from a separate process (--peek).
    public static (uint writeIdx, uint readIdx, uint state, uint cx, uint cy, ulong interval) Peek()
    {
        using var mmf = MemoryMappedFile.OpenExisting(MapName);
        using var view = mmf.CreateViewAccessor(0, 80, MemoryMappedFileAccess.Read);
        byte* basePtr = null;
        view.SafeMemoryMappedViewHandle.AcquirePointer(ref basePtr);
        try
        {
            return (
                *(uint*)(basePtr + 0),
                *(uint*)(basePtr + 4),
                *(uint*)(basePtr + 8),
                *(uint*)(basePtr + 28),
                *(uint*)(basePtr + 32),
                *(ulong*)(basePtr + 40));
        }
        finally
        {
            view.SafeMemoryMappedViewHandle.ReleasePointer();
        }
    }

    public void Dispose()
    {
        WriteU32(8, 3); // STOPPING
        _view.SafeMemoryMappedViewHandle.ReleasePointer();
        _view.Dispose();
        _mmf.Dispose();
    }
}
