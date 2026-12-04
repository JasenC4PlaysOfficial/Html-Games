<#
  Remote Desktop - host helper
  ----------------------------
  Runs on the PC you want to control. It:
    * serves the host page to a browser on this PC only (http://127.0.0.1:<port>/)
    * turns the viewer's mouse / keyboard messages into real input (SendInput)
    * keeps the PC awake while it is running

  It listens on 127.0.0.1 only. Nothing on your network or the internet can reach it
  directly; the browser page it opens is what talks to the outside world (WebRTC).

  Start it with Start-Host.bat. It opens one small browser window per monitor, and each
  one shares its monitor automatically, so the viewer can switch between all of them.
  Start-Host-Manual.bat is a fallback that asks you to pick one screen yourself.
#>
param(
    [int]$Port = 47821,
    [switch]$Manual,
    [switch]$NoBrowser,
    [string]$Browser = '',
    [string]$ConfigDir = (Join-Path $env:LOCALAPPDATA 'RemoteDesktopHost')
)

$ErrorActionPreference = 'Stop'

$htmlPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'index.html'
if (-not (Test-Path -LiteralPath $htmlPath)) {
    Write-Host "Can't find index.html next to the host folder ($htmlPath)." -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $ConfigDir)) { New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null }
$configPath = Join-Path $ConfigDir 'config.json'

$source = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

namespace RemoteDesktopHost
{
    public class Mon
    {
        public int X, Y, W, H;
        public bool Primary;
        public string Name;
    }

    class MarkerForm : Form
    {
        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= 0x08000000 | 0x00000080 | 0x00000008; // NOACTIVATE | TOOLWINDOW | TOPMOST
                return cp;
            }
        }
    }

    public static class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Sequential)]
        struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Explicit)]
        struct INPUTUNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
        [StructLayout(LayoutKind.Sequential)]
        struct INPUT { public uint type; public INPUTUNION u; }

        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int L, T, R, B; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct MONITORINFOEX
        {
            public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
        }
        delegate bool MonitorEnumProc(IntPtr hMon, IntPtr hdc, IntPtr rect, IntPtr data);

        [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] inputs, int size);
        [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc cb, IntPtr data);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr hMon, ref MONITORINFOEX mi);
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
        [DllImport("shcore.dll")] static extern int SetProcessDpiAwareness(int value);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);

        const uint MOUSE_MOVE = 0x0001, MOUSE_ABSOLUTE = 0x8000, MOUSE_VIRTUALDESK = 0x4000, MOUSE_WHEEL = 0x0800, MOUSE_HWHEEL = 0x1000;
        const uint KEY_EXTENDED = 0x0001, KEY_UP = 0x0002, KEY_UNICODE = 0x0004;
        static readonly uint[] BtnDown = { 0x0002, 0x0020, 0x0008, 0x0080, 0x0080 };
        static readonly uint[] BtnUp = { 0x0004, 0x0040, 0x0010, 0x0100, 0x0100 };

        static readonly object monLock = new object();
        static List<Mon> monCache;
        static DateTime monCacheAt = DateTime.MinValue;

        public static readonly Color[] MarkerColors = {
            Color.FromArgb(255, 0, 255), Color.FromArgb(0, 255, 255), Color.FromArgb(255, 255, 0),
            Color.FromArgb(255, 128, 0), Color.FromArgb(0, 128, 255), Color.FromArgb(128, 255, 0)
        };

        public static void InitDpi()
        {
            try { SetProcessDpiAwareness(2); } catch { try { SetProcessDPIAware(); } catch { } }
        }

        public static void ThreadDpi()
        {
            try { SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch { }
        }

        // Keep the PC from going to sleep while the calling thread is alive.
        public static void KeepAwake(bool on)
        {
            try { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); } catch { }
        }

        public static List<Mon> Monitors(bool fresh)
        {
            lock (monLock)
            {
                if (!fresh && monCache != null && (DateTime.UtcNow - monCacheAt).TotalSeconds < 3) return monCache;
                ThreadDpi();
                List<Mon> list = new List<Mon>();
                MonitorEnumProc cb = delegate(IntPtr hMon, IntPtr hdc, IntPtr rect, IntPtr data)
                {
                    MONITORINFOEX mi = new MONITORINFOEX();
                    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
                    if (GetMonitorInfo(hMon, ref mi))
                    {
                        Mon m = new Mon();
                        m.X = mi.rcMonitor.L; m.Y = mi.rcMonitor.T;
                        m.W = mi.rcMonitor.R - mi.rcMonitor.L; m.H = mi.rcMonitor.B - mi.rcMonitor.T;
                        m.Primary = (mi.dwFlags & 1) != 0;
                        m.Name = mi.szDevice ?? "";
                        list.Add(m);
                    }
                    return true;
                };
                EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero);
                GC.KeepAlive(cb);
                list.Sort(delegate(Mon a, Mon b) { return DeviceNumber(a.Name).CompareTo(DeviceNumber(b.Name)); });
                monCache = list; monCacheAt = DateTime.UtcNow;
                return list;
            }
        }

        static int DeviceNumber(string name)
        {
            Match m = Regex.Match(name ?? "", @"(\d+)\s*$");
            int n;
            return (m.Success && int.TryParse(m.Groups[1].Value, out n)) ? n : 9999;
        }

        public static string MonitorsJson(bool fresh)
        {
            List<Mon> mons = Monitors(fresh);
            StringBuilder sb = new StringBuilder("[");
            for (int i = 0; i < mons.Count; i++)
            {
                Mon m = mons[i];
                if (i > 0) sb.Append(',');
                sb.Append("{\"i\":").Append(i)
                  .Append(",\"x\":").Append(m.X).Append(",\"y\":").Append(m.Y)
                  .Append(",\"w\":").Append(m.W).Append(",\"h\":").Append(m.H)
                  .Append(",\"primary\":").Append(m.Primary ? "true" : "false").Append('}');
            }
            return sb.Append(']').ToString();
        }

        static void Send(INPUT[] inputs)
        {
            SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
        }

        static INPUT MouseInput(int dx, int dy, uint data, uint flags)
        {
            INPUT i = new INPUT(); i.type = 0;
            i.u.mi.dx = dx; i.u.mi.dy = dy; i.u.mi.mouseData = data; i.u.mi.dwFlags = flags;
            return i;
        }

        static INPUT KeyInput(ushort vk, ushort scan, uint flags)
        {
            INPUT i = new INPUT(); i.type = 1;
            i.u.ki.wVk = vk; i.u.ki.wScan = scan; i.u.ki.dwFlags = flags;
            return i;
        }

        public static void MoveTo(double fx, double fy, int mon)
        {
            List<Mon> mons = Monitors(false);
            if (mons.Count == 0) return;
            if (mon < 0 || mon >= mons.Count)
            {
                mon = 0;
                for (int k = 0; k < mons.Count; k++) if (mons[k].Primary) { mon = k; break; }
            }
            Mon m = mons[mon];
            fx = Math.Max(0, Math.Min(1, fx)); fy = Math.Max(0, Math.Min(1, fy));
            double px = m.X + fx * (m.W - 1), py = m.Y + fy * (m.H - 1);
            ThreadDpi();
            int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
            int nx = (int)Math.Round((px - vx) * 65535.0 / Math.Max(1, vw - 1));
            int ny = (int)Math.Round((py - vy) * 65535.0 / Math.Max(1, vh - 1));
            Send(new INPUT[] { MouseInput(nx, ny, 0, MOUSE_MOVE | MOUSE_ABSOLUTE | MOUSE_VIRTUALDESK) });
        }

        public static void Button(int btn, bool down)
        {
            if (btn < 0 || btn > 4) return;
            uint data = btn == 3 ? 1u : (btn == 4 ? 2u : 0u);
            Send(new INPUT[] { MouseInput(0, 0, data, down ? BtnDown[btn] : BtnUp[btn]) });
        }

        public static void Wheel(int dx, int dy)
        {
            dx = Math.Max(-2400, Math.Min(2400, dx)); dy = Math.Max(-2400, Math.Min(2400, dy));
            if (dy != 0) Send(new INPUT[] { MouseInput(0, 0, unchecked((uint)dy), MOUSE_WHEEL) });
            if (dx != 0) Send(new INPUT[] { MouseInput(0, 0, unchecked((uint)dx), MOUSE_HWHEEL) });
        }

        public static void Key(int vk, bool down, bool ext)
        {
            if (vk < 1 || vk > 254) return;
            ushort scan = (ushort)MapVirtualKey((uint)vk, 0);
            uint flags = (down ? 0 : KEY_UP) | (ext ? KEY_EXTENDED : 0);
            Send(new INPUT[] { KeyInput((ushort)vk, scan, flags) });
        }

        public static void TypeText(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            text = text.Replace("\r\n", "\n").Replace('\r', '\n');
            int sinceSleep = 0;
            foreach (char c in text)
            {
                if (c == '\n') { Key(0x0D, true, false); Key(0x0D, false, false); }
                else if (c == '\t') { Key(0x09, true, false); Key(0x09, false, false); }
                else Send(new INPUT[] { KeyInput(0, c, KEY_UNICODE), KeyInput(0, c, KEY_UNICODE | KEY_UP) });
                if (++sinceSleep >= 24) { sinceSleep = 0; Thread.Sleep(8); }
            }
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

        // Puts text or a picture on the Windows clipboard. The clipboard only works from an STA thread.
        public static bool SetClipboard(string text, byte[] image)
        {
            bool ok = false;
            Thread t = new Thread(delegate()
            {
                try
                {
                    if (text != null)
                    {
                        if (text.Length == 0) Clipboard.Clear();
                        else Clipboard.SetDataObject(new DataObject(DataFormats.UnicodeText, text), true, 8, 80);
                    }
                    else
                    {
                        using (MemoryStream ms = new MemoryStream(image))
                        using (Image img = Image.FromStream(ms))
                        using (Bitmap bmp = new Bitmap(img))
                        using (MemoryStream png = new MemoryStream())
                        {
                            bmp.Save(png, ImageFormat.Png);
                            DataObject d = new DataObject();
                            d.SetData(DataFormats.Bitmap, true, bmp);
                            d.SetData("PNG", false, png);
                            Clipboard.SetDataObject(d, true, 8, 80);
                        }
                    }
                    ok = true;
                }
                catch { }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
            t.Join(10000);
            return ok;
        }

        // Turns whatever name the viewer sent into a plain file name: no folders, no characters Windows refuses.
        public static string SafeFileName(string name)
        {
            name = (name ?? "").Replace('\\', '/');
            int slash = name.LastIndexOf('/');
            if (slash >= 0) name = name.Substring(slash + 1);
            char[] bad = Path.GetInvalidFileNameChars();
            StringBuilder sb = new StringBuilder();
            foreach (char c in name) sb.Append(c < 32 || Array.IndexOf(bad, c) >= 0 ? '_' : c);
            name = sb.ToString().Trim().TrimEnd('.', ' ');
            if (name.Length == 0) name = "file";
            if (name.Length > 150)
            {
                string ext = Path.GetExtension(name);
                if (ext.Length > 20) ext = "";
                name = name.Substring(0, 150 - ext.Length) + ext;
            }
            string stem = Path.GetFileNameWithoutExtension(name).ToUpperInvariant();
            if (Regex.IsMatch(stem, "^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$")) name = "_" + name;
            return name;
        }

        // Never overwrites: "photo.png" becomes "photo (2).png" if it is already there.
        public static string UniquePath(string folder, string name)
        {
            string path = Path.Combine(folder, name);
            string stem = Path.GetFileNameWithoutExtension(name), ext = Path.GetExtension(name);
            for (int i = 2; (File.Exists(path) || Directory.Exists(path)) && i < 10000; i++)
                path = Path.Combine(folder, stem + " (" + i + ")" + ext);
            return path;
        }

        // Marks a received file as "came from another computer", the same way browsers mark downloads,
        // so Windows shows its usual warning before running it.
        public static void MarkDownloaded(string path)
        {
            try
            {
                using (SafeFileHandle h = CreateFile(path + ":Zone.Identifier", 0x40000000, 0, IntPtr.Zero, 2, 0x80, IntPtr.Zero))
                {
                    if (h.IsInvalid) return;
                    using (FileStream fs = new FileStream(h, FileAccess.Write))
                    {
                        byte[] b = Encoding.ASCII.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\n");
                        fs.Write(b, 0, b.Length);
                    }
                }
            }
            catch { }
        }

        // Briefly shows a differently coloured square in the top-left corner of every monitor so the
        // host page can tell which captured screen belongs to which monitor.
        public static void ShowMarkers(int ms)
        {
            List<Mon> mons = Monitors(true);
            Thread t = new Thread(delegate()
            {
                List<Form> forms = new List<Form>();
                try
                {
                    ThreadDpi();
                    for (int i = 0; i < mons.Count; i++)
                    {
                        MarkerForm f = new MarkerForm();
                        f.FormBorderStyle = FormBorderStyle.None;
                        f.StartPosition = FormStartPosition.Manual;
                        f.AutoScaleMode = AutoScaleMode.None;
                        f.ShowInTaskbar = false;
                        f.TopMost = true;
                        f.BackColor = MarkerColors[i % MarkerColors.Length];
                        f.Bounds = new Rectangle(mons[i].X, mons[i].Y, 48, 48);
                        f.Show();
                        SetWindowPos(f.Handle, new IntPtr(-1), mons[i].X, mons[i].Y, 48, 48, 0x0010 | 0x0040);
                        forms.Add(f);
                    }
                    DateTime end = DateTime.UtcNow.AddMilliseconds(ms);
                    while (DateTime.UtcNow < end) { Application.DoEvents(); Thread.Sleep(15); }
                }
                catch { }
                finally
                {
                    foreach (Form f in forms) { try { f.Close(); f.Dispose(); } catch { } }
                }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
        }
    }

    public class Server
    {
        readonly int port;
        readonly string htmlPath, configPath, token, origin, incomingDir;
        const long MaxFileBytes = 2147483648L, MaxClipTextBytes = 8000000L, MaxClipImageBytes = 64000000L;
        readonly bool autoShare;
        readonly int instances;
        readonly HttpListener listener = new HttpListener();
        readonly object stateLock = new object();
        readonly List<Client> clients = new List<Client>();
        bool everConnected = false;
        DateTime lastMainGone = DateTime.UtcNow;

        class Client
        {
            public WebSocket Ws;
            public int Screen;   // 0 = not said yet, 1 = main window, 2+ = extra monitor windows
            public readonly SemaphoreSlim Gate = new SemaphoreSlim(1, 1);
        }

        static readonly Regex ConfigShape = new Regex(@"^\{[A-Za-z0-9"":,_\-\. ]{0,1500}\}$");

        public Server(int port, string htmlPath, string configPath, bool autoShare, int instances)
        {
            this.port = port; this.htmlPath = htmlPath; this.configPath = configPath; this.autoShare = autoShare;
            this.instances = Math.Max(1, instances);
            this.origin = "http://127.0.0.1:" + port;
            byte[] b = new byte[24];
            using (RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider()) rng.GetBytes(b);
            StringBuilder sb = new StringBuilder();
            foreach (byte x in b) sb.Append(x.ToString("x2"));
            this.token = sb.ToString();
            // Half-received files wait here until they are complete. Anything left over from last time is thrown away.
            this.incomingDir = Path.Combine(Path.GetDirectoryName(configPath), "incoming");
            try { if (Directory.Exists(incomingDir)) foreach (string old in Directory.GetFiles(incomingDir, "*.part")) File.Delete(old); } catch { }
        }

        public string Url { get { return origin + "/"; } }

        // True once the main host window has been open and then stayed closed for a while.
        public bool ShouldExit
        {
            get
            {
                lock (stateLock)
                {
                    foreach (Client c in clients) if (c.Screen <= 1) return false;
                    return everConnected && (DateTime.UtcNow - lastMainGone).TotalSeconds > 25;
                }
            }
        }

        string LiveList()
        {
            List<int> live = new List<int>();
            lock (stateLock) { foreach (Client c in clients) if (c.Screen > 0 && !live.Contains(c.Screen)) live.Add(c.Screen); }
            live.Sort();
            StringBuilder sb = new StringBuilder("live ");
            for (int i = 0; i < live.Count; i++) { if (i > 0) sb.Append(','); sb.Append(live[i]); }
            return sb.ToString();
        }

        async Task SendTo(Client c, string text)
        {
            byte[] data = Encoding.UTF8.GetBytes(text);
            await c.Gate.WaitAsync();
            try
            {
                if (c.Ws.State == WebSocketState.Open)
                    await c.Ws.SendAsync(new ArraySegment<byte>(data), WebSocketMessageType.Text, true, CancellationToken.None);
            }
            catch { }
            finally { c.Gate.Release(); }
        }

        async Task Broadcast(string text, bool extrasOnly)
        {
            List<Client> copy;
            lock (stateLock) { copy = new List<Client>(clients); }
            foreach (Client c in copy) if (!extrasOnly || c.Screen != 1) await SendTo(c, text);
        }

        public void Start()
        {
            listener.Prefixes.Add(origin + "/");
            listener.Start();
            Task.Run(new Func<Task>(AcceptLoop));
        }

        public void Stop()
        {
            try { listener.Stop(); } catch { }
        }

        async Task AcceptLoop()
        {
            while (listener.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = await listener.GetContextAsync(); }
                catch { break; }
                HttpListenerContext c = ctx;
                Task ignored = Task.Run(new Func<Task>(delegate() { return Handle(c); }));
            }
        }

        static void Log(string text)
        {
            Console.WriteLine("[" + DateTime.Now.ToString("HH:mm:ss") + "] " + text);
        }

        static void Reply(HttpListenerResponse res, int status, string type, byte[] body)
        {
            try
            {
                res.StatusCode = status;
                res.ContentType = type;
                res.Headers["Cache-Control"] = "no-store";
                res.Headers["X-Content-Type-Options"] = "nosniff";
                res.Headers["X-Frame-Options"] = "DENY";
                res.Headers["Referrer-Policy"] = "no-referrer";
                res.ContentLength64 = body.Length;
                res.OutputStream.Write(body, 0, body.Length);
                res.OutputStream.Close();
            }
            catch { try { res.Abort(); } catch { } }
        }

        static void ReplyText(HttpListenerResponse res, int status, string text)
        {
            Reply(res, status, "text/plain; charset=utf-8", Encoding.UTF8.GetBytes(text));
        }

        string ReadConfig()
        {
            try
            {
                if (!File.Exists(configPath)) return "null";
                string s = File.ReadAllText(configPath, Encoding.UTF8).Trim();
                return ConfigShape.IsMatch(s) ? s : "null";
            }
            catch { return "null"; }
        }

        bool Trusted(HttpListenerRequest req)
        {
            return req.Headers["X-RD-Token"] == token && req.Headers["Origin"] == origin;
        }

        static string ReadBody(HttpListenerRequest req, int max)
        {
            if (req.ContentLength64 < 0 || req.ContentLength64 > max) return null;
            using (StreamReader r = new StreamReader(req.InputStream, Encoding.UTF8))
            {
                char[] buf = new char[max + 1];
                int n = r.ReadBlock(buf, 0, buf.Length);
                return n > max ? null : new string(buf, 0, n);
            }
        }

        async Task Handle(HttpListenerContext ctx)
        {
            HttpListenerRequest req = ctx.Request;
            HttpListenerResponse res = ctx.Response;
            try
            {
                if ((req.Headers["Host"] ?? "") != "127.0.0.1:" + port) { ReplyText(res, 403, "Forbidden"); return; }
                string path = req.Url.AbsolutePath;

                if (path == "/ws")
                {
                    if (!req.IsWebSocketRequest || req.Headers["Origin"] != origin || req.QueryString["token"] != token)
                    {
                        ReplyText(res, 403, "Forbidden"); return;
                    }
                    HttpListenerWebSocketContext wsctx = await ctx.AcceptWebSocketAsync(null);
                    await WsLoop(wsctx.WebSocket);
                    return;
                }

                if (req.HttpMethod == "GET" && (path == "/" || path == "/viewer"))
                {
                    string html = File.ReadAllText(htmlPath, Encoding.UTF8);
                    if (path == "/")
                    {
                        int screen;
                        if (!int.TryParse(req.QueryString["s"] ?? "1", out screen) || screen < 1 || screen > 16) screen = 1;
                        string inject = "<script>window.RD_HOST={\"token\":\"" + token + "\",\"auto\":" + (autoShare ? "true" : "false")
                            + ",\"screen\":" + screen + ",\"instances\":" + instances
                            + ",\"config\":" + ReadConfig() + ",\"monitors\":" + Native.MonitorsJson(true) + "};</script>";
                        int at = html.IndexOf("<head>", StringComparison.OrdinalIgnoreCase);
                        html = at >= 0 ? html.Insert(at + 6, inject) : inject + html;
                    }
                    Reply(res, 200, "text/html; charset=utf-8", Encoding.UTF8.GetBytes(html));
                    return;
                }

                if (req.HttpMethod == "POST" && path == "/api/config")
                {
                    if (!Trusted(req)) { ReplyText(res, 403, "Forbidden"); return; }
                    string body = ReadBody(req, 2000);
                    if (body == null || !ConfigShape.IsMatch(body.Trim())) { ReplyText(res, 400, "Bad config"); return; }
                    File.WriteAllText(configPath, body.Trim(), new UTF8Encoding(false));
                    Log("Settings saved.");
                    ReplyText(res, 200, "ok");
                    await Broadcast("reload", true);
                    return;
                }

                if (req.HttpMethod == "POST" && path.StartsWith("/api/xfer/"))
                {
                    if (!Trusted(req)) { ReplyText(res, 403, "Forbidden"); return; }
                    HandleTransfer(req, res, path);
                    return;
                }

                if (req.HttpMethod == "POST" && path == "/api/log")
                {
                    if (!Trusted(req)) { ReplyText(res, 403, "Forbidden"); return; }
                    string body = ReadBody(req, 400) ?? "";
                    StringBuilder sb = new StringBuilder();
                    foreach (char ch in body) if (ch >= ' ' && ch != 127) sb.Append(ch);
                    if (sb.Length > 0) Log(sb.ToString());
                    ReplyText(res, 200, "ok");
                    return;
                }

                ReplyText(res, 404, "Not found");
            }
            catch (Exception)
            {
                try { res.Abort(); } catch { }
            }
        }

        async Task WsLoop(WebSocket ws)
        {
            HashSet<int> keys = new HashSet<int>();
            HashSet<int> buttons = new HashSet<int>();
            Client me = new Client();
            me.Ws = ws;
            lock (stateLock) { clients.Add(me); everConnected = true; lastMainGone = DateTime.UtcNow; }
            byte[] buf = new byte[65536];
            try
            {
                await SendTo(me, "mon " + Native.MonitorsJson(true));
                while (ws.State == WebSocketState.Open)
                {
                    int count = 0;
                    WebSocketReceiveResult r;
                    do
                    {
                        r = await ws.ReceiveAsync(new ArraySegment<byte>(buf, count, buf.Length - count), CancellationToken.None);
                        count += r.Count;
                    } while (!r.EndOfMessage && count < buf.Length);
                    if (r.MessageType == WebSocketMessageType.Close || !r.EndOfMessage) break;
                    if (r.MessageType != WebSocketMessageType.Text) continue;
                    string msg = Encoding.UTF8.GetString(buf, 0, count);
                    foreach (string line in msg.Split('\n'))
                    {
                        if (line.StartsWith("hello "))
                        {
                            int k;
                            if (int.TryParse(line.Substring(6).Trim(), out k) && k >= 1 && k <= 16)
                            {
                                lock (stateLock) { me.Screen = k; if (k > 1) lastMainGone = DateTime.UtcNow; }
                                Log(k == 1 ? "Host window connected." : "Screen " + k + " window connected.");
                                await Broadcast(LiveList(), false);
                            }
                            continue;
                        }
                        string reply = null;
                        try { reply = Exec(line, keys, buttons); } catch { }
                        if (reply != null) await SendTo(me, reply);
                    }
                }
            }
            catch { }
            ReleaseAll(keys, buttons);
            try { ws.Abort(); ws.Dispose(); } catch { }
            lock (stateLock) { clients.Remove(me); if (me.Screen <= 1) lastMainGone = DateTime.UtcNow; }
            if (me.Screen > 0) Log(me.Screen == 1 ? "Host window closed." : "Screen " + me.Screen + " window closed.");
            await Broadcast(LiveList(), false);
        }

        // Query values, always decoded as UTF-8 (file names can contain any language).
        static string Query(HttpListenerRequest req, string key)
        {
            string q = req.Url.Query;
            if (q.StartsWith("?")) q = q.Substring(1);
            foreach (string pair in q.Split('&'))
            {
                int eq = pair.IndexOf('=');
                if (eq <= 0 || pair.Substring(0, eq) != key) continue;
                try { return Uri.UnescapeDataString(pair.Substring(eq + 1)); } catch { return ""; }
            }
            return "";
        }

        // Things the viewer sends over: files for the desktop, or text / a picture for the clipboard.
        // They arrive in pieces: start, data (many times), finish.
        void HandleTransfer(HttpListenerRequest req, HttpListenerResponse res, string path)
        {
            string id = Query(req, "id");
            if (!Regex.IsMatch(id, "^[0-9a-f]{8,40}$")) { ReplyText(res, 400, "Bad id"); return; }
            string part = Path.Combine(incomingDir, id + ".part");

            if (path == "/api/xfer/start")
            {
                Directory.CreateDirectory(incomingDir);
                File.WriteAllBytes(part, new byte[0]);
                ReplyText(res, 200, "ok");
                return;
            }
            if (path == "/api/xfer/cancel")
            {
                try { File.Delete(part); } catch { }
                ReplyText(res, 200, "ok");
                return;
            }
            if (!File.Exists(part)) { ReplyText(res, 404, "No such transfer"); return; }

            if (path == "/api/xfer/data")
            {
                long len = req.ContentLength64;
                if (len < 0 || len > 16000000) { ReplyText(res, 400, "Bad piece"); return; }
                long total;
                using (FileStream fs = new FileStream(part, FileMode.Append, FileAccess.Write))
                {
                    req.InputStream.CopyTo(fs);
                    total = fs.Length;
                }
                if (total > MaxFileBytes) { try { File.Delete(part); } catch { } ReplyText(res, 413, "Too big"); return; }
                ReplyText(res, 200, "ok");
                return;
            }

            if (path == "/api/xfer/finish")
            {
                string kind = Query(req, "kind");
                try
                {
                    long size = new FileInfo(part).Length;
                    if (kind == "file")
                    {
                        string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                        string dest = Native.UniquePath(desktop, Native.SafeFileName(Query(req, "name")));
                        File.Move(part, dest);
                        Native.MarkDownloaded(dest);
                        Log("Received a file and saved it on the desktop: " + Path.GetFileName(dest) + " (" + size + " bytes)");
                        ReplyText(res, 200, Path.GetFileName(dest));
                    }
                    else if (kind == "clip-text")
                    {
                        if (size > MaxClipTextBytes) { ReplyText(res, 413, "Too big"); return; }
                        bool ok = Native.SetClipboard(File.ReadAllText(part, Encoding.UTF8), null);
                        if (ok) Log("Clipboard set from the viewer (text).");
                        ReplyText(res, ok ? 200 : 500, ok ? "ok" : "The clipboard is busy");
                    }
                    else if (kind == "clip-image")
                    {
                        if (size > MaxClipImageBytes) { ReplyText(res, 413, "Too big"); return; }
                        bool ok = Native.SetClipboard(null, File.ReadAllBytes(part));
                        if (ok) Log("Clipboard set from the viewer (picture).");
                        ReplyText(res, ok ? 200 : 500, ok ? "ok" : "That picture could not be used");
                    }
                    else ReplyText(res, 400, "Bad kind");
                }
                catch (Exception)
                {
                    ReplyText(res, 500, "Could not save it");
                }
                finally
                {
                    try { if (File.Exists(part)) File.Delete(part); } catch { }
                }
                return;
            }
            ReplyText(res, 404, "Not found");
        }

        static void ReleaseAll(HashSet<int> keys, HashSet<int> buttons)
        {
            foreach (int k in keys) { try { Native.Key(k & 0xFF, false, (k & 0x100) != 0); } catch { } }
            foreach (int b in buttons) { try { Native.Button(b, false); } catch { } }
            keys.Clear(); buttons.Clear();
        }

        static double Num(string s) { return double.Parse(s, NumberStyles.Float, CultureInfo.InvariantCulture); }

        string Exec(string line, HashSet<int> keys, HashSet<int> buttons)
        {
            string[] p = line.Trim().Split(' ');
            if (p.Length == 0 || p[0].Length == 0) return null;
            switch (p[0])
            {
                case "m":
                    if (p.Length >= 4) Native.MoveTo(Num(p[1]), Num(p[2]), int.Parse(p[3]));
                    return null;
                case "b":
                    if (p.Length >= 3)
                    {
                        int b = int.Parse(p[1]); bool down = p[2] == "1";
                        if (b < 0 || b > 4) return null;
                        if (down) buttons.Add(b); else buttons.Remove(b);
                        Native.Button(b, down);
                    }
                    return null;
                case "w":
                    if (p.Length >= 3) Native.Wheel(int.Parse(p[1]), int.Parse(p[2]));
                    return null;
                case "k":
                    if (p.Length >= 4)
                    {
                        int vk = int.Parse(p[1]); bool down = p[2] == "1"; bool ext = p[3] == "1";
                        if (vk < 1 || vk > 254) return null;
                        int id = vk | (ext ? 0x100 : 0);
                        if (down) keys.Add(id); else keys.Remove(id);
                        Native.Key(vk, down, ext);
                    }
                    return null;
                case "t":
                    if (p.Length >= 2 && p[1].Length <= 40000) Native.TypeText(Encoding.UTF8.GetString(Convert.FromBase64String(p[1])));
                    return null;
                case "r":
                    ReleaseAll(keys, buttons);
                    return null;
                case "cal":
                    Native.ShowMarkers(2200);
                    return "cal " + Native.MonitorsJson(true);
                case "mon":
                    return "mon " + Native.MonitorsJson(true);
                case "ping":
                    return "pong";
            }
            return null;
        }
    }
}
'@

Add-Type -TypeDefinition $source -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
[RemoteDesktopHost.Native]::InitDpi()

$monitorCount = [Math]::Max(1, ([RemoteDesktopHost.Native]::Monitors($true)).Count)
$instances = if ($Manual) { 1 } else { $monitorCount }

$server = New-Object RemoteDesktopHost.Server($Port, $htmlPath, $configPath, (-not $Manual), $instances)
try {
    $server.Start()
} catch {
    Write-Host ""
    Write-Host "Couldn't start on port $Port. The host is probably already running" -ForegroundColor Yellow
    Write-Host "(look for the 'Remote Desktop Host' window), or another program is using that port." -ForegroundColor Yellow
    exit 1
}

[RemoteDesktopHost.Native]::KeepAwake($true)

Write-Host ""
Write-Host "  Remote Desktop host is running" -ForegroundColor Green
Write-Host "  Host page (this PC only): $($server.Url)"
Write-Host "  Leave this window and the host window open. Close either one to stop."
Write-Host ""

$started = @()
if (-not $NoBrowser) {
    $exe = $Browser
    if (-not $exe) {
        $candidates = @(
            "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
            "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
            "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
            "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
            "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
        )
        $exe = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    }
    if ($exe) {
        # A browser only auto-shares one fixed screen per running copy, so every monitor gets its own small
        # browser window (each with its own profile folder). Window 1 is the main one you see; the others
        # start minimised and just capture their monitor.
        for ($k = 1; $k -le $instances; $k++) {
            $profileDir = Join-Path $ConfigDir ($(if ($k -eq 1) { 'browser-profile' } else { "browser-profile-$k" }))
            $browserArgs = @(
                "--app=$($server.Url)?s=$k",
                "--user-data-dir=`"$profileDir`"",
                '--no-first-run', '--no-default-browser-check',
                '--disable-background-timer-throttling',
                '--disable-renderer-backgrounding',
                '--disable-backgrounding-occluded-windows',
                '--disable-features=CalculateNativeWinOcclusion',
                '--autoplay-policy=no-user-gesture-required'
            )
            if ($k -eq 1) { $browserArgs += '--window-size=640,860' } else { $browserArgs += '--window-size=460,560' }
            if (-not $Manual) {
                if ($k -eq 1) {
                    # Shares the first screen, with the PC's sound, without asking.
                    $browserArgs += '--use-fake-ui-for-media-stream'
                } else {
                    # Chrome and Edge call the monitors "Screen 1", "Screen 2"... in their share dialog.
                    $browserArgs += "--auto-select-desktop-capture-source=`"Screen $k`""
                }
            }
            if ($k -eq 1) {
                $started += Start-Process -FilePath $exe -ArgumentList $browserArgs -PassThru
            } else {
                $started += Start-Process -FilePath $exe -ArgumentList $browserArgs -PassThru -WindowStyle Minimized
            }
        }
        if ($instances -gt 1) { Write-Host "  Sharing $instances monitors (one small window each; the extra ones start minimised)." }
    } else {
        Write-Host "  Chrome or Edge wasn't found. Open $($server.Url) in a Chromium browser yourself." -ForegroundColor Yellow
    }
}

try {
    while (-not $server.ShouldExit) { Start-Sleep -Milliseconds 1000 }
    Write-Host "  Host window was closed - stopping."
} finally {
    $server.Stop()
    [RemoteDesktopHost.Native]::KeepAwake($false)
    # Close the capture windows this script opened.
    foreach ($p in $started) {
        try { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch { }
    }
}
