# SpeedMeter.ps1 — v2 C# speed core (shared byte cap / warmup accounting / cancellable)
# C# block is ASCII-only on purpose: PowerShell 5.1 Add-Type reads here-strings
# with the ANSI code page and non-ASCII literals break the C# compiler.

$script:SpeedMeterSource = @"
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Cache;
using System.Threading;
using System.Threading.Tasks;

public sealed class SpeedMeterResult
{
    public double AverageMbps { get; set; }
    public double PeakMbps { get; set; }
    public long TotalBytes { get; set; }
    public long MeasuredBytes { get; set; }
    public bool Success { get; set; }
    public string ErrorMessage { get; set; }
    public string StoppedReason { get; set; }
    public double WallSeconds { get; set; }
    public string Source { get; set; }
}

public static class ClashSpeedMeter
{
    // HttpWebRequest based core. System.Net.Http is deliberately avoided: on hosts where
    // the assembly is not preloaded the compiled handler silently ignores UseProxy and
    // returns empty bodies, which used to make every proxy-side test read 0 bytes.
    public static SpeedMeterResult Run(string proxyUrl, string[] urls, int warmupSeconds, int measureSeconds, int streams, long totalByteCap, CancellationToken token)
    {
        try
        {
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
            ServicePointManager.Expect100Continue = false;
            if (ServicePointManager.DefaultConnectionLimit < 32) ServicePointManager.DefaultConnectionLimit = 32;
        }
        catch { }

        bool useProxy = false;
        IWebProxy proxy = null;
        if (!String.IsNullOrWhiteSpace(proxyUrl))
        {
            try
            {
                proxy = new WebProxy(new Uri(proxyUrl.Trim()));
                useProxy = true;
            }
            catch { useProxy = false; proxy = null; }
        }

        string lastError = "no source";
        int warm = Math.Max(0, warmupSeconds);
        int measure = Math.Max(1, measureSeconds);
        int totalSeconds = warm + measure;
        long cap = totalByteCap > 0 ? totalByteCap : Int64.MaxValue;

        if (urls == null || urls.Length == 0)
        {
            return Fail("no_url");
        }

        for (int u = 0; u < urls.Length; u++)
        {
            string url = urls[u];
            if (token.IsCancellationRequested) return Cancelled();

            Stopwatch watch = Stopwatch.StartNew();
            long totalBytes = 0;
            long measuredBytes = 0;
            int capHit = 0;
            double peak = 0;
            double lastBytes = 0;
            double lastSeconds = 0;
            ConcurrentQueue<string> errors = new ConcurrentQueue<string>();
            ConcurrentBag<HttpWebRequest> live = new ConcurrentBag<HttpWebRequest>();

            CancellationTokenRegistration reg = token.Register(() =>
            {
                HttpWebRequest r;
                while (live.TryTake(out r)) { try { r.Abort(); } catch { } }
            });

            int n = Math.Max(1, streams);
            Task[] workers = new Task[n];
            for (int i = 0; i < n; i++)
            {
                workers[i] = Task.Run(() =>
                {
                    byte[] buffer = new byte[65536];
                    while (watch.Elapsed.TotalSeconds < totalSeconds && !token.IsCancellationRequested && Interlocked.CompareExchange(ref capHit, 0, 0) == 0)
                    {
                        HttpWebRequest req = null;
                        bool early = false;
                        try
                        {
                            req = (HttpWebRequest)WebRequest.Create(url);
                            req.Method = "GET";
                            req.UserAgent = "ClashSpeedTest-v2";
                            req.CachePolicy = new RequestCachePolicy(RequestCacheLevel.NoCacheNoStore);
                            req.AutomaticDecompression = DecompressionMethods.None;
                            req.Timeout = 15000;
                            req.ReadWriteTimeout = 8000;
                            req.KeepAlive = true;
                            req.Proxy = useProxy ? proxy : null;
                            live.Add(req);

                            using (WebResponse resp = req.GetResponse())
                            using (Stream stream = resp.GetResponseStream())
                            {
                                // capHit is shared across streams: once any stream hits the
                                // cap every stream must stop, otherwise the other streams
                                // keep downloading and the byte budget silently blows up.
                                while (watch.Elapsed.TotalSeconds < totalSeconds && !token.IsCancellationRequested
                                       && Interlocked.CompareExchange(ref capHit, 0, 0) == 0)
                                {
                                    int read = stream.Read(buffer, 0, buffer.Length);
                                    if (read <= 0) break;
                                    long now = Interlocked.Add(ref totalBytes, read);
                                    if (now >= cap)
                                    {
                                        Interlocked.Exchange(ref capHit, 1);
                                        early = true;
                                        break;
                                    }
                                    if (watch.Elapsed.TotalSeconds >= warm)
                                        Interlocked.Add(ref measuredBytes, read);
                                }
                                if (Interlocked.CompareExchange(ref capHit, 0, 0) == 1) early = true;
                            }
                            if (!early && watch.Elapsed.TotalSeconds >= totalSeconds) early = true;
                        }
                        catch (Exception ex)
                        {
                            if (token.IsCancellationRequested) break;
                            errors.Enqueue(Short(ex));
                            break;
                        }
                        finally
                        {
                            if (req != null && early) { try { req.Abort(); } catch { } }
                        }
                    }
                });
            }

            while (watch.Elapsed.TotalSeconds < totalSeconds && !token.IsCancellationRequested && Interlocked.CompareExchange(ref capHit, 0, 0) == 0)
            {
                Thread.Sleep(100);
                long nowBytes = Interlocked.Read(ref measuredBytes);
                double delta = nowBytes - lastBytes;
                lastBytes = nowBytes;
                double s = watch.Elapsed.TotalSeconds;
                double interval = Math.Max(0.05, s - lastSeconds);
                lastSeconds = s;
                double instant = delta * 8.0 / interval / 1000000.0;
                if (instant > peak) peak = instant;
            }
            try { Task.WaitAll(workers, 4000); } catch { }
            try { reg.Dispose(); } catch { }

            watch.Stop();
            if (token.IsCancellationRequested) return Cancelled();

            long finalTotal = Interlocked.Read(ref totalBytes);
            long finalMeasured = Interlocked.Read(ref measuredBytes);
            if (finalMeasured < 65536)
            {
                string e;
                lastError = errors.TryPeek(out e) ? e : (finalTotal > 0 ? "payload_too_small" : "no_bytes");
                continue;
            }

            double measuredSeconds = Math.Max(0.25, Math.Min(measure, watch.Elapsed.TotalSeconds - warm));
            SpeedMeterResult good = new SpeedMeterResult();
            good.AverageMbps = finalMeasured * 8.0 / measuredSeconds / 1000000.0;
            good.PeakMbps = peak;
            good.TotalBytes = finalTotal;
            good.MeasuredBytes = finalMeasured;
            good.Success = true;
            good.StoppedReason = Interlocked.CompareExchange(ref capHit, 0, 0) == 1 ? "byte_cap" : "completed";
            good.WallSeconds = watch.Elapsed.TotalSeconds;
            good.Source = url;
            good.ErrorMessage = "";
            return good;
        }

        SpeedMeterResult bad = Fail(lastError);
        return bad;
    }

    private static string Short(Exception ex)
    {
        Exception b = ex.GetBaseException();
        string m = b.Message;
        if (String.IsNullOrEmpty(m)) m = b.GetType().Name;
        if (m.Length > 120) m = m.Substring(0, 120);
        return m;
    }

    private static SpeedMeterResult Fail(string msg)
    {
        SpeedMeterResult r = new SpeedMeterResult();
        r.Success = false;
        r.AverageMbps = 0;
        r.PeakMbps = 0;
        r.TotalBytes = 0;
        r.MeasuredBytes = 0;
        r.StoppedReason = "source_error";
        r.ErrorMessage = msg;
        r.WallSeconds = 0;
        r.Source = "";
        return r;
    }

    private static SpeedMeterResult Cancelled()
    {
        SpeedMeterResult r = new SpeedMeterResult();
        r.Success = false;
        r.AverageMbps = 0;
        r.PeakMbps = 0;
        r.TotalBytes = 0;
        r.MeasuredBytes = 0;
        r.StoppedReason = "cancelled";
        r.ErrorMessage = "cancelled_by_user";
        r.WallSeconds = 0;
        r.Source = "";
        return r;
    }

    public static bool TestProxyConnectivity(string proxyUrl, CancellationToken token)
    {
        try
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create("http://www.gstatic.com/generate_204");
            req.Method = "GET";
            req.Timeout = 5000;
            req.ReadWriteTimeout = 5000;
            req.AllowAutoRedirect = false;
            if (!String.IsNullOrWhiteSpace(proxyUrl)) req.Proxy = new WebProxy(new Uri(proxyUrl.Trim()));
            using (WebResponse resp = req.GetResponse())
            {
                return true;
            }
        }
        catch { return false; }
    }
}

"@

function Import-SpeedMeter {
    if ("ClashSpeedMeter" -as [type]) { return $true }
    try {
        # The core is built on HttpWebRequest only. Do not add a System.Net.Http
        # reference: on hosts where that assembly is not preloaded the compiled
        # HttpClientHandler silently ignores the proxy setting and returns empty
        # bodies, so every proxy-side measurement would read 0 bytes.
        Add-Type -TypeDefinition $script:SpeedMeterSource -Language CSharp -ErrorAction Stop
        return $true
    } catch {
        Write-Warning ("SpeedMeter load failed: " + $_.Exception.Message)
        return $false
    }
}

function Invoke-SpeedMeter {
    param([string]$ProxyUrl, [string[]]$Urls, [int]$WarmupSeconds = 0, [int]$MeasureSeconds = 1,
          [int]$Streams = 1, [long]$ByteCap = 1048576L, $Token)
    if (-not (Import-SpeedMeter)) { return $null }
    if ($null -eq $Token) { $Token = [System.Threading.CancellationToken]::None }
    return [ClashSpeedMeter]::Run($ProxyUrl, $Urls, $WarmupSeconds, $MeasureSeconds, $Streams, $ByteCap, $Token)
}
