using System.Diagnostics;
using System.Net;
using System.Net.Sockets;

namespace PhoneCam.Receiver;

public static class Program
{
    public static int Main(string[] args)
    {
        int port = 7777;
        uint width = 1280, height = 720;
        double fps = 30.0;
        bool testMode = args.Contains("--test");
        string? ffmpegOverride = GetFlag(args, "--ffmpeg");

        if (args.Contains("--peek"))
        {
            var (w, r, state, cx, cy, interval) = ObsVirtualCamera.Peek();
            Console.WriteLine($"write_idx={w} read_idx={r} state={state} {cx}x{cy} interval={interval} (100ns)");
            return 0;
        }

        string ffmpeg = ResolveFfmpeg(ffmpegOverride);
        Console.WriteLine($"PhoneCam receiver: {width}x{height}@{fps} | ffmpeg: {ffmpeg}");

        using var cam = new ObsVirtualCamera(width, height, fps);
        Console.WriteLine("OBS Virtual Camera queue created. Pick 'OBS Virtual Camera' in your conferencing app.");

        using var cts = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; cts.Cancel(); };

        if (testMode)
        {
            RunFfmpegSource(
                ffmpeg,
                $"-hide_banner -loglevel error -f lavfi -i testsrc2=size={width}x{height}:rate={fps} " +
                $"-f rawvideo -pix_fmt nv12 pipe:1",
                width, height, fps, cam, cts.Token);
            return 0;
        }

        var listener = new TcpListener(IPAddress.Any, port);
        listener.Start();
        Console.WriteLine($"Waiting for iPhone on tcp://{GetLocalIp()}:{port} ...");

        while (!cts.IsCancellationRequested)
        {
            using var client = listener.AcceptTcpClient();
            Console.WriteLine($"Phone connected: {client.Client.RemoteEndPoint}");
            try
            {
                ServeStream(client, ffmpeg, width, height, fps, cam, cts.Token);
            }
            catch (IOException)
            {
                Console.WriteLine("Phone disconnected.");
            }
        }
        return 0;
    }

    // Protocol: repeated [4-byte big-endian length][H.264 Annex-B access unit]
    private static void ServeStream(TcpClient client, string ffmpeg, uint width, uint height,
        double fps, ObsVirtualCamera cam, CancellationToken ct)
    {
        client.ReceiveBufferSize = 1 << 20;

        var psi = new ProcessStartInfo(ffmpeg,
            $"-hide_banner -loglevel error -f h264 -i pipe:0 -f rawvideo -pix_fmt nv12 pipe:1")
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };

        using var proc = Process.Start(psi)!;
        var net = client.GetStream();
        var stdin = proc.StandardInput.BaseStream;
        var stdout = proc.StandardOutput.BaseStream;
        var frame = new byte[width * height * 3 / 2];
        long frames = 0;
        var sw = Stopwatch.StartNew();
        var lastStats = Stopwatch.StartNew();

        ct.Register(() => { try { proc.Kill(entireProcessTree: true); } catch { } });

        // feeder: socket AUs -> ffmpeg stdin
        var feedTask = Task.Run(() =>
        {
            var lenBuf = new byte[4];
            var au = Array.Empty<byte>();
            try
            {
                while (!ct.IsCancellationRequested)
                {
                    if (!ReadExact(net, lenBuf, ct)) break;
                    int len = (lenBuf[0] << 24) | (lenBuf[1] << 16) | (lenBuf[2] << 8) | lenBuf[3];
                    if (len <= 0 || len > 16 * 1024 * 1024) throw new InvalidDataException("bad AU length");
                    if (au.Length < len) au = new byte[len];
                    if (!ReadExact(net, au, len, ct)) break;
                    stdin.Write(au, 0, len);
                }
            }
            catch (IOException) { }
            finally { try { stdin.Close(); } catch { } }
        }, ct);

        // consumer: decoded NV12 frames -> OBS queue
        while (!ct.IsCancellationRequested)
        {
            if (!ReadExact(stdout, frame, ct)) break;
            cam.WriteNv12(frame);
            frames++;

            if (lastStats.ElapsedMilliseconds > 5000)
            {
                Console.WriteLine($"  {frames * 1000.0 / sw.Elapsed.TotalSeconds / 1000.0:F1} fps avg");
                lastStats.Restart();
            }
        }

        try { net.Close(); } catch { }
        feedTask.Wait(1000);
        proc.WaitForExit(2000);
    }

    private static void RunFfmpegSource(string ffmpeg, string args, uint width, uint height,
        double fps, ObsVirtualCamera cam, CancellationToken ct)
    {
        var psi = new ProcessStartInfo(ffmpeg, args)
        {
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        using var proc = Process.Start(psi)!;
        var frame = new byte[width * height * 3 / 2];
        var interval = (int)(1000 / fps);
        long frames = 0;
        var sw = Stopwatch.StartNew();

        ct.Register(() => { try { proc.Kill(entireProcessTree: true); } catch { } });

        while (!ct.IsCancellationRequested && ReadExact(proc.StandardOutput.BaseStream, frame, ct))
        {
            cam.WriteNv12(frame);
            frames++;
            var sleep = interval - (int)(sw.ElapsedMilliseconds % interval);
            if (sleep > 0 && sleep < interval) Thread.Sleep(sleep);
            if (frames % (int)fps * 10 == 0)
                Console.WriteLine($"  test pattern: {frames} frames, {frames / sw.Elapsed.TotalSeconds:F1} fps");
        }
        proc.WaitForExit(2000);
    }

    private static bool ReadExact(Stream s, byte[] buf, CancellationToken ct) => ReadExact(s, buf, buf.Length, ct);

    private static bool ReadExact(Stream s, byte[] buf, int count, CancellationToken ct)
    {
        int off = 0;
        while (off < count)
        {
            ct.ThrowIfCancellationRequested();
            int n = s.Read(buf, off, count - off);
            if (n <= 0) return false;
            off += n;
        }
        return true;
    }

    private static string? GetFlag(string[] args, string name)
    {
        int i = Array.IndexOf(args, name);
        return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
    }

    private static string ResolveFfmpeg(string? @override)
    {
        if (@override is not null) return @override;
        string[] candidates =
        [
            Path.Combine(AppContext.BaseDirectory, "ffmpeg", "bin", "ffmpeg.exe"),
            Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", "..", "..", "tools", "ffmpeg", "bin", "ffmpeg.exe")),
            @"A:\game\steam\steamapps\common\OBS Studio\bin\64bit\ffmpeg.exe",
        ];
        foreach (var c in candidates)
            if (File.Exists(c)) return c;
        var onPath = Environment.GetEnvironmentVariable("PATH")?
            .Split(';', StringSplitOptions.RemoveEmptyEntries)
            .Select(p => Path.Combine(p, "ffmpeg.exe"))
            .FirstOrDefault(File.Exists);
        return onPath ?? throw new FileNotFoundException("ffmpeg.exe not found; pass --ffmpeg <path>");
    }

    private static string GetLocalIp()
    {
        using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, 0);
        socket.Connect("8.8.8.8", 65530);
        return ((IPEndPoint)socket.LocalEndPoint!).Address.ToString();
    }
}
