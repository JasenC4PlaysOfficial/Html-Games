<#
  Remote Desktop - host
  ---------------------
  Runs on the PC you want to control. It:
    * copies the screen itself and sends it, encrypted, to whoever signs in with the Host ID and password
    * turns the viewer's mouse / keyboard messages into real input (SendInput)
    * runs Cloudflare's tunnel program (cloudflared) so the PC can be reached from other networks as
      ordinary https traffic, without opening any port on your router
    * keeps the PC awake while it is running

  It listens on 127.0.0.1 only:
    port        the host page for this PC (settings and status)
    port + 1    the viewer's door. This is the only thing the tunnel can reach, and it answers nothing
                but the encrypted, password-protected viewer connection.

  Start it with Start-Host.bat.
#>
param(
    [int]$Port = 47821,
    [switch]$NoBrowser,
    [switch]$NoTunnel,
    [string]$Cloudflared = '',
    [string]$ConfigDir = (Join-Path $env:LOCALAPPDATA 'RemoteDesktopHost')
)

$ErrorActionPreference = 'Stop'

$htmlPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'index.html'
if (-not (Test-Path -LiteralPath $htmlPath)) {
    Write-Host "Can't find index.html next to the host folder ($htmlPath)." -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $ConfigDir)) { New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null }

$source = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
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
using System.Web.Script.Serialization;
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
        [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);

        const uint MOUSE_MOVE = 0x0001, MOUSE_ABSOLUTE = 0x8000, MOUSE_VIRTUALDESK = 0x4000, MOUSE_WHEEL = 0x0800, MOUSE_HWHEEL = 0x1000;
        const uint KEY_EXTENDED = 0x0001, KEY_UP = 0x0002, KEY_UNICODE = 0x0004;
        static readonly uint[] BtnDown = { 0x0002, 0x0020, 0x0008, 0x0080, 0x0080 };
        static readonly uint[] BtnUp = { 0x0004, 0x0040, 0x0010, 0x0100, 0x0100 };

        static readonly object monLock = new object();
        static List<Mon> monCache;
        static DateTime monCacheAt = DateTime.MinValue;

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
    }

    // ====================================================================================================
    //  The host proper. It captures the screen itself and talks to the viewer over one encrypted
    //  WebSocket, which reaches this PC from outside through a Cloudflare tunnel.
    // ====================================================================================================

    public class Config
    {
        public string HostId = "", Name = "", KeyHex = "", Raw = "null";
        public byte[] Key = new byte[0];
        public bool ViewOnly, Valid;
    }

    static class Gdi
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct BITMAPINFO
        {
            public int biSize, biWidth, biHeight;
            public short biPlanes, biBitCount;
            public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
            public uint colors;
        }
        [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] public struct CURSORINFO { public int cbSize; public int flags; public IntPtr hCursor; public POINT pt; }

        [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hwnd);
        [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
        [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
        [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr dc);
        [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFO bmi, uint usage, out IntPtr bits, IntPtr section, uint offset);
        [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
        [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
        [DllImport("gdi32.dll")] public static extern bool BitBlt(IntPtr dst, int x, int y, int w, int h, IntPtr src, int sx, int sy, uint rop);
        [DllImport("gdi32.dll")] public static extern bool GdiFlush();
        [DllImport("user32.dll")] public static extern bool GetCursorInfo(ref CURSORINFO ci);
        [DllImport("user32.dll")] public static extern IntPtr LoadCursor(IntPtr inst, IntPtr name);
        [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] public static extern int memcmp(IntPtr a, IntPtr b, UIntPtr count);
    }

    // Copies one monitor's picture into memory. Two buffers take turns, so the newest picture can be
    // compared with the one the viewer already has.
    class Grabber : IDisposable
    {
        IntPtr screenDc, memDc, oldBmp;
        readonly IntPtr[] dib = new IntPtr[2];
        readonly IntPtr[] bits = new IntPtr[2];
        int cur;
        public int W, H, Stride;

        public IntPtr Cur { get { return bits[cur]; } }
        public IntPtr Prev { get { return bits[1 - cur]; } }
        public void Swap() { cur = 1 - cur; }

        public void Resize(int w, int h)
        {
            Free();
            screenDc = Gdi.GetDC(IntPtr.Zero);
            memDc = Gdi.CreateCompatibleDC(screenDc);
            if (screenDc == IntPtr.Zero || memDc == IntPtr.Zero) { Free(); throw new InvalidOperationException("no screen"); }
            Gdi.BITMAPINFO bmi = new Gdi.BITMAPINFO();
            bmi.biSize = 40; bmi.biWidth = w; bmi.biHeight = -h; bmi.biPlanes = 1; bmi.biBitCount = 32;
            for (int i = 0; i < 2; i++)
            {
                IntPtr p;
                dib[i] = Gdi.CreateDIBSection(screenDc, ref bmi, 0, out p, IntPtr.Zero, 0);
                bits[i] = p;
                if (dib[i] == IntPtr.Zero || p == IntPtr.Zero) { Free(); throw new InvalidOperationException("no memory for the picture"); }
            }
            W = w; H = h; Stride = w * 4; cur = 0;
        }

        public bool Grab(int x, int y)
        {
            if (W == 0) return false;
            IntPtr before = Gdi.SelectObject(memDc, dib[cur]);
            if (oldBmp == IntPtr.Zero) oldBmp = before;
            bool ok = Gdi.BitBlt(memDc, 0, 0, W, H, screenDc, x, y, 0x00CC0020 | 0x40000000);
            Gdi.GdiFlush();
            return ok;
        }

        void Free()
        {
            if (memDc != IntPtr.Zero && oldBmp != IntPtr.Zero) Gdi.SelectObject(memDc, oldBmp);
            oldBmp = IntPtr.Zero;
            for (int i = 0; i < 2; i++) { if (dib[i] != IntPtr.Zero) Gdi.DeleteObject(dib[i]); dib[i] = IntPtr.Zero; bits[i] = IntPtr.Zero; }
            if (memDc != IntPtr.Zero) Gdi.DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) Gdi.ReleaseDC(IntPtr.Zero, screenDc);
            memDc = IntPtr.Zero; screenDc = IntPtr.Zero; W = 0; H = 0;
        }

        public void Dispose() { Free(); }
    }

    // ---------------------------------------------------------------- sound
    // Windows can hand a program a copy of whatever an output device is playing ("loopback"). Nothing has to
    // be installed and nothing changes on the PC: it keeps playing through its own speakers as before.
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorCom { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int stateMask, out IntPtr devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object obj);
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr props);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }

    [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioClient
    {
        [PreserveSig] int Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr sessionGuid);
        [PreserveSig] int GetBufferSize(out uint frames);
        [PreserveSig] int GetStreamLatency(out long latency);
        [PreserveSig] int GetCurrentPadding(out uint padding);
        [PreserveSig] int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
        [PreserveSig] int GetMixFormat(out IntPtr format);
        [PreserveSig] int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
        [PreserveSig] int Start();
        [PreserveSig] int Stop();
        [PreserveSig] int Reset();
        [PreserveSig] int SetEventHandle(IntPtr handle);
        [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }

    [ComImport, Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioCaptureClient
    {
        [PreserveSig] int GetBuffer(out IntPtr data, out uint frames, out uint flags, out long devicePosition, out long qpcPosition);
        [PreserveSig] int ReleaseBuffer(uint frames);
        [PreserveSig] int GetNextPacketSize(out uint frames);
    }

    // Listens to the PC's default output device while a viewer wants sound, and hands the session small pieces
    // of it: stereo, at most 48000 samples a second, squeezed 4:1 (IMA ADPCM) so it stays light on the connection.
    class SoundTap
    {
        const int ChunkMs = 10;
        static readonly int[] StepTab = {
            7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
            130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060,
            1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
            7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767 };
        static readonly int[] IdxTab = { -1, -1, -1, -1, 2, 4, 6, 8 };
        static int streamIds;

        readonly Session owner;
        volatile bool stop;
        // the piece being put together
        short[] chunk; int chunkFrames, chunkCap; long chunkPos;
        int predL, predR, idxL, idxR, quietFrames;
        int rate, streamId;
        // the last packet Windows handed over, in whichever shape the device uses
        float[] fb = new float[0]; short[] sb = new short[0]; byte[] bb = new byte[0]; int mode;

        public SoundTap(Session owner) { this.owner = owner; }

        public void Start()
        {
            Thread t = new Thread(Run);
            t.IsBackground = true; t.Name = "sound";
            t.Priority = ThreadPriority.AboveNormal;   // tiny, regular work that must not wait behind the picture
            t.SetApartmentState(ApartmentState.MTA);
            t.Start();
        }
        public void Stop() { stop = true; }

        void Run()
        {
            while (!stop)
            {
                try { Listen(); } catch { }
                // No output device, or it changed (headphones plugged in, another device picked): look again shortly.
                for (int i = 0; i < 12 && !stop; i++) Thread.Sleep(100);
            }
        }

        static void Release(object o) { if (o != null) { try { Marshal.ReleaseComObject(o); } catch { } } }

        static bool SameDefault(IMMDeviceEnumerator en, string id)
        {
            IMMDevice d = null;
            try
            {
                string now;
                return en.GetDefaultAudioEndpoint(0, 0, out d) >= 0 && d != null && d.GetId(out now) >= 0 && now == id;
            }
            catch { return false; }
            finally { Release(d); }
        }

        void Listen()
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
            IMMDevice dev = null; object oClient = null, oCap = null; IntPtr fmt = IntPtr.Zero;
            IAudioClient ac = null; bool started = false;
            try
            {
                string devId;
                if (en.GetDefaultAudioEndpoint(0, 0, out dev) < 0 || dev == null || dev.GetId(out devId) < 0) return;
                Guid iidClient = new Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
                if (dev.Activate(ref iidClient, 23, IntPtr.Zero, out oClient) < 0 || oClient == null) return;
                ac = (IAudioClient)oClient;
                if (ac.GetMixFormat(out fmt) < 0 || fmt == IntPtr.Zero) return;
                int tag = (ushort)Marshal.ReadInt16(fmt, 0), ch = (ushort)Marshal.ReadInt16(fmt, 2), srcRate = Marshal.ReadInt32(fmt, 4);
                int align = (ushort)Marshal.ReadInt16(fmt, 12), bits = (ushort)Marshal.ReadInt16(fmt, 14);
                if (tag == 0xFFFE && (ushort)Marshal.ReadInt16(fmt, 16) >= 22) tag = Marshal.ReadInt32(fmt, 24) & 0xFFFF;
                if (tag == 3 && bits == 32) mode = 0;
                else if (tag == 1 && bits == 16) mode = 1;
                else if (tag == 1 && bits == 24) mode = 2;
                else if (tag == 1 && bits == 32) mode = 3;
                else return;
                if (ch < 1 || ch > 16 || align != ch * bits / 8 || srcRate < 8000 || srcRate > 768000) return;
                int decim = 1;
                while (srcRate / decim > 48000) decim++;
                rate = srcRate / decim;
                // shared mode, loopback, room for 0.4 s
                if (ac.Initialize(0, 0x00020000, 4000000, 0, fmt, IntPtr.Zero) < 0) return;
                Guid iidCap = new Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
                if (ac.GetService(ref iidCap, out oCap) < 0 || oCap == null) return;
                IAudioCaptureClient cc = (IAudioCaptureClient)oCap;
                if (ac.Start() < 0) return;
                started = true;

                streamId = Interlocked.Increment(ref streamIds) & 0xFF;
                chunkCap = Math.Max(80, rate * ChunkMs / 1000);
                chunk = new short[chunkCap * 2];
                chunkFrames = 0; predL = predR = idxL = idxR = quietFrames = 0;
                Stopwatch sw = Stopwatch.StartNew();
                long origin = 0, srcPos = 0, lastCheck = 0, lastData = 0;
                bool first = true;
                float sumL = 0, sumR = 0; int cnt = 0;

                while (!stop)
                {
                    Thread.Sleep(4);
                    uint next;
                    if (cc.GetNextPacketSize(out next) < 0) return;
                    while (next > 0 && !stop)
                    {
                        IntPtr data; uint frames, flags; long devPos, qpc;
                        if (cc.GetBuffer(out data, out frames, out flags, out devPos, out qpc) < 0) return;
                        if (frames == 0) { cc.ReleaseBuffer(0); break; }
                        try
                        {
                            // Where this packet belongs in time. When nothing plays, Windows sends nothing, so
                            // the clock - not the count of samples - says how long the silence was.
                            long at = qpc != 0
                                ? (long)(qpc * (double)srcRate / 10000000.0)
                                : (long)(Stopwatch.GetTimestamp() * (double)srcRate / Stopwatch.Frequency) - frames;
                            if (first || Math.Abs(at - origin - srcPos) > srcRate / 16)
                            {
                                Flush();
                                if (first) { origin = at; first = false; }
                                srcPos = at - origin; sumL = 0; sumR = 0; cnt = 0;
                            }
                            if ((flags & 2) != 0) { Flush(); sumL = 0; sumR = 0; cnt = 0; }   // marked as silence
                            else
                            {
                                int count = (int)frames * ch;
                                if (mode == 0) { if (fb.Length < count) fb = new float[count]; Marshal.Copy(data, fb, 0, count); }
                                else if (mode == 1) { if (sb.Length < count) sb = new short[count]; Marshal.Copy(data, sb, 0, count); }
                                else { int bytes = count * (bits / 8); if (bb.Length < bytes) bb = new byte[bytes]; Marshal.Copy(data, bb, 0, bytes); }
                                for (int i = 0; i < (int)frames; i++)
                                {
                                    int o = i * ch;
                                    float l = At(o), r = ch > 1 ? At(o + 1) : l;
                                    // surround: fold the centre and back speakers into left and right
                                    if (ch >= 6) { float c = At(o + 2) * 0.7f; l += c + At(o + 4) * 0.5f; r += c + At(o + 5) * 0.5f; }
                                    sumL += l; sumR += r;
                                    if (++cnt < decim) continue;
                                    Push(sumL / decim, sumR / decim, (srcPos + i) / decim);
                                    sumL = 0; sumR = 0; cnt = 0;
                                }
                                lastData = sw.ElapsedMilliseconds;
                            }
                            srcPos += frames;
                        }
                        finally { cc.ReleaseBuffer(frames); }
                        if (cc.GetNextPacketSize(out next) < 0) return;
                    }
                    long now = sw.ElapsedMilliseconds;
                    if (chunkFrames > 0 && now - lastData > 30) Flush();   // the end of a sound: don't sit on it
                    if (now - lastCheck > 2000) { lastCheck = now; if (!SameDefault(en, devId)) return; }
                }
            }
            finally
            {
                if (started) { try { ac.Stop(); } catch { } }
                if (fmt != IntPtr.Zero) Marshal.FreeCoTaskMem(fmt);
                Release(oCap); Release(oClient); Release(dev); Release(en);
            }
        }

        float At(int i)
        {
            if (mode == 0) return fb[i];
            if (mode == 1) return sb[i] / 32768f;
            if (mode == 2) { int o = i * 3; return (bb[o] | (bb[o + 1] << 8) | ((sbyte)bb[o + 2] << 16)) / 8388608f; }
            return BitConverter.ToInt32(bb, i * 4) / 2147483648f;
        }

        void Push(float l, float r, long pos)
        {
            if (chunkFrames == 0) chunkPos = pos;
            int a = (int)(l * 32767f), b = (int)(r * 32767f);
            chunk[chunkFrames * 2] = (short)(a > 32767 ? 32767 : a < -32768 ? -32768 : a);
            chunk[chunkFrames * 2 + 1] = (short)(b > 32767 ? 32767 : b < -32768 ? -32768 : b);
            if (++chunkFrames == chunkCap) Flush();
        }

        static int Code(int sample, ref int pred, ref int idx)
        {
            int step = StepTab[idx], diff = sample - pred, code = 0;
            if (diff < 0) { code = 8; diff = -diff; }
            int d = step >> 3;
            if (diff >= step) { code |= 4; diff -= step; d += step; }
            if (diff >= (step >> 1)) { code |= 2; diff -= step >> 1; d += step >> 1; }
            if (diff >= (step >> 2)) { code |= 1; d += step >> 2; }
            pred += (code & 8) != 0 ? -d : d;
            if (pred > 32767) pred = 32767; else if (pred < -32768) pred = -32768;
            idx += IdxTab[code & 7];
            if (idx < 0) idx = 0; else if (idx > 88) idx = 88;
            return code;
        }

        // type 4 | codec 1 | stream | 0 | u32 rate | u32 position | u16 frames | i16 u8 (left state) | i16 u8 (right state) | one byte per frame
        void Flush()
        {
            int n = chunkFrames;
            if (n == 0) return;
            chunkFrames = 0;
            byte[] pkt = new byte[20 + n];
            uint pos = (uint)(chunkPos & 0xFFFFFFFFL);
            pkt[0] = 4; pkt[1] = 1; pkt[2] = (byte)streamId;
            pkt[4] = (byte)(rate >> 24); pkt[5] = (byte)(rate >> 16); pkt[6] = (byte)(rate >> 8); pkt[7] = (byte)rate;
            pkt[8] = (byte)(pos >> 24); pkt[9] = (byte)(pos >> 16); pkt[10] = (byte)(pos >> 8); pkt[11] = (byte)pos;
            pkt[12] = (byte)(n >> 8); pkt[13] = (byte)n;
            pkt[14] = (byte)(predL >> 8); pkt[15] = (byte)predL; pkt[16] = (byte)idxL;
            pkt[17] = (byte)(predR >> 8); pkt[18] = (byte)predR; pkt[19] = (byte)idxR;
            bool quiet = true;
            for (int i = 0; i < n; i++)
            {
                int l = chunk[i * 2], r = chunk[i * 2 + 1];
                if (l > 3 || l < -3 || r > 3 || r < -3) quiet = false;
                pkt[20 + i] = (byte)(Code(l, ref predL, ref idxL) | (Code(r, ref predR, ref idxR) << 4));
            }
            // Nothing is playing: send nothing. The position in each piece keeps the viewer's timing right across the gap.
            if (quiet) { if (quietFrames > rate / 4) return; quietFrames += n; } else quietFrames = 0;
            if (!stop) owner.SendSound(pkt);
        }
    }

    // Encrypts and signs every message of a session: AES-256-CBC, then HMAC-SHA256 over a message
    // counter, the IV and the ciphertext. Each direction has its own keys and its own counter.
    class Sealer
    {
        readonly byte[] encKey;
        readonly HMACSHA256 mac;
        readonly Aes aes;
        readonly RandomNumberGenerator rng = RandomNumberGenerator.Create();
        long seq;

        public Sealer(byte[] encKey, byte[] macKey)
        {
            this.encKey = encKey;
            mac = new HMACSHA256(macKey);
            aes = Aes.Create();
            aes.Mode = CipherMode.CBC; aes.Padding = PaddingMode.PKCS7;
        }

        byte[] Tag(byte[] buf, int len)
        {
            byte[] n = new byte[8];
            long s = seq;
            for (int i = 7; i >= 0; i--) { n[i] = (byte)(s & 0xFF); s >>= 8; }
            mac.Initialize();
            mac.TransformBlock(n, 0, 8, null, 0);
            mac.TransformFinalBlock(buf, 0, len);
            return mac.Hash;
        }

        public byte[] Seal(byte[] plain, int len)
        {
            byte[] iv = new byte[16];
            rng.GetBytes(iv);
            byte[] ct;
            using (ICryptoTransform t = aes.CreateEncryptor(encKey, iv)) ct = t.TransformFinalBlock(plain, 0, len);
            byte[] msg = new byte[16 + ct.Length + 32];
            Buffer.BlockCopy(iv, 0, msg, 0, 16);
            Buffer.BlockCopy(ct, 0, msg, 16, ct.Length);
            byte[] tag = Tag(msg, 16 + ct.Length);
            Buffer.BlockCopy(tag, 0, msg, 16 + ct.Length, 32);
            seq++;
            return msg;
        }

        // Returns null when the message was not made by the other side of this session, or is out of order.
        public byte[] Open(byte[] msg, int len)
        {
            if (len < 16 + 16 + 32 || (len - 48) % 16 != 0) return null;
            byte[] tag = Tag(msg, len - 32);
            int diff = 0;
            for (int i = 0; i < 32; i++) diff |= tag[i] ^ msg[len - 32 + i];
            if (diff != 0) return null;
            seq++;
            byte[] iv = new byte[16];
            Buffer.BlockCopy(msg, 0, iv, 0, 16);
            using (ICryptoTransform t = aes.CreateDecryptor(encKey, iv)) return t.TransformFinalBlock(msg, 16, len - 48);
        }
    }

    class Xfer
    {
        public string Id, Kind, Name, Part;
        public long Size, Got;
        public bool Paste;
        public FileStream Fs;
    }

    // One connected viewer.
    class Session
    {
        const int Tile = 64, MaxRunTiles = 15, MaxStripTiles = 4, MaxMessage = 524288;
        const long MaxFileBytes = 2147483648L, MaxClipTextBytes = 8000000L, MaxClipImageBytes = 64000000L;
        static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
        static readonly ImageCodecInfo JpegCodec = FindJpeg();
        static readonly ParallelOptions ParOpts = MakeParOpts();
        static readonly int[] CurIds = { 32512, 32513, 32514, 32515, 32642, 32643, 32644, 32645, 32646, 32648, 32649, 32650, 32651 };
        static readonly string[] CurCss = { "default", "text", "wait", "crosshair", "nwse-resize", "nesw-resize", "ew-resize", "ns-resize", "move", "not-allowed", "pointer", "progress", "help" };
        static IntPtr[] curHandles;

        readonly HostApp host;
        readonly WebSocket ws;
        readonly object sendLock = new object(), inputLock = new object();
        readonly byte[] rbuf = new byte[MaxMessage];
        readonly HashSet<int> keys = new HashSet<int>();
        readonly HashSet<int> buttons = new HashSet<int>();
        readonly Dictionary<string, Xfer> xfers = new Dictionary<string, Xfer>();
        readonly JavaScriptSerializer json = new JavaScriptSerializer();
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly long[] sendAt = new long[64];
        Sealer tx, rx;
        volatile bool closed, forceKey = true, blocked, monDirty;
        volatile int screen = -1;
        volatile string quality = "auto";
        volatile int autoQ = 68, autoScale = 1, window = 3;
        long bestRtt = long.MaxValue, bestRttAt;
        int sentFrames, ackedFrames, lastInputTick;
        long statStart, statBytes; int statFrames;
        readonly Queue<byte[]> soundQ = new Queue<byte[]>();
        SoundTap sound;
        Thread soundTx;
        volatile int fps, kbps;

        public bool Counted = true;
        public bool Authed;
        public readonly DateTime Since = DateTime.UtcNow;
        public int Fps { get { return clock.ElapsedMilliseconds - statStart > 2500 ? 0 : fps; } }
        public int Kbps { get { return clock.ElapsedMilliseconds - statStart > 2500 ? 0 : kbps; } }
        public int Screen { get { return screen; } }

        public Session(HostApp host, WebSocket ws) { this.host = host; this.ws = ws; }

        static ImageCodecInfo FindJpeg()
        {
            foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) if (c.MimeType == "image/jpeg") return c;
            return null;
        }
        static ParallelOptions MakeParOpts()
        {
            ParallelOptions o = new ParallelOptions();
            o.MaxDegreeOfParallelism = Math.Max(1, Math.Min(4, Environment.ProcessorCount - 1));
            return o;
        }

        // ---------------------------------------------------------------- sending and receiving

        bool SendRaw(byte[] data, WebSocketMessageType type)
        {
            lock (sendLock)
            {
                if (closed) return false;
                try
                {
                    if (ws.SendAsync(new ArraySegment<byte>(data), type, true, CancellationToken.None).Wait(20000)) return true;
                }
                catch { }
                Abort();
                return false;
            }
        }

        // Sealing happens inside the lock so the message counter always matches the order on the wire.
        bool SendSealed(byte[] plain, int len)
        {
            lock (sendLock)
            {
                if (closed || tx == null) return false;
                return SendRaw(tx.Seal(plain, len), WebSocketMessageType.Binary);
            }
        }

        bool SendJson(string text)
        {
            byte[] body = Encoding.UTF8.GetBytes(text);
            byte[] plain = new byte[body.Length + 1];
            plain[0] = 1;
            Buffer.BlockCopy(body, 0, plain, 1, body.Length);
            return SendSealed(plain, plain.Length);
        }

        bool Receive(int timeoutMs, out int len, out WebSocketMessageType type)
        {
            len = 0; type = WebSocketMessageType.Close;
            using (CancellationTokenSource cts = new CancellationTokenSource(timeoutMs))
            {
                while (true)
                {
                    if (len >= rbuf.Length) return false;
                    WebSocketReceiveResult r;
                    try { r = ws.ReceiveAsync(new ArraySegment<byte>(rbuf, len, rbuf.Length - len), cts.Token).Result; }
                    catch { return false; }
                    if (r.MessageType == WebSocketMessageType.Close) return false;
                    len += r.Count; type = r.MessageType;
                    if (r.EndOfMessage) return true;
                }
            }
        }

        Dictionary<string, object> Parse(string text)
        {
            try { return json.Deserialize<Dictionary<string, object>>(text); } catch { return null; }
        }
        static string Str(Dictionary<string, object> m, string k)
        {
            object o;
            return (m != null && m.TryGetValue(k, out o) && o is string) ? (string)o : "";
        }
        static bool Has(Dictionary<string, object> m, string k)
        {
            object o;
            return m.TryGetValue(k, out o) && o != null && !(o is string) && !(o is bool);
        }
        static double Num(Dictionary<string, object> m, string k)
        {
            object o;
            if (m.TryGetValue(k, out o) && o != null && !(o is string))
            {
                try
                {
                    double d = Convert.ToDouble(o, Inv);
                    if (!double.IsNaN(d) && !double.IsInfinity(d)) return d;
                }
                catch { }
            }
            return 0;
        }
        static int Int(Dictionary<string, object> m, string k) { return (int)Math.Max(-1e9, Math.Min(1e9, Num(m, k))); }

        public void Abort()
        {
            closed = true;
            try { ws.Abort(); } catch { }
            wake.Set();
        }

        // ---------------------------------------------------------------- sound (only while the viewer asks for it)

        void SetSound(bool on)
        {
            lock (soundQ)
            {
                if (on && sound == null && !closed)
                {
                    sound = new SoundTap(this);
                    sound.Start();
                    if (soundTx == null)
                    {
                        soundTx = new Thread(SoundSendLoop);
                        soundTx.IsBackground = true; soundTx.Name = "sound-send";
                        soundTx.Priority = ThreadPriority.AboveNormal;
                        soundTx.Start();
                    }
                }
                else if (!on && sound != null) { sound.Stop(); sound = null; soundQ.Clear(); }
            }
        }

        // Called by the listening thread. It must never wait for the network, so pieces queue up here.
        public void SendSound(byte[] pkt)
        {
            lock (soundQ)
            {
                if (sound == null) return;
                // The connection can't keep up: throw away what is waiting rather than play it late.
                if (soundQ.Count >= 40) soundQ.Clear();
                soundQ.Enqueue(pkt);
                Monitor.Pulse(soundQ);
            }
        }

        void SoundSendLoop()
        {
            while (!closed)
            {
                byte[] pkt = null;
                lock (soundQ)
                {
                    if (soundQ.Count == 0) Monitor.Wait(soundQ, 500);
                    if (soundQ.Count > 0) pkt = soundQ.Dequeue();
                }
                if (pkt != null) SendSealed(pkt, pkt.Length);
            }
        }

        // Tells the viewer why, then hangs up.
        public void Bye(string reason)
        {
            SendJson("{\"t\":\"bye\",\"reason\":\"" + reason + "\"}");
            Thread t = new Thread(delegate() { Thread.Sleep(300); Abort(); });
            t.IsBackground = true; t.Start();
        }

        // ---------------------------------------------------------------- the session itself

        public void Run()
        {
            try
            {
                Native.ThreadDpi();
                int wait = host.LockedSeconds();
                if (wait > 0)
                {
                    SendRaw(Encoding.UTF8.GetBytes("{\"t\":\"no\",\"reason\":\"locked\",\"wait\":" + wait + "}"), WebSocketMessageType.Text);
                    Thread.Sleep(400);
                    return;
                }
                string nonce = HostApp.RandHex(16);
                SendRaw(Encoding.UTF8.GetBytes("{\"t\":\"hello\",\"v\":2,\"nonce\":\"" + nonce + "\"}"), WebSocketMessageType.Text);
                int len; WebSocketMessageType type;
                if (!Receive(15000, out len, out type) || type != WebSocketMessageType.Text) return;
                Dictionary<string, object> m = Parse(Encoding.UTF8.GetString(rbuf, 0, len));
                string cnonce = Str(m, "cnonce"), mac = Str(m, "mac");
                Config cfg = host.Cfg;
                if (m == null || !cfg.Valid || Str(m, "t") != "auth") return;
                if (!Regex.IsMatch(cnonce, "^[0-9a-f]{16,64}$") || !Regex.IsMatch(mac, "^[0-9a-f]{64}$")) return;
                if (host.LockedSeconds() > 0) return;
                string who = cfg.HostId + "|" + nonce + "|" + cnonce;
                if (!HostApp.SameText(mac, HostApp.Hex(HostApp.Hmac(cfg.Key, "rd2|c|" + who))))
                {
                    host.AuthFailed();
                    SendRaw(Encoding.UTF8.GetBytes("{\"t\":\"no\",\"reason\":\"bad\"}"), WebSocketMessageType.Text);
                    Thread.Sleep(400);
                    return;
                }
                tx = new Sealer(HostApp.Hmac(cfg.Key, "rd2|key|h-enc|" + nonce + "|" + cnonce), HostApp.Hmac(cfg.Key, "rd2|key|h-mac|" + nonce + "|" + cnonce));
                rx = new Sealer(HostApp.Hmac(cfg.Key, "rd2|key|c-enc|" + nonce + "|" + cnonce), HostApp.Hmac(cfg.Key, "rd2|key|c-mac|" + nonce + "|" + cnonce));
                if (!SendRaw(Encoding.UTF8.GetBytes("{\"t\":\"ok\",\"mac\":\"" + HostApp.Hex(HostApp.Hmac(cfg.Key, "rd2|h|" + who)) + "\"}"), WebSocketMessageType.Text)) return;
                Authed = true;
                lastInputTick = Environment.TickCount;
                host.SetViewer(this);
                PushInfo();
                Thread cap = new Thread(CaptureLoop);
                cap.IsBackground = true; cap.Name = "capture";
                cap.Start();

                while (!closed)
                {
                    if (!Receive(30000, out len, out type)) break;
                    if (type != WebSocketMessageType.Binary) break;
                    byte[] plain = rx.Open(rbuf, len);
                    if (plain == null || plain.Length < 1) break;
                    if (plain[0] == 1)
                    {
                        Dictionary<string, object> d = Parse(Encoding.UTF8.GetString(plain, 1, plain.Length - 1));
                        if (d != null) OnControl(d);
                    }
                    else if (plain[0] == 3) OnChunk(plain);
                }
            }
            catch { }
            finally
            {
                Abort();
                SetSound(false);
                ReleaseAll();
                DropTransfers();
                host.SessionEnded(this);
                try { ws.Dispose(); } catch { }
            }
        }

        public void ReleaseAll()
        {
            lock (inputLock)
            {
                foreach (int k in keys) { try { Native.Key(k & 0xFF, false, (k & 0x100) != 0); } catch { } }
                foreach (int b in buttons) { try { Native.Button(b, false); } catch { } }
                keys.Clear(); buttons.Clear();
            }
        }

        void Touched() { lastInputTick = Environment.TickCount; wake.Set(); }

        void OnControl(Dictionary<string, object> m)
        {
            bool can = !host.Cfg.ViewOnly;
            switch (Str(m, "t"))
            {
                case "p":
                    SendJson("{\"t\":\"pp\",\"ts\":" + Num(m, "ts").ToString("R", Inv) + "}");
                    break;
                case "m":
                    if (can && Has(m, "x") && Has(m, "y")) { Native.MoveTo(Num(m, "x"), Num(m, "y"), screen); Touched(); }
                    break;
                case "b":
                {
                    int b = Int(m, "b"); bool down = Num(m, "d") != 0;
                    if (!can || b < 0 || b > 4) break;
                    lock (inputLock)
                    {
                        if (Has(m, "x") && Has(m, "y")) Native.MoveTo(Num(m, "x"), Num(m, "y"), screen);
                        if (down) buttons.Add(b); else buttons.Remove(b);
                        Native.Button(b, down);
                    }
                    Touched();
                    break;
                }
                case "w":
                    if (can) { Native.Wheel(Int(m, "dx"), Int(m, "dy")); Touched(); }
                    break;
                case "k":
                {
                    int vk = Int(m, "vk"); bool down = Num(m, "d") != 0, ext = Num(m, "e") != 0;
                    if (!can || vk < 1 || vk > 254) break;
                    lock (inputLock)
                    {
                        int id = vk | (ext ? 0x100 : 0);
                        if (down) keys.Add(id); else keys.Remove(id);
                        Native.Key(vk, down, ext);
                    }
                    Touched();
                    break;
                }
                case "t":
                {
                    string s = Str(m, "s");
                    if (can && s.Length > 0 && s.Length <= 5000) { Native.TypeText(s); Touched(); }
                    break;
                }
                case "r":
                    ReleaseAll();
                    break;
                case "scr":
                {
                    int i = Int(m, "i");
                    if (i >= 0 && i < 16 && i != screen) { screen = i; monDirty = true; Touched(); }
                    break;
                }
                case "q":
                {
                    string q = Str(m, "q");
                    if (q == "auto" || q == "max" || q == "high" || q == "mid" || q == "low" || q == "min") { quality = q; forceKey = true; PushInfo(); Touched(); }
                    break;
                }
                case "ack":
                {
                    int n = Int(m, "n");
                    if (n > ackedFrames && n <= sentFrames)
                    {
                        long rtt = clock.ElapsedMilliseconds - sendAt[n & 63];
                        // Judge the connection against its own best time, not a fixed number: a far-away viewer has
                        // a long round trip even when nothing is wrong. Slower than usual means pictures are piling
                        // up, so send fewer and slightly rougher ones; as quick as usual means there is room for more.
                        // Automatic never drops to half resolution: a blurry screen is worse than a few missed pictures.
                        long nowMs = clock.ElapsedMilliseconds;
                        if (rtt < bestRtt || nowMs - bestRttAt > 20000) { bestRtt = rtt; bestRttAt = nowMs; }
                        if (rtt > bestRtt * 2 + 150)
                        {
                            window = Math.Max(2, window * 2 / 3);
                            autoQ = Math.Max(52, autoQ - 4);
                        }
                        else if (rtt < bestRtt * 14 / 10 + 60)
                        {
                            if (window < 10) window++;
                            autoQ = Math.Min(80, autoQ + 3);
                        }
                        Interlocked.Exchange(ref ackedFrames, n);
                        wake.Set();
                    }
                    break;
                }
                case "au": SetSound(Num(m, "on") != 0); break;
                case "xs": TransferStart(m); break;
                case "xe": TransferEnd(Str(m, "id"), false); break;
                case "xc": TransferEnd(Str(m, "id"), true); break;
                case "bye": Abort(); break;
            }
        }

        // ---------------------------------------------------------------- what the viewer is told about this PC

        public void PushInfo()
        {
            if (!Authed) return;
            List<Mon> mons = Native.Monitors(false);
            StringBuilder sb = new StringBuilder("{\"t\":\"info\",\"info\":{\"mons\":[");
            for (int i = 0; i < mons.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append("{\"w\":").Append(mons[i].W).Append(",\"h\":").Append(mons[i].H).Append(",\"p\":").Append(mons[i].Primary ? "true" : "false").Append('}');
            }
            Config cfg = host.Cfg;
            sb.Append("],\"scr\":").Append(screen)
              .Append(",\"viewOnly\":").Append(cfg.ViewOnly ? "true" : "false")
              .Append(",\"blocked\":").Append(blocked ? "true" : "false")
              .Append(",\"q\":\"").Append(quality).Append("\"")
              .Append(",\"snd\":true")
              .Append(",\"name\":").Append(HostApp.J(cfg.Name.Length > 0 ? cfg.Name : cfg.HostId))
              .Append("}}");
            SendJson(sb.ToString());
        }

        // ---------------------------------------------------------------- the picture

        void CaptureLoop()
        {
            Grabber g = new Grabber();
            int cols = 0, rows = 0, monX = 0, monY = 0;
            bool[] dirty = null; byte[] tileQ = null;
            string monSig = "", curKey = "";
            long lastMonCheck = -100000, lastCap = -100000, lastChange = 0, lastCur = -100000;
            try
            {
                Native.ThreadDpi();
                while (!closed)
                {
                    // Never run ahead of the connection: wait until the viewer has caught up.
                    if (sentFrames - ackedFrames >= window) { wake.WaitOne(20); continue; }
                    long now = clock.ElapsedMilliseconds;
                    bool active = now - lastChange < 1500 || unchecked(Environment.TickCount - lastInputTick) < 1500;
                    long due = lastCap + (active ? 16 : 140);
                    if (now < due && !forceKey && !monDirty) { wake.WaitOne((int)Math.Min(due - now, 140)); continue; }

                    if (now - lastMonCheck > 2000 || forceKey || monDirty)
                    {
                        lastMonCheck = now; monDirty = false;
                        List<Mon> mons = Native.Monitors(true);
                        if (mons.Count == 0) { Thread.Sleep(400); continue; }
                        int idx = screen;
                        if (idx < 0 || idx >= mons.Count)
                        {
                            idx = 0;
                            for (int k = 0; k < mons.Count; k++) if (mons[k].Primary) { idx = k; break; }
                            screen = idx;
                        }
                        Mon mon = mons[idx];
                        StringBuilder sig = new StringBuilder().Append(idx);
                        foreach (Mon mm in mons) sig.Append('|').Append(mm.X).Append(',').Append(mm.Y).Append(',').Append(mm.W).Append(',').Append(mm.H);
                        if (sig.ToString() != monSig)
                        {
                            monSig = sig.ToString(); monX = mon.X; monY = mon.Y;
                            if (g.W != mon.W || g.H != mon.H)
                            {
                                g.Resize(mon.W, mon.H);
                                cols = (mon.W + Tile - 1) / Tile; rows = (mon.H + Tile - 1) / Tile;
                                dirty = new bool[cols * rows]; tileQ = new byte[cols * rows];
                            }
                            forceKey = true;
                            PushInfo();
                        }
                    }

                    lastCap = clock.ElapsedMilliseconds;
                    bool ok = false;
                    try { ok = g.Grab(monX, monY); } catch { }
                    if (!ok)
                    {
                        // The lock screen and administrator prompts live on a desktop that can't be copied.
                        if (!blocked) { blocked = true; PushInfo(); }
                        Thread.Sleep(700);
                        try { g.Resize(g.W > 0 ? g.W : 16, g.H > 0 ? g.H : 16); } catch { }
                        monSig = ""; forceKey = true;
                        continue;
                    }
                    if (blocked) { blocked = false; forceKey = true; PushInfo(); }

                    if (lastCap - lastCur >= 50) { if (SendCursor(monX, monY, g.W, g.H, ref curKey)) lastCur = lastCap; }

                    bool key = forceKey;
                    forceKey = false;
                    int n = 0;
                    if (key) { for (int i = 0; i < dirty.Length; i++) dirty[i] = true; n = dirty.Length; }
                    else n = Diff(g, cols, rows, dirty);

                    int q, scale;
                    if (n == 0)
                    {
                        // Nothing moved for a moment: resend the parts that went out blurry, this time sharp.
                        if (now - lastChange < 250 || sentFrames != ackedFrames) continue;
                        int target = RefineQuality();
                        int picked = 0;
                        for (int i = 0; i < tileQ.Length && picked < 220; i++) { if (tileQ[i] < target) { dirty[i] = true; picked++; } }
                        if (picked == 0) continue;
                        SendFrame(g, dirty, cols, rows, target, 1, false);
                        for (int i = 0; i < tileQ.Length; i++) if (dirty[i]) { tileQ[i] = (byte)target; dirty[i] = false; }
                        continue;
                    }
                    lastChange = clock.ElapsedMilliseconds;
                    MotionQuality(out q, out scale);
                    SendFrame(g, dirty, cols, rows, q, scale, key);
                    byte mark = (byte)(scale > 1 ? 1 : q);
                    for (int i = 0; i < tileQ.Length; i++) if (dirty[i]) tileQ[i] = mark;
                    g.Swap();
                }
            }
            catch { }
            finally
            {
                g.Dispose();
                Abort();
            }
        }

        void MotionQuality(out int q, out int scale)
        {
            switch (quality)
            {
                case "max": q = 85; scale = 1; break;
                case "high": q = 70; scale = 1; break;
                case "mid": q = 52; scale = 1; break;
                case "low": q = 50; scale = 2; break;
                case "min": q = 30; scale = 2; break;
                default: q = autoQ; scale = autoScale; break;
            }
        }
        int RefineQuality()
        {
            switch (quality)
            {
                case "max": return 93;
                case "mid": return 76;
                case "low": return 62;
                case "min": return 48;
                default: return 88;
            }
        }

        static int Diff(Grabber g, int cols, int rows, bool[] dirty)
        {
            IntPtr a = g.Cur, b = g.Prev;
            int stride = g.Stride, n = 0;
            for (int ty = 0; ty < rows; ty++)
            {
                int y0 = ty * Tile, th = Math.Min(Tile, g.H - y0), rowBase = ty * cols;
                if (Gdi.memcmp(IntPtr.Add(a, y0 * stride), IntPtr.Add(b, y0 * stride), (UIntPtr)(uint)(th * stride)) == 0)
                {
                    for (int tx = 0; tx < cols; tx++) dirty[rowBase + tx] = false;
                    continue;
                }
                for (int tx = 0; tx < cols; tx++)
                {
                    int x0 = tx * Tile, tw = Math.Min(Tile, g.W - x0);
                    bool d = false;
                    for (int y = 0; y < th; y++)
                    {
                        int off = (y0 + y) * stride + x0 * 4;
                        if (Gdi.memcmp(IntPtr.Add(a, off), IntPtr.Add(b, off), (UIntPtr)(uint)(tw * 4)) != 0) { d = true; break; }
                    }
                    dirty[rowBase + tx] = d;
                    if (d) n++;
                }
            }
            return n;
        }

        // Groups the changed squares into strips, so each strip can be compressed on its own processor core.
        static List<Rectangle> Rects(bool[] dirty, int cols, int rows, int w, int h)
        {
            List<Rectangle> done = new List<Rectangle>();
            List<int[]> open = new List<int[]>();
            for (int ty = 0; ty <= rows; ty++)
            {
                List<int[]> next = new List<int[]>();
                if (ty < rows)
                {
                    int tx = 0;
                    while (tx < cols)
                    {
                        if (!dirty[ty * cols + tx]) { tx++; continue; }
                        int c0 = tx;
                        while (tx < cols && dirty[ty * cols + tx] && tx - c0 < MaxRunTiles) tx++;
                        int[] hit = null;
                        foreach (int[] o in open) if (o[0] == c0 && o[1] == tx && ty - o[2] < MaxStripTiles) { hit = o; break; }
                        if (hit != null) { open.Remove(hit); hit[3] = ty + 1; next.Add(hit); }
                        else next.Add(new int[] { c0, tx, ty, ty + 1 });
                    }
                }
                foreach (int[] o in open)
                {
                    int x = o[0] * Tile, y = o[2] * Tile;
                    done.Add(new Rectangle(x, y, Math.Min(o[1] * Tile, w) - x, Math.Min(o[3] * Tile, h) - y));
                }
                open = next;
            }
            return done;
        }

        static byte[] Jpeg(IntPtr basePtr, int stride, Rectangle r, int quality, int scale)
        {
            using (Bitmap view = new Bitmap(r.Width, r.Height, stride, PixelFormat.Format32bppRgb, IntPtr.Add(basePtr, r.Y * stride + r.X * 4)))
            using (MemoryStream ms = new MemoryStream(r.Width * r.Height / 6 + 1024))
            using (EncoderParameters ep = new EncoderParameters(1))
            {
                ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)quality);
                if (scale <= 1) view.Save(ms, JpegCodec, ep);
                else
                {
                    int sw = (r.Width + scale - 1) / scale, sh = (r.Height + scale - 1) / scale;
                    using (Bitmap small = new Bitmap(sw, sh, PixelFormat.Format24bppRgb))
                    {
                        using (Graphics gr = Graphics.FromImage(small))
                        using (ImageAttributes ia = new ImageAttributes())
                        {
                            ia.SetWrapMode(WrapMode.TileFlipXY);
                            gr.CompositingMode = CompositingMode.SourceCopy;
                            gr.InterpolationMode = InterpolationMode.Bilinear;
                            gr.PixelOffsetMode = PixelOffsetMode.Half;
                            gr.DrawImage(view, new Rectangle(0, 0, sw, sh), 0, 0, r.Width, r.Height, GraphicsUnit.Pixel, ia);
                        }
                        small.Save(ms, JpegCodec, ep);
                    }
                }
                return ms.ToArray();
            }
        }

        static void Put16(byte[] b, ref int o, int v) { b[o++] = (byte)(v >> 8); b[o++] = (byte)v; }
        static void Put32(byte[] b, ref int o, uint v) { b[o++] = (byte)(v >> 24); b[o++] = (byte)(v >> 16); b[o++] = (byte)(v >> 8); b[o++] = (byte)v; }

        void SendFrame(Grabber g, bool[] dirty, int cols, int rows, int q, int scale, bool key)
        {
            List<Rectangle> rects = Rects(dirty, cols, rows, g.W, g.H);
            if (rects.Count == 0) return;
            byte[][] blobs = new byte[rects.Count][];
            IntPtr basePtr = g.Cur;
            int stride = g.Stride;
            Parallel.For(0, rects.Count, ParOpts, delegate(int i) { blobs[i] = Jpeg(basePtr, stride, rects[i], q, scale); });
            int total = 12;
            for (int i = 0; i < blobs.Length; i++) total += 12 + blobs[i].Length;
            byte[] msg = new byte[total];
            int o = 0;
            uint id = (uint)(sentFrames + 1);
            msg[o++] = 2;
            Put32(msg, ref o, id);
            msg[o++] = (byte)(key ? 1 : 0);
            Put16(msg, ref o, g.W); Put16(msg, ref o, g.H); Put16(msg, ref o, rects.Count);
            for (int i = 0; i < blobs.Length; i++)
            {
                Rectangle r = rects[i];
                Put16(msg, ref o, r.X); Put16(msg, ref o, r.Y); Put16(msg, ref o, r.Width); Put16(msg, ref o, r.Height);
                Put32(msg, ref o, (uint)blobs[i].Length);
                Buffer.BlockCopy(blobs[i], 0, msg, o, blobs[i].Length);
                o += blobs[i].Length;
            }
            sendAt[id & 63] = clock.ElapsedMilliseconds;
            Interlocked.Increment(ref sentFrames);
            if (!SendSealed(msg, msg.Length)) return;
            long t = clock.ElapsedMilliseconds;
            statBytes += total; statFrames++;
            if (t - statStart >= 1000)
            {
                long span = Math.Max(1, t - statStart);
                fps = (int)(statFrames * 1000 / span); kbps = (int)(statBytes * 8 / span);
                statStart = t; statBytes = 0; statFrames = 0;
            }
        }

        // The viewer draws its own pointer, so all it needs is the pointer's shape and where it is.
        bool SendCursor(int monX, int monY, int w, int h, ref string last)
        {
            if (curHandles == null)
            {
                IntPtr[] hs = new IntPtr[CurIds.Length];
                for (int i = 0; i < hs.Length; i++) hs[i] = Gdi.LoadCursor(IntPtr.Zero, new IntPtr(CurIds[i]));
                curHandles = hs;
            }
            Gdi.CURSORINFO ci = new Gdi.CURSORINFO();
            ci.cbSize = Marshal.SizeOf(typeof(Gdi.CURSORINFO));
            if (!Gdi.GetCursorInfo(ref ci)) return false;
            string css = "default";
            if ((ci.flags & 1) != 0)
                for (int i = 0; i < curHandles.Length; i++) if (curHandles[i] == ci.hCursor && ci.hCursor != IntPtr.Zero) { css = CurCss[i]; break; }
            bool inside = ci.pt.X >= monX && ci.pt.Y >= monY && ci.pt.X < monX + w && ci.pt.Y < monY + h;
            string key = css + ":" + ci.pt.X + ":" + ci.pt.Y;
            if (key == last) return false;
            last = key;
            double fx = (ci.pt.X - monX) / (double)Math.Max(1, w - 1), fy = (ci.pt.Y - monY) / (double)Math.Max(1, h - 1);
            SendJson("{\"t\":\"cur\",\"c\":\"" + css + "\",\"x\":" + fx.ToString("0.#####", Inv) + ",\"y\":" + fy.ToString("0.#####", Inv) + ",\"in\":" + (inside ? "1" : "0") + "}");
            return true;
        }

        // ---------------------------------------------------------------- files and clipboard from the viewer

        void Reply(string id, bool ok, string msg, string name)
        {
            SendJson("{\"t\":\"xr\",\"id\":\"" + id + "\",\"ok\":" + (ok ? "true" : "false") + ",\"msg\":" + HostApp.J(msg) + ",\"name\":" + HostApp.J(name) + "}");
        }

        void TransferStart(Dictionary<string, object> m)
        {
            string id = Str(m, "id"), kind = Str(m, "kind");
            if (!Regex.IsMatch(id, "^[0-9a-f]{16}$") || xfers.ContainsKey(id)) return;
            double size = Num(m, "size");
            long limit = kind == "file" ? MaxFileBytes : kind == "clip-text" ? MaxClipTextBytes : kind == "clip-image" ? MaxClipImageBytes : -1;
            if (host.Cfg.ViewOnly) { Reply(id, false, "The PC is set to view only.", ""); return; }
            if (limit < 0) { Reply(id, false, "The PC does not know what that is.", ""); return; }
            if (size < 0 || size > limit) { Reply(id, false, "That is too big.", ""); return; }
            if (xfers.Count >= 4) { Reply(id, false, "Too many things are being sent at once.", ""); return; }
            Xfer x = new Xfer();
            x.Id = id; x.Kind = kind; x.Size = (long)size; x.Paste = Num(m, "paste") != 0;
            x.Name = Str(m, "name");
            if (x.Name.Length > 300) x.Name = x.Name.Substring(0, 300);
            try
            {
                Directory.CreateDirectory(host.IncomingDir);
                x.Part = Path.Combine(host.IncomingDir, id + ".part");
                x.Fs = new FileStream(x.Part, FileMode.Create, FileAccess.Write, FileShare.None, 131072);
            }
            catch { Reply(id, false, "The PC could not save it.", ""); return; }
            xfers[id] = x;
        }

        void OnChunk(byte[] plain)
        {
            if (plain.Length < 9) return;
            StringBuilder sb = new StringBuilder(16);
            for (int i = 1; i <= 8; i++) sb.Append(plain[i].ToString("x2"));
            Xfer x;
            if (!xfers.TryGetValue(sb.ToString(), out x)) return;
            int n = plain.Length - 9;
            x.Got += n;
            if (x.Got > x.Size) { Discard(x); Reply(x.Id, false, "More data arrived than was announced.", ""); return; }
            try { x.Fs.Write(plain, 9, n); }
            catch { Discard(x); Reply(x.Id, false, "The PC could not save it.", ""); }
        }

        void Discard(Xfer x)
        {
            xfers.Remove(x.Id);
            try { if (x.Fs != null) x.Fs.Dispose(); } catch { }
            try { File.Delete(x.Part); } catch { }
        }

        void DropTransfers()
        {
            foreach (Xfer x in new List<Xfer>(xfers.Values)) Discard(x);
        }

        void TransferEnd(string id, bool cancelled)
        {
            Xfer x;
            if (id == null || !xfers.TryGetValue(id, out x)) return;
            if (cancelled) { Discard(x); return; }
            xfers.Remove(id);
            try
            {
                x.Fs.Dispose(); x.Fs = null;
                if (x.Got != x.Size) { Reply(id, false, "Part of it went missing on the way.", ""); return; }
                if (host.Cfg.ViewOnly) { Reply(id, false, "The PC is set to view only.", ""); return; }
                if (x.Kind == "file")
                {
                    string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                    string dest = Native.UniquePath(desktop, Native.SafeFileName(x.Name));
                    File.Move(x.Part, dest);
                    Native.MarkDownloaded(dest);
                    host.Log("Received a file and saved it on the desktop: " + Path.GetFileName(dest) + " (" + x.Size + " bytes)");
                    Reply(id, true, "", Path.GetFileName(dest));
                    return;
                }
                bool ok = x.Kind == "clip-text"
                    ? Native.SetClipboard(File.ReadAllText(x.Part, Encoding.UTF8), null)
                    : Native.SetClipboard(null, File.ReadAllBytes(x.Part));
                if (!ok) { Reply(id, false, x.Kind == "clip-text" ? "The PC's clipboard is busy." : "The PC could not use that picture.", ""); return; }
                host.Log(x.Kind == "clip-text" ? "Clipboard set from the viewer (text)." : "Clipboard set from the viewer (picture).");
                if (x.Paste)
                {
                    // It is on the PC's clipboard now: press Ctrl+V there.
                    Thread.Sleep(80);
                    lock (inputLock)
                    {
                        Native.Key(162, true, false); Native.Key(86, true, false);
                        Native.Key(86, false, false); Native.Key(162, false, false);
                    }
                    Touched();
                }
                Reply(id, true, "", "");
            }
            catch { Reply(id, false, "The PC could not save it.", ""); }
            finally
            {
                try { if (x.Fs != null) x.Fs.Dispose(); } catch { }
                try { if (File.Exists(x.Part)) File.Delete(x.Part); } catch { }
            }
        }
    }

    // Runs Cloudflare's tunnel program, which gives this PC an https address that works from other networks.
    class Tunnel
    {
        [StructLayout(LayoutKind.Sequential)]
        struct BASIC_LIMITS
        {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)] struct IO_COUNTERS { public ulong A, B, C, D, E, F; }
        [StructLayout(LayoutKind.Sequential)]
        struct EXTENDED_LIMITS
        {
            public BASIC_LIMITS Basic;
            public IO_COUNTERS Io;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
        [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint len);
        [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        static readonly Regex UrlRe = new Regex(@"https://([a-z0-9][a-z0-9-]*)\.trycloudflare\.com", RegexOptions.IgnoreCase);
        readonly HostApp host;
        readonly string exe;
        readonly int port;
        readonly AutoResetEvent nap = new AutoResetEvent(false);
        IntPtr job = IntPtr.Zero;
        Process proc;
        volatile bool stop;
        public volatile string Url = "", State = "starting", Last = "";

        public Tunnel(HostApp host, string exe, int port) { this.host = host; this.exe = exe; this.port = port; }

        public void Start()
        {
            // Tie the tunnel program to this one: if the host stops for any reason, Windows closes the tunnel too.
            try
            {
                job = CreateJobObject(IntPtr.Zero, null);
                EXTENDED_LIMITS lim = new EXTENDED_LIMITS();
                lim.Basic.LimitFlags = 0x2000;
                int size = Marshal.SizeOf(typeof(EXTENDED_LIMITS));
                IntPtr mem = Marshal.AllocHGlobal(size);
                try { Marshal.StructureToPtr(lim, mem, false); SetInformationJobObject(job, 9, mem, (uint)size); }
                finally { Marshal.FreeHGlobal(mem); }
            }
            catch { job = IntPtr.Zero; }
            Thread t = new Thread(Run);
            t.IsBackground = true; t.Name = "tunnel";
            t.Start();
        }

        public void Stop()
        {
            stop = true; nap.Set();
            try { if (proc != null && !proc.HasExited) proc.Kill(); } catch { }
        }

        void OnLine(string line)
        {
            if (string.IsNullOrEmpty(line)) return;
            Last = line.Length > 200 ? line.Substring(0, 200) : line;
            Match m = UrlRe.Match(line);
            if (!m.Success || m.Groups[1].Value.ToLowerInvariant() == "api") return;
            string url = m.Value.ToLowerInvariant();
            if (url == Url) return;
            Url = url; State = "online";
            host.Log("Reachable from other networks at " + url);
        }

        void Run()
        {
            int wait = 5000;
            while (!stop)
            {
                State = "starting"; Url = "";
                DateTime began = DateTime.UtcNow;
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = exe;
                    psi.Arguments = "tunnel --no-autoupdate --url http://127.0.0.1:" + port + " --http-host-header 127.0.0.1:" + port;
                    psi.UseShellExecute = false; psi.CreateNoWindow = true;
                    psi.RedirectStandardError = true; psi.RedirectStandardOutput = true;
                    Process p = new Process();
                    p.StartInfo = psi;
                    DataReceivedEventHandler onLine = delegate(object o, DataReceivedEventArgs e) { try { OnLine(e.Data); } catch { } };
                    p.ErrorDataReceived += onLine; p.OutputDataReceived += onLine;
                    p.Start();
                    proc = p;
                    try { if (job != IntPtr.Zero) AssignProcessToJobObject(job, p.Handle); } catch { }
                    p.BeginErrorReadLine(); p.BeginOutputReadLine();
                    p.WaitForExit();
                }
                catch (Exception ex) { Last = ex.Message; }
                if (stop) break;
                Url = ""; State = "error";
                if ((DateTime.UtcNow - began).TotalSeconds > 120) wait = 5000;
                host.Log("The tunnel stopped (" + (Last.Length > 0 ? Last : "no reason given") + "). Starting it again in " + (wait / 1000) + " seconds.");
                nap.WaitOne(wait);
                wait = Math.Min(wait * 2, 60000);
            }
            State = "off"; Url = "";
        }
    }

    // Keeps this PC listed under its Host ID on the public PeerJS directory, and answers one question
    // there: "what is your address right now?". Nothing else travels that way.
    class Lookup
    {
        readonly HostApp host;
        readonly string token;
        readonly AutoResetEvent nap = new AutoResetEvent(false);
        readonly object sendLock = new object();
        readonly JavaScriptSerializer json = new JavaScriptSerializer();
        ClientWebSocket current;
        volatile bool stop;
        public volatile string State = "off";

        public Lookup(HostApp host, string token) { this.host = host; this.token = token; }

        public void Start()
        {
            Thread t = new Thread(Run);
            t.IsBackground = true; t.Name = "lookup";
            t.Start();
        }
        public void Stop() { stop = true; Restart(); }
        public void Restart()
        {
            ClientWebSocket s = current;
            try { if (s != null) s.Abort(); } catch { }
            nap.Set();
        }

        void SendText(ClientWebSocket s, string text)
        {
            lock (sendLock)
            {
                try
                {
                    if (s.State == WebSocketState.Open)
                        s.SendAsync(new ArraySegment<byte>(Encoding.UTF8.GetBytes(text)), WebSocketMessageType.Text, true, CancellationToken.None).Wait(8000);
                }
                catch { }
            }
        }

        void Run()
        {
            int backoff = 3000, takenRuns = 0;
            bool said = false;
            while (!stop)
            {
                Config cfg = host.Cfg;
                if (!cfg.Valid) { State = "off"; nap.WaitOne(1500); continue; }
                string id = "rdh2-" + cfg.HostId;
                bool taken = false, opened = false;
                ClientWebSocket s = new ClientWebSocket();
                try
                {
                    if (State != "taken") State = "connecting";
                    s.Options.KeepAliveInterval = TimeSpan.FromSeconds(25);
                    using (CancellationTokenSource cts = new CancellationTokenSource(15000))
                        s.ConnectAsync(new Uri(HostApp.LookupUrl + "?key=peerjs&id=" + id + "&token=" + token + "&version=1.5.4"), cts.Token).Wait();
                    current = s;
                    using (System.Threading.Timer beat = new System.Threading.Timer(delegate(object state) { SendText(s, "{\"type\":\"HEARTBEAT\"}"); }, null, 5000, 5000))
                    {
                        byte[] buf = new byte[32768];
                        while (!stop && s.State == WebSocketState.Open)
                        {
                            int len = 0;
                            WebSocketReceiveResult r;
                            do
                            {
                                r = s.ReceiveAsync(new ArraySegment<byte>(buf, len, buf.Length - len), CancellationToken.None).Result;
                                len += r.Count;
                            } while (!r.EndOfMessage && len < buf.Length);
                            if (r.MessageType == WebSocketMessageType.Close || !r.EndOfMessage) break;
                            if (r.MessageType != WebSocketMessageType.Text) continue;
                            Dictionary<string, object> m;
                            try { m = json.Deserialize<Dictionary<string, object>>(Encoding.UTF8.GetString(buf, 0, len)); } catch { continue; }
                            if (m == null) continue;
                            object o;
                            string type = (m.TryGetValue("type", out o) && o is string) ? (string)o : "";
                            if (type == "OPEN")
                            {
                                opened = true; State = "online"; backoff = 3000; takenRuns = 0;
                                if (!said) { said = true; host.Log("Listed under the Host ID \"" + (cfg.Name.Length > 0 ? cfg.Name : cfg.HostId) + "\"."); }
                            }
                            else if (type == "ID-TAKEN") { taken = true; break; }
                            else if (type == "ERROR") break;
                            else if (type == "OFFER")
                            {
                                string src = (m.TryGetValue("src", out o) && o is string) ? (string)o : "";
                                Dictionary<string, object> p = (m.TryGetValue("payload", out o)) ? o as Dictionary<string, object> : null;
                                // The directory only passes on messages shaped like its own "offer" and "answer",
                                // so the question and the address travel in the text field of that shape.
                                Dictionary<string, object> sdp = (p != null && p.TryGetValue("sdp", out o)) ? o as Dictionary<string, object> : null;
                                string ask = (sdp != null && sdp.TryGetValue("sdp", out o) && o is string) ? (string)o : "";
                                string cid = (p != null && p.TryGetValue("connectionId", out o) && o is string) ? (string)o : "";
                                if (ask.IndexOf("a=rd2", StringComparison.Ordinal) < 0) continue;
                                if (!Regex.IsMatch(src, "^[A-Za-z0-9_-]{4,64}$")) continue;
                                if (!Regex.IsMatch(cid, "^[A-Za-z0-9_]{1,40}$")) cid = "dc_rd2";
                                SendText(s, "{\"type\":\"ANSWER\",\"dst\":\"" + src + "\",\"payload\":{\"sdp\":{\"type\":\"answer\",\"sdp\":"
                                    + HostApp.J("v=0\r\na=rd2:" + host.PublicUrl + "\r\n") + "},\"type\":\"data\",\"connectionId\":\"" + cid + "\"}}");
                            }
                        }
                    }
                }
                catch { }
                finally
                {
                    current = null;
                    try { s.Abort(); s.Dispose(); } catch { }
                }
                if (stop) break;
                if (taken)
                {
                    // Usually this is our own earlier run that the directory has not forgotten yet; that clears in a minute.
                    takenRuns++;
                    if (takenRuns >= 5 && State != "taken") { State = "taken"; host.Log("That Host ID is already in use by someone else. Pick another one in the host page."); }
                    nap.WaitOne(15000);
                }
                else
                {
                    if (host.Cfg.HostId == cfg.HostId) State = "offline";
                    if (!opened) backoff = Math.Min(backoff * 2, 30000);
                    nap.WaitOne(opened ? 2000 : backoff);
                }
            }
            State = "off";
        }
    }

    public class HostApp
    {
        public const string LookupUrl = "wss://0.peerjs.com/peerjs";
        static readonly Regex ConfigShape = new Regex(@"^\{[A-Za-z0-9"":,_\-\. ]{0,1500}\}$");
        static readonly Regex IdShape = new Regex("^[a-z0-9]+(?:[-_][a-z0-9]+)*$");

        public readonly int Port, PublicPort;
        public readonly string IncomingDir;
        readonly string htmlPath, configDir, configPath, token, origin, tunnelExe;
        readonly HttpListener admin = new HttpListener();
        readonly HttpListener pub = new HttpListener();
        readonly object stateLock = new object();
        readonly List<string> log = new List<string>();
        volatile Config cfg = new Config();
        Session viewer;
        Tunnel tunnel;
        Lookup lookup;
        int pending, fails;
        DateTime lockUntil = DateTime.MinValue;

        public Config Cfg { get { return cfg; } }
        public string Url { get { return origin + "/"; } }
        public string PublicUrl { get { Tunnel t = tunnel; return t == null ? "" : t.Url; } }

        public HostApp(int port, int publicPort, string htmlPath, string configDir, string tunnelExe)
        {
            Port = port; PublicPort = publicPort;
            this.htmlPath = htmlPath; this.configDir = configDir; this.tunnelExe = tunnelExe ?? "";
            configPath = Path.Combine(configDir, "config.json");
            IncomingDir = Path.Combine(configDir, "incoming");
            origin = "http://127.0.0.1:" + port;
            token = RandHex(24);
            // Half-received files wait in "incoming" until they are complete. Leftovers from last time are thrown away.
            try { if (Directory.Exists(IncomingDir)) foreach (string old in Directory.GetFiles(IncomingDir, "*.part")) File.Delete(old); } catch { }
        }

        // ---------------------------------------------------------------- small helpers

        public static string RandHex(int bytes)
        {
            byte[] b = new byte[bytes];
            using (RandomNumberGenerator rng = RandomNumberGenerator.Create()) rng.GetBytes(b);
            return Hex(b);
        }
        public static string Hex(byte[] b)
        {
            StringBuilder sb = new StringBuilder(b.Length * 2);
            foreach (byte x in b) sb.Append(x.ToString("x2"));
            return sb.ToString();
        }
        public static byte[] Hmac(byte[] key, string text)
        {
            using (HMACSHA256 h = new HMACSHA256(key)) return h.ComputeHash(Encoding.UTF8.GetBytes(text));
        }
        public static bool SameText(string a, string b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            int diff = 0;
            for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
            return diff == 0;
        }
        public static string J(string s)
        {
            StringBuilder sb = new StringBuilder("\"");
            foreach (char c in s ?? "")
            {
                if (c == '"' || c == '\\') sb.Append('\\').Append(c);
                else if (c < 32 || c > 126 || c == '<' || c == '>' || c == '&') sb.Append("\\u").Append(((int)c).ToString("x4"));
                else sb.Append(c);
            }
            return sb.Append('"').ToString();
        }

        public void Log(string text)
        {
            string line = "[" + DateTime.Now.ToString("HH:mm:ss") + "] " + text;
            Console.WriteLine("  " + line);
            lock (log) { log.Add(line); if (log.Count > 60) log.RemoveAt(0); }
        }

        // ---------------------------------------------------------------- settings

        static Config ParseConfig(string raw)
        {
            Config c = new Config();
            try
            {
                raw = (raw ?? "").Trim();
                if (!ConfigShape.IsMatch(raw)) return c;
                Dictionary<string, object> m = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(raw);
                object o;
                string id = (m.TryGetValue("hostId", out o) && o is string) ? (string)o : "";
                string key = (m.TryGetValue("key", out o) && o is string) ? (string)o : "";
                string name = (m.TryGetValue("name", out o) && o is string) ? (string)o : "";
                bool viewOnly = m.TryGetValue("viewOnly", out o) && o is bool && (bool)o;
                if (id.Length < 3 || id.Length > 40 || !IdShape.IsMatch(id) || !Regex.IsMatch(key, "^[0-9a-f]{64}$")) return c;
                c.HostId = id; c.Name = name; c.KeyHex = key; c.ViewOnly = viewOnly; c.Raw = raw; c.Valid = true;
                c.Key = new byte[32];
                for (int i = 0; i < 32; i++) c.Key[i] = Convert.ToByte(key.Substring(i * 2, 2), 16);
            }
            catch { return new Config(); }
            return c;
        }

        void LoadConfig(bool starting)
        {
            Config next = new Config();
            try { if (File.Exists(configPath)) next = ParseConfig(File.ReadAllText(configPath, Encoding.UTF8)); } catch { }
            Config old = cfg;
            cfg = next;
            if (starting) return;
            Session v;
            lock (stateLock) { v = viewer; }
            if (old.HostId != next.HostId || old.KeyHex != next.KeyHex)
            {
                if (v != null) v.Bye("settings");
                if (lookup != null) lookup.Restart();
                Log("Host ID or password changed.");
            }
            else if (v != null)
            {
                if (next.ViewOnly) v.ReleaseAll();
                v.PushInfo();
            }
        }

        // ---------------------------------------------------------------- sign-in bookkeeping

        public int LockedSeconds()
        {
            lock (stateLock)
            {
                double s = (lockUntil - DateTime.UtcNow).TotalSeconds;
                return s > 0 ? (int)Math.Ceiling(s) : 0;
            }
        }

        public void AuthFailed()
        {
            lock (stateLock)
            {
                fails++;
                if (fails >= 5)
                {
                    double secs = Math.Min(60 * Math.Pow(2, fails - 5), 900);
                    lockUntil = DateTime.UtcNow.AddSeconds(secs);
                    Log("Too many wrong passwords. Refusing sign-ins for " + Math.Round(secs / 60) + " min.");
                }
                else Log("Refused a sign-in: wrong password.");
            }
        }

        internal void SetViewer(Session s)
        {
            Session old;
            lock (stateLock) { fails = 0; old = viewer; viewer = s; }
            Uncount(s);
            if (old != null && old != s) old.Bye("replaced");
            Log(old != null ? "Another device connected; the earlier one was disconnected." : "A viewer connected.");
        }

        internal void SessionEnded(Session s)
        {
            bool was;
            lock (stateLock) { was = viewer == s; if (was) viewer = null; }
            Uncount(s);
            if (was) Log("Viewer disconnected.");
        }

        void Uncount(Session s)
        {
            lock (stateLock) { if (s.Counted) { s.Counted = false; pending--; } }
        }

        // ---------------------------------------------------------------- start / stop

        public void Start()
        {
            LoadConfig(true);
            admin.Prefixes.Add(origin + "/");
            admin.Start();
            pub.Prefixes.Add("http://127.0.0.1:" + PublicPort + "/");
            pub.Start();
            Thread a = new Thread(AdminLoop); a.IsBackground = true; a.Name = "admin"; a.Start();
            Thread p = new Thread(PublicLoop); p.IsBackground = true; p.Name = "public"; p.Start();
            if (tunnelExe.Length > 0) { tunnel = new Tunnel(this, tunnelExe, PublicPort); tunnel.Start(); }
            string tok = "";
            try
            {
                string f = Path.Combine(configDir, "lookup-token.txt");
                if (File.Exists(f)) tok = File.ReadAllText(f).Trim();
                if (!Regex.IsMatch(tok, "^[0-9a-f]{24}$")) { tok = RandHex(12); File.WriteAllText(f, tok); }
            }
            catch { tok = RandHex(12); }
            lookup = new Lookup(this, tok);
            lookup.Start();
        }

        public void Stop()
        {
            try { if (lookup != null) lookup.Stop(); } catch { }
            try { if (tunnel != null) tunnel.Stop(); } catch { }
            Session v;
            lock (stateLock) { v = viewer; }
            try { if (v != null) { v.ReleaseAll(); v.Abort(); } } catch { }
            try { admin.Stop(); } catch { }
            try { pub.Stop(); } catch { }
        }

        // ---------------------------------------------------------------- the outside door (reached through the tunnel)

        void PublicLoop()
        {
            while (pub.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = pub.GetContext(); } catch { break; }
                HttpListenerContext c = ctx;
                Thread t = new Thread(delegate() { HandlePublic(c); });
                t.IsBackground = true; t.Name = "viewer";
                t.Start();
            }
        }

        // Only one thing is offered to the outside world: the viewer's encrypted socket. Everything else is "not found".
        void HandlePublic(HttpListenerContext ctx)
        {
            try
            {
                HttpListenerRequest req = ctx.Request;
                if (req.Url.AbsolutePath != "/v" || !req.IsWebSocketRequest) { ReplyText(ctx.Response, 404, "Not found"); return; }
                bool room;
                lock (stateLock) { room = pending < 8; if (room) pending++; }
                if (!room) { ReplyText(ctx.Response, 503, "Busy"); return; }
                WebSocket ws;
                try { ws = ctx.AcceptWebSocketAsync(null, 16384, TimeSpan.FromSeconds(20)).Result.WebSocket; }
                catch { lock (stateLock) { pending--; } throw; }
                new Session(this, ws).Run();
            }
            catch { try { ctx.Response.Abort(); } catch { } }
        }

        // ---------------------------------------------------------------- the host page (this PC only)

        void AdminLoop()
        {
            while (admin.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = admin.GetContext(); } catch { break; }
                HttpListenerContext c = ctx;
                ThreadPool.QueueUserWorkItem(delegate(object o) { HandleAdmin(c); });
            }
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

        bool Trusted(HttpListenerRequest req)
        {
            return SameText(req.Headers["X-RD-Token"], token) && req.Headers["Origin"] == origin;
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

        string StatusJson()
        {
            Config c = cfg;
            Tunnel t = tunnel;
            Session v;
            int locked = LockedSeconds();
            lock (stateLock) { v = viewer; }
            StringBuilder sb = new StringBuilder("{");
            sb.Append("\"configured\":").Append(c.Valid ? "true" : "false");
            sb.Append(",\"viewOnly\":").Append(c.ViewOnly ? "true" : "false");
            sb.Append(",\"tunnel\":{\"state\":").Append(J(t == null ? "missing" : t.State)).Append(",\"url\":").Append(J(t == null ? "" : t.Url)).Append('}');
            sb.Append(",\"lookup\":").Append(J(lookup == null ? "off" : lookup.State));
            sb.Append(",\"monitors\":").Append(Native.Monitors(false).Count);
            sb.Append(",\"locked\":").Append(locked);
            if (v == null) sb.Append(",\"viewer\":null");
            else sb.Append(",\"viewer\":{\"secs\":").Append((int)(DateTime.UtcNow - v.Since).TotalSeconds)
                   .Append(",\"screen\":").Append(v.Screen + 1).Append(",\"fps\":").Append(v.Fps).Append(",\"kbps\":").Append(v.Kbps).Append('}');
            sb.Append(",\"log\":[");
            lock (log) { for (int i = 0; i < log.Count; i++) { if (i > 0) sb.Append(','); sb.Append(J(log[i])); } }
            return sb.Append("]}").ToString();
        }

        void HandleAdmin(HttpListenerContext ctx)
        {
            HttpListenerRequest req = ctx.Request;
            HttpListenerResponse res = ctx.Response;
            try
            {
                if ((req.Headers["Host"] ?? "") != "127.0.0.1:" + Port) { ReplyText(res, 403, "Forbidden"); return; }
                string path = req.Url.AbsolutePath;

                if (req.HttpMethod == "GET" && path == "/")
                {
                    string html = File.ReadAllText(htmlPath, Encoding.UTF8);
                    string inject = "<script>window.RD_HOST={\"v\":2,\"token\":\"" + token + "\",\"config\":" + cfg.Raw + "};</script>";
                    int at = html.IndexOf("<head>", StringComparison.OrdinalIgnoreCase);
                    html = at >= 0 ? html.Insert(at + 6, inject) : inject + html;
                    Reply(res, 200, "text/html; charset=utf-8", Encoding.UTF8.GetBytes(html));
                    return;
                }
                if (req.HttpMethod == "GET" && path == "/api/status")
                {
                    if (!SameText(req.Headers["X-RD-Token"], token)) { ReplyText(res, 403, "Forbidden"); return; }
                    Reply(res, 200, "application/json; charset=utf-8", Encoding.UTF8.GetBytes(StatusJson()));
                    return;
                }
                if (req.HttpMethod == "POST" && path == "/api/config")
                {
                    if (!Trusted(req)) { ReplyText(res, 403, "Forbidden"); return; }
                    string body = ReadBody(req, 2000);
                    if (body == null || !ParseConfig(body).Valid) { ReplyText(res, 400, "Bad config"); return; }
                    File.WriteAllText(configPath, body.Trim(), new UTF8Encoding(false));
                    LoadConfig(false);
                    Log("Settings saved.");
                    ReplyText(res, 200, "ok");
                    return;
                }
                if (req.HttpMethod == "POST" && path == "/api/kick")
                {
                    if (!Trusted(req)) { ReplyText(res, 403, "Forbidden"); return; }
                    Session v;
                    lock (stateLock) { v = viewer; }
                    if (v != null) { v.ReleaseAll(); v.Bye("kicked"); Log("You disconnected the viewer."); }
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
    }
}
'@

Add-Type -TypeDefinition $source -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing', 'System.Web.Extensions'
[RemoteDesktopHost.Native]::InitDpi()
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "  Remote Desktop host" -ForegroundColor Green
Write-Host ""

# ---- Cloudflare's tunnel program: what makes this PC reachable from other networks ----
$tunnelExe = ''
if (-not $NoTunnel) {
    $own = Join-Path $ConfigDir 'cloudflared.exe'
    $candidates = @($Cloudflared, $own)
    $onPath = Get-Command cloudflared -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }
    $candidates += @("${env:ProgramFiles(x86)}\cloudflared\cloudflared.exe", "$env:ProgramFiles\cloudflared\cloudflared.exe")
    $tunnelExe = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

    if (-not $tunnelExe) {
        $url = 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe'
        Write-Host "  To be reachable from other networks, this PC needs Cloudflare's tunnel program" -ForegroundColor Yellow
        Write-Host "  (cloudflared). It is free, needs no account, and is about 55 MB. It would be" -ForegroundColor Yellow
        Write-Host "  downloaded from Cloudflare's own page on GitHub:" -ForegroundColor Yellow
        Write-Host "    $url"
        Write-Host "  and kept in $ConfigDir"
        Write-Host ""
        $answer = ''
        try { $answer = Read-Host "  Download it now? (Y/N)" } catch { $answer = '' }
        if ($answer -match '^\s*y') {
            $tmp = "$own.download"
            try {
                Write-Host "  Downloading... (this can take a minute)"
                $oldProgress = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
                try { Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing } finally { $ProgressPreference = $oldProgress }
                # Only keep it if Windows confirms it is signed by Cloudflare.
                $sig = Get-AuthenticodeSignature -LiteralPath $tmp
                if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '^CN="?Cloudflare, Inc\.') {
                    throw "the downloaded file is not signed by Cloudflare (signature: $($sig.Status))"
                }
                Move-Item -LiteralPath $tmp -Destination $own -Force
                $tunnelExe = $own
                Write-Host "  Done." -ForegroundColor Green
            } catch {
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                Write-Host "  Couldn't get it: $($_.Exception.Message)" -ForegroundColor Red
            }
        }
        if (-not $tunnelExe) {
            Write-Host ""
            Write-Host "  Carrying on WITHOUT the tunnel: nothing outside this PC can connect." -ForegroundColor Yellow
            Write-Host "  Run Start-Host.bat again to be asked again." -ForegroundColor Yellow
        }
        Write-Host ""
    }
}

$app = New-Object RemoteDesktopHost.HostApp($Port, ($Port + 1), $htmlPath, $ConfigDir, [string]$tunnelExe)
try {
    $app.Start()
} catch {
    Write-Host "  Couldn't start on ports $Port and $($Port + 1). The host is probably already running" -ForegroundColor Yellow
    Write-Host "  (look for another 'Remote Desktop Host' window), or another program is using them." -ForegroundColor Yellow
    try { $app.Stop() } catch { }
    exit 1
}

[RemoteDesktopHost.Native]::KeepAwake($true)

Write-Host "  Running. Close this window to stop hosting."
Write-Host "  Settings and status (this PC only): $($app.Url)"
Write-Host ""

$configured = $app.Cfg.Valid
if (-not $configured) {
    Write-Host "  First time: choose a Host ID and password in the page that opens." -ForegroundColor Yellow
    Write-Host ""
}
if (-not $NoBrowser -and -not $configured) {
    try { Start-Process $app.Url } catch { Write-Host "  Open $($app.Url) in a browser on this PC to finish setting up." -ForegroundColor Yellow }
}

try {
    while ($true) { Start-Sleep -Seconds 1 }
} finally {
    $app.Stop()
    [RemoteDesktopHost.Native]::KeepAwake($false)
}
