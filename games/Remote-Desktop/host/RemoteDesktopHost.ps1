<#
  Remote Desktop - host
  ---------------------
  Runs on the PC you want to control. It:
    * copies the screen itself and sends it, encrypted, to whoever signs in with the Host ID and password:
      as H.264 video made by the graphics card (or, failing that, the processor), or as still pictures
      of the parts that changed when video isn't possible
    * sends the sound the PC is playing along with it
    * turns the viewer's mouse / keyboard messages into real input (SendInput)
    * runs Cloudflare's tunnel program (cloudflared) so the PC can be reached from other networks as
      ordinary https traffic, without opening any port on your router. The tunnel is left running if
      the host is ended without being closed, so a restarted host keeps the same address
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

        // A move by so many mouse counts instead of to a place on the screen. Games that turn the camera read
        // these steps; sent a place instead, they see one huge jump every time and the view spins.
        public static void MoveBy(int dx, int dy)
        {
            dx = Math.Max(-4000, Math.Min(4000, dx)); dy = Math.Max(-4000, Math.Min(4000, dy));
            if (dx != 0 || dy != 0) Send(new INPUT[] { MouseInput(dx, dy, 0, MOUSE_MOVE) });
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

    // ---------------------------------------------------------------- video: fast screen copy + H.264
    // Windows' graphics and video parts are reached through each object's method table directly: only a
    // handful of methods are needed, from interfaces that have dozens.
    static class Com
    {
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D0(IntPtr s);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D1(IntPtr s, IntPtr a);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D2(IntPtr s, IntPtr a, IntPtr b);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D3(IntPtr s, IntPtr a, IntPtr b, IntPtr c);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D4(IntPtr s, IntPtr a, IntPtr b, IntPtr c, IntPtr d);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int D5(IntPtr s, IntPtr a, IntPtr b, IntPtr c, IntPtr d, IntPtr e);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int DPL(IntPtr s, IntPtr a, long b);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int DL(IntPtr s, long a);

        static IntPtr Fn(IntPtr o, int slot) { return Marshal.ReadIntPtr(Marshal.ReadIntPtr(o), slot * IntPtr.Size); }
        public static int Call(IntPtr o, int slot) { return ((D0)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D0)))(o); }
        public static int Call(IntPtr o, int slot, IntPtr a) { return ((D1)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D1)))(o, a); }
        public static int Call(IntPtr o, int slot, IntPtr a, IntPtr b) { return ((D2)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D2)))(o, a, b); }
        public static int Call(IntPtr o, int slot, IntPtr a, IntPtr b, IntPtr c) { return ((D3)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D3)))(o, a, b, c); }
        public static int Call(IntPtr o, int slot, IntPtr a, IntPtr b, IntPtr c, IntPtr d) { return ((D4)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D4)))(o, a, b, c, d); }
        public static int Call(IntPtr o, int slot, IntPtr a, IntPtr b, IntPtr c, IntPtr d, IntPtr e) { return ((D5)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(D5)))(o, a, b, c, d, e); }
        public static int CallPL(IntPtr o, int slot, IntPtr a, long b) { return ((DPL)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(DPL)))(o, a, b); }
        public static int CallL(IntPtr o, int slot, long a) { return ((DL)Marshal.GetDelegateForFunctionPointer(Fn(o, slot), typeof(DL)))(o, a); }

        public static IntPtr Id(string s)
        {
            IntPtr p = Marshal.AllocHGlobal(16);
            Marshal.Copy(new Guid(s).ToByteArray(), 0, p, 16);
            return p;
        }
        public static IntPtr Query(IntPtr o, string iid)
        {
            Guid g = new Guid(iid);
            IntPtr r;
            return (o != IntPtr.Zero && Marshal.QueryInterface(o, ref g, out r) >= 0) ? r : IntPtr.Zero;
        }
        public static void Release(ref IntPtr o)
        {
            if (o != IntPtr.Zero) { try { Marshal.Release(o); } catch { } o = IntPtr.Zero; }
        }
    }

    static class Mf
    {
        [DllImport("mfplat.dll")] public static extern int MFStartup(uint version, uint flags);
        [DllImport("mfplat.dll")] public static extern int MFCreateMediaType(out IntPtr type);
        [DllImport("mfplat.dll")] public static extern int MFCreateSample(out IntPtr sample);
        [DllImport("mfplat.dll")] public static extern int MFCreateMemoryBuffer(uint max, out IntPtr buffer);
        [DllImport("mfplat.dll")] public static extern int MFTEnumEx(Guid category, uint flags, IntPtr inType, IntPtr outType, out IntPtr activates, out uint count);
        [DllImport("ole32.dll")] public static extern int CoCreateInstance(ref Guid clsid, IntPtr outer, uint ctx, ref Guid iid, out IntPtr obj);
        [DllImport("ole32.dll")] public static extern int CoInitializeEx(IntPtr reserved, uint model);
        [DllImport("ole32.dll")] public static extern void CoTaskMemFree(IntPtr p);
        [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")] public static extern void Copy(IntPtr dst, IntPtr src, UIntPtr n);
        [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr process, int cls, uint[] info, uint size);

        // Windows slows down programs whose window is minimised or hidden ("efficiency mode") and stops giving
        // them precise timers. The host usually sits minimised, and it is doing live video: ask to be left alone.
        public static void FullSpeed()
        {
            try { SetProcessInformation(GetCurrentProcess(), 4, new uint[] { 1, 0x1 | 0x4, 0 }, 12); } catch { }
            try { timeBeginPeriod(1); } catch { }
        }
    }

    // Copies a monitor's picture the way screen recorders do (Desktop Duplication): Windows hands over each
    // finished picture as it is shown, along with which part changed, instead of the program having to copy
    // the whole screen and look for differences.
    unsafe class DxCap : IDisposable
    {
        [DllImport("dxgi.dll")] static extern int CreateDXGIFactory1(ref Guid iid, out IntPtr factory);
        [DllImport("d3d11.dll")] static extern int D3D11CreateDevice(IntPtr adapter, int driverType, IntPtr software, uint flags, IntPtr levels, uint nLevels, uint sdk, out IntPtr device, out int level, out IntPtr context);
        const int WaitTimeout = unchecked((int)0x887A0027);

        IntPtr device, context, dupl, staging, meta;
        int metaSize;
        bool mapped, first = true, gone;
        static readonly object gate = new object();
        static DxCap live;
        public int W, H, Pitch, DirtyTop, DirtyBottom;
        public IntPtr Data;

        // Windows gives a program only one copy of a screen at a time. A session that is still letting go of
        // its copy gets a moment to finish; one that never will (its thread is stuck inside a driver that
        // stopped answering) has the copy taken away, so the next session isn't left without video.
        public static DxCap Open(int x, int y, int w, int h)
        {
            for (int i = 0; i < 40; i++)
            {
                lock (gate) { if (live == null) break; }
                Thread.Sleep(50);
            }
            DxCap old;
            lock (gate) { old = live; live = null; }
            if (old != null) old.Dispose();
            DxCap cap = OpenNow(x, y, w, h);
            if (cap != null) { lock (gate) { live = cap; } }
            return cap;
        }

        static DxCap OpenNow(int x, int y, int w, int h)
        {
            IntPtr factory;
            Guid iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
            if (CreateDXGIFactory1(ref iid, out factory) < 0 || factory == IntPtr.Zero) return null;
            DxCap cap = null;
            byte* desc = stackalloc byte[128];
            uint* td = stackalloc uint[11];
            try
            {
                for (int a = 0; a < 8 && cap == null; a++)
                {
                    IntPtr adapter = IntPtr.Zero;
                    if (Com.Call(factory, 12, (IntPtr)a, (IntPtr)(&adapter)) < 0 || adapter == IntPtr.Zero) break;
                    for (int o = 0; o < 16 && cap == null; o++)
                    {
                        IntPtr output = IntPtr.Zero;
                        if (Com.Call(adapter, 7, (IntPtr)o, (IntPtr)(&output)) < 0 || output == IntPtr.Zero) break;
                        bool match = false;
                        if (Com.Call(output, 7, (IntPtr)desc) >= 0)
                        {
                            int l = *(int*)(desc + 64), t = *(int*)(desc + 68), r = *(int*)(desc + 72), b = *(int*)(desc + 76);
                            int attached = *(int*)(desc + 80), rot = *(int*)(desc + 84);
                            // A screen that is turned on its side arrives unturned, so that one is left to the other method.
                            match = l == x && t == y && r - l == w && b - t == h && attached != 0 && rot <= 1;
                        }
                        if (match)
                        {
                            IntPtr dev, ctx; int lvl;
                            if (D3D11CreateDevice(adapter, 0, IntPtr.Zero, 0, IntPtr.Zero, 0, 7, out dev, out lvl, out ctx) >= 0)
                            {
                                IntPtr out1 = Com.Query(output, "00cddea8-939b-4b83-a340-a685226666cc");
                                IntPtr dup = IntPtr.Zero, tex = IntPtr.Zero;
                                if (out1 != IntPtr.Zero && Com.Call(out1, 22, dev, (IntPtr)(&dup)) >= 0 && dup != IntPtr.Zero)
                                {
                                    // A plain 32-bit picture in ordinary memory that the processor may read.
                                    td[0] = (uint)w; td[1] = (uint)h; td[2] = 1; td[3] = 1; td[4] = 87; td[5] = 1; td[6] = 0;
                                    td[7] = 3; td[8] = 0; td[9] = 0x20000; td[10] = 0;
                                    if (Com.Call(dev, 5, (IntPtr)td, IntPtr.Zero, (IntPtr)(&tex)) >= 0 && tex != IntPtr.Zero)
                                    {
                                        cap = new DxCap();
                                        cap.device = dev; cap.context = ctx; cap.dupl = dup; cap.staging = tex;
                                        cap.W = w; cap.H = h; cap.DirtyTop = 0; cap.DirtyBottom = h;
                                    }
                                }
                                Com.Release(ref out1);
                                if (cap == null) { Com.Release(ref dup); Com.Release(ref ctx); Com.Release(ref dev); }
                            }
                        }
                        Com.Release(ref output);
                    }
                    Com.Release(ref adapter);
                }
            }
            catch { if (cap != null) { cap.Dispose(); cap = null; } }
            finally { Com.Release(ref factory); }
            return cap;
        }

        void Unmap()
        {
            if (mapped) { Com.Call(context, 15, staging, IntPtr.Zero); mapped = false; }
        }

        // 1 = there is a new picture (Data / Pitch, good until the next call), 0 = nothing new in that time,
        // -1 = the screen went away (resolution change, lock screen, administrator prompt): open it again.
        // DirtyTop / DirtyBottom grow to cover every row that changed; the caller resets them once it has used them.
        public int Acquire(int timeoutMs)
        {
            lock (this) { return gone ? -1 : AcquireNow(timeoutMs); }
        }

        int AcquireNow(int timeoutMs)
        {
            Unmap();
            byte* info = stackalloc byte[48];
            byte* map = stackalloc byte[16];
            IntPtr res = IntPtr.Zero;
            int hr = Com.Call(dupl, 8, (IntPtr)timeoutMs, (IntPtr)info, (IntPtr)(&res));
            if (hr == WaitTimeout) return 0;
            if (hr < 0) return -1;
            bool got = false;
            try
            {
                // No "shown at" time means only the mouse pointer moved.
                if (*(long*)info != 0 && res != IntPtr.Zero)
                {
                    IntPtr tex = Com.Query(res, "6f15aaf2-d208-4e89-9ab4-489535d34f9c");
                    if (tex != IntPtr.Zero)
                    {
                        Com.Call(context, 47, staging, tex);
                        Com.Release(ref tex);
                        got = true;
                        int top = 0, bottom = H;
                        int bytes = (int)*(uint*)(info + 40);
                        if (!first && bytes > 0)
                        {
                            if (bytes > metaSize)
                            {
                                if (meta != IntPtr.Zero) Marshal.FreeHGlobal(meta);
                                metaSize = bytes + 1024; meta = Marshal.AllocHGlobal(metaSize);
                            }
                            byte* m = (byte*)meta;
                            uint need = 0;
                            top = H; bottom = 0;
                            // Parts that were moved (scrolling, dragging a window)...
                            if (Com.Call(dupl, 10, (IntPtr)metaSize, meta, (IntPtr)(&need)) >= 0)
                            {
                                for (int i = 0; i + 24 <= (int)need; i += 24)
                                {
                                    top = Math.Min(top, *(int*)(m + i + 12)); bottom = Math.Max(bottom, *(int*)(m + i + 20));
                                }
                            }
                            else { top = 0; bottom = H; }
                            need = 0;
                            // ...and parts that were redrawn.
                            if (Com.Call(dupl, 9, (IntPtr)metaSize, meta, (IntPtr)(&need)) >= 0)
                            {
                                for (int i = 0; i + 16 <= (int)need; i += 16)
                                {
                                    top = Math.Min(top, *(int*)(m + i + 4)); bottom = Math.Max(bottom, *(int*)(m + i + 12));
                                }
                            }
                            else { top = 0; bottom = H; }
                        }
                        first = false;
                        DirtyTop = Math.Max(0, Math.Min(DirtyTop, top));
                        DirtyBottom = Math.Min(H, Math.Max(DirtyBottom, bottom));
                    }
                }
            }
            finally
            {
                Com.Release(ref res);
                Com.Call(dupl, 14);
            }
            if (!got) return 0;
            if (Com.Call(context, 14, staging, IntPtr.Zero, (IntPtr)1, IntPtr.Zero, (IntPtr)map) < 0) return -1;
            mapped = true;
            Data = *(IntPtr*)map;
            Pitch = *(int*)(map + IntPtr.Size);
            return 1;
        }

        public void Dispose()
        {
            lock (gate) { if (live == this) live = null; }
            lock (this)
            {
                if (gone) return;
                gone = true;
                try { if (context != IntPtr.Zero) Unmap(); } catch { }
                Com.Release(ref dupl); Com.Release(ref staging); Com.Release(ref context); Com.Release(ref device);
                if (meta != IntPtr.Zero) { Marshal.FreeHGlobal(meta); meta = IntPtr.Zero; metaSize = 0; }
            }
        }
    }

    // Turns the screen's colours (blue, green, red per dot) into the form video encoders take (NV12: brightness
    // for every dot, colour for every 2x2 block).
    static unsafe class Nv12
    {
        static readonly ParallelOptions Opts = MakeOpts();
        static ParallelOptions MakeOpts()
        {
            ParallelOptions o = new ParallelOptions();
            o.MaxDegreeOfParallelism = Math.Max(1, Math.Min(4, Environment.ProcessorCount / 2));
            return o;
        }

        // Rows y0 (inclusive) to y1 (exclusive). w and h are even.
        public static void Convert(IntPtr src, int pitch, IntPtr dst, int w, int h, int y0, int y1)
        {
            y0 = Math.Max(0, y0 & ~1); y1 = Math.Min(h, (y1 + 1) & ~1);
            if (y1 <= y0) return;
            int pairs = (y1 - y0) / 2;
            const int Chunk = 24;
            int jobs = (pairs + Chunk - 1) / Chunk;
            if (jobs <= 1) { Rows(src, pitch, dst, w, h, y0, y1); return; }
            Parallel.For(0, jobs, Opts, delegate(int j)
            {
                int a = y0 + j * Chunk * 2;
                Rows(src, pitch, dst, w, h, a, Math.Min(y1, a + Chunk * 2));
            });
        }

        static void Rows(IntPtr src, int pitch, IntPtr dst, int w, int h, int y0, int y1)
        {
            byte* s = (byte*)src; byte* d = (byte*)dst;
            for (int y = y0; y < y1; y += 2)
            {
                byte* p0 = s + (long)y * pitch; byte* p1 = p0 + pitch;
                byte* a0 = d + (long)y * w; byte* a1 = a0 + w;
                byte* uv = d + (long)w * h + (long)(y >> 1) * w;
                for (int x = 0; x < w; x += 2)
                {
                    int b0 = p0[0], g0 = p0[1], r0 = p0[2], b1 = p0[4], g1 = p0[5], r1 = p0[6];
                    int b2 = p1[0], g2 = p1[1], r2 = p1[2], b3 = p1[4], g3 = p1[5], r3 = p1[6];
                    a0[0] = (byte)(((47 * r0 + 157 * g0 + 16 * b0 + 128) >> 8) + 16);
                    a0[1] = (byte)(((47 * r1 + 157 * g1 + 16 * b1 + 128) >> 8) + 16);
                    a1[0] = (byte)(((47 * r2 + 157 * g2 + 16 * b2 + 128) >> 8) + 16);
                    a1[1] = (byte)(((47 * r3 + 157 * g3 + 16 * b3 + 128) >> 8) + 16);
                    int r = r0 + r1 + r2 + r3, g = g0 + g1 + g2 + g3, b = b0 + b1 + b2 + b3;
                    uv[0] = (byte)(((-26 * r - 86 * g + 112 * b + 512) >> 10) + 128);
                    uv[1] = (byte)(((112 * r - 102 * g - 10 * b + 512) >> 10) + 128);
                    p0 += 8; p1 += 8; a0 += 2; a1 += 2; uv += 2;
                }
            }
        }
    }

    // Windows' own H.264 video encoders (Media Foundation): the graphics card's, which costs almost no processor
    // time, or Windows' software one, which answers sooner but keeps two or three processor cores busy.
    // Pictures go in with Feed; each encoded picture comes back through OnFrame, in order, on the encoder's thread.
    unsafe class H264Enc : IDisposable
    {
        static readonly IntPtr
            KMajor = Com.Id("48eba18e-f8c9-4687-bf11-0a74c9f96a8f"), KSub = Com.Id("f7e34c9a-42e8-4714-b74b-cb29d72c35e5"),
            KBitrate = Com.Id("20332624-fb0d-4d9e-bd0d-cbf6786c102e"), KSize = Com.Id("1652c33d-d6b2-4012-b834-72030849a37d"),
            KRate = Com.Id("c459a2e8-3d2c-4e44-b132-fee5156c7bb0"), KAspect = Com.Id("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6"),
            KInterlace = Com.Id("e2724bb8-e676-4806-b4b2-a8d6efb44ccd"), KProfile = Com.Id("ad76a80b-2d5c-4e0b-b375-64e520137036"),
            KMatrix = Com.Id("3e23d450-2c75-4d25-a00e-b91670d12327"), KRange = Com.Id("c21b8ee5-b956-4071-8daf-325edf5cab11"),
            KPrimaries = Com.Id("dbfbe4d7-0740-4ee0-8192-850ab0e21935"), KTransfer = Com.Id("5fb0fce9-be5c-4935-a811-ec838f8eed93"),
            KLowLatency = Com.Id("9c27891a-ed7a-40e1-88e8-b22727a024ee"), KAsync = Com.Id("f81a699a-649a-497d-8c73-29f8fed6ad7a"),
            KAsyncUnlock = Com.Id("e5666d6b-3422-4eb6-a421-da7db1f8e207"), KName = Com.Id("314ffbae-5b41-4c95-9c19-4e7d586face3"),
            VVideo = Com.Id("73646976-0000-0010-8000-00AA00389B71"), VH264 = Com.Id("34363248-0000-0010-8000-00AA00389B71"),
            VNv12 = Com.Id("3231564E-0000-0010-8000-00AA00389B71"),
            CRateMode = Com.Id("1c0608e9-370c-4710-8a58-cb6181c42423"), CMeanBitrate = Com.Id("f7222374-2144-4815-b550-a37f8e12ee52"),
            CForceKey = Com.Id("398c1b98-8353-475a-9ef2-8f265d260345"), CGop = Com.Id("95f31b26-95a4-41aa-9303-246a7fc6eef1"),
            CBFrames = Com.Id("8d390aac-dc5c-4200-b57f-814d04babab2"), CCabac = Com.Id("ee6cad62-d305-4248-a50e-e1b255f7caf8");
        const int NeedMoreInput = unchecked((int)0xC00D6D72), StreamChange = unchecked((int)0xC00D6D61);
        static readonly object startLock = new object();
        static bool started;

        public delegate void FrameHandler(byte[] data, bool key);

        IntPtr mft, codec, gen, queued;
        int w, h, fps, needInput, outSize, pending;
        bool provides, dead, stop, queuedKey;
        double delayMs;
        Thread worker;
        readonly object q = new object(), codecLock = new object();
        readonly Queue<long> fedAt = new Queue<long>();
        public string Name = "";
        public bool Hardware;
        public FrameHandler OnFrame;

        // Pictures given to the encoder that have not come back yet.
        public int Pending { get { return Volatile.Read(ref pending); } }
        // How long a picture takes to come back, on average (milliseconds).
        public double DelayMs { get { lock (q) return delayMs; } }
        public bool Dead { get { lock (q) return dead; } }

        // Why the last attempt to open an encoder failed (for the log).
        public static volatile string Why = "";
        public static H264Enc Open(int w, int h, int fps, int bps, bool hardware)
        {
            lock (startLock)
            {
                if (!started) { if (Mf.MFStartup(0x00020070, 0) < 0) return null; started = true; }
            }
            if (!hardware)
            {
                H264Enc e = new H264Enc();
                e.w = w; e.h = h; e.fps = fps; e.Name = "Windows software encoder";
                try
                {
                    Guid clsid = new Guid("6CA50344-051A-4DED-9779-A43305165E35"), iid = new Guid("bf94c121-5b05-4e6f-8000-ba598961414d");
                    IntPtr t;
                    int hr = Mf.CoCreateInstance(ref clsid, IntPtr.Zero, 1, ref iid, out t);
                    if (hr >= 0 && t != IntPtr.Zero)
                    {
                        e.mft = t;
                        if (e.Setup(bps)) return e;
                    }
                    else Why = "Windows' own video encoder could not be started (0x" + hr.ToString("X8") + ")";
                }
                catch (Exception ex) { Why = "Windows' own video encoder: " + ex.Message; }
                e.Dispose();
                return null;
            }
            IntPtr info = Marshal.AllocHGlobal(32), arr = IntPtr.Zero;
            uint n = 0;
            H264Enc found = null;
            try
            {
                Mf.Copy(info, VVideo, (UIntPtr)16); Mf.Copy(IntPtr.Add(info, 16), VH264, (UIntPtr)16);
                // Hardware encoders that produce H.264, best first.
                if (Mf.MFTEnumEx(new Guid("f79eac7d-e545-4387-bdee-d647d7bde42a"), 0x04 | 0x40, IntPtr.Zero, info, out arr, out n) >= 0 && arr != IntPtr.Zero)
                {
                    for (int i = 0; i < (int)n; i++)
                    {
                        IntPtr act = Marshal.ReadIntPtr(arr, i * IntPtr.Size);
                        if (act == IntPtr.Zero) continue;
                        if (found == null)
                        {
                            H264Enc e = new H264Enc();
                            e.w = w; e.h = h; e.fps = fps; e.Hardware = true; e.Name = "graphics card encoder";
                            try
                            {
                                IntPtr str = IntPtr.Zero; uint len = 0;
                                if (Com.Call(act, 13, KName, (IntPtr)(&str), (IntPtr)(&len)) >= 0 && str != IntPtr.Zero)
                                {
                                    string name = Marshal.PtrToStringUni(str);
                                    if (!string.IsNullOrEmpty(name)) e.Name = name;
                                    Mf.CoTaskMemFree(str);
                                }
                                Guid iid = new Guid("bf94c121-5b05-4e6f-8000-ba598961414d");
                                IntPtr t = IntPtr.Zero;
                                if (Com.Call(act, 33, (IntPtr)(&iid), (IntPtr)(&t)) >= 0 && t != IntPtr.Zero)
                                {
                                    e.mft = t;
                                    if (e.Setup(bps)) found = e;
                                }
                            }
                            catch { }
                            if (found == null) { e.Dispose(); try { Com.Call(act, 34); } catch { } }
                        }
                        Marshal.Release(act);
                    }
                    Mf.CoTaskMemFree(arr);
                }
            }
            catch { }
            finally { Marshal.FreeHGlobal(info); }
            return found;
        }

        void SetU(IntPtr key, uint v)
        {
            lock (codecLock)
            {
                if (codec == IntPtr.Zero) return;
                byte* var = stackalloc byte[24];
                for (int i = 0; i < 24; i++) var[i] = 0;
                *(ushort*)var = 19; *(uint*)(var + 8) = v;
                Com.Call(codec, 9, key, (IntPtr)var);
            }
        }
        void SetB(IntPtr key, bool v)
        {
            lock (codecLock)
            {
                if (codec == IntPtr.Zero) return;
                byte* var = stackalloc byte[24];
                for (int i = 0; i < 24; i++) var[i] = 0;
                *(ushort*)var = 11; *(short*)(var + 8) = (short)(v ? -1 : 0);
                Com.Call(codec, 9, key, (IntPtr)var);
            }
        }

        static void TypeBasics(IntPtr t, IntPtr sub, int w, int h, int fps)
        {
            Com.Call(t, 24, KMajor, VVideo);
            Com.Call(t, 24, KSub, sub);
            Com.CallPL(t, 22, KSize, ((long)w << 32) | (uint)h);
            Com.CallPL(t, 22, KRate, ((long)fps << 32) | 1);
            Com.CallPL(t, 22, KAspect, (1L << 32) | 1);
            Com.Call(t, 21, KInterlace, (IntPtr)2);
        }

        // One picture in, one picture out, straight away: no looking ahead, no pictures that depend on later
        // ones, a steady number of bits, and no scheduled "fresh start" pictures (they are asked for when needed).
        void Tune(int bps)
        {
            SetU(CRateMode, 0);
            SetU(CMeanBitrate, (uint)bps);
            SetB(KLowLatency, true);
            SetU(CBFrames, 0);
            SetU(CGop, 100000);
            SetB(CCabac, true);
        }

        bool Setup(int bps)
        {
            IntPtr attrs = IntPtr.Zero;
            if (Com.Call(mft, 8, (IntPtr)(&attrs)) >= 0 && attrs != IntPtr.Zero)
            {
                uint isAsync = 0;
                Com.Call(attrs, 7, KAsync, (IntPtr)(&isAsync));
                if (isAsync != 0)
                {
                    Com.Call(attrs, 21, KAsyncUnlock, (IntPtr)1);
                    gen = Com.Query(mft, "2CD0BD52-BCD5-4B89-B62C-EADC0C031E7D");
                }
                Com.Call(attrs, 21, KLowLatency, (IntPtr)1);
                Com.Release(ref attrs);
                if (isAsync != 0 && gen == IntPtr.Zero) return false;
            }
            codec = Com.Query(mft, "901db4c7-31ce-41a2-85dc-8fa0bf41b8da");
            Tune(bps);

            IntPtr ot;
            if (Mf.MFCreateMediaType(out ot) < 0) return false;
            TypeBasics(ot, VH264, w, h, fps);
            Com.Call(ot, 21, KBitrate, (IntPtr)bps);
            Com.Call(ot, 21, KProfile, (IntPtr)77);
            int hr = Com.Call(mft, 16, IntPtr.Zero, ot, IntPtr.Zero);
            Com.Release(ref ot);
            if (hr < 0) { Why = Name + " refused " + w + "x" + h + " video (0x" + hr.ToString("X8") + ")"; return false; }

            IntPtr it;
            if (Mf.MFCreateMediaType(out it) < 0) return false;
            TypeBasics(it, VNv12, w, h, fps);
            // Colours as HD video carries them (BT.709, 16-235).
            Com.Call(it, 21, KMatrix, (IntPtr)2);
            Com.Call(it, 21, KRange, (IntPtr)2);
            Com.Call(it, 21, KPrimaries, (IntPtr)2);
            Com.Call(it, 21, KTransfer, (IntPtr)5);
            hr = Com.Call(mft, 15, IntPtr.Zero, it, IntPtr.Zero);
            Com.Release(ref it);
            if (hr < 0) { Why = Name + " refused the screen's picture format (0x" + hr.ToString("X8") + ")"; return false; }
            Tune(bps);

            uint* si = stackalloc uint[3];
            si[0] = 0; si[1] = 0; si[2] = 0;
            Com.Call(mft, 7, IntPtr.Zero, (IntPtr)si);
            provides = (si[0] & 0x300) != 0;
            outSize = (int)si[1];
            Com.Call(mft, 23, (IntPtr)0x10000000, IntPtr.Zero);
            Com.Call(mft, 23, (IntPtr)0x10000003, IntPtr.Zero);
            worker = new Thread(gen != IntPtr.Zero ? new ThreadStart(PumpLoop) : new ThreadStart(WorkLoop));
            worker.IsBackground = true; worker.Name = "encoder";
            worker.Priority = ThreadPriority.AboveNormal;
            worker.Start();
            return true;
        }

        public void SetBitrate(int bps) { SetU(CMeanBitrate, (uint)bps); }

        // The graphics card's encoder works in the background and says with events when it wants the next
        // picture and when an encoded one is ready. This thread listens for those, so nothing has to poll.
        void PumpLoop()
        {
            try
            {
                Mf.CoInitializeEx(IntPtr.Zero, 0);
                while (true)
                {
                    IntPtr ev = IntPtr.Zero;
                    int hr = Com.Call(gen, 3, IntPtr.Zero, (IntPtr)(&ev));
                    if (hr < 0 || ev == IntPtr.Zero) break;
                    uint type = 0;
                    Com.Call(ev, 33, (IntPtr)(&type));
                    Com.Release(ref ev);
                    if (type == 601) { lock (q) { needInput++; Monitor.PulseAll(q); } }
                    else if (type == 602) { if (Output() < 0) break; }
                }
            }
            catch { }
            lock (q) { dead = true; Monitor.PulseAll(q); }
        }

        // The software encoder does its work when it is called, so it gets a thread of its own: the next
        // picture can be copied and prepared while this one is being encoded.
        void WorkLoop()
        {
            try
            {
                Mf.CoInitializeEx(IntPtr.Zero, 0);
                while (true)
                {
                    IntPtr s; bool key;
                    lock (q)
                    {
                        while (queued == IntPtr.Zero && !stop) Monitor.Wait(q, 200);
                        if (stop) break;
                        s = queued; key = queuedKey;
                    }
                    if (key) SetU(CForceKey, 1);
                    int hr = Com.Call(mft, 24, IntPtr.Zero, s, IntPtr.Zero);
                    lock (q) { Com.Release(ref queued); Monitor.PulseAll(q); }
                    if (hr < 0) break;
                    bool bad = false;
                    for (int i = 0; i < 8; i++)
                    {
                        int r = Output();
                        if (r < 0) bad = true;
                        if (r <= 0) break;
                    }
                    if (bad) break;
                }
            }
            catch { }
            lock (q) { dead = true; Monitor.PulseAll(q); }
        }

        // Takes one encoded picture from the encoder and hands it on. 1 = got one, 0 = none ready, -1 = broken.
        int Output()
        {
            for (int attempt = 0; attempt < 2; attempt++)
            {
                IntPtr sample = IntPtr.Zero, buf = IntPtr.Zero;
                if (!provides)
                {
                    if (Mf.MFCreateSample(out sample) < 0) return -1;
                    if (Mf.MFCreateMemoryBuffer((uint)Math.Max(outSize, w * h), out buf) < 0) { Com.Release(ref sample); return -1; }
                    Com.Call(sample, 42, buf);
                }
                byte* ob = stackalloc byte[40];
                for (int i = 0; i < 40; i++) ob[i] = 0;
                *(IntPtr*)(ob + IntPtr.Size) = sample;
                uint status = 0;
                int hr = Com.Call(mft, 25, IntPtr.Zero, (IntPtr)1, (IntPtr)ob, (IntPtr)(&status));
                IntPtr got = *(IntPtr*)(ob + IntPtr.Size), evs = *(IntPtr*)(ob + 3 * IntPtr.Size);
                Com.Release(ref evs);
                byte[] data = null;
                try
                {
                    if (hr == StreamChange)
                    {
                        IntPtr t = IntPtr.Zero;
                        if (Com.Call(mft, 14, IntPtr.Zero, IntPtr.Zero, (IntPtr)(&t)) >= 0 && t != IntPtr.Zero)
                        {
                            Com.Call(mft, 16, IntPtr.Zero, t, IntPtr.Zero);
                            Com.Release(ref t);
                        }
                        continue;
                    }
                    if (hr == NeedMoreInput) return 0;
                    if (hr < 0 || got == IntPtr.Zero) return -1;
                    IntPtr cb = IntPtr.Zero;
                    if (Com.Call(got, 41, (IntPtr)(&cb)) < 0 || cb == IntPtr.Zero) return -1;
                    try
                    {
                        byte* p = null; uint max = 0, cur = 0;
                        if (Com.Call(cb, 3, (IntPtr)(&p), (IntPtr)(&max), (IntPtr)(&cur)) < 0) return -1;
                        data = new byte[cur];
                        if (cur > 0) Marshal.Copy((IntPtr)p, data, 0, (int)cur);
                        Com.Call(cb, 4);
                    }
                    finally { Com.Release(ref cb); }
                }
                finally
                {
                    if (got != IntPtr.Zero && got != sample) Com.Release(ref got);
                    Com.Release(ref sample); Com.Release(ref buf);
                }
                Deliver(data);
                return 1;
            }
            return -1;
        }

        void Deliver(byte[] data)
        {
            lock (q)
            {
                if (fedAt.Count > 0)
                {
                    double ms = (Stopwatch.GetTimestamp() - fedAt.Dequeue()) * 1000.0 / Stopwatch.Frequency;
                    delayMs = delayMs <= 0 ? ms : delayMs * 0.9 + ms * 0.1;
                }
                if (pending > 0) pending--;
                Monitor.PulseAll(q);
            }
            FrameHandler hnd = OnFrame;
            if (hnd != null && data != null && data.Length > 0) hnd(data, IsKey(data));
        }

        // A picture that stands on its own (the decoder can start from it) carries an "IDR" slice.
        static bool IsKey(byte[] d)
        {
            for (int i = 0; i + 3 < d.Length; i++)
            {
                if (d[i] != 0 || d[i + 1] != 0) continue;
                int at = d[i + 2] == 1 ? i + 3 : (d[i + 2] == 0 && i + 4 < d.Length && d[i + 3] == 1) ? i + 4 : -1;
                if (at < 0 || at >= d.Length) continue;
                int type = d[at] & 31;
                if (type == 5) return true;
                if (type == 1) return false;
                i = at;
            }
            return false;
        }

        // Gives the encoder one picture, waiting (briefly) until it can take it. False means the encoder has
        // stopped working and should be opened again.
        public bool Feed(IntPtr nv12, bool key)
        {
            int size = w * h * 3 / 2;
            IntPtr buf, sample;
            if (Mf.MFCreateMemoryBuffer((uint)size, out buf) < 0) return false;
            if (Mf.MFCreateSample(out sample) < 0) { Com.Release(ref buf); return false; }
            try
            {
                byte* p = null; uint max = 0, cur = 0;
                if (Com.Call(buf, 3, (IntPtr)(&p), (IntPtr)(&max), (IntPtr)(&cur)) < 0) return false;
                Mf.Copy((IntPtr)p, nv12, (UIntPtr)(uint)size);
                Com.Call(buf, 4);
                Com.Call(buf, 6, (IntPtr)size);
                Com.Call(sample, 42, buf);
                Com.CallL(sample, 36, Stopwatch.GetTimestamp() * 10000000L / Stopwatch.Frequency);
                Com.CallL(sample, 38, 10000000L / fps);
                bool background = gen != IntPtr.Zero;
                lock (q)
                {
                    long until = Stopwatch.GetTimestamp() + Stopwatch.Frequency;
                    while (!dead && (background ? needInput == 0 : queued != IntPtr.Zero))
                    {
                        if (Stopwatch.GetTimestamp() > until) return false;
                        Monitor.Wait(q, 50);
                    }
                    if (dead) return false;
                    pending++;
                    fedAt.Enqueue(Stopwatch.GetTimestamp());
                    if (background) needInput--;
                    else { queued = sample; queuedKey = key; sample = IntPtr.Zero; Monitor.PulseAll(q); }
                }
                if (background)
                {
                    if (key) SetU(CForceKey, 1);
                    if (Com.Call(mft, 24, IntPtr.Zero, sample, IntPtr.Zero) < 0)
                    {
                        lock (q) { dead = true; Monitor.PulseAll(q); }
                        return false;
                    }
                }
                return true;
            }
            finally { Com.Release(ref sample); Com.Release(ref buf); }
        }

        // Closes the encoder on a thread of its own. Closing means calling into the graphics driver, and a
        // driver that stops answering there must not freeze the session - or keep hold of the screen copy.
        public void DisposeLater()
        {
            OnFrame = null;
            lock (q) { stop = true; Monitor.PulseAll(q); }
            Thread t = new Thread(delegate() { try { Dispose(); } catch { } });
            t.IsBackground = true; t.Name = "encoder-close";
            t.Start();
        }

        public void Dispose()
        {
            OnFrame = null;
            lock (q) { stop = true; Monitor.PulseAll(q); }
            // "End of streaming" is only said to the software encoder. AMD's graphics card encoder has been seen
            // to never come back from it; for that kind, "shut down" (below) is the proper way to stop anyway.
            try { if (mft != IntPtr.Zero && gen == IntPtr.Zero) Com.Call(mft, 23, (IntPtr)0x10000001, IntPtr.Zero); } catch { }
            if (gen != IntPtr.Zero)
            {
                // "Shut down" is what makes the listening thread's wait come back.
                IntPtr sd = Com.Query(mft, "97ec2ea4-0e42-4937-97ac-9d6d328824e1");
                if (sd != IntPtr.Zero) { try { Com.Call(sd, 3); } catch { } Com.Release(ref sd); }
            }
            if (worker != null)
            {
                // If the encoder never lets its thread go, its objects are left alone rather than pulled from under it.
                if (worker != Thread.CurrentThread && !worker.Join(2000)) { gen = IntPtr.Zero; codec = IntPtr.Zero; mft = IntPtr.Zero; queued = IntPtr.Zero; }
                worker = null;
            }
            lock (codecLock) { Com.Release(ref codec); }
            Com.Release(ref queued); Com.Release(ref gen); Com.Release(ref mft);
        }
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

    // A controller on the viewer's device, shown to Windows as a wired Xbox 360 controller, so games and apps that
    // read controllers (XInput, SDL, Steam, Chiaki) see it. Windows has no way for a program to simply "be" one, so
    // it is plugged in through USB/IP (usbip-win2, when installed): this serves the pretend controller on 127.0.0.1
    // and usbip.exe attaches it. Without usbip-win2 the viewer is not offered the controller.
    class VirtualPad
    {
        static readonly byte[] DevDesc = Hex("12010002FFFFFF085E048E02140101020301");
        static readonly byte[] CfgDesc = Hex("09023100010100A0FA" + "0904000002FF5D0100" + "1121000101258114000000001301080000" +
                                             "07058103200004" + "07050103200008");
        static readonly byte[][] Strings = { Hex("04030904"), StrDesc("Microsoft"), StrDesc("Controller"), StrDesc("RD0001") };

        readonly object wl = new object();
        readonly List<uint> pending = new List<uint>();
        readonly byte[] report = new byte[20];
        System.Net.Sockets.TcpListener listener;
        System.Net.Sockets.NetworkStream stream;
        int hubPort;
        bool dirty = true;
        volatile bool closed;

        public static string Tool()
        {
            string pf = Environment.GetEnvironmentVariable("ProgramW6432");
            if (string.IsNullOrEmpty(pf)) pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string p = Path.Combine(pf, @"USBip\usbip.exe");
            return File.Exists(p) ? p : null;
        }

        public static VirtualPad Open(out string why)
        {
            why = null;
            string tool = Tool();
            if (tool == null) { why = "usbip-win2 is not installed."; return null; }
            VirtualPad p = new VirtualPad();
            p.report[1] = 20;
            p.listener = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
            p.listener.Start();
            int port = ((IPEndPoint)p.listener.LocalEndpoint).Port;
            Thread t = new Thread(p.Serve); t.IsBackground = true; t.Name = "controller"; t.Start();
            string outp = Run(tool, "-t " + port + " attach -r 127.0.0.1 -b 1-1 --once", 15000);
            Match m = Regex.Match(outp, @"attached to port (\d+)");
            if (!m.Success) { why = "usbip-win2 said: " + outp.Trim(); p.Shut(); return null; }
            p.hubPort = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
            return p;
        }

        public void Set(int buttons, int lt, int rt, int lx, int ly, int rx, int ry)
        {
            byte[] n = new byte[20];
            n[1] = 20;
            n[2] = (byte)buttons; n[3] = (byte)(buttons >> 8);
            n[4] = (byte)Clamp(lt, 0, 255); n[5] = (byte)Clamp(rt, 0, 255);
            PutAxis(n, 6, lx); PutAxis(n, 8, ly); PutAxis(n, 10, rx); PutAxis(n, 12, ry);
            lock (wl)
            {
                bool same = true;
                for (int i = 0; i < 20; i++) if (n[i] != report[i]) { same = false; break; }
                if (same) return;
                Buffer.BlockCopy(n, 0, report, 0, 20);
                if (pending.Count > 0) { uint seq = pending[0]; pending.RemoveAt(0); Ret(seq, 0, report, 20); }
                else dirty = true;
            }
        }

        // Lets go of everything, unplugs the controller and stops serving it, without holding up the caller.
        public void CloseLater()
        {
            Set(0, 0, 0, 0, 0, 0, 0);
            Thread t = new Thread(() =>
            {
                Thread.Sleep(100);
                string tool = Tool();
                if (tool != null && hubPort > 0) Run(tool, "detach -p " + hubPort, 10000);
                Shut();
            });
            t.IsBackground = true; t.Start();
        }

        void Shut()
        {
            closed = true;
            try { listener.Stop(); } catch { }
            lock (wl) { try { if (stream != null) stream.Close(); } catch { } stream = null; }
        }

        void Serve()
        {
            try
            {
                while (!closed)
                {
                    System.Net.Sockets.TcpClient c = listener.AcceptTcpClient();
                    c.NoDelay = true;
                    System.Net.Sockets.NetworkStream s = c.GetStream();
                    lock (wl) { stream = s; pending.Clear(); dirty = true; }
                    try { Talk(s); } catch { }
                    lock (wl) { if (stream == s) stream = null; pending.Clear(); }
                    try { c.Close(); } catch { }
                }
            }
            catch { }
        }

        void Talk(Stream s)
        {
            byte[] h = new byte[48];
            ReadFull(s, h, 8);
            if (((h[2] << 8) | h[3]) != 0x8003) return;          // only "import" is offered
            ReadFull(s, h, 32);                                   // bus id; there is only one device
            byte[] r = new byte[8 + 312];
            r[0] = 1; r[1] = 0x11; r[3] = 3;
            DevInfo().CopyTo(r, 8);
            lock (wl) s.Write(r, 0, r.Length);
            byte[] data = new byte[1024];
            while (!closed)
            {
                ReadFull(s, h, 48);
                uint cmd = BE(h, 0), seq = BE(h, 4), dir = BE(h, 12), ep = BE(h, 16);
                if (cmd == 2)
                {
                    uint target = BE(h, 20); bool found;
                    lock (wl) found = pending.Remove(target);
                    byte[] u = new byte[48];
                    PutBE(u, 0, 4); PutBE(u, 4, seq); PutBE(u, 20, (uint)(found ? -104 : 0));
                    lock (wl) s.Write(u, 0, 48);
                    continue;
                }
                if (cmd != 1) return;
                uint len = BE(h, 24); int np = (int)BE(h, 32);
                int outLen = dir == 0 ? (int)len : 0, iso = np > 0 ? np * 16 : 0;
                if (outLen < 0 || outLen + iso > 65536) return;
                if (outLen + iso > data.Length) data = new byte[outLen + iso];
                ReadFull(s, data, outLen + iso);
                if (ep == 0) Control(seq, h);
                else if (dir == 1)
                {
                    lock (wl)
                    {
                        if (dirty) { dirty = false; Ret(seq, 0, report, 20); }
                        else pending.Add(seq);
                    }
                }
                else lock (wl) Ret(seq, 0, null, 0);                // rumble and lights: nothing to do
            }
        }

        void Control(uint seq, byte[] h)
        {
            int rt = h[40], rq = h[41], wv = h[42] | (h[43] << 8), wlen = h[46] | (h[47] << 8);
            byte[] d = null; int status = 0;
            if (rt == 0x80 && rq == 6)
            {
                int type = wv >> 8, ix = wv & 255;
                if (type == 1) d = DevDesc;
                else if (type == 2) d = CfgDesc;
                else if (type == 3 && ix < Strings.Length) d = Strings[ix];
                else status = -32;
            }
            else if ((rt & 0x80) != 0) d = new byte[rq == 0 ? 2 : wlen];
            lock (wl)
            {
                if (status != 0) Ret(seq, status, null, 0);
                else if (d != null) Ret(seq, 0, d, Math.Min(wlen, d.Length));
                else Ret(seq, 0, null, 0);
            }
        }

        // Answers one request (called with wl held).
        void Ret(uint seq, int status, byte[] d, int n)
        {
            if (stream == null) return;
            byte[] o = new byte[48 + n];
            PutBE(o, 0, 3); PutBE(o, 4, seq); PutBE(o, 20, (uint)status); PutBE(o, 24, (uint)n);
            if (n > 0) Buffer.BlockCopy(d, 0, o, 48, n);
            try { stream.Write(o, 0, o.Length); } catch { }
        }

        static byte[] DevInfo()
        {
            byte[] b = new byte[312];
            Encoding.ASCII.GetBytes("/rd/x360").CopyTo(b, 0);
            Encoding.ASCII.GetBytes("1-1").CopyTo(b, 256);
            PutBE(b, 288, 1); PutBE(b, 292, 1); PutBE(b, 296, 2);
            b[300] = 0x04; b[301] = 0x5E; b[302] = 0x02; b[303] = 0x8E; b[304] = 0x01; b[305] = 0x14;
            b[306] = 0xFF; b[307] = 0xFF; b[308] = 0xFF; b[309] = 1; b[310] = 1; b[311] = 1;
            return b;
        }

        static string Run(string exe, string args, int ms)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo(exe, args);
                psi.UseShellExecute = false; psi.CreateNoWindow = true;
                psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                StringBuilder sb = new StringBuilder();
                using (Process p = new Process())
                {
                    p.StartInfo = psi;
                    p.OutputDataReceived += (o, e) => { if (e.Data != null) lock (sb) sb.AppendLine(e.Data); };
                    p.ErrorDataReceived += (o, e) => { if (e.Data != null) lock (sb) sb.AppendLine(e.Data); };
                    p.Start(); p.BeginOutputReadLine(); p.BeginErrorReadLine();
                    if (!p.WaitForExit(ms)) { try { p.Kill(); } catch { } lock (sb) sb.Append("(no answer)"); }
                    else p.WaitForExit();
                }
                lock (sb) return sb.ToString();
            }
            catch (Exception e) { return e.Message; }
        }

        static void ReadFull(Stream s, byte[] b, int n)
        {
            int got = 0;
            while (got < n) { int k = s.Read(b, got, n - got); if (k <= 0) throw new IOException("closed"); got += k; }
        }
        static uint BE(byte[] b, int o) { return (uint)((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]); }
        static void PutBE(byte[] b, int o, uint v) { b[o] = (byte)(v >> 24); b[o + 1] = (byte)(v >> 16); b[o + 2] = (byte)(v >> 8); b[o + 3] = (byte)v; }
        static int Clamp(int v, int lo, int hi) { return v < lo ? lo : v > hi ? hi : v; }
        static void PutAxis(byte[] b, int o, int v) { v = Clamp(v, -32768, 32767); b[o] = (byte)v; b[o + 1] = (byte)(v >> 8); }
        static byte[] Hex(string s) { byte[] b = new byte[s.Length / 2]; for (int i = 0; i < b.Length; i++) b[i] = Convert.ToByte(s.Substring(i * 2, 2), 16); return b; }
        static byte[] StrDesc(string s) { byte[] b = new byte[2 + s.Length * 2]; b[0] = (byte)b.Length; b[1] = 3; Encoding.Unicode.GetBytes(s).CopyTo(b, 2); return b; }
    }

    // The viewer's microphone. Windows has no way for a program to simply "be" a microphone, so the sound is played
    // into the playing end of a virtual sound cable (VB-CABLE and the like); apps on the PC then pick the cable's
    // other end as their microphone. Without such a cable on the PC there is nothing to play into, and the viewer
    // is not offered the button.
    class MicOut
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 1)]
        struct WAVEOUTCAPS
        {
            public ushort wMid, wPid; public uint vDriverVersion;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szPname;
            public uint dwFormats; public ushort wChannels, wReserved1; public uint dwSupport;
        }
        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        struct WAVEFORMATEX { public ushort wFormatTag, nChannels; public uint nSamplesPerSec, nAvgBytesPerSec; public ushort nBlockAlign, wBitsPerSample, cbSize; }

        [DllImport("winmm.dll")] static extern uint waveOutGetNumDevs();
        [DllImport("winmm.dll", CharSet = CharSet.Unicode)] static extern uint waveOutGetDevCapsW(UIntPtr id, out WAVEOUTCAPS caps, uint size);
        [DllImport("winmm.dll")] static extern uint waveOutMessage(IntPtr h, uint msg, ref uint p1, ref uint p2);
        [DllImport("winmm.dll")] static extern uint waveOutOpen(out IntPtr h, uint id, ref WAVEFORMATEX fmt, IntPtr cb, IntPtr inst, uint flags);
        [DllImport("winmm.dll")] static extern uint waveOutPrepareHeader(IntPtr h, IntPtr hdr, uint size);
        [DllImport("winmm.dll")] static extern uint waveOutUnprepareHeader(IntPtr h, IntPtr hdr, uint size);
        [DllImport("winmm.dll")] static extern uint waveOutWrite(IntPtr h, IntPtr hdr, uint size);
        [DllImport("winmm.dll")] static extern uint waveOutReset(IntPtr h);
        [DllImport("winmm.dll")] static extern uint waveOutClose(IntPtr h);
        [DllImport("kernel32.dll", EntryPoint = "RtlZeroMemory")] static extern void Zero(IntPtr p, UIntPtr n);

        static readonly int[] StepTab = {
            7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
            130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060,
            1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
            7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767 };
        static readonly int[] IndexTab = { -1, -1, -1, -1, 2, 4, 6, 8 };

        // A WAVEHDR, laid out by hand because it has to stay at one address while Windows plays it.
        static readonly int P = IntPtr.Size, HdrSize = 4 * IntPtr.Size + 16, OffLen = IntPtr.Size, OffUser = IntPtr.Size + 8, OffFlags = 2 * IntPtr.Size + 8;

        // Finds the playing end of a virtual cable, and the name apps see for its recording end.
        public static bool Find(out int id, out string micName)
        {
            id = -1; micName = "";
            try
            {
                uint preferred = 0xFFFFFFFF, flags = 0;
                try { waveOutMessage(new IntPtr(IntPtr.Size == 8 ? 0xFFFFFFFFL : -1L), 0x2015, ref preferred, ref flags); } catch { }
                uint n = Math.Min(waveOutGetNumDevs(), 64); int best = 0;
                for (uint i = 0; i < n; i++)
                {
                    WAVEOUTCAPS c;
                    if (waveOutGetDevCapsW((UIntPtr)i, out c, (uint)Marshal.SizeOf(typeof(WAVEOUTCAPS))) != 0) continue;
                    // Played into the PC's own speakers' device, the microphone would come straight back with the PC's sound.
                    if (i == preferred) continue;
                    string nm = c.szPname ?? ""; int score = 0; string mic = "";
                    if (nm.StartsWith("CABLE Input", StringComparison.OrdinalIgnoreCase)) { score = 3; mic = "CABLE Output (VB-Audio Virtual Cable)"; }
                    else if (nm.StartsWith("Line 1 (Virtual Audio Cable", StringComparison.OrdinalIgnoreCase)) { score = 2; mic = "Line 1 (Virtual Audio Cable)"; }
                    else if (nm.StartsWith("VoiceMeeter Input", StringComparison.OrdinalIgnoreCase)) { score = 1; mic = "VoiceMeeter Output"; }
                    if (score > best) { best = score; id = (int)i; micName = mic; }
                }
            }
            catch { id = -1; }
            return id >= 0;
        }

        // Unpacks one piece (4 bits a sample) into "pcm". Returns how many samples.
        public static int Decode(byte[] src, int off, int n, int pred, int idx, short[] pcm)
        {
            for (int i = 0; i < n; i++)
            {
                int c = (src[off + (i >> 1)] >> ((i & 1) * 4)) & 15, step = StepTab[idx], d = step >> 3;
                if ((c & 4) != 0) d += step;
                if ((c & 2) != 0) d += step >> 1;
                if ((c & 1) != 0) d += step >> 2;
                pred += (c & 8) != 0 ? -d : d;
                if (pred > 32767) pred = 32767; else if (pred < -32768) pred = -32768;
                idx += IndexTab[c & 7];
                if (idx < 0) idx = 0; else if (idx > 88) idx = 88;
                pcm[i] = (short)pred;
            }
            return n;
        }

        readonly int dev;
        IntPtr h = IntPtr.Zero;
        int rate, queued;
        bool dropping;
        Queue<IntPtr> pending = new Queue<IntPtr>();

        public MicOut(int device) { dev = device; }

        bool Open(int r)
        {
            CloseLater();
            WAVEFORMATEX f = new WAVEFORMATEX();
            f.wFormatTag = 1; f.nChannels = 1; f.nSamplesPerSec = (uint)r; f.wBitsPerSample = 16; f.nBlockAlign = 2; f.nAvgBytesPerSec = (uint)(r * 2);
            IntPtr hh;
            if (waveOutOpen(out hh, (uint)dev, ref f, IntPtr.Zero, IntPtr.Zero, 0) != 0) return false;
            h = hh; rate = r; queued = 0; dropping = false;
            return true;
        }

        // Gives back the pieces Windows has finished playing.
        void Reap()
        {
            while (pending.Count > 0)
            {
                IntPtr b = pending.Peek();
                if ((Marshal.ReadInt32(b, OffFlags) & 1) == 0) break;
                waveOutUnprepareHeader(h, b, (uint)HdrSize);
                queued -= (int)Marshal.ReadIntPtr(b, OffUser);
                Marshal.FreeHGlobal(b);
                pending.Dequeue();
            }
        }

        bool Push(short[] pcm, int n)
        {
            IntPtr b = Marshal.AllocHGlobal(HdrSize + n * 2);
            Zero(b, (UIntPtr)(uint)(HdrSize + n * 2));
            IntPtr data = IntPtr.Add(b, HdrSize);
            Marshal.WriteIntPtr(b, 0, data);
            Marshal.WriteInt32(b, OffLen, n * 2);
            Marshal.WriteIntPtr(b, OffUser, (IntPtr)n);
            if (pcm != null) Marshal.Copy(pcm, 0, data, n);
            if (waveOutPrepareHeader(h, b, (uint)HdrSize) != 0) { Marshal.FreeHGlobal(b); return false; }
            if (waveOutWrite(h, b, (uint)HdrSize) != 0) { waveOutUnprepareHeader(h, b, (uint)HdrSize); Marshal.FreeHGlobal(b); return false; }
            pending.Enqueue(b); queued += n;
            return true;
        }

        public bool Play(short[] pcm, int n, int r)
        {
            if (h == IntPtr.Zero || r != rate) { if (!Open(r)) return false; }
            Reap();
            // Pieces arrive unevenly. With nothing left playing, start with a little silence so the next late piece
            // doesn't leave a hole. With a lot waiting (the link stalled, then caught up in a burst), skip pieces until
            // little is waiting again, so the voice doesn't stay that far behind for the rest of the call.
            if (queued > rate * 3 / 10) dropping = true; else if (queued <= rate / 10) dropping = false;
            if (dropping) return true;
            if (pending.Count == 0 && !Push(null, rate * 6 / 100)) return false;
            return Push(pcm, n);
        }

        // Closing talks to a sound driver, which is allowed to take its time: not on the session's own thread.
        public void CloseLater()
        {
            IntPtr hh = h; Queue<IntPtr> q = pending;
            h = IntPtr.Zero; pending = new Queue<IntPtr>(); queued = 0;
            if (hh == IntPtr.Zero) return;
            Thread t = new Thread(delegate()
            {
                try
                {
                    waveOutReset(hh);
                    foreach (IntPtr b in q) { waveOutUnprepareHeader(hh, b, (uint)HdrSize); Marshal.FreeHGlobal(b); }
                    waveOutClose(hh);
                }
                catch { }
            });
            t.IsBackground = true; t.Name = "mic-close";
            t.Start();
        }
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
                            // (Flag 4 is Windows saying the time on this packet can't be trusted: then it simply follows the last one.)
                            bool timed = qpc != 0 && (flags & 4) == 0;
                            long at = timed ? (long)(qpc * (double)srcRate / 10000000.0)
                                : first ? (long)(Stopwatch.GetTimestamp() * (double)srcRate / Stopwatch.Frequency) - frames
                                : origin + srcPos;
                            long off = first ? 0 : at - origin - srcPos;
                            if (first || Math.Abs(off) > srcRate / 16)
                            {
                                Flush();
                                if (first) { origin = at; first = false; }
                                srcPos = at - origin; sumL = 0; sumR = 0; cnt = 0;
                            }
                            // The sound card's clock and the PC's clock drift apart slowly. Follow that, so it
                            // never adds up to a jump (which would be heard as a click or a dropped bit of sound).
                            else origin += off / 32;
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
        volatile bool closed, forceKey = true, blocked, monDirty, uac;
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
        // Video (H.264) instead of still pictures, when the viewer's browser can decode it.
        const int MinBitrate = 500000;
        readonly object frameLock = new object();
        volatile bool vidOn, vidKey;
        volatile string encPref = "auto", vidMode = "", vidWhy = "";
        long loopBeat;                 // when the video loop last went round (0 = not running)
        int capGen;                    // goes up when a stuck picture thread is left behind and replaced
        static long hwBadUntil;        // the graphics card's encoder hung: leave it alone until then
        volatile int bitrate, smallFrames, encMs;
        int vidW, vidH, vidFails;
        long vidRetryAt, lastDown, lastUp, vBestCur = long.MaxValue, vBestPrev = long.MaxValue, vBestAt, vBest = long.MaxValue, behindSince = -1;

        public bool Counted = true;
        public bool Authed;
        public readonly DateTime Since = DateTime.UtcNow;
        public int Fps { get { return clock.ElapsedMilliseconds - statStart > 2500 ? 0 : fps; } }
        public int Kbps { get { return clock.ElapsedMilliseconds - statStart > 2500 ? 0 : kbps; } }
        public int Screen { get { return screen; } }
        public string Video { get { return vidMode; } }
        public int EncodeMs { get { return encMs; } }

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

        // ---------------------------------------------------------------- the viewer's microphone

        MicOut mic;
        VirtualPad pad;
        bool padTried;
        string micName = "";
        readonly short[] micPcm = new short[4800];

        // One piece: version, step index, start value, samples a second, sample count, then 4 bits a sample.
        void OnMic(byte[] plain)
        {
            if (host.Cfg.ViewOnly || plain.Length < 10 || plain[1] != 1) return;
            int idx = plain[2], pred = (short)((plain[3] << 8) | plain[4]), rate = (plain[5] << 8) | plain[6], n = (plain[7] << 8) | plain[8];
            if (idx > 88 || rate < 8000 || rate > 48000 || n < 1 || n > micPcm.Length || plain.Length < 9 + (n + 1) / 2) return;
            if (mic == null)
            {
                int id; string name;
                if (!MicOut.Find(out id, out name)) return;
                mic = new MicOut(id); micName = name;
                host.Log("The viewer's microphone is on. Apps on this PC hear it as \"" + name + "\".");
            }
            MicOut.Decode(plain, 9, n, pred, idx, micPcm);
            if (!mic.Play(micPcm, n, rate))
            {
                host.Log("Couldn't play the viewer's microphone into \"" + micName + "\".");
                MicOff(false);
            }
        }

        // What the viewer is told: the name of the microphone its voice would come out of, or nothing if it can't.
        static string MicName(Config cfg)
        {
            int id; string name;
            return !cfg.ViewOnly && MicOut.Find(out id, out name) ? name : "";
        }

        void PadOff(bool say)
        {
            VirtualPad p = pad; pad = null; padTried = false;
            if (p == null) return;
            p.CloseLater();
            if (say) host.Log("The viewer's controller is unplugged.");
        }

        void MicOff(bool say)
        {
            MicOut m = mic; mic = null;
            if (m == null) return;
            m.CloseLater();
            if (say) host.Log("The viewer's microphone is off.");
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
                if (soundQ.Count >= 25) soundQ.Clear();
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
                    else if (plain[0] == 6) OnMic(plain);
                    CheckCapture();
                }
            }
            catch { }
            finally
            {
                Abort();
                SetSound(false);
                MicOff(true);
                PadOff(true);
                ReleaseAll();
                DropTransfers();
                host.SessionEnded(this);
                try { ws.Dispose(); } catch { }
            }
        }

        // The picture thread can get stuck inside a graphics driver that stops answering. A stuck thread can't be
        // freed, so it is left behind and a new one takes over - without the graphics card's encoder for a while.
        void CheckCapture()
        {
            long beat = Interlocked.Read(ref loopBeat);
            if (beat == 0 || closed || clock.ElapsedMilliseconds - beat < 8000) return;
            Interlocked.Exchange(ref loopBeat, 0);
            Interlocked.Increment(ref capGen);
            Interlocked.Exchange(ref hwBadUntil, DateTime.UtcNow.AddMinutes(30).Ticks);
            vidMode = ""; vidFails = 0;
            Interlocked.Exchange(ref vidRetryAt, 0);
            host.Log("The video encoder stopped answering. Starting the picture again, without the graphics card's encoder for a while.");
            Thread cap = new Thread(CaptureLoop);
            cap.IsBackground = true; cap.Name = "capture";
            cap.Start();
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
                    CheckPrompt();
                    break;
                case "m":
                    if (can && Has(m, "x") && Has(m, "y")) { Native.MoveTo(Num(m, "x"), Num(m, "y"), screen); Touched(); }
                    break;
                case "mr":
                    if (can) { Native.MoveBy(Int(m, "dx"), Int(m, "dy")); Touched(); }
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
                    if (q == "auto" || q == "max" || q == "high" || q == "mid" || q == "low" || q == "min")
                    {
                        quality = q; forceKey = true;
                        int top = MaxBitrate();
                        if (bitrate > 0) bitrate = Math.Min(top, Math.Max(bitrate, top / 3));
                        PushInfo(); Touched();
                    }
                    break;
                }
                case "vid":
                {
                    // The viewer says whether its browser can show video, and which encoder it would like.
                    string e = Str(m, "enc");
                    if (e == "auto" || e == "cpu") encPref = e;
                    vidOn = Num(m, "on") != 0;
                    vidRetryAt = 0; vidFails = 0;
                    Touched();
                    break;
                }
                case "kf":
                    // The viewer's decoder lost its place: send a picture it can start from.
                    vidKey = true; wake.Set();
                    break;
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
                        if (vidMode.Length > 0) TuneBitrate(rtt, nowMs);
                        Interlocked.Exchange(ref ackedFrames, n);
                        wake.Set();
                    }
                    break;
                }
                case "au": SetSound(Num(m, "on") != 0); break;
                case "mic": if (Num(m, "on") == 0) MicOff(true); break;
                case "g":
                    if (!can) break;
                    if (Num(m, "off") != 0) { PadOff(true); break; }
                    if (pad == null)
                    {
                        if (padTried) break;
                        padTried = true;
                        string why;
                        pad = VirtualPad.Open(out why);
                        if (pad == null) { host.Log("Couldn't plug the viewer's controller into this PC. " + why); break; }
                        padTried = false;
                        host.Log("The viewer's controller is plugged into this PC as an Xbox 360 controller.");
                    }
                    pad.Set(Int(m, "b"), Int(m, "lt"), Int(m, "rt"), Int(m, "lx"), Int(m, "ly"), Int(m, "rx"), Int(m, "ry"));
                    Touched();
                    break;
                case "xs": TransferStart(m); break;
                case "xe": TransferEnd(Str(m, "id"), false); break;
                case "xc": TransferEnd(Str(m, "id"), true); break;
                case "bye": Abort(); break;
            }
        }

        // ---------------------------------------------------------------- what the viewer is told about this PC

        // Windows' administrator prompt ("Do you want to allow this app to make changes?") is drawn by consent.exe.
        // Windows lets no ordinary program press its buttons, not even one running as administrator, so the
        // viewer is only told that one is waiting. Checked with every ping, about every 2 seconds.
        void CheckPrompt()
        {
            bool now = false;
            try
            {
                Process[] ps = Process.GetProcessesByName("consent");
                now = ps.Length > 0;
                foreach (Process p in ps) p.Dispose();
            }
            catch { }
            if (now == uac) return;
            uac = now;
            host.Log(now ? "Windows is showing an administrator prompt. Only someone at the PC can answer it." : "The administrator prompt is gone.");
            PushInfo();
        }

        // True when Windows shows administrator prompts as a normal window (Show-Admin-Prompts.bat), which the
        // host can copy, instead of on its separate protected screen, which it can't.
        static bool PromptsOnScreen()
        {
            try
            {
                object v = Microsoft.Win32.Registry.GetValue(@"HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System", "PromptOnSecureDesktop", 1);
                return v is int && (int)v == 0;
            }
            catch { return false; }
        }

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
              .Append(",\"viewOnly\":").Append(cfg.ViewOnly ? "true" : "false").Append(",\"rel\":true")
              .Append(",\"pad\":").Append(!cfg.ViewOnly && VirtualPad.Tool() != null ? "true" : "false")
              .Append(",\"blocked\":").Append(blocked ? "true" : "false")
              .Append(",\"uac\":").Append(uac ? "true" : "false")
              .Append(",\"uacSee\":").Append(PromptsOnScreen() ? "true" : "false")
              .Append(",\"q\":\"").Append(quality).Append("\"")
              .Append(",\"snd\":true")
              .Append(",\"mic\":").Append(HostApp.J(MicName(cfg)))
              .Append(",\"vid\":true,\"vmode\":\"").Append(vidMode).Append("\"")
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
                int myGen = Volatile.Read(ref capGen);
                while (!closed && myGen == Volatile.Read(ref capGen))
                {
                    if (vidOn && clock.ElapsedMilliseconds >= Interlocked.Read(ref vidRetryAt))
                    {
                        bool ran = false;
                        try { ran = VideoLoop(myGen); } catch { }
                        if (closed || myGen != Volatile.Read(ref capGen)) break;
                        vidFails = ran ? 0 : vidFails + 1;
                        if (!ran && vidFails == 1)
                            host.Log("Smooth video isn't possible right now (" + (vidWhy.Length > 0 ? vidWhy : "unknown reason") + "). Sending still pictures and trying again shortly.");
                        Interlocked.Exchange(ref vidRetryAt, clock.ElapsedMilliseconds + (ran ? 0 : Math.Min(10000, 3000 * vidFails)));
                        // Back to still pictures (the viewer asked, or video isn't possible right now): begin with a whole one.
                        monSig = ""; lastMonCheck = -100000; forceKey = true;
                        continue;
                    }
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
            lock (frameLock)
            {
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
            Count(total);
            }
        }

        void Count(int bytes)
        {
            long t = clock.ElapsedMilliseconds;
            statBytes += bytes; statFrames++;
            if (t - statStart >= 1000)
            {
                long span = Math.Max(1, t - statStart);
                fps = (int)(statFrames * 1000 / span); kbps = (int)(statBytes * 8 / span);
                statStart = t; statBytes = 0; statFrames = 0;
            }
        }

        // ---------------------------------------------------------------- the picture, as video
        // When the viewer's browser can decode H.264, the screen goes out as real video instead of still pictures:
        // Windows hands over each finished picture (no copying the whole screen, no hunting for what changed), a
        // video encoder squeezes it, and it leaves straight away.

        // The most bits per second each "Picture" setting may use, for a 1920x1080 screen (others in proportion).
        int MaxBitrate()
        {
            int full;
            switch (quality)
            {
                case "max": full = 24000000; break;
                case "high": full = 12000000; break;
                case "mid": full = 6000000; break;
                case "low": full = 3000000; break;
                case "min": full = 1200000; break;
                default: full = 16000000; break;
            }
            return (int)(full * SizeFactor());
        }
        double SizeFactor() { return Math.Max(0.4, Math.Min(3.0, vidW * (double)vidH / (1920.0 * 1080.0))); }

        // Judges the connection by how long pictures take to be confirmed, compared with its own best time:
        // slower than usual means they are queueing somewhere, so send fewer bits; as quick as usual while the
        // current amount is really being used means there is room for more.
        void TuneBitrate(long rtt, long nowMs)
        {
            if (nowMs - vBestAt > 10000) { vBestPrev = vBestCur; vBestCur = long.MaxValue; vBestAt = nowMs; }
            if (rtt < vBestCur) vBestCur = rtt;
            long best = Math.Min(vBestCur, vBestPrev);
            Interlocked.Exchange(ref vBest, best);
            int br = bitrate;
            if (br <= 0) return;
            if (rtt > best + Math.Max(60, best / 2))
            {
                if (nowMs - lastDown > 500) { br = Math.Max(MinBitrate, br / 5 * 4); lastDown = nowMs; }
            }
            else if (rtt < best + Math.Max(30, best / 4) && nowMs - lastUp > 400 && nowMs - lastDown > 2500 && kbps * 1000L > br / 2)
            {
                br += br / 10 + 100000; lastUp = nowMs;
            }
            bitrate = Math.Max(MinBitrate, Math.Min(MaxBitrate(), br));
        }

        // True while the viewer is further behind than this connection normally runs. Waiting then, instead of
        // adding to the queue, is what keeps the delay short: the next picture sent is the newest one.
        bool Behind(long now)
        {
            int acked = Volatile.Read(ref ackedFrames);
            int flying = Volatile.Read(ref sentFrames) - acked;
            if (flying <= 0) { behindSince = -1; return false; }
            long best = Interlocked.Read(ref vBest);
            if (best == long.MaxValue) best = 120;
            bool behind = flying >= 30 || now - sendAt[(acked + 1) & 63] > best + Math.Max(90, best / 2);
            if (!behind) { behindSince = -1; return false; }
            if (behindSince < 0) behindSince = now;
            if (now - behindSince > 3000)
            {
                // Nothing confirmed for seconds. Rather than freeze for good over one lost confirmation, start over.
                Interlocked.Exchange(ref ackedFrames, Volatile.Read(ref sentFrames));
                behindSince = -1; vidKey = true;
                return false;
            }
            return true;
        }

        H264Enc OpenEncoder(bool processor)
        {
            if (DateTime.UtcNow.Ticks < Interlocked.Read(ref hwBadUntil)) processor = true;
            // The one asked for first; if that one won't start, the other is better than no video at all.
            H264Enc e = H264Enc.Open(vidW, vidH, 60, bitrate, !processor);
            if (e == null) e = H264Enc.Open(vidW, vidH, 60, bitrate, processor);
            return e;
        }

        // Called on the encoder's thread with each encoded picture.
        void SendVideo(byte[] data, bool key)
        {
            if (closed) return;
            byte[] msg = new byte[10 + data.Length];
            int o = 0;
            lock (frameLock)
            {
                uint id = (uint)(sentFrames + 1);
                msg[o++] = 5;
                msg[o++] = (byte)(key ? 1 : 0);
                Put32(msg, ref o, id);
                Put16(msg, ref o, vidW); Put16(msg, ref o, vidH);
                Buffer.BlockCopy(data, 0, msg, o, data.Length);
                sendAt[id & 63] = clock.ElapsedMilliseconds;
                Interlocked.Increment(ref sentFrames);
                smallFrames = data.Length < 2500 ? smallFrames + 1 : 0;
                if (!SendSealed(msg, msg.Length)) return;
                Count(msg.Length);
            }
        }

        // Runs until the viewer leaves or turns video off. False = video can't be done right now (lock screen,
        // administrator prompt, a PC with no such encoder): the caller carries on with still pictures for a while.
        bool VideoLoop(int myGen)
        {
            DxCap cap = null; H264Enc enc = null;
            IntPtr nv = IntPtr.Zero;
            string sig = "", curKey = "", pref = "";
            int monX = 0, monY = 0, lost = 0, refine = 0, sentRate = 0, fed = 0;
            long lastMon = -100000, lastCur = -100000, lastFeed = -100000, stuckSince = -1;
            bool have = false, needKey = true, processor = false;
            try
            {
                Mf.CoInitializeEx(IntPtr.Zero, 0);
                while (!closed && vidOn && myGen == Volatile.Read(ref capGen))
                {
                    long now = clock.ElapsedMilliseconds;
                    Interlocked.Exchange(ref loopBeat, now);
                    if (cap == null || enc == null || monDirty || now - lastMon > 2000 || pref != encPref)
                    {
                        lastMon = now; monDirty = false;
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
                        StringBuilder sb = new StringBuilder().Append(idx);
                        foreach (Mon mm in mons) sb.Append('|').Append(mm.X).Append(',').Append(mm.Y).Append(',').Append(mm.W).Append(',').Append(mm.H);
                        if (cap == null || enc == null || sb.ToString() != sig || pref != encPref)
                        {
                            bool keepEncoder = enc != null && !enc.Dead && pref == encPref && vidW == (mon.W & ~1) && vidH == (mon.H & ~1);
                            if (cap != null) { cap.Dispose(); cap = null; }
                            cap = DxCap.Open(mon.X, mon.Y, mon.W, mon.H);
                            if (cap == null) { vidWhy = "Windows won't hand over the screen that way at the moment: lock screen, an administrator prompt, or an older graphics driver"; return false; }
                            sig = sb.ToString(); monX = mon.X; monY = mon.Y;
                            if (!keepEncoder)
                            {
                                if (enc != null) { enc.DisposeLater(); enc = null; }
                                if (pref != encPref) processor = false;
                                pref = encPref;
                                vidW = mon.W & ~1; vidH = mon.H & ~1;
                                if (vidW < 64 || vidH < 64) { vidWhy = "the screen is too small"; return false; }
                                bitrate = Math.Min(MaxBitrate(), (int)(6000000 * SizeFactor()));
                                H264Enc.Why = "";
                                Interlocked.Exchange(ref loopBeat, clock.ElapsedMilliseconds);
                                enc = OpenEncoder(processor || pref == "cpu");
                                if (enc == null) { string w = H264Enc.Why; vidWhy = w.Length > 0 ? w : "this PC has no usable video encoder"; return false; }
                                enc.OnFrame = SendVideo;
                                sentRate = bitrate; fed = 0;
                                if (nv != IntPtr.Zero) Marshal.FreeHGlobal(nv);
                                nv = Marshal.AllocHGlobal(vidW * vidH * 3 / 2);
                                vidMode = enc.Hardware ? "gpu" : "cpu";
                                host.Log("Sending video: " + vidW + "x" + vidH + ", " + (enc.Hardware ? "graphics card (" + enc.Name + ")" : "processor (" + enc.Name + ")") + ".");
                            }
                            have = false; needKey = true; stuckSince = -1;
                            PushInfo();
                        }
                    }
                    if (blocked) { blocked = false; PushInfo(); }
                    if (now - lastCur >= 30) { if (SendCursor(monX, monY, cap.W, cap.H, ref curKey)) lastCur = now; }

                    // Never run ahead: not of the encoder, and not of the connection.
                    bool busy = enc.Pending >= 2;
                    if (busy && stuckSince < 0) stuckSince = now;
                    if (!busy) stuckSince = -1;
                    if (enc.Dead || (busy && now - stuckSince > 1500))
                    {
                        enc.DisposeLater(); enc = null;
                        if (++lost > 3) { vidWhy = "the video encoder stopped answering"; return false; }
                        continue;
                    }
                    if (busy || Behind(now)) { wake.WaitOne(4); continue; }
                    if (now - lastFeed < 15) { wake.WaitOne((int)(15 - (now - lastFeed))); continue; }

                    int r = cap.Acquire(!have ? 250 : refine > 0 ? (int)Math.Max(1, Math.Min(40, lastFeed + 40 - now)) : 50);
                    if (r < 0)
                    {
                        // Resolution change, lock screen or administrator prompt: open the screen again, or give up for now.
                        cap.Dispose(); cap = null;
                        if (++lost > 2) { vidWhy = "the screen is locked, changing, or showing an administrator prompt"; return false; }
                        Thread.Sleep(150);
                        continue;
                    }
                    now = clock.ElapsedMilliseconds;
                    bool feed = false;
                    if (r == 1)
                    {
                        Nv12.Convert(cap.Data, cap.Pitch, nv, vidW, vidH, cap.DirtyTop, cap.DirtyBottom);
                        cap.DirtyTop = cap.H; cap.DirtyBottom = 0;
                        have = true; feed = true; lost = 0;
                        refine = 45; smallFrames = 0;
                    }
                    else if (have && (needKey || vidKey)) feed = true;
                    else if (have && refine > 0 && now - lastFeed >= 40)
                    {
                        // Nothing is moving: send the same picture again a few times. The encoder spends those bits on
                        // sharpening it, and they cost next to nothing once it is as sharp as it gets.
                        if (smallFrames >= 3) refine = 0; else { feed = true; refine--; }
                    }
                    if (!feed) continue;
                    bool key = needKey || vidKey;
                    int br = bitrate;
                    if (Math.Abs(br - sentRate) * 20L > sentRate) { enc.SetBitrate(br); sentRate = br; }
                    if (!enc.Feed(nv, key))
                    {
                        enc.DisposeLater(); enc = null;
                        if (++lost > 3) { vidWhy = "the video encoder stopped taking pictures"; return false; }
                        continue;
                    }
                    if (key) { needKey = false; vidKey = false; }
                    lastFeed = now; fed++;
                    encMs = (int)Math.Round(enc.DelayMs);
                    // The graphics card can be too busy (a game, another video) to answer in good time. On
                    // "automatic", the processor takes over in that case.
                    if (enc.Hardware && pref == "auto" && !processor && fed > 120 && enc.DelayMs > 60)
                    {
                        processor = true;
                        enc.DisposeLater(); enc = null;
                    }
                }
                return true;
            }
            catch (Exception ex) { vidWhy = ex.Message; return false; }
            finally
            {
                // The screen copy first: nothing that happens while closing the encoder may keep hold of it.
                if (cap != null) cap.Dispose();
                if (enc != null) enc.DisposeLater();
                if (myGen == Volatile.Read(ref capGen)) { vidMode = ""; Interlocked.Exchange(ref loopBeat, 0); }
                if (nv != IntPtr.Zero) Marshal.FreeHGlobal(nv);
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
    // The tunnel program is started on its own, tied to nothing, and a note about it is kept beside the settings.
    // A host that starts while it is still running carries on with it, so restarting the host keeps the same
    // address instead of asking Cloudflare for a new one. Stopping the host on purpose (closing its window,
    // Ctrl+C) stops the tunnel too.
    class Tunnel
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct STARTUPINFO
        {
            public int cb;
            public string lpReserved, lpDesktop, lpTitle;
            public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
            public short wShowWindow, cbReserved2;
            public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
        delegate bool CtrlHandler(uint type);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr procAttrs, IntPtr threadAttrs, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(CtrlHandler handler, bool add);

        static readonly Regex UrlRe = new Regex(@"https://([a-z0-9][a-z0-9-]*)\.trycloudflare\.com", RegexOptions.IgnoreCase);
        static readonly Regex WholeUrlRe = new Regex(@"^https://[a-z0-9][a-z0-9-]*\.trycloudflare\.com$");
        static readonly Regex MessageRe = new Regex(@"""message"":""((?:[^""\\]|\\.)*)""");
        static CtrlHandler closeHook;   // kept here so it is never tidied away while Windows may still call it
        readonly HostApp host;
        readonly string exe, dir, notePath, logPath;
        readonly int port;
        readonly AutoResetEvent nap = new AutoResetEvent(false);
        Process proc;
        long procStarted;
        volatile bool stop;
        public volatile string Url = "", State = "starting", Last = "";

        public Tunnel(HostApp host, string exe, int port, string dir)
        {
            this.host = host; this.exe = exe; this.port = port; this.dir = dir;
            notePath = Path.Combine(dir, "tunnel.json");
            logPath = Path.Combine(dir, "tunnel.log");
        }

        public void Start()
        {
            // Closing the host's window, signing out and shutting down all count as stopping on purpose.
            try
            {
                closeHook = delegate(uint type) { if (type == 2 || type == 5 || type == 6) { try { Stop(); } catch { } } return false; };
                SetConsoleCtrlHandler(closeHook, true);
            }
            catch { }
            Thread t = new Thread(Run);
            t.IsBackground = true; t.Name = "tunnel";
            t.Start();
        }

        // Stopping on purpose. A host that is simply ended (a crash, or being restarted) never gets here, and
        // that is what leaves the tunnel running for the next one.
        public void Stop()
        {
            stop = true; nap.Set();
            Process p = proc;
            try { if (p != null && !p.HasExited) p.Kill(); } catch { }
            try { File.Delete(notePath); } catch { }
        }

        // The note a later host reads to find this tunnel: which program it is, and the address it was given.
        void Save(string url)
        {
            Process p = proc;
            if (p == null) return;
            try { File.WriteAllText(notePath, "{\"pid\":" + p.Id + ",\"started\":\"" + procStarted + "\",\"port\":" + port + ",\"url\":" + HostApp.J(url) + "}"); }
            catch { }
        }

        void OnLine(string line)
        {
            if (string.IsNullOrEmpty(line)) return;
            Match msg = MessageRe.Match(line);
            string text = msg.Success ? msg.Groups[1].Value : line;
            Last = text.Length > 200 ? text.Substring(0, 200) : text;
            Match m = UrlRe.Match(line);
            if (!m.Success || m.Groups[1].Value.ToLowerInvariant() == "api") return;
            string url = m.Value.ToLowerInvariant();
            if (url == Url) return;
            Url = url; State = "online";
            Save(url);
            host.Log("Reachable from other networks at " + url);
        }

        // A tunnel left running by the host before this one, if it is still there and still ours.
        Process Adopt()
        {
            try
            {
                if (!File.Exists(notePath)) return null;
                Dictionary<string, object> m = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(File.ReadAllText(notePath));
                long started = Convert.ToInt64(Convert.ToString(m["started"]), CultureInfo.InvariantCulture);
                string url = Convert.ToString(m["url"]);
                Process p = Process.GetProcessById(Convert.ToInt32(m["pid"]));
                // Windows hands the same number to another program once the first has gone, so make sure of it.
                if (p.HasExited || p.StartTime.ToUniversalTime().Ticks != started
                    || !string.Equals(p.ProcessName, Path.GetFileNameWithoutExtension(exe), StringComparison.OrdinalIgnoreCase)) return null;
                if (Convert.ToInt32(m["port"]) != port || !WholeUrlRe.IsMatch(url))
                {
                    // Ours, but no use: it never got an address, or it leads to another door.
                    try { p.Kill(); } catch { }
                    return null;
                }
                proc = p; procStarted = started;
                Url = url; State = "online";
                host.Log("The tunnel was still running, so the address is the same: " + url);
                return p;
            }
            catch { return null; }
        }

        Process Launch()
        {
            try { File.Delete(logPath); } catch { }
            StringBuilder cmd = new StringBuilder();
            cmd.Append('"').Append(exe).Append("\" tunnel --no-autoupdate --logfile \"").Append(logPath)
               .Append("\" --url http://127.0.0.1:").Append(port).Append(" --http-host-header 127.0.0.1:").Append(port);
            STARTUPINFO si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            PROCESS_INFORMATION pi;
            // No window, none of this program's open files or connections, and outside any group this program
            // is in: nothing that ends this program ends the tunnel with it.
            const uint NoWindow = 0x08000000, OutsideJob = 0x01000000;
            if (!CreateProcess(exe, cmd, IntPtr.Zero, IntPtr.Zero, false, NoWindow | OutsideJob, IntPtr.Zero, dir, ref si, out pi)
                && !CreateProcess(exe, cmd, IntPtr.Zero, IntPtr.Zero, false, NoWindow, IntPtr.Zero, dir, ref si, out pi))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                Process p = Process.GetProcessById(pi.dwProcessId);
                procStarted = p.StartTime.ToUniversalTime().Ticks;
                return p;
            }
            finally { CloseHandle(pi.hThread); CloseHandle(pi.hProcess); }
        }

        // Waits for the tunnel program to end, reading what it adds to its log in the meantime.
        void Follow(Process p, bool fromEnd)
        {
            long pos = 0;
            if (fromEnd) { try { pos = new FileInfo(logPath).Length; } catch { pos = 0; } }
            StringBuilder line = new StringBuilder();
            byte[] buf = new byte[8192];
            for (;;)
            {
                bool ended = p.WaitForExit(500);
                try
                {
                    if (File.Exists(logPath))
                    {
                        using (FileStream f = new FileStream(logPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        {
                            if (f.Length < pos) pos = 0;
                            f.Position = pos;
                            int n;
                            while ((n = f.Read(buf, 0, buf.Length)) > 0)
                            {
                                pos += n;
                                for (int i = 0; i < n; i++)
                                {
                                    char c = (char)buf[i];
                                    if (c == '\n') { OnLine(line.ToString()); line.Length = 0; }
                                    else if (c != '\r' && line.Length < 4000) line.Append(c);
                                }
                            }
                        }
                    }
                }
                catch { }
                if (ended || stop) return;
            }
        }

        void Run()
        {
            int wait = 5000;
            bool first = true;
            while (!stop)
            {
                State = "starting"; Url = "";
                DateTime began = DateTime.UtcNow;
                try
                {
                    Process p = first ? Adopt() : null;
                    bool kept = p != null;
                    first = false;
                    if (!kept)
                    {
                        Last = "";
                        p = Launch();
                        proc = p;
                        Save("");
                    }
                    if (stop) { try { p.Kill(); } catch { } break; }
                    Follow(p, kept);
                }
                catch (Exception ex) { Last = ex.Message; }
                if (stop) break;
                Url = ""; State = "error";
                try { File.Delete(notePath); } catch { }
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
            Mf.FullSpeed();
            LoadConfig(true);
            admin.Prefixes.Add(origin + "/");
            admin.Start();
            pub.Prefixes.Add("http://127.0.0.1:" + PublicPort + "/");
            pub.Start();
            Thread a = new Thread(AdminLoop); a.IsBackground = true; a.Name = "admin"; a.Start();
            Thread p = new Thread(PublicLoop); p.IsBackground = true; p.Name = "public"; p.Start();
            if (tunnelExe.Length > 0) { tunnel = new Tunnel(this, tunnelExe, PublicPort, configDir); tunnel.Start(); }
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
                   .Append(",\"screen\":").Append(v.Screen + 1).Append(",\"fps\":").Append(v.Fps).Append(",\"kbps\":").Append(v.Kbps)
                   .Append(",\"video\":\"").Append(v.Video).Append("\",\"encodeMs\":").Append(v.EncodeMs).Append('}');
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

# The video part reads the screen's memory directly, which needs the compiler's "unsafe" switch.
$compile = New-Object System.CodeDom.Compiler.CompilerParameters
$compile.GenerateInMemory = $true
$compile.CompilerOptions = '/unsafe /optimize+'
[void]$compile.ReferencedAssemblies.AddRange([string[]]@('System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll'))
Add-Type -TypeDefinition $source -CompilerParameters $compile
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
