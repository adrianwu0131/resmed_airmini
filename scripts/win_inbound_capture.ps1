<#
.SYNOPSIS
    Zero-touch Windows SPP Server capture for ResMed AirMini (INBOUND_CONNECTION).
.DESCRIPTION
    Listens on the Windows incoming Bluetooth Serial Port (UUID 00001101, e.g. COM4)
    so the AirMini can dial in automatically when therapy starts or ends — no button
    press, no outbound polling, and no Python/GCC/libairmini.so required.

    Once AirMini dials in, this script performs key-only RequestSession +
    CheckSessionIntegrity (no PIN, no key rotation), captures GetVersion / GetDateTime /
    MachineMetrics / Settings / GetLoggedData (4 core signals), and automatically records
    true 100 Hz StartStream while FGState == "Therapy" with a 45 s lightweight keepalive.

.EXAMPLE
    # Auto-detect incoming Bluetooth COM port, daemon mode (loops across nights)
    .\scripts\win_inbound_capture.ps1 -KeyFile pull\master_pair_key.json -OutDir pull

.EXAMPLE
    # Explicit COM port, single session then exit
    .\scripts\win_inbound_capture.ps1 -ComPort COM4 -KeyFile pull\master_pair_key.json -OutDir pull -Once
#>
param(
    [string]$ComPort = $(if ($env:AIRMINI_COMPORT) { $env:AIRMINI_COMPORT } else { "" }),
    [string]$KeyFile = $(if ($env:AIRMINI_KEYFILE) { $env:AIRMINI_KEYFILE } else { "pull\master_pair_key.json" }),
    [string]$OutDir = $(if ($env:AIRMINI_OUTDIR) { $env:AIRMINI_OUTDIR } else { "pull" }),
    [string]$FromTime = "2008-01-01T00:00:00.000Z",
    [int]$KeepAliveSeconds = $(if ($env:AIRMINI_KEEPALIVE) { [int]$env:AIRMINI_KEEPALIVE } else { 45 }),
    [int]$SampleMs = 10,
    [int]$ReportMs = 0,
    [int]$IdleDisconnectSeconds = 150,
    [switch]$AlwaysStream,
    [switch]$NoStream,
    [switch]$Once,
    [switch]$SelfTestOnly
)

if ($ReportMs -le 0) { $ReportMs = $SampleMs * 5 }

$code = @"
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Ports;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class AirMiniInboundWin {
    public const ushort VCID_PLAIN_TX = 0x0393;
    public const ushort VCID_PLAIN_RX = 0x0392;
    public const ushort VCID_ENC_TX   = 0x0397;
    public const ushort VCID_ENC_RX   = 0x0396;
    public const int MAX_PAYLOAD      = 3172;

    private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
    private static readonly uint[] CrcTable = BuildCrcTable();

    private static uint[] BuildCrcTable() {
        uint[] t = new uint[256];
        for (uint n = 0; n < 256; n++) {
            uint c = n;
            for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            t[n] = c;
        }
        return t;
    }

    public static uint Crc32(byte[] d, int off, int len) {
        uint c = 0xFFFFFFFFu;
        for (int i = 0; i < len; i++) c = (c >> 8) ^ CrcTable[(c ^ d[off + i]) & 0xFF];
        return c ^ 0xFFFFFFFFu;
    }

    static string HexEnc(byte[] b) {
        var sb = new StringBuilder(b.Length * 2);
        foreach (byte x in b) sb.Append(x.ToString("X2"));
        return sb.ToString();
    }

    static byte[] HexDec(string h) {
        h = h.Trim();
        byte[] b = new byte[h.Length / 2];
        for (int i = 0; i < b.Length; i++) b[i] = Convert.ToByte(h.Substring(i * 2, 2), 16);
        return b;
    }

    static byte[] Sha256(params byte[][] parts) {
        using (var sha = SHA256.Create())
        using (var ms = new MemoryStream()) {
            foreach (var p in parts) ms.Write(p, 0, p.Length);
            return sha.ComputeHash(ms.ToArray());
        }
    }

    static byte[] HmacSha256(byte[] k, byte[] m) {
        using (var hm = new HMACSHA256(k)) return hm.ComputeHash(m);
    }

    static byte[] RandBytes(int n) {
        byte[] b = new byte[n];
        using (var r = RandomNumberGenerator.Create()) r.GetBytes(b);
        return b;
    }

    static byte[] AesCbc(bool enc, byte[] k, byte[] iv, byte[] inp) {
        using (var a = Aes.Create()) {
            a.KeySize = 256;
            a.Mode = CipherMode.CBC;
            a.Padding = PaddingMode.None;
            a.Key = k;
            a.IV = iv;
            using (var x = enc ? a.CreateEncryptor() : a.CreateDecryptor()) {
                return x.TransformFinalBlock(inp, 0, inp.Length);
            }
        }
    }

    public static byte[] EncodeFrame(ushort vcid, byte[] pl) {
        if (pl.Length > MAX_PAYLOAD) throw new Exception("payload exceeds MAX_PAYLOAD");
        byte[] f = new byte[16 + pl.Length];
        f[0] = 0xBE; f[1] = 0xBA; f[2] = 0xFE; f[3] = 0xCA;
        f[4] = (byte)(vcid & 0xFF); f[5] = (byte)(vcid >> 8);
        f[6] = (byte)(pl.Length & 0xFF); f[7] = (byte)(pl.Length >> 8);
        uint dc = Crc32(pl, 0, pl.Length);
        f[8] = (byte)dc; f[9] = (byte)(dc >> 8); f[10] = (byte)(dc >> 16); f[11] = (byte)(dc >> 24);
        uint hc = Crc32(f, 4, 8);
        f[12] = (byte)hc; f[13] = (byte)(hc >> 8); f[14] = (byte)(hc >> 16); f[15] = (byte)(hc >> 24);
        Buffer.BlockCopy(pl, 0, f, 16, pl.Length);
        return f;
    }

    public class Frame { public ushort Vcid; public byte[] Payload; }

    public class Deframer {
        private List<byte> buf = new List<byte>();
        public List<Frame> Push(byte[] d, int n) {
            for (int i = 0; i < n; i++) buf.Add(d[i]);
            var res = new List<Frame>();
            byte[] a = buf.ToArray();
            int off = 0;
            while (true) {
                while (off + 4 <= a.Length && !(a[off] == 0xBE && a[off+1] == 0xBA && a[off+2] == 0xFE && a[off+3] == 0xCA)) off++;
                if (off + 16 > a.Length) break;
                ushort vcid = (ushort)(a[off+4] | (a[off+5] << 8));
                ushort plen = (ushort)(a[off+6] | (a[off+7] << 8));
                uint dc = (uint)(a[off+8] | (a[off+9] << 8) | (a[off+10] << 16) | (a[off+11] << 24));
                uint hc = (uint)(a[off+12] | (a[off+13] << 8) | (a[off+14] << 16) | (a[off+15] << 24));
                if (Crc32(a, off + 4, 8) != hc || plen > MAX_PAYLOAD) { off++; continue; }
                int tot = 16 + plen;
                if (off + tot > a.Length) break;
                if (Crc32(a, off + 16, plen) == dc) {
                    byte[] pl = new byte[plen];
                    Buffer.BlockCopy(a, off + 16, pl, 0, plen);
                    res.Add(new Frame { Vcid = vcid, Payload = pl });
                }
                off += tot;
            }
            if (off > 0) buf.RemoveRange(0, off);
            return res;
        }
    }

    static string ExtractJson(byte[] b) {
        string s = Encoding.UTF8.GetString(b);
        int st = s.IndexOf('{');
        if (st < 0) return null;
        int d = 0; bool ins = false, esc = false;
        for (int i = st; i < s.Length; i++) {
            char c = s[i];
            if (ins) { if (esc) esc = false; else if (c == '\\') esc = true; else if (c == '"') ins = false; }
            else if (c == '"') ins = true;
            else if (c == '{') d++;
            else if (c == '}') { if (--d == 0) return s.Substring(st, i - st + 1); }
        }
        return null;
    }

    static string JsonStr(string j, string k) {
        var m = Regex.Match(j, "\"" + Regex.Escape(k) + "\"\\s*:\\s*\"([^\"]+)\"");
        return m.Success ? m.Groups[1].Value : null;
    }

    static byte[] PlainRpc(int id, string m, string p) {
        string j = p != null
            ? string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\",\"params\":{2}}}", id, m, p)
            : string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\"}}", id, m);
        return EncodeFrame(VCID_PLAIN_TX, Encoding.UTF8.GetBytes(j));
    }

    static byte[] EncRpc(byte[] sk, int id, string m, string p) {
        string j = p != null
            ? string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\",\"params\":{2}}}", id, m, p)
            : string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\"}}", id, m);
        byte[] jb = Encoding.UTF8.GetBytes(j);
        int jl = jb.Length;
        int pad = (2 + jl + 15) & ~15;
        if (pad == 0) pad = 16;
        byte[] pt = new byte[pad];
        pt[0] = (byte)(jl & 0xFF);
        pt[1] = (byte)(jl >> 8);
        Buffer.BlockCopy(jb, 0, pt, 2, jl);
        byte[] iv = RandBytes(16);
        byte[] ct = AesCbc(true, sk, iv, pt);
        byte[] pl = new byte[16 + ct.Length];
        Buffer.BlockCopy(iv, 0, pl, 0, 16);
        Buffer.BlockCopy(ct, 0, pl, 16, ct.Length);
        return EncodeFrame(VCID_ENC_TX, pl);
    }

    static string DecodeFrame(byte[] sk, Frame f) {
        if (f.Vcid != VCID_ENC_RX) return ExtractJson(f.Payload);
        if (f.Payload.Length < 32 || (f.Payload.Length - 16) % 16 != 0) return null;
        byte[] iv = new byte[16];
        byte[] ct = new byte[f.Payload.Length - 16];
        Buffer.BlockCopy(f.Payload, 0, iv, 0, 16);
        Buffer.BlockCopy(f.Payload, 16, ct, 0, ct.Length);
        return ExtractJson(AesCbc(false, sk, iv, ct));
    }

    static long UnixMs() {
        return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
    }

    static void Log(string m) {
        Console.WriteLine(string.Format("[{0:HH:mm:ss}] {1}", DateTime.Now, m));
        Console.Out.Flush();
    }

    public static void RunSelfTest() {
        byte[] t = Encoding.ASCII.GetBytes("123456789");
        if (Crc32(t, 0, t.Length) != 0xCBF43926u) throw new Exception("CRC32 mismatch");
        byte[] sk = RandBytes(32);
        byte[] fr = EncRpc(sk, 7, "GetDateTime", null);
        var df = new Deframer();
        var f = df.Push(fr, fr.Length)[0];
        f.Vcid = VCID_ENC_RX;
        string dec = DecodeFrame(sk, f);
        if (dec != "{\"id\":7,\"jsonrpc\":\"2.0\",\"method\":\"GetDateTime\"}")
            throw new Exception("AES RPC roundtrip failed: " + dec);
        Console.WriteLine("SELFTEST PASS (win_inbound_capture)");
    }

    static string NextMsg(SerialPort sp, Deframer df, Queue<string> q, byte[] sk, int timeoutMs) {
        if (q.Count > 0) return q.Dequeue();
        var sw = System.Diagnostics.Stopwatch.StartNew();
        byte[] rb = new byte[8192];
        while (sw.ElapsedMilliseconds < timeoutMs) {
            int avail = sp.BytesToRead;
            if (avail > 0) {
                int n = sp.Read(rb, 0, Math.Min(rb.Length, avail));
                foreach (var f in df.Push(rb, n)) {
                    string j = sk != null ? DecodeFrame(sk, f) : ExtractJson(f.Payload);
                    if (!string.IsNullOrEmpty(j)) q.Enqueue(j);
                }
                if (q.Count > 0) return q.Dequeue();
            } else {
                Thread.Sleep(40);
            }
        }
        return null;
    }

    static void HandleAsync(string j, StreamWriter logSw, StreamWriter strSw,
                            ref int lgCount, ref int stCount, ref int hbCount) {
        if (j.Contains("\"LoggedData\"")) {
            if (logSw != null) {
                logSw.WriteLine(j);
                lgCount++;
                if (lgCount % 100 == 0) { logSw.Flush(); Log("  LoggedData " + lgCount + " records"); }
            }
        } else if (j.Contains("\"StreamData\"")) {
            if (strSw != null) {
                strSw.WriteLine("{\"recv\":" + UnixMs() + ",\"method\":\"StreamData\",\"data\":" + j + "}");
                stCount++;
                if (stCount % 200 == 0) { strSw.Flush(); Log("  StreamData " + stCount + " records"); }
            }
        } else if (j.Contains("HeartBeat") || j.Contains("Heartbeat")) {
            hbCount++;
        }
    }

    static string WaitId(SerialPort sp, Deframer df, Queue<string> q, byte[] sk, int id, int timeoutMs,
                         StreamWriter logSw, StreamWriter strSw,
                         ref int lgCount, ref int stCount, ref int hbCount) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs) {
            string j = NextMsg(sp, df, q, sk, 500);
            if (j == null) continue;
            if (Regex.IsMatch(j, "\"id\"\\s*:\\s*" + id + "\\b")) return j;
            HandleAsync(j, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
        }
        return null;
    }

    static void SendStartStream(SerialPort sp, byte[] sk, int id, int sampleMs, int reportMs) {
        string p = string.Format(
            "{{\"dataIds\":[\"MaskPressure-100hz\",\"InspiratoryPressure-50hz\",\"Leak-TwoSecond\"],\"sampleIntervalMs\":{0},\"reportIntervalMs\":{1}}}",
            sampleMs, reportMs);
        byte[] pkt = EncRpc(sk, id, "StartStream", p);
        sp.Write(pkt, 0, pkt.Length);
        Log("TX StartStream id=" + id + " (" + sampleMs + "ms/" + reportMs + "ms)");
    }

    static void SendLoggedData(SerialPort sp, byte[] sk, int id, string fromTime) {
        string p =
            "[{\"dataId\":\"TherapyOneMinutePeriodic-Leak\",\"fromTime\":\"" + fromTime + "\"}," +
            "{\"dataId\":\"TherapyOneMinutePeriodic-InspiratoryPressure\",\"fromTime\":\"" + fromTime + "\"}," +
            "{\"dataId\":\"TherapyEvents-RespiratoryEvent\",\"fromTime\":\"" + fromTime + "\"}," +
            "{\"dataId\":\"UsageEvents-TherapyStatusEvent\",\"fromTime\":\"" + fromTime + "\"}]";
        byte[] pkt = EncRpc(sk, id, "GetLoggedData", p);
        sp.Write(pkt, 0, pkt.Length);
        Log("TX GetLoggedData id=" + id + " (4 core signals from " + fromTime + ")");
    }

    public static void RunDaemon(string comPort, string mpkHex, string outDir, string fromTime,
                                 int keepAliveSec, int sampleMs, int reportMs, int idleDiscSec,
                                 bool alwaysStream, bool noStream, bool once) {
        byte[] mpk = HexDec(mpkHex);
        Directory.CreateDirectory(outDir);
        string logPath = Path.Combine(outDir, "logged_data.jsonl");
        string strPath = Path.Combine(outDir, "stream_data.jsonl");

        Log("Starting AirMini Windows Inbound SPP Capture on " + comPort + " (out=" + outDir + ")");
        Log("Keepalive=" + keepAliveSec + "s, Stream=" + (noStream ? "off" : (sampleMs + "ms/" + reportMs + "ms")) + ", Once=" + once);

        int sessionNum = 0;
        while (true) {
            using (var sp = new SerialPort(comPort, 115200)) {
                sp.ReadTimeout = 500;
                sp.WriteTimeout = 3000;
                sp.Open();
                var df = new Deframer();
                var q = new Queue<string>();
                Log("Listening on " + comPort + " — waiting for AirMini INBOUND_CONNECTION (no button press needed)...");

                // Wait for inbound HeartBeat/frame (also probe once on startup in case already connected)
                string r1 = null;
                bool triedInitial = false;
                while (r1 == null) {
                    string pre = NextMsg(sp, df, q, null, triedInitial ? 5000 : 1500);
                    if (pre != null || !triedInitial) {
                        triedInitial = true;
                        if (pre != null) Log("Inbound activity detected: " + (pre.Length > 100 ? pre.Substring(0, 100) : pre));
                        try {
                            byte[] p1 = PlainRpc(2, "RequestSession", null);
                            sp.Write(p1, 0, p1.Length);
                            int z1 = 0, z2 = 0, z3 = 0;
                            r1 = WaitId(sp, df, q, null, 2, 6000, null, null, ref z1, ref z2, ref z3);
                        } catch (Exception ex) {
                            Log("Handshake probe note: " + ex.Message);
                        }
                    }
                }

                if (r1.Contains("\"error\"")) {
                    Log("RequestSession error: " + r1);
                    Thread.Sleep(5000);
                    continue;
                }

                byte[] resp = HmacSha256(mpk, HexDec(JsonStr(r1, "challenge")));
                string nonce = JsonStr(r1, "nonce");
                byte[] p2 = PlainRpc(3, "CheckSessionIntegrity", "{\"response\":\"" + HexEnc(resp) + "\"}");
                sp.Write(p2, 0, p2.Length);
                int d1 = 0, d2 = 0, d3 = 0;
                string r2 = WaitId(sp, df, q, null, 3, 10000, null, null, ref d1, ref d2, ref d3);
                if (r2 == null || !r2.Contains("\"confirmation\":true")) {
                    Log("CheckSessionIntegrity failed (check masterPairKey sync!): " + (r2 ?? "TIMEOUT"));
                    Thread.Sleep(5000);
                    continue;
                }

                sessionNum++;
                byte[] sk = Sha256(mpk, HexDec(nonce));
                Log("=== Session #" + sessionNum + " OPEN via INBOUND " + comPort + " ===");

                int lgCount = 0, stCount = 0, hbCount = 0, kaCount = 0;
                int nextId = 10;
                string fgState = "Unknown";

                using (var logSw = new StreamWriter(logPath, true, Utf8NoBom))
                using (var strSw = new StreamWriter(strPath, true, Utf8NoBom)) {
                    // 1. Metadata RPCs
                    int cid = nextId++;
                    byte[] pkt = EncRpc(sk, cid, "GetVersion", null);
                    sp.Write(pkt, 0, pkt.Length);
                    string rep = WaitId(sp, df, q, sk, cid, 12000, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                    if (rep != null) { File.WriteAllText(Path.Combine(outDir, "version.json"), rep + "\n", Utf8NoBom); Log("[ok] version.json"); }

                    cid = nextId++;
                    string hostUtc = DateTime.UtcNow.ToString("o");
                    pkt = EncRpc(sk, cid, "GetDateTime", null);
                    sp.Write(pkt, 0, pkt.Length);
                    rep = WaitId(sp, df, q, sk, cid, 12000, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                    if (rep != null) {
                        File.WriteAllText(Path.Combine(outDir, "datetime.json"),
                            "{\"hostUtc\":\"" + hostUtc + "\",\"deviceResponse\":" + rep + "}\n", Utf8NoBom);
                        Log("[ok] datetime.json (" + JsonStr(rep, "dateTime") + ")");
                    }

                    cid = nextId++;
                    pkt = EncRpc(sk, cid, "Get", "[\"MachineMetrics\"]");
                    sp.Write(pkt, 0, pkt.Length);
                    rep = WaitId(sp, df, q, sk, cid, 12000, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                    if (rep != null) { File.WriteAllText(Path.Combine(outDir, "metrics.json"), rep + "\n", Utf8NoBom); Log("[ok] metrics.json"); }

                    cid = nextId++;
                    pkt = EncRpc(sk, cid, "Get", "[\"FGState\",\"ActiveTherapyProfile\",\"FeatureProfiles\",\"TherapyProfiles\"]");
                    sp.Write(pkt, 0, pkt.Length);
                    rep = WaitId(sp, df, q, sk, cid, 12000, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                    if (rep != null) {
                        File.WriteAllText(Path.Combine(outDir, "settings.json"), rep + "\n", Utf8NoBom);
                        fgState = JsonStr(rep, "FGState") ?? "Unknown";
                        Log("[ok] settings.json (FGState=" + fgState + ")");
                    }

                    // 2. Pull GetLoggedData (4 core signals)
                    int lgId = nextId++;
                    SendLoggedData(sp, sk, lgId, fromTime);
                    rep = WaitId(sp, df, q, sk, lgId, 20000, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                    Log("[rx:GetLoggedData] " + (rep ?? "TIMEOUT"));

                    // 3. Start 100 Hz stream if Therapy (or -AlwaysStream) and not -NoStream
                    bool wantStream = !noStream && (alwaysStream || fgState == "Therapy");
                    int streamResends = 0;
                    int lastCheckedSt = 0;
                    var streamCheckSw = System.Diagnostics.Stopwatch.StartNew();
                    if (wantStream) {
                        SendStartStream(sp, sk, nextId++, sampleMs, reportMs);
                        streamCheckSw.Restart();
                    }

                    // 4. Main receive + 45 s lightweight keepalive loop
                    var lastRxSw = System.Diagnostics.Stopwatch.StartNew();
                    var kaSw = System.Diagnostics.Stopwatch.StartNew();
                    while (true) {
                        string j = NextMsg(sp, df, q, sk, 1000);
                        if (j != null) {
                            lastRxSw.Restart();
                            if (j.Contains("\"LoggedData\"") || j.Contains("\"StreamData\"") || j.Contains("HeartBeat") || j.Contains("Heartbeat")) {
                                HandleAsync(j, logSw, strSw, ref lgCount, ref stCount, ref hbCount);
                            } else {
                                string newFg = JsonStr(j, "FGState");
                                if (newFg != null && newFg != fgState) {
                                    Log("FGState changed: " + fgState + " -> " + newFg);
                                    string prevFg = fgState;
                                    fgState = newFg;
                                    if (newFg == "Therapy" && !noStream && !wantStream) {
                                        wantStream = true;
                                        streamResends = 0;
                                        lastCheckedSt = stCount;
                                        SendStartStream(sp, sk, nextId++, sampleMs, reportMs);
                                        streamCheckSw.Restart();
                                    } else if (prevFg == "Therapy" && newFg == "Standby") {
                                        wantStream = false;
                                        Log("Therapy ended — pulling incremental GetLoggedData...");
                                        SendLoggedData(sp, sk, nextId++, fromTime);
                                    }
                                }
                            }
                        }

                        // Trickle / residual TTL guard: 25 s with no stream growth -> resend StartStream (<=3)
                        if (wantStream && streamCheckSw.Elapsed.TotalSeconds >= 25) {
                            if (stCount == lastCheckedSt && streamResends < 3) {
                                streamResends++;
                                Log("No StreamData growth in 25s -> resending StartStream (" + streamResends + "/3)");
                                try { SendStartStream(sp, sk, nextId++, sampleMs, reportMs); } catch {}
                            } else if (stCount > lastCheckedSt) {
                                streamResends = 0;
                            }
                            lastCheckedSt = stCount;
                            streamCheckSw.Restart();
                        }

                        // Lightweight keepalive every KeepAliveSeconds
                        if (kaSw.Elapsed.TotalSeconds >= keepAliveSec) {
                            kaSw.Restart();
                            kaCount++;
                            try {
                                byte[] kpkt = EncRpc(sk, nextId++, "Get", "[\"FGState\"]");
                                sp.Write(kpkt, 0, kpkt.Length);
                                logSw.Flush();
                                strSw.Flush();
                            } catch (Exception ex) {
                                Log("Keepalive TX error (device disconnected): " + ex.Message);
                                break;
                            }
                        }

                        if (lastRxSw.Elapsed.TotalSeconds >= idleDiscSec) {
                            Log("Idle " + idleDiscSec + "s with no frames -> session ended.");
                            break;
                        }
                    }

                    logSw.Flush();
                    strSw.Flush();
                    Log(string.Format("=== Session #{0} DONE: LoggedData={1}, StreamData={2}, HeartBeat={3}, KeepAlive={4} ===",
                        sessionNum, lgCount, stCount, hbCount, kaCount));
                }
            }

            if (once) break;
            Thread.Sleep(2000);
        }
    }
}
"@

Add-Type -TypeDefinition $code -Language CSharp

if ($SelfTestOnly) {
    [AirMiniInboundWin]::RunSelfTest()
    exit 0
}

if (-not $ComPort) {
    $dev = Get-PnpDevice -Class Ports -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -match '00001101-0000-1000-8000-00805F9B34FB.*LOCALMFG' -and $_.FriendlyName -match '\((COM\d+)\)'
    } | Select-Object -First 1
    if ($dev -and $dev.FriendlyName -match '\((COM\d+)\)') {
        $ComPort = $Matches[1]
        Write-Host "[auto] Detected incoming Bluetooth SPP port: $ComPort"
    } else {
        Write-Error "Could not auto-detect incoming Bluetooth SPP COM port. Pass -ComPort COMx explicitly."
        exit 1
    }
}

if (-not (Test-Path $KeyFile)) {
    Write-Error "KeyFile not found: $KeyFile (pair once with win_pull.ps1 -Passkey <PIN> first)."
    exit 1
}

$rawKey = (Get-Content $KeyFile -Raw).Trim()
if ($rawKey.StartsWith("{")) {
    $mpkHex = ($rawKey | ConvertFrom-Json).masterPairKey
} else {
    $mpkHex = $rawKey
}
if (-not $mpkHex -or $mpkHex.Length -ne 64) {
    Write-Error "Invalid masterPairKey length in $KeyFile (expected 64 hex chars)."
    exit 1
}

[AirMiniInboundWin]::RunDaemon(
    $ComPort, $mpkHex, $OutDir, $FromTime,
    $KeepAliveSeconds, $SampleMs, $ReportMs, $IdleDisconnectSeconds,
    [bool]$AlwaysStream, [bool]$NoStream, [bool]$Once
)
