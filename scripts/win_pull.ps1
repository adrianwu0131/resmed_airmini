<#
.SYNOPSIS
    Windows native outbound RFCOMM ch5 pairing & history pull for ResMed AirMini.
.DESCRIPTION
    Connects directly over Windows Winsock2 AF_BTH RFCOMM channel 5 (no Python, no GCC,
    no libairmini.so required). Use this for:
      1) First-time SRP-6a pairing (-Passkey <PIN>) to save master_pair_key.json
      2) On-demand manual history pulls (-KeyFile pull\master_pair_key.json) after waking
         AirMini with a short Bluetooth button press (stays awake ~5-10 min on Windows).

    For hands-free zero-button-press overnight capture, use scripts\win_inbound_capture.ps1.

.EXAMPLE
    # First-time pair (auto-detects paired ResMed Bluetooth device)
    .\scripts\win_pull.ps1 -Passkey <PIN> -SaveKeyFile pull\master_pair_key.json -PullDir pull

.EXAMPLE
    # Key-only reconnect and pull full GetLoggedData history (no key rotation)
    .\scripts\win_pull.ps1 -KeyFile pull\master_pair_key.json -PullDir pull
#>
param(
    [string]$Mac = $(if ($env:AIRMINI_ADDR) { $env:AIRMINI_ADDR } else { "" }),
    [int]$Channel = $(if ($env:AIRMINI_CHANNEL) { [int]$env:AIRMINI_CHANNEL } else { 5 }),
    [string]$Passkey = $(if ($env:AIRMINI_PIN) { $env:AIRMINI_PIN } else { "" }),
    [string]$KeyFile = $(if ($env:AIRMINI_KEYFILE) { $env:AIRMINI_KEYFILE } else { "" }),
    [string]$SaveKeyFile = "pull\master_pair_key.json",
    [string]$PullDir = $(if ($env:AIRMINI_OUTDIR) { $env:AIRMINI_OUTDIR } else { "pull" }),
    [string]$FromTime = "2008-01-01T00:00:00.000Z",
    [int]$IdleSeconds = 12,
    [int]$MaxTries = 12,
    [switch]$MetadataOnly,
    [switch]$SelfTestOnly
)

$code = @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

public static class AirMiniWinPull {
    public const int AF_BTH = 32, SOCK_STREAM = 1, BTHPROTO_RFCOMM = 3;
    public const ushort VCID_PLAIN_TX = 0x0393, VCID_ENC_TX = 0x0397, VCID_ENC_RX = 0x0396;
    public const int MAX_PAYLOAD = 3172;
    private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

    private const string N_HEX =
        "EEAF0AB9ADB38DD69C33F80AFA8FC5E86072618775FF3C0B9EA2314C9C256576" +
        "D674DF7496EA81D3383B4813D692C6E0E0D5D8E250B98BE48E495C1D6089DAD15" +
        "DC7D7B46154D6B6CE8EF4AD69B15D4982559B297BCF1885C529F566660E57EC68" +
        "EDBC3C05726CC02FD4CBF4976EAA9AFD5138FE8376435B9FC61D2FC0EB06E3";

    [StructLayout(LayoutKind.Sequential)]
    public struct WSAData {
        public ushort wVersion, wHighVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 257)] public string szDescription;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 129)] public string szSystemStatus;
        public ushort iMaxSockets, iMaxUdpDg;
        public IntPtr lpVendorInfo;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct SOCKADDR_BTH { public ushort addressFamily; public ulong btAddr; public Guid serviceClassId; public uint port; }

    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int WSAStartup(ushort ver, out WSAData data);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int WSACleanup();
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern IntPtr socket(int af, int type, int protocol);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int connect(IntPtr s, ref SOCKADDR_BTH name, int namelen);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int closesocket(IntPtr s);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int send(IntPtr s, byte[] buf, int len, int flags);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int recv(IntPtr s, byte[] buf, int len, int flags);
    [DllImport("ws2_32.dll", SetLastError = true)] public static extern int setsockopt(IntPtr s, int level, int optname, ref int optval, int optlen);
    [DllImport("ws2_32.dll")] public static extern int WSAGetLastError();

    private static readonly uint[] CrcTable = BuildCrcTable();
    private static uint[] BuildCrcTable() {
        uint[] t = new uint[256];
        for (uint n = 0; n < 256; n++) { uint c = n; for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1); t[n] = c; }
        return t;
    }
    public static uint Crc32(byte[] d, int off, int len) { uint c = 0xFFFFFFFFu; for (int i = 0; i < len; i++) c = (c >> 8) ^ CrcTable[(c ^ d[off + i]) & 0xFF]; return c ^ 0xFFFFFFFFu; }
    static string HexEnc(byte[] b) { var sb = new StringBuilder(b.Length * 2); foreach (byte x in b) sb.Append(x.ToString("X2")); return sb.ToString(); }
    static byte[] HexDec(string h) { h = h.Trim(); byte[] b = new byte[h.Length / 2]; for (int i = 0; i < b.Length; i++) b[i] = Convert.ToByte(h.Substring(i * 2, 2), 16); return b; }

    static BigInteger FromBigEndian(byte[] be) {
        byte[] le = new byte[be.Length + 1];
        for (int i = 0; i < be.Length; i++) le[be.Length - 1 - i] = be[i];
        le[be.Length] = 0;
        return new BigInteger(le);
    }
    static byte[] ToBigEndian(BigInteger bi, int fixedLen) {
        byte[] le = bi.ToByteArray();
        int len = le.Length; while (len > 1 && le[len - 1] == 0) len--;
        byte[] res = new byte[fixedLen];
        for (int i = 0; i < len; i++) res[fixedLen - 1 - i] = le[i];
        return res;
    }

    static byte[] Sha256(params byte[][] parts) { using (var sha = SHA256.Create()) using (var ms = new MemoryStream()) { foreach (var p in parts) ms.Write(p, 0, p.Length); return sha.ComputeHash(ms.ToArray()); } }
    static byte[] HmacSha256(byte[] k, byte[] m) { using (var hm = new HMACSHA256(k)) return hm.ComputeHash(m); }
    static byte[] RandBytes(int n) { byte[] b = new byte[n]; using (var r = RandomNumberGenerator.Create()) r.GetBytes(b); return b; }
    static byte[] AesCbc(bool enc, byte[] k, byte[] iv, byte[] inp) {
        using (var a = Aes.Create()) { a.KeySize = 256; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.None; a.Key = k; a.IV = iv;
            using (var x = enc ? a.CreateEncryptor() : a.CreateDecryptor()) return x.TransformFinalBlock(inp, 0, inp.Length); }
    }

    static byte[] EncodeFrame(ushort vcid, byte[] pl) {
        if (pl.Length > MAX_PAYLOAD) throw new Exception("payload too large");
        byte[] f = new byte[16 + pl.Length];
        f[0]=0xBE; f[1]=0xBA; f[2]=0xFE; f[3]=0xCA;
        f[4]=(byte)(vcid&0xFF); f[5]=(byte)(vcid>>8); f[6]=(byte)(pl.Length&0xFF); f[7]=(byte)(pl.Length>>8);
        uint dc = Crc32(pl, 0, pl.Length); f[8]=(byte)dc; f[9]=(byte)(dc>>8); f[10]=(byte)(dc>>16); f[11]=(byte)(dc>>24);
        uint hc = Crc32(f, 4, 8); f[12]=(byte)hc; f[13]=(byte)(hc>>8); f[14]=(byte)(hc>>16); f[15]=(byte)(hc>>24);
        Buffer.BlockCopy(pl, 0, f, 16, pl.Length); return f;
    }

    class Frame { public ushort Vcid; public byte[] Payload; }
    class Deframer {
        List<byte> buf = new List<byte>();
        public List<Frame> Push(byte[] d, int n) {
            for (int i = 0; i < n; i++) buf.Add(d[i]);
            var res = new List<Frame>(); byte[] a = buf.ToArray(); int off = 0;
            while (true) {
                while (off + 4 <= a.Length && !(a[off]==0xBE && a[off+1]==0xBA && a[off+2]==0xFE && a[off+3]==0xCA)) off++;
                if (off + 16 > a.Length) break;
                ushort vcid = (ushort)(a[off+4] | (a[off+5]<<8)), plen = (ushort)(a[off+6] | (a[off+7]<<8));
                uint dc = (uint)(a[off+8] | (a[off+9]<<8) | (a[off+10]<<16) | (a[off+11]<<24));
                uint hc = (uint)(a[off+12] | (a[off+13]<<8) | (a[off+14]<<16) | (a[off+15]<<24));
                if (Crc32(a, off+4, 8) != hc || plen > MAX_PAYLOAD) { off++; continue; }
                int tot = 16 + plen; if (off + tot > a.Length) break;
                if (Crc32(a, off+16, plen) == dc) { byte[] pl = new byte[plen]; Buffer.BlockCopy(a, off+16, pl, 0, plen); res.Add(new Frame { Vcid = vcid, Payload = pl }); }
                off += tot;
            }
            if (off > 0) buf.RemoveRange(0, off);
            return res;
        }
    }

    static byte[] SrpPublicKey(byte[] a) {
        return ToBigEndian(BigInteger.ModPow(new BigInteger(2), FromBigEndian(a), FromBigEndian(HexDec(N_HEX))), 128);
    }

    static void SrpClient(string passkey, byte[] salt, byte[] B, byte[] a,
                          out byte[] A, out byte[] masterKey, out byte[] M1, out byte[] expectedM2) {
        byte[] Nb = HexDec(N_HEX); BigInteger N = FromBigEndian(Nb), g = new BigInteger(2);
        byte[] gpad = new byte[128]; gpad[127] = 2;
        BigInteger ba = FromBigEndian(a), bB = FromBigEndian(B);
        A = ToBigEndian(BigInteger.ModPow(g, ba, N), 128);
        BigInteger bx = FromBigEndian(Sha256(salt, Sha256(Encoding.UTF8.GetBytes(passkey))));
        BigInteger bu = FromBigEndian(Sha256(A, B));
        BigInteger bk = FromBigEndian(Sha256(Nb, gpad));
        BigInteger v = BigInteger.ModPow(g, bx, N);
        BigInteger kv = (bk * v) % N;
        BigInteger baseVal = bB - kv; while (baseVal.Sign < 0) baseVal += N; baseVal %= N;
        BigInteger S = BigInteger.ModPow(baseVal, ba + bu * bx, N);
        masterKey = Sha256(ToBigEndian(S, 128));
        byte[] hN = Sha256(Nb), hg = Sha256(gpad), xored = new byte[32];
        for (int i = 0; i < 32; i++) xored[i] = (byte)(hN[i] ^ hg[i]);
        M1 = Sha256(xored, salt, A, B, masterKey);
        expectedM2 = Sha256(A, M1, masterKey);
    }

    static string ExtractJson(byte[] b) {
        string s = Encoding.UTF8.GetString(b); int st = s.IndexOf('{'); if (st < 0) return null;
        int d = 0; bool ins = false, esc = false;
        for (int i = st; i < s.Length; i++) {
            char c = s[i];
            if (ins) { if (esc) esc = false; else if (c == '\\') esc = true; else if (c == '"') ins = false; }
            else if (c == '"') ins = true; else if (c == '{') d++; else if (c == '}') { if (--d == 0) return s.Substring(st, i - st + 1); }
        }
        return null;
    }
    static string JsonStr(string j, string k) { var m = Regex.Match(j, "\"" + Regex.Escape(k) + "\"\\s*:\\s*\"([^\"]+)\""); return m.Success ? m.Groups[1].Value : null; }
    static byte[] PlainRpc(int id, string m, string p) {
        string j = p != null ? string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\",\"params\":{2}}}", id, m, p)
                             : string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\"}}", id, m);
        return EncodeFrame(VCID_PLAIN_TX, Encoding.UTF8.GetBytes(j));
    }
    static byte[] EncRpc(byte[] sk, int id, string m, string p) {
        string j = p != null ? string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\",\"params\":{2}}}", id, m, p)
                             : string.Format("{{\"id\":{0},\"jsonrpc\":\"2.0\",\"method\":\"{1}\"}}", id, m);
        byte[] jb = Encoding.UTF8.GetBytes(j); int jl = jb.Length, pad = (2 + jl + 15) & ~15; if (pad == 0) pad = 16;
        byte[] pt = new byte[pad]; pt[0] = (byte)(jl & 0xFF); pt[1] = (byte)(jl >> 8); Buffer.BlockCopy(jb, 0, pt, 2, jl);
        byte[] iv = RandBytes(16), ct = AesCbc(true, sk, iv, pt), pl = new byte[16 + ct.Length];
        Buffer.BlockCopy(iv, 0, pl, 0, 16); Buffer.BlockCopy(ct, 0, pl, 16, ct.Length);
        return EncodeFrame(VCID_ENC_TX, pl);
    }
    static string DecodeFrame(byte[] sk, Frame f) {
        if (f.Vcid != VCID_ENC_RX) return ExtractJson(f.Payload);
        if (f.Payload.Length < 32 || (f.Payload.Length - 16) % 16 != 0) return null;
        byte[] iv = new byte[16], ct = new byte[f.Payload.Length - 16];
        Buffer.BlockCopy(f.Payload, 0, iv, 0, 16); Buffer.BlockCopy(f.Payload, 16, ct, 0, ct.Length);
        return ExtractJson(AesCbc(false, sk, iv, ct));
    }

    public static void RunSelfTest() {
        byte[] t = Encoding.ASCII.GetBytes("123456789");
        if (Crc32(t, 0, t.Length) != 0xCBF43926u) throw new Exception("CRC32 mismatch");
        byte[] Nb = HexDec(N_HEX), gpad = new byte[128]; gpad[127] = 2;
        BigInteger N = FromBigEndian(Nb), g = new BigInteger(2), bk = FromBigEndian(Sha256(Nb, gpad));
        byte[] salt = RandBytes(16), bSec = RandBytes(32), aSec = RandBytes(32);
        BigInteger bx = FromBigEndian(Sha256(salt, Sha256(Encoding.UTF8.GetBytes("0000"))));
        BigInteger v = BigInteger.ModPow(g, bx, N), bb = FromBigEndian(bSec);
        byte[] Bb = ToBigEndian((bk * v + BigInteger.ModPow(g, bb, N)) % N, 128);
        byte[] Ab, cK, M1, M2;
        SrpClient("0000", salt, Bb, aSec, out Ab, out cK, out M1, out M2);
        BigInteger bu = FromBigEndian(Sha256(Ab, Bb));
        byte[] sK = Sha256(ToBigEndian(BigInteger.ModPow((FromBigEndian(Ab) * BigInteger.ModPow(v, bu, N)) % N, bb, N), 128));
        if (HexEnc(cK) != HexEnc(sK)) throw new Exception("SRP-6a mismatch");
        Console.WriteLine("SELFTEST PASS (win_pull)");
    }

    static void SendAll(IntPtr s, byte[] d) {
        int off = 0; while (off < d.Length) {
            byte[] sl = off == 0 ? d : new byte[d.Length - off]; if (off > 0) Buffer.BlockCopy(d, off, sl, 0, sl.Length);
            int n = send(s, sl, sl.Length, 0); if (n <= 0) throw new Exception("send err=" + WSAGetLastError()); off += n;
        }
    }

    class SessionReader {
        IntPtr sock; Deframer df = new Deframer(); Queue<string> q = new Queue<string>(); byte[] rb = new byte[8192];
        public byte[] SessionKey;
        public SessionReader(IntPtr s) { sock = s; int tv = 1000; setsockopt(s, 0xFFFF, 0x1006, ref tv, 4); }
        public string Next(int timeoutMs, out bool timedOut, out bool closed) {
            timedOut = false; closed = false; if (q.Count > 0) return q.Dequeue();
            var sw = System.Diagnostics.Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs) {
                int n = recv(sock, rb, rb.Length, 0);
                if (n == 0) { closed = true; return null; }
                if (n < 0) { int e = WSAGetLastError(); if (e == 10060) continue; throw new Exception("recv err=" + e); }
                foreach (var f in df.Push(rb, n)) {
                    string j = SessionKey != null ? DecodeFrame(SessionKey, f) : ExtractJson(f.Payload);
                    if (!string.IsNullOrEmpty(j)) q.Enqueue(j);
                }
                if (q.Count > 0) return q.Dequeue();
            }
            timedOut = true; return null;
        }
        public string WaitRpcReply(int expectedId, int timeoutMs, StreamWriter logOut, ref int logCount) {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs) {
                bool to, cl; string j = Next(1000, out to, out cl);
                if (cl) throw new Exception("Peer closed connection while waiting for id=" + expectedId);
                if (to || j == null || j.Contains("HeartBeat")) continue;
                if (j.Contains("\"LoggedData\"")) { if (logOut != null) { logOut.WriteLine(j); logOut.Flush(); logCount++; } continue; }
                if (Regex.IsMatch(j, "\"id\"\\s*:\\s*" + expectedId + "\\b")) return j;
            }
            throw new Exception("Timeout waiting for RPC id=" + expectedId);
        }
    }

    public static void RunLive(string macHex, uint channel, string passkey, string keyHex, string saveKeyPath,
                               string pullDir, string fromTime, int idleSec, int maxTries, bool metadataOnly) {
        WSAData wsa; if (WSAStartup(0x0202, out wsa) != 0) throw new Exception("WSAStartup failed");
        IntPtr s = new IntPtr(-1);
        try {
            ulong addr = Convert.ToUInt64(macHex.Replace(":", "").Replace("-", "").Trim(), 16);
            SOCKADDR_BTH sa = new SOCKADDR_BTH { addressFamily = AF_BTH, btAddr = addr, serviceClassId = Guid.Empty, port = channel };
            int size = Marshal.SizeOf(sa);
            bool connected = false;
            for (int t = 1; t <= maxTries; t++) {
                s = socket(AF_BTH, SOCK_STREAM, BTHPROTO_RFCOMM);
                Console.WriteLine(string.Format("[{0:HH:mm:ss}] Connect try {1}/{2} ch{3}...", DateTime.Now, t, maxTries, channel));
                var sw = System.Diagnostics.Stopwatch.StartNew();
                int rc = connect(s, ref sa, size);
                sw.Stop();
                if (rc == 0) { Console.WriteLine(string.Format("[{0:HH:mm:ss}] RFCOMM CONNECTED in {1} ms!", DateTime.Now, sw.ElapsedMilliseconds)); connected = true; break; }
                int err = WSAGetLastError(); closesocket(s); s = new IntPtr(-1);
                Console.WriteLine(string.Format("[{0:HH:mm:ss}] Connect failed err={1} ({2} ms)", DateTime.Now, err, sw.ElapsedMilliseconds));
                System.Threading.Thread.Sleep(err == 10054 ? 1500 : 3000);
            }
            if (!connected) throw new Exception("Could not establish RFCOMM connection.");

            var reader = new SessionReader(s); int dummy = 0;
            if (!string.IsNullOrEmpty(keyHex)) {
                byte[] mpk = HexDec(keyHex);
                SendAll(s, PlainRpc(2, "RequestSession", null));
                string r1 = reader.WaitRpcReply(2, 15000, null, ref dummy);
                if (r1.Contains("\"error\"")) throw new Exception("RequestSession error: " + r1);
                byte[] resp = HmacSha256(mpk, HexDec(JsonStr(r1, "challenge")));
                string nonceHex = JsonStr(r1, "nonce");
                SendAll(s, PlainRpc(3, "CheckSessionIntegrity", "{\"response\":\"" + HexEnc(resp) + "\"}"));
                string r2 = reader.WaitRpcReply(3, 15000, null, ref dummy);
                if (!r2.Contains("\"confirmation\":true")) throw new Exception("VerificationFailure (re-pair needed): " + r2);
                reader.SessionKey = Sha256(mpk, HexDec(nonceHex));
                Console.WriteLine("[ok] Encrypted session OPEN (via masterPairKey)");
            } else if (!string.IsNullOrEmpty(passkey)) {
                byte[] a = RandBytes(32), A = SrpPublicKey(a);
                SendAll(s, PlainRpc(1, "StartKeyExchange", "{\"clientPk\":\"" + HexEnc(A) + "\"}"));
                string r1 = reader.WaitRpcReply(1, 15000, null, ref dummy);
                if (r1.Contains("\"error\"")) throw new Exception("StartKeyExchange error: " + r1);
                byte[] A2, mpk, M1, expM2;
                SrpClient(passkey, HexDec(JsonStr(r1, "salt")), HexDec(JsonStr(r1, "serverPk")), a, out A2, out mpk, out M1, out expM2);
                SendAll(s, PlainRpc(2, "ConfirmKeyExchange", "{\"clientConfirmation\":\"" + HexEnc(M1) + "\"}"));
                string r2 = reader.WaitRpcReply(2, 15000, null, ref dummy);
                if (r2.Contains("\"error\"")) throw new Exception("ConfirmKeyExchange error: " + r2);
                if (!string.Equals(JsonStr(r2, "serverConfirmation"), HexEnc(expM2), StringComparison.OrdinalIgnoreCase))
                    throw new Exception("Server M2 mismatch");
                reader.SessionKey = Sha256(mpk, HexDec(JsonStr(r2, "nonce")));
                Console.WriteLine("[ok] SRP-6a PAIR SUCCESS! Encrypted session OPEN");
                if (!string.IsNullOrEmpty(saveKeyPath)) {
                    string parent = Path.GetDirectoryName(saveKeyPath);
                    if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                    File.WriteAllText(saveKeyPath, "{\"masterPairKey\":\"" + HexEnc(mpk) + "\",\"pairedAt\":\"" + DateTime.UtcNow.ToString("o") + "\"}\n", Utf8NoBom);
                    Console.WriteLine("[ok] Saved masterPairKey to " + saveKeyPath);
                }
            } else {
                throw new Exception("Provide -KeyFile or -Passkey.");
            }

            Directory.CreateDirectory(pullDir);
            SendAll(s, EncRpc(reader.SessionKey, 10, "GetVersion", null));
            File.WriteAllText(Path.Combine(pullDir, "version.json"), reader.WaitRpcReply(10, 15000, null, ref dummy) + "\n", Utf8NoBom);

            string hostUtc = DateTime.UtcNow.ToString("o");
            SendAll(s, EncRpc(reader.SessionKey, 11, "GetDateTime", null));
            string dtResp = reader.WaitRpcReply(11, 15000, null, ref dummy);
            File.WriteAllText(Path.Combine(pullDir, "datetime.json"), "{\"hostUtc\":\"" + hostUtc + "\",\"deviceResponse\":" + dtResp + "}\n", Utf8NoBom);

            SendAll(s, EncRpc(reader.SessionKey, 12, "Get", "[\"MachineMetrics\"]"));
            File.WriteAllText(Path.Combine(pullDir, "metrics.json"), reader.WaitRpcReply(12, 15000, null, ref dummy) + "\n", Utf8NoBom);

            SendAll(s, EncRpc(reader.SessionKey, 13, "Get", "[\"FGState\",\"ActiveTherapyProfile\",\"FeatureProfiles\",\"TherapyProfiles\"]"));
            File.WriteAllText(Path.Combine(pullDir, "settings.json"), reader.WaitRpcReply(13, 15000, null, ref dummy) + "\n", Utf8NoBom);

            SendAll(s, EncRpc(reader.SessionKey, 14, "GetHistory", "{\"settings\":{\"fromDateTime\":\"" + fromTime + "\"}}"));
            File.WriteAllText(Path.Combine(pullDir, "history.json"), reader.WaitRpcReply(14, 15000, null, ref dummy) + "\n", Utf8NoBom);
            Console.WriteLine("[ok] Saved version/datetime/metrics/settings/history JSON");

            if (metadataOnly) return;

            string loggedParams =
                "[{\"dataId\":\"TherapyOneMinutePeriodic-Leak\",\"fromTime\":\"" + fromTime + "\"}," +
                "{\"dataId\":\"TherapyOneMinutePeriodic-InspiratoryPressure\",\"fromTime\":\"" + fromTime + "\"}," +
                "{\"dataId\":\"TherapyEvents-RespiratoryEvent\",\"fromTime\":\"" + fromTime + "\"}," +
                "{\"dataId\":\"UsageEvents-TherapyStatusEvent\",\"fromTime\":\"" + fromTime + "\"}]";
            string logPath = Path.Combine(pullDir, "logged_data.jsonl");
            int logCount = 0;
            using (var swLog = new StreamWriter(logPath, false, Utf8NoBom)) {
                SendAll(s, EncRpc(reader.SessionKey, 15, "GetLoggedData", loggedParams));
                reader.WaitRpcReply(15, 20000, swLog, ref logCount);
                var totSw = System.Diagnostics.Stopwatch.StartNew();
                var idleSw = System.Diagnostics.Stopwatch.StartNew();
                while (totSw.Elapsed.TotalSeconds < 300) {
                    bool to, cl; string j = reader.Next(1000, out to, out cl);
                    if (cl) break;
                    if (to || j == null) { if (idleSw.Elapsed.TotalSeconds >= idleSec) break; continue; }
                    if (j.Contains("\"LoggedData\"")) {
                        swLog.WriteLine(j); logCount++; idleSw.Restart();
                        if (logCount % 100 == 0) { swLog.Flush(); Console.WriteLine("  LoggedData " + logCount + " records..."); }
                    }
                }
                swLog.Flush();
                Console.WriteLine(string.Format("[DONE] Total LoggedData: {0} records ({1:F1}s) -> {2}", logCount, totSw.Elapsed.TotalSeconds, logPath));
            }
        } finally {
            if (s != new IntPtr(-1)) closesocket(s);
            WSACleanup();
        }
    }
}
"@

Add-Type -TypeDefinition $code -Language CSharp -ReferencedAssemblies System.Numerics

if ($SelfTestOnly) {
    [AirMiniWinPull]::RunSelfTest()
    exit 0
}

if (-not $Mac) {
    $bt = Get-PnpDevice -Class Bluetooth -ErrorAction SilentlyContinue | Where-Object {
        $_.FriendlyName -match 'ResMed' -and $_.InstanceId -match 'DEV_([0-9A-Fa-f]{12})'
    } | Select-Object -First 1
    if ($bt -and $bt.InstanceId -match 'DEV_([0-9A-Fa-f]{12})') {
        $raw = $Matches[1].ToUpper()
        $Mac = ($raw -replace '(.{2})(?!$)', '$1:')
        Write-Host "[auto] Detected paired ResMed device ($($bt.FriendlyName)): $Mac"
    } else {
        Write-Error "Could not auto-detect paired ResMed Bluetooth device. Pass -Mac or set AIRMINI_ADDR."
        exit 1
    }
}

$keyHex = ""
if ($KeyFile -and (Test-Path $KeyFile)) {
    $rawKey = (Get-Content $KeyFile -Raw).Trim()
    $keyHex = if ($rawKey.StartsWith("{")) { ($rawKey | ConvertFrom-Json).masterPairKey } else { $rawKey }
}

[AirMiniWinPull]::RunLive($Mac, [uint32]$Channel, $Passkey, $keyHex, $SaveKeyFile, $PullDir, $FromTime, $IdleSeconds, $MaxTries, [bool]$MetadataOnly)
