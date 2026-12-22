# NerdyTeK Audio - a small, clean volume mixer for Windows. Made by TeK.
#
# What it is: the Windows volume mixer, made small and easy. Your main volume, your mic, and every app that
# is making sound, in one little bar on top of your game, with a full window one click away.
# It works with any speakers, headset or microphone. No special hardware is needed.
#
# How it keeps your sound safe:
#   * It only ever changes two things: a volume and a mute (of a device, or of one app). The same two things
#     the Windows volume mixer changes. And only when YOU move a slider, scroll on a tile or press a button.
#   * It never changes which device is the default, never installs or touches a driver, never records or
#     listens to your sound (it only reads the same level meters Windows draws), and uses nothing exclusive.
#   * The moment it opens it remembers how every volume was. Settings has a button that puts them all back.
#   * It never talks to the internet.

$ErrorActionPreference = 'Stop'
$Version = '0.3.7'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$Here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $env:APPDATA 'NerdyTeK'
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }
$CfgPath = Join-Path $DataDir 'audio.json'
$LogPath = Join-Path $DataDir 'audio.log'
try { if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 512KB) { Remove-Item $LogPath } } catch { }
function Log([string]$m) { try { Add-Content -Path $LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $m) } catch { } }
# the same mistake is written to the log once, not ten times a second
$script:LogSeen = @{}
function Log-Once([string]$m) { if ($script:LogSeen.ContainsKey($m)) { return }; if ($script:LogSeen.Count -gt 200) { $script:LogSeen = @{} }; $script:LogSeen[$m] = $true; Log $m }
Log "start $Version"

# one copy at a time: a named Mutex. Nothing else is ever closed. (A copy that crashed leaves the Mutex
# "abandoned": then this copy simply owns it.)
$Mutex = New-Object System.Threading.Mutex($false, 'NerdyTeK.Audio')
$got = $false
try { $got = $Mutex.WaitOne(1500) } catch [System.Threading.AbandonedMutexException] { $got = $true }
# a second start asks the open copy to come forward (a named signal: nothing is closed, nothing is forced)
$ShowSignal = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'NerdyTeK.Audio.Show')
if (-not $got) { Log 'already open: asked that copy to show its window'; $null = $ShowSignal.Set(); return }

# --- the bits of Windows that PowerShell cannot reach on its own -------------------------------------------
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class NtAuWin {
    // (perf) hand back to Windows the memory this app is holding but not using. Windows does the same by itself
    // when a game needs memory; this just does it before anyone has to ask.
    [DllImport("psapi.dll")] static extern bool EmptyWorkingSet(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    public static void Trim() { try { EmptyWorkingSet(GetCurrentProcess()); } catch { } }
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int i);
    [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr h, int i, int v);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    // its own name on the taskbar, so it gets its own button with the TeK icon instead of sitting under PowerShell
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
    // is this window still "always on top"? If Windows took that away, or force is set, put it back on top
    // (without moving it, resizing it or taking the keyboard). Returns true when it had been lost.
    public static bool KeepOnTop(IntPtr h, bool force) {
        bool lost = (GetWindowLong(h, -20) & 0x8) == 0;
        if (lost || force) SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);
        return lost;
    }
    // clickable, but never takes focus from the game and is not on the taskbar
    public static void NoActivate(IntPtr h) {
        int ex = GetWindowLong(h, -20);
        SetWindowLong(h, -20, ex | 0x80 | 0x08000000);
    }
    // where a window with this exact title is on screen (left, top, right, bottom in screen pixels), or null
    // when there is none or it is hidden. Read-only: it only asks Windows where the window is.
    public static int[] RectOf(string title) {
        IntPtr h = FindWindow(null, title);
        if (h == IntPtr.Zero || !IsWindowVisible(h)) return null;
        RECT r;
        if (!GetWindowRect(h, out r)) return null;
        return new int[] { r.L, r.T, r.R, r.B };
    }
}
'@
try { $null = [NtAuWin]::SetCurrentProcessExplicitAppUserModelID('NerdyTeK.Audio') } catch { }

# --- what Windows itself is doing with sound ----------------------------------------------------------------
# If this part fails to load, the app still opens and says so.
$SoundCs = @'
// What Windows itself is doing with sound. It reads the playback and recording devices and
// every program's volume. The ONLY things it can change are a volume and a mute, of one device or one program (the
// same things the Windows volume mixer changes), and only when you move that slider or press that button.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace NtAuSound {
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorCo { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice endpoint);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int Item(uint index, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PropertyKey { public Guid fmtid; public int pid; }

    // big enough for a PROPVARIANT on 32-bit and 64-bit Windows
    [StructLayout(LayoutKind.Explicit)]
    struct PropVariant {
        [FieldOffset(0)] public short vt;
        [FieldOffset(8)] public IntPtr p;
        [FieldOffset(16)] public IntPtr pad;
    }

    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetAt(int index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
    }

    // only the two "read" methods are used; the ones before them are listed so the table lines up
    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume {
        [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int GetChannelCount(out uint count);
        [PreserveSig] int SetMasterVolumeLevel(float level, ref Guid context);
        [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid context);
        [PreserveSig] int GetMasterVolumeLevel(out float level);
        [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
        [PreserveSig] int SetChannelVolumeLevel(uint channel, float level, ref Guid context);
        [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid context);
        [PreserveSig] int GetChannelVolumeLevel(uint channel, out float level);
        [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
        [PreserveSig] int SetMute(int mute, ref Guid context);
        [PreserveSig] int GetMute(out int mute);
    }

    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterInformation {
        [PreserveSig] int GetPeakValue(out float peak);
    }

    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionManager2 {
        [PreserveSig] int GetAudioSessionControl(IntPtr sessionGuid, int flags, out IntPtr control);
        [PreserveSig] int GetSimpleAudioVolume(IntPtr sessionGuid, int flags, out IntPtr volume);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator sessions);
    }

    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionEnumerator {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetSession(int index, out IAudioSessionControl2 session);
    }

    [ComImport, Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl2 {
        [PreserveSig] int GetState(out int state);
        [PreserveSig] int GetDisplayName(out IntPtr name);
        [PreserveSig] int SetDisplayName(IntPtr name, IntPtr context);
        [PreserveSig] int GetIconPath(out IntPtr path);
        [PreserveSig] int SetIconPath(IntPtr path, IntPtr context);
        [PreserveSig] int GetGroupingParam(out Guid group);
        [PreserveSig] int SetGroupingParam(IntPtr group, IntPtr context);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr client);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr client);
        [PreserveSig] int GetSessionIdentifier(out IntPtr id);
        [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr id);
        [PreserveSig] int GetProcessId(out uint pid);
    }

    [ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISimpleAudioVolume {
        [PreserveSig] int SetMasterVolume(float level, ref Guid context);
        [PreserveSig] int GetMasterVolume(out float level);
        [PreserveSig] int SetMute(int mute, ref Guid context);
        [PreserveSig] int GetMute(out int mute);
    }

    public class Dev {
        public string Id = ""; public string Name = "";
        public bool IsDefault; public bool IsComm;
        public int Volume = -1; public bool Muted; public bool MuteKnown;
    }
    public class App {
        public string DeviceId = ""; public string Device = ""; public string Name = ""; public string Exe = "";
        public int Pid; public int Volume = -1; public bool Muted; public bool Playing;
        public string InstanceId = ""; public float Scalar = -1f; public bool MuteKnown;
    }

    public static class Sound {
        public static string Error = "";
        static Guid ctx = Guid.Empty;
        static Dictionary<int, string[]> names = new Dictionary<int, string[]>();
        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVariant v);

        static string NameOf(IMMDevice d) {
            try {
                IPropertyStore ps;
                if (d.OpenPropertyStore(0, out ps) != 0 || ps == null) return "";
                PropertyKey key = new PropertyKey();
                key.fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"); key.pid = 14;      // the device's friendly name
                PropVariant v;
                if (ps.GetValue(ref key, out v) != 0) return "";
                try { return (v.vt == 31 && v.p != IntPtr.Zero) ? Marshal.PtrToStringUni(v.p) : ""; }
                finally { PropVariantClear(ref v); }
            } catch { return ""; }
        }
        static string IdOf(IMMDevice d) { string id; return (d != null && d.GetId(out id) == 0 && id != null) ? id : ""; }
        static string DefaultId(IMMDeviceEnumerator en, int flow, int role) {
            IMMDevice d;
            return (en.GetDefaultAudioEndpoint(flow, role, out d) == 0 && d != null) ? IdOf(d) : "";
        }

        // flow 0 = playback, 1 = recording. Read-only.
        public static List<Dev> Devices(int flow) {
            List<Dev> list = new List<Dev>();
            try {
                IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
                string def = DefaultId(en, flow, 0), comm = DefaultId(en, flow, 2);
                IMMDeviceCollection all;
                if (en.EnumAudioEndpoints(flow, 1, out all) != 0 || all == null) return list;
                uint n; all.GetCount(out n);
                Guid iid = typeof(IAudioEndpointVolume).GUID;
                for (uint i = 0; i < n; i++) {
                    IMMDevice dev;
                    if (all.Item(i, out dev) != 0 || dev == null) continue;
                    Dev x = new Dev();
                    x.Id = IdOf(dev); x.Name = NameOf(dev);
                    if (x.Name == "") x.Name = "Device " + (i + 1);
                    x.IsDefault = x.Id != "" && x.Id == def; x.IsComm = x.Id != "" && x.Id == comm;
                    object o;
                    if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) == 0 && o != null) {
                        IAudioEndpointVolume ev = (IAudioEndpointVolume)o;
                        float lv; if (ev.GetMasterVolumeLevelScalar(out lv) == 0) x.Volume = (int)Math.Round(lv * 100);
                        int m; if (ev.GetMute(out m) == 0) { x.Muted = m != 0; x.MuteKnown = true; }
                    }
                    list.Add(x);
                }
                Error = "";
            } catch (Exception ex) { Error = ex.Message; }
            return list;
        }

        delegate void Each(IMMDevice dev, IAudioSessionControl2 ctl, uint pid);
        static void Walk(Each f) {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
            IMMDeviceCollection all;
            if (en.EnumAudioEndpoints(0, 1, out all) != 0 || all == null) return;
            uint n; all.GetCount(out n);
            Guid iid = typeof(IAudioSessionManager2).GUID;
            for (uint i = 0; i < n; i++) {
                IMMDevice dev;
                if (all.Item(i, out dev) != 0 || dev == null) continue;
                object o;
                if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0 || o == null) continue;
                IAudioSessionEnumerator sessions;
                if (((IAudioSessionManager2)o).GetSessionEnumerator(out sessions) != 0 || sessions == null) continue;
                int count; sessions.GetCount(out count);
                for (int s = 0; s < count; s++) {
                    IAudioSessionControl2 ctl;
                    if (sessions.GetSession(s, out ctl) != 0 || ctl == null) continue;
                    uint pid; if (ctl.GetProcessId(out pid) != 0) pid = 0;
                    f(dev, ctl, pid);
                }
            }
        }

        static string SessionId(IAudioSessionControl2 ctl) {
            IntPtr p = IntPtr.Zero;
            try {
                if (ctl.GetSessionInstanceIdentifier(out p) != 0 || p == IntPtr.Zero) return "";
                return Marshal.PtrToStringUni(p) ?? "";
            } catch { return ""; }
            finally { if (p != IntPtr.Zero) Marshal.FreeCoTaskMem(p); }
        }
        // Keep individual sessions for restore. Read-Sound still groups them for the UI.
        public static List<App> Apps() {
            List<App> list = new List<App>();
            Dictionary<int, bool> seen = new Dictionary<int, bool>();
            try {
                Walk(delegate(IMMDevice dev, IAudioSessionControl2 ctl, uint pid) {
                    int state; if (ctl.GetState(out state) != 0) state = 0;
                    if (state == 2) return;                                   // that program has gone
                    ISimpleAudioVolume vol = ctl as ISimpleAudioVolume;
                    if (vol == null) return;
                    string id = IdOf(dev);
                    App x = new App();
                    x.InstanceId = SessionId(ctl);
                    x.DeviceId = id; x.Device = NameOf(dev); x.Pid = (int)pid; x.Playing = state == 1;
                    if (pid == 0) x.Name = "System sounds";
                    else {
                        // looked up once per program, then remembered: asking Windows for a program's name reads the whole
                        // process list, and doing it for every entry every 2 s froze the window for a moment each time
                        string[] nm;
                        if (!names.TryGetValue((int)pid, out nm)) {
                            nm = new string[] { "", "Program " + pid };
                            try {
                                Process pr = Process.GetProcessById((int)pid);
                                nm[0] = pr.ProcessName; nm[1] = pr.ProcessName;
                                // the program's proper name, when Windows lets us read it
                                try { string d = pr.MainModule.FileVersionInfo.FileDescription; if (d != null && d.Trim().Length > 1) nm[1] = d.Trim(); } catch { }
                            } catch { }
                            names[(int)pid] = nm;
                        }
                        seen[(int)pid] = true;
                        x.Exe = nm[0]; x.Name = nm[1];
                    }
                    float lv; if (vol.GetMasterVolume(out lv) == 0) { x.Scalar = lv; x.Volume = (int)Math.Round(lv * 100); }
                    int m; if (vol.GetMute(out m) == 0) { x.Muted = m != 0; x.MuteKnown = true; }
                    list.Add(x);
                });
                // forget programs that have gone, so a new program that gets an old number is looked up again
                List<int> gone = new List<int>();
                foreach (int k in names.Keys) { if (!seen.ContainsKey(k)) gone.Add(k); }
                foreach (int k in gone) names.Remove(k);
                Error = "";
            } catch (Exception ex) { Error = ex.Message; }
            return list;
        }

        // how loud each program and each device is right now, 0 to 1. Read-only (the same meters Windows draws).
        // Keys: "a|<pid>|<device id>" for a program on a device, "d|<device id>" for a device.
        public static Dictionary<string, float> Levels() {
            Dictionary<string, float> lv = new Dictionary<string, float>();
            try {
                Walk(delegate(IMMDevice dev, IAudioSessionControl2 ctl, uint pid) {
                    IAudioMeterInformation m = ctl as IAudioMeterInformation;
                    float p;
                    if (m == null || m.GetPeakValue(out p) != 0) return;
                    string key = "a|" + pid + "|" + IdOf(dev);
                    float old;
                    if (!lv.TryGetValue(key, out old) || p > old) lv[key] = p;
                });
                IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
                Guid iid = typeof(IAudioMeterInformation).GUID;
                for (int flow = 0; flow < 2; flow++) {
                    IMMDeviceCollection all;
                    if (en.EnumAudioEndpoints(flow, 1, out all) != 0 || all == null) continue;
                    uint n; all.GetCount(out n);
                    for (uint i = 0; i < n; i++) {
                        IMMDevice dev;
                        if (all.Item(i, out dev) != 0 || dev == null) continue;
                        object o;
                        if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0 || o == null) continue;
                        float p;
                        if (((IAudioMeterInformation)o).GetPeakValue(out p) == 0) lv["d|" + IdOf(dev)] = p;
                    }
                }
            } catch (Exception ex) { Error = ex.Message; }
            return lv;
        }

        // Restore only the original instance. Never fall back to matching a process number.
        public static int RestoreSession(string deviceId, string instance, float scalar, int mute) {
            if (String.IsNullOrEmpty(instance) || String.IsNullOrEmpty(deviceId)) return 0;
            int done = 0;
            try {
                Walk(delegate(IMMDevice dev, IAudioSessionControl2 ctl, uint p) {
                    int state;
                    if (IdOf(dev) != deviceId || SessionId(ctl) != instance ||
                        ctl.GetState(out state) != 0 || state == 2) return;
                    ISimpleAudioVolume vol = ctl as ISimpleAudioVolume;
                    if (vol == null) return;
                    if (scalar >= 0f && scalar <= 1f && vol.SetMasterVolume(scalar, ref ctx) == 0) done++;
                    if ((mute == 0 || mute == 1) && vol.SetMute(mute, ref ctx) == 0) done++;
                });
                Error = "";
            } catch (Exception ex) { Error = ex.Message; }
            return done;
        }
        // every entry of these programs, on every device (one app is often several entries). 0 to 100.
        public static int SetPidsVolume(int[] pids, int percent) {
            int done = 0;
            float level = Math.Max(0f, Math.Min(1f, percent / 100f));
            try {
                Walk(delegate(IMMDevice dev, IAudioSessionControl2 ctl, uint p) {
                    if (Array.IndexOf(pids, (int)p) < 0) return;
                    ISimpleAudioVolume vol = ctl as ISimpleAudioVolume;
                    if (vol != null && vol.SetMasterVolume(level, ref ctx) == 0) done++;
                });
                Error = "";
            } catch (Exception ex) { Error = ex.Message; }
            return done;
        }
        public static int SetPidsMute(int[] pids, bool mute) {
            int done = 0;
            try {
                Walk(delegate(IMMDevice dev, IAudioSessionControl2 ctl, uint p) {
                    if (Array.IndexOf(pids, (int)p) < 0) return;
                    ISimpleAudioVolume vol = ctl as ISimpleAudioVolume;
                    if (vol != null && vol.SetMute(mute ? 1 : 0, ref ctx) == 0) done++;
                });
                Error = "";
            } catch (Exception ex) { Error = ex.Message; }
            return done;
        }

        // one device's own volume and mute (speakers, a headset, a microphone). Never which device is the default.
        static IAudioEndpointVolume VolumeOf(string deviceId) {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            for (int flow = 0; flow < 2; flow++) {
                IMMDeviceCollection all;
                if (en.EnumAudioEndpoints(flow, 1, out all) != 0 || all == null) continue;
                uint n; all.GetCount(out n);
                for (uint i = 0; i < n; i++) {
                    IMMDevice dev;
                    if (all.Item(i, out dev) != 0 || dev == null) continue;
                    if (IdOf(dev) != deviceId) continue;
                    object o;
                    if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0 || o == null) return null;
                    return (IAudioEndpointVolume)o;
                }
            }
            return null;
        }
        public static bool SetDevVolume(string deviceId, int percent) {
            try {
                IAudioEndpointVolume ev = VolumeOf(deviceId);
                if (ev == null) { Error = "device not found"; return false; }
                float level = Math.Max(0f, Math.Min(1f, percent / 100f));
                int hr = ev.SetMasterVolumeLevelScalar(level, ref ctx);
                Error = hr == 0 ? "" : "Windows said 0x" + hr.ToString("X8");
                return hr == 0;
            } catch (Exception ex) { Error = ex.Message; return false; }
        }
        public static bool SetDevMute(string deviceId, bool mute) {
            try {
                IAudioEndpointVolume ev = VolumeOf(deviceId);
                if (ev == null) { Error = "device not found"; return false; }
                int hr = ev.SetMute(mute ? 1 : 0, ref ctx);
                Error = (hr == 0 || hr == 1) ? "" : "Windows said 0x" + hr.ToString("X8");
                return hr == 0 || hr == 1;
            } catch (Exception ex) { Error = ex.Message; return false; }
        }
    }
}
'@
$script:SoundOk = $false
try { Add-Type -TypeDefinition $SoundCs -ErrorAction Stop; $script:SoundOk = $true } catch { Log "windows sound not loaded: $($_.Exception.Message)" }


# --- "Report a problem" and "How to use": the same helper file every NerdyTeK Windows app carries -----------
$script:SharedOk = $false
try { . (Join-Path $Here 'NerdyTeK.Shared.ps1'); $script:SharedOk = $true } catch { Log "shared helpers not loaded: $($_.Exception.Message)" }
$ReportWhere = 'paste it into a new issue on GitHub (the button below opens that page)'
$ReportUrl = 'https://github.com/NerdyTeK/NerdyTeK-Audio/issues/new'

# --- settings ------------------------------------------------------------------------------------------
# Everything that does something by itself starts OFF.
$Cfg = [ordered]@{
    theme = 'music'; page = 'Mixer'; appTiles = 3; ownTiles = $false; tiles = @(); mini = $false; miniX = -1; miniY = -1
    startSmall = $true; miniFade = $true; link = $true; winW = 0; winH = 0; winX = -1; winY = -1
    tray = $true; closeToTray = $false; startup = $false; reactMute = $true; onTop = $false
}
# Settings are written to a temp file first and then swapped in, so a crash or a full disk can never leave a
# half-written audio.json (your pinned tiles live in it). The swap is tried again if another program is reading it.
function Write-SafeFile([string]$path, [string]$text) {
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding($true)))
    for ($i = 0; $i -lt 10; $i++) {
        try {
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
            return
        } catch { if ($i -eq 9) { throw }; Start-Sleep -Milliseconds 30 }
    }
}
# A settings file that cannot be read is kept as audio.json.bad-<date> before anything else is saved, so your
# settings are never lost to a damaged file: they can still be copied back by hand.
function Keep-BadFile([string]$path) {
    try { $bad = '{0}.bad-{1:yyyyMMdd-HHmmss}' -f $path, (Get-Date); Copy-Item -LiteralPath $path -Destination $bad; Log "kept the unreadable settings file as $bad" }
    catch { Log "could not keep the unreadable settings file: $_" }
}
if (Test-Path $CfgPath) {
    try {
        $j = Get-Content -Path $CfgPath -Raw | ConvertFrom-Json
        if ($null -eq $j -or $j -isnot [System.Management.Automation.PSCustomObject]) { throw 'the file is empty or not settings' }
        foreach ($p in $j.PSObject.Properties) { if ($Cfg.Contains($p.Name)) { $Cfg[$p.Name] = $p.Value } }
    } catch { Log "settings unreadable, using defaults: $_"; Keep-BadFile $CfgPath }
}
$Cfg.tiles = @(@($Cfg.tiles) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -First 5)
function Save-Cfg { try { Write-SafeFile $CfgPath ($Cfg | ConvertTo-Json -Depth 6) } catch { Log "settings not saved: $_" } }

# --- looks: the same ones as NerdyTeK Music and NerdyTeK GoXLR ---------------------------------------------
$Themes = [ordered]@{
    music    = @{ name = 'Same as NerdyTeK Music'; bg = '#0F0D0D'; card = '#2A2223'; hover = '#662E2B'; accent = '#FF4D4D'; gold = '#FFD12E'; text = '#F5F0E6'; dim = '#B8ADA3' }
    horde    = @{ name = 'Horde';    bg = '#0F0D0D'; card = '#2A2223'; hover = '#662E2B'; accent = '#FF4D4D'; gold = '#FFD12E'; text = '#F5F0E6'; dim = '#B8ADA3' }
    alliance = @{ name = 'Alliance'; bg = '#0D0E13'; card = '#1F2433'; hover = '#334D80'; accent = '#5B9BFF'; gold = '#F5D166'; text = '#EDF2FC'; dim = '#ADB5C7' }
    forsaken = @{ name = 'Forsaken'; bg = '#0B0F0D'; card = '#1C2620'; hover = '#36613F'; accent = '#7AE06A'; gold = '#B8FF9E'; text = '#E6F7E6'; dim = '#A8C2AD' }
    goblin   = @{ name = 'Goblin';   bg = '#0F0E0A'; card = '#29251A'; hover = '#66591F'; accent = '#FFD633'; gold = '#FFD633'; text = '#FAF2D6'; dim = '#C7BD99' }
    void     = @{ name = 'Void';     bg = '#0F0B14'; card = '#241C30'; hover = '#5C388A'; accent = '#B37DFF'; gold = '#D6A8FF'; text = '#F2EBFC'; dim = '#BDADD1' }
    forest   = @{ name = 'Forest';   bg = '#0B110B'; card = '#1C281B'; hover = '#3D6B38'; accent = '#8FCB5A'; gold = '#DBEB73'; text = '#EDFAE0'; dim = '#B3C7A3' }
    frost    = @{ name = 'Frost';    bg = '#0B0F14'; card = '#1A2430'; hover = '#33638C'; accent = '#66C8FF'; gold = '#B3EBFF'; text = '#EDF7FF'; dim = '#ADC2D1' }
    graphite = @{ name = 'Graphite'; bg = '#121214'; card = '#25262B'; hover = '#575C6B'; accent = '#C8C8D2'; gold = '#E6E6F0'; text = '#F2F4FA'; dim = '#B3B5C2' }
    neon     = @{ name = 'Neon';       bg = '#07060B'; card = '#17131F'; hover = '#4A1D5C'; accent = '#FF2D95'; gold = '#00E5FF'; text = '#F6F0FF'; dim = '#A99CC2' }
    synth    = @{ name = 'Synthwave';  bg = '#120A1F'; card = '#24143A'; hover = '#5A2A8A'; accent = '#FF6AD5'; gold = '#FFD166'; text = '#F7EEFF'; dim = '#B7A3D6' }
    cyber    = @{ name = 'Cyber';      bg = '#0A0A08'; card = '#1C1C14'; hover = '#5C5A14'; accent = '#FCEE0A'; gold = '#00F0FF'; text = '#F5F5E6'; dim = '#B5B59A' }
    ocean    = @{ name = 'Deep Sea';   bg = '#06101A'; card = '#0F2233'; hover = '#1F5A7A'; accent = '#19D3DA'; gold = '#7CF7C9'; text = '#E8F7FF'; dim = '#9DB9C9' }
    ember    = @{ name = 'Ember';      bg = '#120906'; card = '#2A1610'; hover = '#7A2E12'; accent = '#FF6A1A'; gold = '#FFC247'; text = '#FFF1E6'; dim = '#C9A893' }
    toxic    = @{ name = 'Toxic';      bg = '#070B06'; card = '#142012'; hover = '#2F6B1A'; accent = '#39FF14'; gold = '#D4FF3A'; text = '#EEFFE8'; dim = '#A3C29A' }
    blood    = @{ name = 'Blood Moon'; bg = '#0C0507'; card = '#220E13'; hover = '#6B1524'; accent = '#E0113C'; gold = '#FF8FA3'; text = '#FFECEF'; dim = '#C79AA3'; ink = '#FFFFFF' }
    ice      = @{ name = 'Ice';        bg = '#0A0F14'; card = '#18222E'; hover = '#2E5C80'; accent = '#9BE7FF'; gold = '#FFFFFF'; text = '#F0FAFF'; dim = '#A9BECC' }
    royal    = @{ name = 'Royal';      bg = '#0B0914'; card = '#1B1733'; hover = '#3B2F8A'; accent = '#7C5CFF'; gold = '#FFD700'; text = '#F1EEFF'; dim = '#ABA4CC'; ink = '#FFFFFF' }
    # a look that moves: Rainbow slowly flows through every color
    rainbow  = @{ name = 'Rainbow (flows)';        flow = $true;   bg = '#0B0B0E'; card = '#1D1D24'; hover = '#3A3A4A'; accent = '#FF4D4D'; gold = '#FFFFFF'; text = '#F5F5F7'; dim = '#A8A8B5' }
    # the glass looks from 0.4 / 0.5
    glass    = @{ glass = $true; name = 'Glass';    bg = '#16171C'; card = '#23252D'; hover = '#33384A'; accent = '#0A84FF'; gold = '#64D2FF'; text = '#F5F5F7'; dim = '#A1A1AA'; ink = '#FFFFFF' }
    light    = @{ glass = $true; name = 'Light';    bg = '#F2F2F7'; card = '#FFFFFF'; hover = '#E1E7F2'; accent = '#007AFF'; gold = '#FF9500'; text = '#1C1C1E'; dim = '#6E6E73'; ink = '#FFFFFF'; light = $true }
    midnight = @{ glass = $true; name = 'Midnight'; bg = '#0B0D14'; card = '#161A26'; hover = '#262D45'; accent = '#5E5CE6'; gold = '#BF5AF2'; text = '#F2F2F7'; dim = '#9A9AB0'; ink = '#FFFFFF' }
    smoke    = @{ glass = $true; name = 'Smoke'; bg = '#1C1C1E'; card = '#2C2C2E'; hover = '#3A3A3C'; accent = '#AEAEB2'; gold = '#E5E5EA'; text = '#F2F2F7'; dim = '#AEAEB2' }
    mint     = @{ glass = $true; name = 'Mint';     bg = '#0E1614'; card = '#18241F'; hover = '#24403A'; accent = '#30D158'; gold = '#66D4CF'; text = '#F2FBF7'; dim = '#9FB8AF' }
    sunset   = @{ glass = $true; name = 'Sunset';   bg = '#17110F'; card = '#261B18'; hover = '#4A2C24'; accent = '#FF9F0A'; gold = '#FF6961'; text = '#FFF6F0'; dim = '#C2ADA3' }
}
if (-not $Themes.Contains([string]$Cfg.theme)) { $Cfg.theme = 'music' }

# --- window --------------------------------------------------------------------------------------------
$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="NerdyTeK Audio" Width="900" Height="680" MinWidth="760" MinHeight="520"
        WindowStartupLocation="CenterScreen" WindowStyle="None" ResizeMode="CanResize" AllowsTransparency="True"
        Background="Transparent" Foreground="{DynamicResource Text}" FontFamily="Segoe UI Variable Display, Segoe UI Variable Text, Segoe UI" FontSize="13"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Ideal">
  <WindowChrome.WindowChrome>
    <WindowChrome CaptionHeight="50" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0" UseAeroCaptionButtons="False"/>
  </WindowChrome.WindowChrome>
  <Window.Resources>
    <!-- colors: Apply-Theme replaces all of these when the window opens -->
    <SolidColorBrush x:Key="Bg" Color="#16171C"/>
    <SolidColorBrush x:Key="Card" Color="#CC23252D"/>
    <SolidColorBrush x:Key="Card2" Color="#14FFFFFF"/>
    <SolidColorBrush x:Key="Solid" Color="#2E3038"/>
    <SolidColorBrush x:Key="Hover" Color="#29FFFFFF"/>
    <SolidColorBrush x:Key="Accent" Color="#0A84FF"/>
    <SolidColorBrush x:Key="Gold" Color="#64D2FF"/>
    <SolidColorBrush x:Key="Text" Color="#F5F5F7"/>
    <SolidColorBrush x:Key="Dim" Color="#A1A1AA"/>
    <SolidColorBrush x:Key="Line" Color="#26FFFFFF"/>
    <SolidColorBrush x:Key="Stroke" Color="#1FFFFFFF"/>
    <SolidColorBrush x:Key="Panel" Color="#16171C"/>
    <SolidColorBrush x:Key="Edge" Color="#1FFFFFFF"/>
    <SolidColorBrush x:Key="Ink" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="Warn" Color="#FF9F0A"/>
    <SolidColorBrush x:Key="Good" Color="#30D158"/>

    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="{DynamicResource Solid}"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Stroke}"/>
      <Setter Property="Padding" Value="12,8"/>
      <Setter Property="MaxWidth" Value="360"/>
      <Setter Property="ContentTemplate">
        <Setter.Value><DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap"/></DataTemplate></Setter.Value>
      </Setter>
    </Style>

    <!-- the menu on the left: the page you are on is a filled pill -->
    <Style x:Key="Nav" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{DynamicResource Dim}"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="GroupName" Value="Nav"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="B" Background="Transparent" CornerRadius="12" Padding="12,10" Margin="0,2">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}" FontFamily="Segoe MDL2 Assets" FontSize="16" Width="30" VerticalAlignment="Center"/>
                <ContentPresenter VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="B" Property="Background" Value="{DynamicResource Card2}"/>
                <Setter Property="Foreground" Value="{DynamicResource Text}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="B" Property="Background" Value="{DynamicResource Accent}"/>
                <Setter Property="Foreground" Value="{DynamicResource Ink}"/>
                <Setter Property="FontWeight" Value="SemiBold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- every button: a soft rounded pill. Hovering lightens it (its own color, e.g. red for muted, stays). -->
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Background" Value="{DynamicResource Card2}"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid x:Name="G" RenderTransformOrigin="0.5,0.5">
              <Border x:Name="B" Background="{TemplateBinding Background}" CornerRadius="14" BorderBrush="{DynamicResource Stroke}" BorderThickness="1"/>
              <Border x:Name="H" Background="{DynamicResource Text}" CornerRadius="14" Opacity="0"/>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="H" Property="Opacity" Value="0.09"/></Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="H" Property="Opacity" Value="0.18"/>
                <Setter TargetName="G" Property="RenderTransform">
                  <Setter.Value><ScaleTransform ScaleX="0.97" ScaleY="0.97"/></Setter.Value>
                </Setter>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="G" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Cap" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Dim}"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="10"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid Background="Transparent">
              <Border x:Name="B" Width="30" Height="30" CornerRadius="15" Background="Transparent"/>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="B" Property="Background" Value="{DynamicResource Hover}"/>
                <Setter Property="Foreground" Value="{DynamicResource Text}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- a routing square: filled with a tick = on -->
    <Style x:Key="Cell" TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="B" CornerRadius="11" Background="{DynamicResource Card2}" Margin="3" Height="36" BorderThickness="1" BorderBrush="{DynamicResource Stroke}">
              <TextBlock x:Name="T" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="14" Foreground="{DynamicResource Ink}" Opacity="0"
                         HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="B" Property="Background" Value="{DynamicResource Accent}"/>
                <Setter TargetName="T" Property="Opacity" Value="1"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Dim}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- an on/off switch: green = on -->
    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Grid Background="Transparent">
              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
              <Border x:Name="Track" Width="46" Height="28" CornerRadius="14" Background="{DynamicResource Line}" VerticalAlignment="Center">
                <Ellipse x:Name="Knob" Width="24" Height="24" Fill="#FFFFFF" Stroke="#30000000" StrokeThickness="1" HorizontalAlignment="Left" Margin="2,0"/>
              </Border>
              <ContentPresenter Grid.Column="1" Margin="12,0,0,0" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Track" Property="Background" Value="{DynamicResource Good}"/>
                <Setter TargetName="Knob" Property="HorizontalAlignment" Value="Right"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="FillH" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton">
        <Border Height="6" CornerRadius="3" Background="{DynamicResource Accent}" VerticalAlignment="Center"/>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <!-- the filled part of a big slider takes its own color (the Slider's Foreground) -->
    <Style x:Key="FillV" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton">
        <Grid Background="Transparent">
          <Border Width="8" CornerRadius="4" HorizontalAlignment="Center" Margin="0,-6,0,0" Background="{Binding Foreground, RelativeSource={RelativeSource AncestorType={x:Type Slider}}}"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Empty" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton">
        <Border Background="Transparent"/>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="KnobH" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Ellipse Width="22" Height="22" Fill="#FFFFFF" Stroke="#40000000" StrokeThickness="1"/>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="KnobV" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Grid Height="28" Background="Transparent">
          <Ellipse Width="28" Height="28" Fill="#FFFFFF" Stroke="#40000000" StrokeThickness="1"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="HSlider" TargetType="Slider">
      <Setter Property="Minimum" Value="0"/>
      <Setter Property="Maximum" Value="100"/>
      <Setter Property="IsMoveToPointEnabled" Value="True"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Slider">
        <Grid Height="28" Background="Transparent">
          <Border Height="6" CornerRadius="3" Background="{DynamicResource Line}" VerticalAlignment="Center"/>
          <Track x:Name="PART_Track">
            <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Style="{StaticResource FillH}"/></Track.DecreaseRepeatButton>
            <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Style="{StaticResource Empty}"/></Track.IncreaseRepeatButton>
            <Track.Thumb><Thumb Style="{StaticResource KnobH}"/></Track.Thumb>
          </Track>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <!-- a big slider: a thin track that fills in its color from the bottom, with a round white knob -->
    <Style x:Key="VSlider" TargetType="Slider">
      <Setter Property="Minimum" Value="0"/>
      <Setter Property="Maximum" Value="100"/>
      <Setter Property="Orientation" Value="Vertical"/>
      <Setter Property="IsMoveToPointEnabled" Value="True"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Width" Value="64"/>
      <Setter Property="Height" Value="230"/>
      <Setter Property="Foreground" Value="{DynamicResource Accent}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Slider">
        <Grid Width="64" Height="230" Background="Transparent">
          <Border Width="8" CornerRadius="4" Background="{DynamicResource Line}" HorizontalAlignment="Center"/>
          <Track x:Name="PART_Track" Orientation="Vertical" IsDirectionReversed="False">
            <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Style="{StaticResource FillV}"/></Track.DecreaseRepeatButton>
            <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Style="{StaticResource Empty}"/></Track.IncreaseRepeatButton>
            <Track.Thumb><Thumb Style="{StaticResource KnobV}"/></Track.Thumb>
          </Track>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <!-- thin scroll bars -->
    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border Width="6" CornerRadius="3" Background="{DynamicResource Dim}" Opacity="0.45" HorizontalAlignment="Center"/>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="MinWidth" Value="12"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
        <Grid Background="Transparent">
          <Track x:Name="PART_Track" IsDirectionReversed="True">
            <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Style="{StaticResource Empty}"/></Track.DecreaseRepeatButton>
            <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Style="{StaticResource Empty}"/></Track.IncreaseRepeatButton>
            <Track.Thumb><Thumb Style="{StaticResource ScrollThumb}"/></Track.Thumb>
          </Track>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Chip" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="B" Background="{DynamicResource Card2}" CornerRadius="17" Padding="4,4,12,4" BorderBrush="{DynamicResource Stroke}" BorderThickness="1">
              <StackPanel Orientation="Horizontal">
                <Border Width="24" Height="24" CornerRadius="12" Background="{TemplateBinding Background}" BorderBrush="{DynamicResource Line}" BorderThickness="1"/>
                <ContentPresenter Margin="8,0,0,0" VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{DynamicResource Hover}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Dot" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Width" Value="30"/>
      <Setter Property="Height" Value="30"/>
      <Setter Property="Margin" Value="0,0,6,6"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="B" CornerRadius="15" Background="{TemplateBinding Background}" BorderBrush="{DynamicResource Line}" BorderThickness="2"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Text}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Background" Value="{DynamicResource Card2}"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="CaretBrush" Value="{DynamicResource Text}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="10,8"/>
      <Setter Property="FontSize" Value="13"/>
    </Style>
  </Window.Resources>

  <!-- no window background: a top pill, the menu and the page float as three rounded panels -->
  <Border x:Name="Root" Background="Transparent">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="56"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="196"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>

      <!-- top pill -->
      <Border Grid.ColumnSpan="2" Margin="6,6,6,6" CornerRadius="18" Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Edge}" BorderThickness="1">
        <Grid>
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="16,0,0,0">
            <Image x:Name="Logo" Width="22" Height="22" Margin="0,0,10,0"/>
            <TextBlock Text="NerdyTeK Audio" FontSize="14" FontWeight="SemiBold" VerticalAlignment="Center"/>
            <Border CornerRadius="8" Padding="6,1,6,2" Margin="8,0,0,0" VerticalAlignment="Center" Background="{DynamicResource Card2}"
                    ToolTip="Still being built. If something goes wrong, Settings has a Report a problem button.">
              <TextBlock Text="beta" FontSize="10" FontWeight="SemiBold" Foreground="{DynamicResource Dim}"/>
            </Border>
            <Border x:Name="ModePill" CornerRadius="11" Padding="10,3" Margin="14,0,0,0" VerticalAlignment="Center" Background="{DynamicResource Warn}">
              <TextBlock x:Name="ModeText" Text="" FontSize="11" FontWeight="SemiBold" Foreground="#0B0B0F"/>
            </Border>
            <TextBlock x:Name="ModeHint" Margin="10,0,0,0" FontSize="12" Foreground="{DynamicResource Dim}" VerticalAlignment="Center"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,0,4,0">
            <Button x:Name="MicQuick" Style="{StaticResource Btn}" Margin="0,7,8,7" Padding="14,2" WindowChrome.IsHitTestVisibleInChrome="True"
                    ToolTip="Your microphone: click to mute or unmute it."/>
            <Button x:Name="MiniBtn" Style="{StaticResource Btn}" Margin="0,7,8,7" Padding="14,2" Content="Small" WindowChrome.IsHitTestVisibleInChrome="True"
                    ToolTip="Go small: your main volume, your mic and your apps in one little bar that stays on top."/>
            <Button x:Name="HelpBtn" Style="{StaticResource Cap}" FontSize="13" Content="&#xE897;" ToolTip="How to use this: what every button and icon does"/>
            <Button x:Name="MinBtn" Style="{StaticResource Cap}" Content="&#xE921;" ToolTip="Minimize"/>
            <Button x:Name="MaxBtn" Style="{StaticResource Cap}" Content="&#xE922;" ToolTip="Maximize"/>
            <Button x:Name="CloseBtn" Style="{StaticResource Cap}" Content="&#xE8BB;" ToolTip="Close this window. Your sound stays exactly as it is."/>
          </StackPanel>
        </Grid>
      </Border>

      <!-- menu -->
      <Border Grid.Row="1" Margin="6,0,4,6" Padding="8,8" CornerRadius="18" Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Edge}" BorderThickness="1">
        <StackPanel>
          <RadioButton x:Name="NavMixer"    Style="{StaticResource Nav}" Tag="&#xE767;" Content="Mixer"    ToolTip="Your main volume, your mic and every app"/>
          <RadioButton x:Name="NavDevices"  Style="{StaticResource Nav}" Tag="&#xE7F5;" Content="Devices"  ToolTip="Every speaker, headset and microphone, each with its own volume"/>
          <RadioButton x:Name="NavSettings" Style="{StaticResource Nav}" Tag="&#xE713;" Content="Settings" ToolTip="Looks, the small bar and putting every volume back"/>
        </StackPanel>
      </Border>

      <!-- the page -->
      <Border Grid.Row="1" Grid.Column="1" Margin="2,0,6,6" CornerRadius="18" Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Edge}" BorderThickness="1">
        <Grid>
          <Rectangle x:Name="Glow1" RadiusX="18" RadiusY="18" IsHitTestVisible="False"/>
          <Rectangle x:Name="Glow2" RadiusX="18" RadiusY="18" IsHitTestVisible="False"/>
          <Grid>
            <Grid.RowDefinitions>
              <RowDefinition Height="*"/>
              <RowDefinition Height="28"/>
            </Grid.RowDefinitions>
            <Grid Margin="16,12,6,2">
              <ScrollViewer x:Name="PgMixer"    VerticalScrollBarVisibility="Auto"><StackPanel x:Name="MixerHost" Margin="0,0,8,0"/></ScrollViewer>
              <ScrollViewer x:Name="PgDevices"  VerticalScrollBarVisibility="Auto" Visibility="Collapsed"><StackPanel x:Name="DevicesHost" Margin="0,0,8,0"/></ScrollViewer>
              <ScrollViewer x:Name="PgSettings" VerticalScrollBarVisibility="Auto" Visibility="Collapsed"><StackPanel x:Name="SettingsHost" Margin="0,0,8,0"/></ScrollViewer>
            </Grid>
            <Grid Grid.Row="1" Margin="18,0,16,6">
              <TextBlock x:Name="Footer" VerticalAlignment="Center" FontSize="12" Foreground="{DynamicResource Dim}" TextTrimming="CharacterEllipsis" Margin="0,0,90,0"/>
              <TextBlock x:Name="VersionText" HorizontalAlignment="Right" VerticalAlignment="Center" FontSize="12" Foreground="{DynamicResource Dim}"/>
            </Grid>
          </Grid>
        </Grid>
      </Border>
    </Grid>
  </Border>
</Window>
'@


$Win = [Windows.Markup.XamlReader]::Parse($Xaml)
$el = @{}
$Pages = @('Mixer', 'Devices', 'Settings')
foreach ($n in @('Root', 'Glow1', 'Glow2', 'HelpBtn', 'Logo', 'ModePill', 'ModeText', 'ModeHint', 'MicQuick', 'MiniBtn', 'MinBtn', 'MaxBtn', 'CloseBtn', 'Footer', 'VersionText') +
               @($Pages | ForEach-Object { "Nav$_"; "Pg$_"; "$($_)Host" })) {
    $el[$n] = $Win.FindName($n)
}
$el.VersionText.Text = "v$Version"
$el.ModePill.Visibility = 'Collapsed'
$IcoPath = Join-Path $Here 'Media\tek.ico'
try {
    $png = Join-Path $Here 'Media\tek_icon.png'
    if (Test-Path $png) { $bmp = New-Object Windows.Media.Imaging.BitmapImage (New-Object Uri $png); $el.Logo.Source = $bmp }
    if (Test-Path -LiteralPath $IcoPath) { $Win.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri $IcoPath)) }   # its own icon; the logo in the window stays TeK's
} catch { Log "icon: $_" }

# --- little builders ------------------------------------------------------------------------------------
$BC = New-Object Windows.Media.BrushConverter
function Brush([string]$hex) { $BC.ConvertFromString($hex) }
function Th([double]$l, [double]$t, [double]$r, [double]$b) { New-Object Windows.Thickness($l, $t, $r, $b) }
function Res($element, $prop, [string]$key) { $element.SetResourceReference($prop, $key) }
$FG = [Windows.Controls.TextBlock]::ForegroundProperty
$BG = [Windows.Controls.Border]::BackgroundProperty
$CtlBG = [Windows.Controls.Control]::BackgroundProperty
$CtlFG = [Windows.Controls.Control]::ForegroundProperty

function New-Text([string]$t, [double]$size = 13, [string]$brush = 'Text', [string]$weight = '') {
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $t; $tb.FontSize = $size; $tb.TextWrapping = 'Wrap'
    Res $tb $FG $brush
    if ($weight) { $tb.FontWeight = [Windows.FontWeights]::$weight }
    return $tb
}
function New-Card([double]$pad = 18) {
    $b = New-Object Windows.Controls.Border
    $b.CornerRadius = New-Object Windows.CornerRadius 20
    $b.Padding = Th $pad $pad $pad $pad
    $b.Margin = Th 0 0 0 14
    $b.BorderThickness = Th 1 1 1 1
    Res $b $BG 'Card'
    Res $b ([Windows.Controls.Border]::BorderBrushProperty) 'Stroke'
    return $b
}
function New-Stack { New-Object Windows.Controls.StackPanel }
function Add($parent, $child) { $parent.Children.Add($child) | Out-Null; return $child }
function New-Btn([string]$content, [string]$tip = '') {
    $b = New-Object Windows.Controls.Button
    $b.Content = $content; $b.Style = $Win.FindResource('Btn')
    if ($tip) { $b.ToolTip = $tip }
    return $b
}
function New-Switch([string]$label, [string]$tip = '') {
    $c = New-Object Windows.Controls.CheckBox
    $c.Content = $label; $c.Style = $Win.FindResource('Switch'); $c.Margin = Th 0 6 0 6
    if ($tip) { $c.ToolTip = $tip }
    return $c
}
function New-Header([string]$title, [string]$sub) {
    $sp = New-Stack; $sp.Margin = Th 4 6 0 16
    Add $sp (New-Text $title 28 'Text' 'Bold') | Out-Null
    if ($sub) { $s = New-Text $sub 13 'Dim'; $s.Margin = Th 0 4 0 0; Add $sp $s | Out-Null }
    return $sp
}
function New-Title([string]$t, [string]$sub = '') {
    $sp = New-Stack; $sp.Margin = Th 0 0 0 10
    Add $sp (New-Text $t.ToUpper() 12 'Gold' 'SemiBold') | Out-Null
    if ($sub) { $s = New-Text $sub 12 'Dim'; $s.Margin = Th 0 2 0 0; Add $sp $s | Out-Null }
    return $sp
}
function New-Row([double[]]$widths) {
    $g = New-Object Windows.Controls.Grid
    foreach ($w in $widths) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = $(if ($w -lt 0) { New-Object Windows.GridLength(1, 'Star') } elseif ($w -eq 0) { [Windows.GridLength]::Auto } else { New-Object Windows.GridLength($w) })
        $g.ColumnDefinitions.Add($cd)
    }
    return $g
}
function Put($grid, $child, [int]$col) { [Windows.Controls.Grid]::SetColumn($child, $col); $grid.Children.Add($child) | Out-Null }
function New-Wrap { $w = New-Object Windows.Controls.WrapPanel; return $w }
function Pct([int]$v) { [int][Math]::Round($v / 255.0 * 100) }
function Say([string]$m) { $el.Footer.Text = $m }
function C6([string]$c) { return ([string]$c).TrimStart('#').ToUpper() }

# --- theme ---------------------------------------------------------------------------------------------
function Mix-Hex([string]$a, [string]$b, [double]$k) {
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($a); $cb = [Windows.Media.ColorConverter]::ConvertFromString($b)
    $r = [int]($ca.R + ($cb.R - $ca.R) * $k); $g = [int]($ca.G + ($cb.G - $ca.G) * $k); $bl = [int]($ca.B + ($cb.B - $ca.B) * $k)
    return ('#{0:X2}{1:X2}{2:X2}' -f $r, $g, $bl)
}
# the look NerdyTeK Music is wearing right now: its look and, if you picked one there, your own color
$MusicCfgPath = Join-Path $DataDir 'music.json'
$script:MusicLook = $null; $script:MusicSig = ''; $script:MusicAt = [DateTime]::MinValue
function Read-MusicLook {
    $base = 'horde'; $acc = ''
    try {
        if (Test-Path $MusicCfgPath) {
            $m = Get-Content -Path $MusicCfgPath -Raw | ConvertFrom-Json
            $k = [string]$m.theme; if ($k -eq 'player') { $k = 'graphite' }
            if ($k -and $k -ne 'music' -and $Themes.Contains($k)) { $base = $k }
            if ([string]$m.accent -match '^#[0-9A-Fa-f]{6}$') { $acc = [string]$m.accent }
        }
    } catch { }
    $t = @{}; foreach ($k2 in @($Themes[$base].Keys)) { $t[$k2] = $Themes[$base][$k2] }
    $t.name = 'Same as NerdyTeK Music'
    if ($acc) { $t.accent = $acc; $t.gold = $acc }
    return $t
}
function Theme-Of {
    if ([string]$Cfg.theme -eq 'music') {
        if (-not $script:MusicLook) { $script:MusicLook = Read-MusicLook; $script:MusicSig = "$($script:MusicLook.bg)|$($script:MusicLook.accent)" }
        return $script:MusicLook
    }
    $t = $Themes[[string]$Cfg.theme]; if (-not $t) { $t = $Themes.horde }; return $t
}
# every few seconds: if NerdyTeK Music's look changed, change with it
function Sync-MusicLook {
    if ([string]$Cfg.theme -ne 'music') { return }
    $n = Read-MusicLook; $sig = "$($n.bg)|$($n.accent)"
    if ($sig -eq $script:MusicSig) { return }
    $script:MusicLook = $n; $script:MusicSig = $sig
    Apply-Theme; Paint-All
}
# a soft patch of color that fades to nothing (the glow behind the window)
function Glow-Brush([string]$hex, [double]$cx, [double]$cy, [int]$alpha) {
    $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
    $b = New-Object Windows.Media.RadialGradientBrush
    $pt = New-Object Windows.Point($cx, $cy)
    $b.Center = $pt; $b.GradientOrigin = $pt; $b.RadiusX = 0.8; $b.RadiusY = 0.8
    $c0 = [Windows.Media.Color]::FromArgb([byte]$alpha, $c.R, $c.G, $c.B)
    $c1 = [Windows.Media.Color]::FromArgb([byte]0, $c.R, $c.G, $c.B)
    $null = $b.GradientStops.Add((New-Object Windows.Media.GradientStop $c0, 0.0))
    $null = $b.GradientStops.Add((New-Object Windows.Media.GradientStop $c1, 1.0))
    return $b
}
function Apply-Theme {
    $t = Theme-Of
    $tx = $t.text.TrimStart('#')
    $Win.Resources['Bg'] = Brush $t.bg
    if ($t.glass) {
        # glass looks: cards let the glow behind them show through a little
        $Win.Resources['Card'] = Brush ($(if ($t.light) { '#E6' } else { '#C4' }) + $t.card.TrimStart('#'))
        $Win.Resources['Card2'] = Brush ('#14' + $tx)
        $Win.Resources['Hover'] = Brush ('#26' + $tx)
        $Win.Resources['Line'] = Brush ('#24' + $tx)
        $Win.Resources['Stroke'] = Brush ('#1A' + $tx)
    } else {
        # the Music player's looks: solid dark cards, solid buttons that light up in the look's hover color
        $Win.Resources['Card'] = Brush (Mix-Hex $t.bg $t.card 0.55)
        $Win.Resources['Card2'] = Brush $t.card
        $Win.Resources['Hover'] = Brush $t.hover
        $Win.Resources['Line'] = Brush (Mix-Hex $t.card $t.text 0.14)
        $Win.Resources['Stroke'] = Brush (Mix-Hex $t.card $t.text 0.06)
    }
    $Win.Resources['Solid'] = Brush (Mix-Hex $t.card $t.text 0.07)
    $Win.Resources['Panel'] = Brush $t.bg       # solid: nothing behind the window shows through the panels
    $script:AccNow = [Windows.Media.ColorConverter]::ConvertFromString($t.accent)
    # made with Brush, like every other color here. A brush from New-Object arrives in the look's
    # table still inside PowerShell's wrapper, and the window then refuses it ("not a valid value").
    $script:AccBrush = Brush $t.accent
    $Win.Resources['Accent'] = Brush $t.accent
    $Win.Resources['Gold'] = Brush $t.gold
    $Win.Resources['Text'] = Brush $t.text
    $Win.Resources['Dim'] = Brush $t.dim
    $Win.Resources['Ink'] = Brush $(if ($t.ink) { $t.ink } else { Mix-Hex $t.bg '#000000' 0.3 })
    try {
        if ($t.glass) {
            $a = $(if ($t.light) { 40 } else { 70 })
            $el.Glow1.Fill = Glow-Brush $t.accent 0.12 0.0 $a
            $el.Glow2.Fill = Glow-Brush $t.gold 1.0 1.0 ([int]($a * 0.6))
        } else { $el.Glow1.Fill = $null; $el.Glow2.Fill = $null }
    } catch { Log "look: $_" }
    Paint-Edge
    Paint-Mini
}

# --- colors ---------------------------------------------------------------------------------------------
$script:AccNow = $null; $script:AccBrush = $null; $script:Hue = 0.0; $script:FlowSkip = $false
function Hsv-Hex([double]$h, [double]$s, [double]$v) {
    $c = $v * $s; $x = $c * (1 - [Math]::Abs((($h / 60) % 2) - 1)); $m = $v - $c
    $r, $g, $b = switch ([int][Math]::Floor($h / 60) % 6) { 0 { $c, $x, 0 } 1 { $x, $c, 0 } 2 { 0, $c, $x } 3 { 0, $x, $c } 4 { $x, 0, $c } default { $c, 0, $x } }
    return ('#{0:X2}{1:X2}{2:X2}' -f [int](($r + $m) * 255), [int](($g + $m) * 255), [int](($b + $m) * 255))
}
# the thin edge of the three panels: red while your mic is muted (if that is switched on), else the look's own edge
$script:EdgeIs = ''
function Mic-Muted { return [bool]($script:S -and $script:S.mic -and $script:S.mic.Muted) }
function Paint-Edge {
    $t = Theme-Of
    $want = $(if ($Cfg.reactMute -and (Mic-Muted)) { '#FF453A' } elseif ($t.glass) { '#1A' + $t.text.TrimStart('#') } else { $t.accent })
    if ($want -eq $script:EdgeIs) { return }
    $script:EdgeIs = $want
    $Win.Resources['Edge'] = Brush $want
}
# the Rainbow look: glide slowly through every color (screen only)
function Flow-Tick {
    $t = Theme-Of
    if (-not $t.flow -or -not $script:AccNow) { return }
    $big = ($Win.IsVisible -and $Win.WindowState -ne 'Minimized'); $small = ($script:Mini -and $script:Mini.IsVisible)
    if (-not $big -and -not $small) { return }
    $script:FlowSkip = -not $script:FlowSkip; if ($script:FlowSkip) { return }
    $script:Hue = ($script:Hue + 2.0) % 360
    $to = [Windows.Media.ColorConverter]::ConvertFromString((Hsv-Hex $script:Hue 0.75 1.0))
    $n = $script:AccNow
    $r = [byte]($n.R + ($to.R - $n.R) * 0.4); $g = [byte]($n.G + ($to.G - $n.G) * 0.4); $b = [byte]($n.B + ($to.B - $n.B) * 0.4)
    $script:AccNow = [Windows.Media.Color]::FromRgb($r, $g, $b)
    $Win.Resources['Accent'] = Brush ('#{0:X2}{1:X2}{2:X2}' -f [int]$r, [int]$g, [int]$b)
}
function Mark($btn, [bool]$on) {
    if ($on) { $btn.SetResourceReference($CtlBG, 'Accent'); $btn.SetResourceReference($CtlFG, 'Ink') }
    else { $btn.ClearValue($CtlBG); $btn.ClearValue($CtlFG) }
}

# --- what Windows says right now ---------------------------------------------------------------------------
# $script:S is everything on screen is drawn from:
#   out / mic  = the default speakers and the default microphone (or $null)
#   outs / ins = every playback / recording device
#   apps       = every app that has a volume, ONE entry per app (an app often has several entries in Windows)
#   raw        = Windows' own list, one line per app per device (for "put everything back")
#   struct     = changes when a device or an app comes or goes;  vals = changes when any volume or mute changes
$script:S = @{ out = $null; mic = $null; outs = @(); ins = @(); apps = @(); byKey = @{}; raw = @(); struct = ''; vals = '' }
$script:ReadAt = [DateTime]::MinValue; $script:BuiltStruct = '?'

# "Speakers (2- Realtek(R) Audio)" -> "Speakers (Realtek(R) Audio)"
function Short-Device([string]$n) { return (($n -replace '\((\d+)-\s*', '(') -replace '^\d+\s*-\s*', '') }
function App-Name($a) {
    if ([int]$a.Pid -eq 0) { return 'System sounds' }
    if ([string]$a.Exe -match '^(AMP|AppleMusic)') { return 'Apple Music' }
    $n = [string]$a.Name
    if (-not $n) { $n = [string]$a.Exe }
    return $n
}
function App-Key($a) {
    if ([int]$a.Pid -eq 0) { return 'system sounds' }
    if ([string]$a.Exe -match '^(AMP|AppleMusic)') { return 'apple music' }
    $e = [string]$a.Exe
    if (-not $e) { $e = "pid$([int]$a.Pid)" }
    return $e.ToLower()
}
function Read-Sound {
    $outs = @([NtAuSound.Sound]::Devices(0)); $ins = @([NtAuSound.Sound]::Devices(1)); $raw = @([NtAuSound.Sound]::Apps())
    if ([NtAuSound.Sound]::Error) { Log-Once "reading Windows sound: $([NtAuSound.Sound]::Error)" }
    $groups = [ordered]@{}
    foreach ($a in $raw) {
        # idle system sounds and our own helper windows only add noise: they show when they are actually playing
        if (-not $a.Playing -and ([int]$a.Pid -eq 0 -or [string]$a.Exe -match '^(powershell|pwsh)$')) { continue }
        $k = App-Key $a
        if (-not $groups.Contains($k)) { $groups[$k] = @{ key = $k; name = (App-Name $a); pids = @(); levels = @(); Volume = 0; Muted = $true; playing = $false } }
        $g = $groups[$k]
        if ($g.pids -notcontains [int]$a.Pid) { $g.pids += [int]$a.Pid }
        $meterKey = "a|$([int]$a.Pid)|$([string]$a.DeviceId)"
        if ($g.levels -notcontains $meterKey) { $g.levels += $meterKey }
        if ([int]$a.Volume -gt [int]$g.Volume) { $g.Volume = [int]$a.Volume }
        if (-not $a.Muted) { $g.Muted = $false }
        if ($a.Playing) { $g.playing = $true }
    }
    $apps = @($groups.Values | Sort-Object @{ Expression = { [string]$_.name } })
    $byKey = @{}; foreach ($g in $apps) { $byKey[$g.key] = $g }
    $out = $null; foreach ($d in $outs) { if ($d.IsDefault) { $out = $d; break } }
    $mic = $null; foreach ($d in $ins) { if ($d.IsDefault) { $mic = $d; break } }
    $struct = (@($outs | ForEach-Object { "o$($_.Id)$($_.IsDefault)$($_.IsComm)" }) + @($ins | ForEach-Object { "i$($_.Id)$($_.IsDefault)$($_.IsComm)" }) + @($apps | ForEach-Object { "a$($_.key)=$($_.levels -join ',')" })) -join ';'
    $vals = (@($outs | ForEach-Object { "$($_.Volume)$($_.Muted)" }) + @($ins | ForEach-Object { "$($_.Volume)$($_.Muted)" }) + @($apps | ForEach-Object { "$($_.Volume)$($_.Muted)$($_.playing)" })) -join ';'
    $script:S = @{ out = $out; mic = $mic; outs = $outs; ins = $ins; apps = $apps; byKey = $byKey; raw = $raw; struct = $struct; vals = $vals }
}

# --- which apps get a tile on the small bar ------------------------------------------------------------------
# An app keeps its tile until it closes, so tiles do not jump about under your mouse. When every tile is taken
# and another app starts playing, it takes the place of the app that has been quiet the longest.
$script:Slots = @(); $script:LastPlayed = @{}
function Update-Slots {
    $max = [Math]::Max(0, [Math]::Min(6, [int]$Cfg.appTiles))
    $by = $script:S.byKey
    foreach ($g in $script:S.apps) { if ($g.playing) { $script:LastPlayed[$g.key] = Get-Date } }
    $keep = New-Object System.Collections.ArrayList
    foreach ($k in $script:Slots) { if ($by.ContainsKey($k) -and $keep.Count -lt $max) { $null = $keep.Add($k) } }
    $over = [bool]($script:Mini -and $script:Mini.IsMouseOver)
    $new = @($script:S.apps | Where-Object { -not $keep.Contains($_.key) } | Sort-Object @{ Expression = { -not $_.playing } }, @{ Expression = { [string]$_.name } })
    foreach ($g in $new) {
        if ($keep.Count -lt $max) { $null = $keep.Add($g.key); continue }
        if (-not $g.playing -or $over) { continue }
        $oldest = $null; $oldestAt = [DateTime]::MaxValue
        foreach ($k in $keep) {
            if ($by[$k].playing) { continue }
            $at = $(if ($script:LastPlayed.ContainsKey($k)) { $script:LastPlayed[$k] } else { [DateTime]::MinValue })
            if ($at -lt $oldestAt) { $oldestAt = $at; $oldest = $k }
        }
        if ($oldest) { $keep[$keep.IndexOf($oldest)] = $g.key }
    }
    $sig = ($keep -join '|')
    $changed = ($sig -ne ($script:Slots -join '|'))
    $script:Slots = @($keep)
    return $changed
}

# --- changing a volume or a mute: the only two things this app ever changes ----------------------------------
function Row-Target([string]$key) {
    if ($key.StartsWith('d|')) {
        $id = $key.Substring(2)
        foreach ($d in (@($script:S.outs) + @($script:S.ins))) { if ([string]$d.Id -eq $id) { return $d } }
        return $null
    }
    return $script:S.byKey[$key.Substring(2)]
}
function Row-Name([string]$key, $o) { if ($key.StartsWith('d|')) { return (Short-Device ([string]$o.Name)) } else { return [string]$o.name } }
function After-Change {
    # Force one readback repaint even if Windows has already reverted to the old signature.
    $script:S.vals = $null
    $script:ReadAt = (Get-Date).AddMilliseconds(500)
    Paint-Values; Paint-Mini; Paint-Edge; Paint-Header
}
function Row-Set([string]$key, [int]$pc) {
    $o = Row-Target $key; if (-not $o) { return }
    $pc = [Math]::Max(0, [Math]::Min(100, $pc))
    $ok = $false
    if ($key.StartsWith('d|')) { if ([int]$o.Volume -lt 0) { return }; $ok = [NtAuSound.Sound]::SetDevVolume([string]$o.Id, $pc) }
    else { $ok = ([NtAuSound.Sound]::SetPidsVolume([int[]]@($o.pids), $pc) -ge 1) }
    if ($ok) { $o.Volume = $pc; Say "$(Row-Name $key $o): $pc%." } else { Say "Windows did not take that for $(Row-Name $key $o)."; Log-Once "set volume failed ($key): $([NtAuSound.Sound]::Error)" }
    After-Change
}
function Row-Mute([string]$key) {
    $o = Row-Target $key; if (-not $o) { return }
    $want = -not [bool]$o.Muted
    $ok = $false
    if ($key.StartsWith('d|')) { $ok = [NtAuSound.Sound]::SetDevMute([string]$o.Id, $want) }
    else { $ok = ([NtAuSound.Sound]::SetPidsMute([int[]]@($o.pids), $want) -ge 1) }
    if ($ok) { $o.Muted = $want; Say "$(Row-Name $key $o) $(if ($want) { 'muted' } else { 'unmuted' })." } else { Say "Windows did not take that for $(Row-Name $key $o)."; Log-Once "set mute failed ($key): $([NtAuSound.Sound]::Error)" }
    After-Change
}
function Toggle-Default([string]$slot, [string]$label) {
    # Periodic reads pause when only the tray is visible. Never toggle a stale endpoint.
    if (-not $script:SoundOk) { Say 'Windows sound is unavailable.'; return }
    try {
        Sync-Sound $true
        $device = $script:S[$slot]
        if (-not $device -or -not $device.Id -or -not $device.MuteKnown) {
            Say "Could not read the default $label. Nothing changed."
            return
        }
        $id = [string]$device.Id
        $want = -not [bool]$device.Muted
        $accepted = [NtAuSound.Sound]::SetDevMute($id, $want)
        Sync-Sound $true
        $now = $script:S[$slot]
        if (-not $accepted -or -not $now -or $now.Id -cne $id -or -not $now.MuteKnown -or $now.Muted -ne $want) {
            Say "Could not confirm the default $label mute. Check Windows sound."
            return
        }
        Say "$label $(if ($want) { 'muted' } else { 'unmuted' })."
    } catch { Say "Could not confirm the default $label mute. Check Windows sound." }
}
function Toggle-Mic { Toggle-Default 'mic' 'microphone' }
function Toggle-Speakers { Toggle-Default 'out' 'speakers' }

# --- "put everything back": how every volume was the moment this app opened ---------------------------------
$script:Opening = $null
function Take-Snapshot {
    $snap = @{ devs = @(); apps = @(); when = (Get-Date) }
    foreach ($d in (@($script:S.outs) + @($script:S.ins))) {
        if ($d.Id -and ($d.Volume -ge 0 -or $d.MuteKnown)) {
            $snap.devs += @{ id = [string]$d.Id; v = [int]$d.Volume; m = [bool]$d.Muted; known = $d.MuteKnown }
        }
    }
    foreach ($a in $script:S.raw) {
        if ($a.InstanceId -and $a.DeviceId -and ($a.Scalar -ge 0 -or $a.MuteKnown)) {
            $snap.apps += @{ dev = [string]$a.DeviceId; instance = [string]$a.InstanceId; v = [single]$a.Scalar; m = [bool]$a.Muted; known = $a.MuteKnown }
        }
    }
    return $snap
}
function Put-Back {
    $snap = $script:Opening
    if (-not $snap) { Say 'Nothing was remembered when the app opened, so there is nothing to put back.'; return }
    $ok = [Windows.MessageBox]::Show("Put every volume and mute back to how it was when NerdyTeK Audio opened ($($snap.when.ToString('HH:mm')))?`n`nApps that were not open then are left as they are.", 'NerdyTeK Audio', 'YesNo', 'Question')
    if ($ok -ne 'Yes') { return }
    Restore-Opening $snap
}
function Restore-Opening($snap) {
    # only what is different now is written: a volume or mute that never changed is left alone (not even rewritten)
    Sync-Sound $true
    $devNow = @{}; foreach ($d in (@($script:S.outs) + @($script:S.ins))) { $devNow[[string]$d.Id] = $d }
    $appNow = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($a in $script:S.raw) { if ($a.InstanceId) { $appNow[[string]$a.InstanceId] = $a } }
    $n = 0; $changed = 0
    foreach ($d in $snap.devs) {
        $c = $devNow[$d.id]; if (-not $c) { continue }      # unplugged since: left as it is
        if ($d.v -ge 0 -and $c.Volume -ge 0 -and [int]$c.Volume -ne $d.v) { $changed++; if ([NtAuSound.Sound]::SetDevVolume($d.id, $d.v)) { $n++ } }
        if ($d.known -and $c.MuteKnown -and [bool]$c.Muted -ne $d.m) { $changed++; if ([NtAuSound.Sound]::SetDevMute($d.id, $d.m)) { $n++ } }
    }
    foreach ($a in $snap.apps) {
        if (-not $appNow.ContainsKey($a.instance)) { continue }
        $c = $appNow[$a.instance]
        if ($c.DeviceId -cne $a.dev) { continue }
        $level = [single]-1; $mute = -1
        if ($a.v -ge 0 -and $c.Scalar -ge 0 -and $c.Scalar -ne $a.v) { $level = $a.v; $changed++ }
        if ($a.known -and $c.MuteKnown -and [bool]$c.Muted -ne $a.m) { $mute = [int]$a.m; $changed++ }
        if ($level -ge 0 -or $mute -ge 0) { $n += [NtAuSound.Sound]::RestoreSession($a.dev, $a.instance, $level, $mute) }
    }
    Log "put back: $n of $changed changes (of $($snap.devs.Count + $snap.apps.Count) remembered)"
    Sync-Sound $true
    if ($changed -eq 0) { Say "Nothing had changed since $($snap.when.ToString('HH:mm')), so nothing was touched." }
    elseif ($n -eq $changed) { Say "Put back $n changes to how they were at $($snap.when.ToString('HH:mm'))." }
    else { Say "Put back $n of $changed changes to how they were at $($snap.when.ToString('HH:mm')). Windows did not take the rest." }
}

# a thin level bar: @{ track; fill; max; now }
function New-Meter([double]$w) {
    $track = New-Object Windows.Controls.Border; $track.Width = $w; $track.Height = 4; $track.CornerRadius = New-Object Windows.CornerRadius 2
    $track.HorizontalAlignment = 'Left'; $track.VerticalAlignment = 'Center'; Res $track $BG 'Line'
    $fill = New-Object Windows.Controls.Border; $fill.Height = 4; $fill.CornerRadius = New-Object Windows.CornerRadius 2; $fill.HorizontalAlignment = 'Left'; $fill.Width = 0
    Res $fill $BG 'Good'
    $track.Child = $fill
    return @{ track = $track; fill = $fill; max = $w; now = 0.0 }
}
# one line with a name, a level bar, a slider, a percent and a mute button. $key says what it controls:
# "d|<device id>" or "a|<app>". $mic = draw a microphone on the mute button instead of a speaker.
$script:Rows = @(); $script:Painting = $false
function New-VolRow($host2, [string]$key, [string]$title, [string]$sub, $tags, $levels, [bool]$mic, [string]$pinKey) {
    $row = New-Row @(240, -1, 58, 0, 0); $row.Margin = Th 0 5 0 5
    $nm = New-Stack; $nm.VerticalAlignment = 'Center'
    $head = New-Object Windows.Controls.StackPanel; $head.Orientation = 'Horizontal'
    $n1 = New-Text $title 13 'Text' 'SemiBold'; $n1.TextTrimming = 'CharacterEllipsis'; $n1.TextWrapping = 'NoWrap'; $n1.MaxWidth = 226; $n1.ToolTip = $title
    $null = $head.Children.Add($n1)
    # "Default" / "Calls" sit on their own line under the name, so a long device name never pushes them out of sight
    $tagRow = New-Object Windows.Controls.StackPanel; $tagRow.Orientation = 'Horizontal'
    foreach ($tg in @($tags)) {
        if (-not $tg) { continue }
        $pill = New-Object Windows.Controls.Border; $pill.CornerRadius = New-Object Windows.CornerRadius 9; $pill.Padding = Th 8 1 8 2; $pill.Margin = Th 0 3 6 0; $pill.VerticalAlignment = 'Center'
        Res $pill $BG 'Accent'
        $pill.Child = (New-Text $tg 11 'Ink' 'SemiBold')
        $pill.ToolTip = $(if ($tg -eq 'Default') { 'Windows uses this one unless an app is told otherwise.' } else { 'Windows uses this one for calls.' })
        $null = $tagRow.Children.Add($pill)
    }
    $n2 = New-Text $sub 11 'Dim'; $n2.TextTrimming = 'CharacterEllipsis'; $n2.TextWrapping = 'NoWrap'
    $mt = New-Meter 150; $mt.track.Margin = Th 0 4 0 0; $mt.track.ToolTip = "How loud $title is right now."
    Add $nm $head | Out-Null
    if ($tagRow.Children.Count -gt 0) { Add $nm $tagRow | Out-Null }
    if ($sub -or -not $key.StartsWith('d|')) { Add $nm $n2 | Out-Null }
    Add $nm $mt.track | Out-Null
    $pct = New-Text '' 13 'Gold' 'SemiBold'; $pct.HorizontalAlignment = 'Right'; $pct.VerticalAlignment = 'Center'
    $sl = New-Object Windows.Controls.Slider; $sl.Style = $Win.FindResource('HSlider'); $sl.VerticalAlignment = 'Center'; $sl.Margin = Th 10 0 0 0
    $sl.Minimum = 0; $sl.Maximum = 100; $sl.Tag = $key
    $sl.ToolTip = "$title`: drag or click to set its volume. (The mouse wheel scrolls the page here, so a volume never moves by accident.)"
    $sl.Add_ValueChanged({ param($s, $e) if ($script:Painting) { return }; Row-Set ([string]$s.Tag) ([int][Math]::Round($s.Value)) })
    $mu = New-Btn '' "Mute or unmute $title."
    $mu.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $mu.FontWeight = [Windows.FontWeights]::Normal
    $mu.Padding = Th 0 0 0 0; $mu.Width = 32; $mu.Height = 32; $mu.Margin = Th 10 0 0 0; $mu.Tag = $key
    $mu.Add_Click({ param($s, $e) Row-Mute ([string]$s.Tag) })
    # the pin: put this one on the small bar (your own tiles, up to five)
    $pn = New-Btn ([string][char]0xE718) ''
    $pn.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $pn.FontWeight = [Windows.FontWeights]::Normal
    $pn.Padding = Th 0 0 0 0; $pn.Width = 32; $pn.Height = 32; $pn.Margin = Th 6 0 0 0; $pn.Tag = $pinKey
    $pn.Add_Click({ param($s, $e) Toggle-Pin ([string]$s.Tag) })
    Put $row $nm 0; Put $row $sl 1; Put $row $pct 2; Put $row $mu 3; Put $row $pn 4
    Add $host2 $row | Out-Null
    $script:Rows += @{ pin = $pn; pinKey = $pinKey; title = $title; key = $key; slider = $sl; pct = $pct; mute = $mu; sub = $n2; meter = $mt; levels = @($levels); mic = $mic; app = (-not $key.StartsWith('d|')) }
}
function Empty-Line($host2, [string]$text) { Add $host2 (New-Text $text 13 'Dim') | Out-Null }

# --- Mixer page ----------------------------------------------------------------------------------------------
$script:MainHost = $null; $script:AppsHost = $null; $script:OutHost = $null; $script:InHost = $null
function Build-Mixer {
    $h = $el.MixerHost; $h.Children.Clear()
    Add $h (New-Header 'Mixer' 'Your main volume, your mic, and every app that has a volume. These are the same sliders Windows has, in one place.') | Out-Null
    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Main' 'The speakers or headphones Windows is using, and your microphone.') | Out-Null
    $script:MainHost = New-Stack; Add $sp $script:MainHost | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Apps' 'Each app''s own volume. The green bar is how loud it is right now. An app shows up here once it has made a sound.') | Out-Null
    $script:AppsHost = New-Stack; Add $sp $script:AppsHost | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
}
# --- Devices page --------------------------------------------------------------------------------------------
function Build-Devices {
    $h = $el.DevicesHost; $h.Children.Clear()
    $top = New-Row @(-1, 0)
    Add $top (New-Header 'Devices' 'Everything Windows can play sound through or record from, each with its own volume.') | Out-Null
    $rf = New-Btn 'Refresh' 'Read it again from Windows.'; $rf.VerticalAlignment = 'Center'; $rf.Add_Click({ Sync-Sound $true; Say 'Read again from Windows.' })
    Put $top $rf 1
    Add $h $top | Out-Null
    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Speakers and headphones' 'Where sound comes out.') | Out-Null
    $script:OutHost = New-Stack; Add $sp $script:OutHost | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Microphones' 'Where sound comes in. A level only shows while some app is listening to that microphone.') | Out-Null
    $script:InHost = New-Stack; Add $sp $script:InHost | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Open in Windows' 'For the things this app never changes, such as which device is the default.') | Out-Null
    $w = New-Wrap
    foreach ($it in @(@('Sound settings', 'ms-settings:sound', ''), @('Volume mixer', 'ms-settings:apps-volume', ''), @('Classic sound panel', 'control.exe', 'mmsys.cpl'))) {
        $b = New-Btn $it[0] "Opens the Windows $($it[0].ToLower())."; $b.Margin = Th 0 0 8 8; $b.Tag = $it
        $b.Add_Click({ param($s, $e) try { if ($s.Tag[2]) { Start-Process $s.Tag[1] $s.Tag[2] } else { Start-Process $s.Tag[1] } } catch { Say "Windows would not open that: $($_.Exception.Message)" } })
        Add $w $b | Out-Null
    }
    Add $sp $w | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
}
# rebuild the lines on both pages (only when a device or an app came or went)
function Paint-Rows {
    if (-not $script:MainHost -or -not $script:OutHost) { return }
    foreach ($x in @($script:MainHost, $script:AppsHost, $script:OutHost, $script:InHost)) { $x.Children.Clear() }
    $script:Rows = @()
    if (-not $script:SoundOk) {
        Empty-Line $script:MainHost 'The part of this app that talks to Windows sound could not load on this PC. The reason is in the log (Settings, Open the log).'
        $script:BuiltStruct = $script:S.struct
        return
    }
    $o = $script:S.out; $m = $script:S.mic
    if ($o) { New-VolRow $script:MainHost "d|$([string]$o.Id)" 'Speakers' (Short-Device ([string]$o.Name)) @() @("d|$([string]$o.Id)") $false 'out' } else { Empty-Line $script:MainHost 'Windows has no default speakers or headphones right now.' }
    if ($m) { New-VolRow $script:MainHost "d|$([string]$m.Id)" 'Microphone' (Short-Device ([string]$m.Name)) @() @("d|$([string]$m.Id)") $true 'mic' } else { Empty-Line $script:MainHost 'Windows has no default microphone right now.' }
    if (@($script:S.apps).Count -eq 0) { Empty-Line $script:AppsHost 'No app has a volume in Windows right now. Play something and it shows up here.' }
    foreach ($g in $script:S.apps) { New-VolRow $script:AppsHost "a|$($g.key)" ([string]$g.name) '' @() $g.levels $false "a|$($g.key)" }
    if (@($script:S.outs).Count -eq 0) { Empty-Line $script:OutHost 'None found.' }
    foreach ($d in $script:S.outs) { New-VolRow $script:OutHost "d|$([string]$d.Id)" (Short-Device ([string]$d.Name)) '' @($(if ($d.IsDefault) { 'Default' }), $(if ($d.IsComm) { 'Calls' })) @("d|$([string]$d.Id)") $false "d|$([string]$d.Id)" }
    if (@($script:S.ins).Count -eq 0) { Empty-Line $script:InHost 'None found.' }
    foreach ($d in $script:S.ins) { New-VolRow $script:InHost "d|$([string]$d.Id)" (Short-Device ([string]$d.Name)) '' @($(if ($d.IsDefault) { 'Default' }), $(if ($d.IsComm) { 'Calls' })) @("d|$([string]$d.Id)") $true "d|$([string]$d.Id)" }
    $script:BuiltStruct = $script:S.struct
    Paint-Values
}
# the numbers on the lines that are already there
function Paint-Values {
    $script:Painting = $true
    try {
        foreach ($r in $script:Rows) {
            $o = Row-Target $r.key; if (-not $o) { continue }
            $v = [int]$o.Volume; $mu = [bool]$o.Muted
            $r.pct.Text = $(if ($v -lt 0) { '' } elseif ($mu) { 'muted' } else { "$v%" })
            $r.slider.IsEnabled = ($v -ge 0)
            if ($v -lt 0) { $r.slider.ToolTip = 'Windows gives this device no volume control.' }
            if (-not $r.slider.IsMouseCaptureWithin) { $r.slider.Value = [double][Math]::Max(0, $v) }
            $r.mute.Content = [string][char]$(if ($r.mic) { if ($mu) { 0xEC54 } else { 0xE720 } } else { if ($mu) { 0xE74F } else { 0xE767 } })
            if ($mu) { $r.mute.Background = Brush '#FF453A' } else { $r.mute.ClearValue($CtlBG) }
            $on = (@($Cfg.tiles) -contains $r.pinKey)
            Mark $r.pin $on
            $r.pin.ToolTip = $(if ($on) { "$($r.title) is one of your own tiles on the small bar. Click to take it off." } else { "Put $($r.title) on the small bar as one of your own tiles (up to five)." })
            if ($r.app) { $r.sub.Text = $(if ($o.playing) { 'Playing' } else { 'Quiet' }); Res $r.sub $FG $(if ($o.playing) { 'Gold' } else { 'Dim' }) }
        }
    } finally { $script:Painting = $false }
}
# about 6 times a second while you are looking at the Mixer or Devices page: move the level bars. Read-only.
$script:LevelSkip = 0
function Sync-Levels {
    if (-not $script:SoundOk -or $script:Rows.Count -eq 0) { return }
    if (-not $Win.IsVisible -or $Win.WindowState -eq 'Minimized' -or [string]$Cfg.page -eq 'Settings') { return }
    $script:LevelSkip = ($script:LevelSkip + 1) % 2; if ($script:LevelSkip -ne 0) { return }
    $lv = [NtAuSound.Sound]::Levels()
    foreach ($r in $script:Rows) {
        $p = 0.0
        foreach ($k in $r.levels) { if ($lv.ContainsKey($k) -and [double]$lv[$k] -gt $p) { $p = [double]$lv[$k] } }
        $p = [Math]::Sqrt([Math]::Max(0.0, [Math]::Min(1.0, $p)))          # quiet sounds still show
        $m = $r.meter
        $m.now = [Math]::Max($p, $m.now * 0.72)                             # falls back smoothly
        $m.fill.Width = [Math]::Round($m.max * $m.now, 1)
    }
}
# keeps the screen the same as Windows: a new app appears by itself, and a volume changed somewhere else
# (the keyboard's volume keys, Windows' own mixer) shows here within a second. It never reads while a mouse
# button is down, so it cannot pull a slider out of your hand. Nothing here changes anything.
function Sync-Sound([bool]$force = $false) {
    if (-not $script:SoundOk) { return }
    $big = ($Win.IsVisible -and $Win.WindowState -ne 'Minimized'); $small = [bool]($script:Mini -and $script:Mini.IsVisible)
    if (-not $force) {
        if (-not $big -and -not $small) { return }
        if ((Get-Date) -lt $script:ReadAt) { return }
        if ([Windows.Input.Mouse]::LeftButton -eq 'Pressed') { return }
    }
    $script:ReadAt = (Get-Date).AddMilliseconds(600)
    $oldVals = $script:S.vals
    Read-Sound
    $slots = Update-Slots
    $valsChanged = ($script:S.vals -ne $oldVals)
    if ($big -or $force) {
        if ($script:S.struct -ne $script:BuiltStruct) { Paint-Rows } elseif ($valsChanged) { Paint-Values }
    }
    if ($valsChanged -or $slots -or $force) { Paint-Mini; Paint-Edge; Paint-Header }
}

# --- help and reports ----------------------------------------------------------------------------------------
function Shared-Look { $t = Theme-Of; return @{ bg = $t.bg; card = $t.card; text = $t.text; dim = $t.dim; accent = $t.accent } }
function Open-Report {
    if (-not $script:SharedOk) { Say 'The report helper file (NerdyTeK.Shared.ps1) is missing from this folder. The log is in %APPDATA%\NerdyTeK\audio.log.'; return }
    # device and app names stay out of a report: only how many there are
    $extra = @("Look: $([string]$Cfg.theme)", "Windows sound part loaded: $($script:SoundOk)", "Playback devices: $(@($script:S.outs).Count)", "Recording devices: $(@($script:S.ins).Count)", "Apps with a volume: $(@($script:S.apps).Count)", "App tiles: $([int]$Cfg.appTiles)")
    try { $null = Show-NerdyReport -App 'NerdyTeK Audio' -Version $Version -LogPath $LogPath -CfgPath $CfgPath -Hide @() -Extra $extra -Where $ReportWhere -Url $ReportUrl -Look (Shared-Look) }
    catch { Log "report window: $_"; Say 'The report window would not open (the reason is in the log).' }
}
$HelpItems = @(
    @{ head = 'The small bar' },
    @{ icon = 0xE700; name = 'Grip'; text = 'Drag here (or any empty spot) to move the bar. Double-click the bar to open the big window.' },
    @{ icon = 0xE767; name = 'Volume tile'; text = 'Your main volume: the speakers or headphones Windows is using. Drag the color bar to change it (the mouse wheel does nothing here, so a stray scroll never changes it). Click the tile to mute or unmute.' },
    @{ icon = 0xE720; name = 'Mic tile'; text = 'Your microphone. Same as the Volume tile. The name turns red while it is muted.' },
    @{ name = 'App tiles'; text = 'One for each app that has a volume: a game, a browser, a voice chat, a music player. They work the same way. Settings sets how many there are.' },
    @{ icon = 0xE718; name = 'Your own tiles'; text = 'Press the pin at the end of any line on the Mixer or Devices page to put it on the bar. Up to five, in the order you pin them. Then the bar shows only yours.' },
    @{ icon = 0xE740; name = 'More'; text = 'Opens the big window.' },
    @{ name = 'TeK button on the taskbar'; text = 'Click it to open the big window, click again to put it away. There is also a TeK icon by the clock (it may be under the little arrow there).' },
    @{ icon = 0xE711; name = 'Close'; text = 'Hides the small bar while the big window is open. If the big window is closed, this closes the app. Your sound stays exactly as it is.' },
    @{ head = 'The big window' },
    @{ icon = 0xE767; name = 'Mixer'; text = 'Your main volume, your mic and every app, each with a slider, a mute button and a bar that shows how loud it is right now.' },
    @{ icon = 0xE7F5; name = 'Devices'; text = 'Every speaker, headset and microphone Windows knows, each with its own volume and mute. "Default" marks the one Windows is using.' },
    @{ icon = 0xE713; name = 'Settings'; text = 'Looks, the small bar, linking with NerdyTeK Music, putting every volume back, and reporting a problem.' },
    @{ head = 'Good to know' },
    @{ name = 'What it changes'; text = 'Only a volume or a mute, and only when you move a slider, scroll on a tile or press a button. It never changes which device Windows uses.' },
    @{ name = 'Put everything back'; text = 'Settings has a button that puts every volume and mute back to how it was when the app opened.' },
    @{ name = 'beta'; text = 'This app is still being built. If something goes wrong, use Settings, Report a problem.' }
)
function Open-Help {
    if (-not $script:SharedOk) { Say 'The help file (NerdyTeK.Shared.ps1) is missing from this folder.'; return }
    try { $null = Show-NerdyHelp -App 'NerdyTeK Audio' -Items $HelpItems -Intro 'Hover anything in the app for a line about what it does. This is the whole map.' -Look (Shared-Look) }
    catch { Log "help window: $_"; Say 'The help window would not open (the reason is in the log).' }
}

# --- link with NerdyTeK Music: when both are running, the small bar sits right under the Music bar ----------
# (and under the NerdyTeK GoXLR bar instead, when that one is docked there too)
$MusicBarPath = Join-Path $DataDir 'music.bar.json'
$script:LinkAt = [DateTime]::MinValue; $script:LinkStamp = [DateTime]::MinValue; $script:LinkRect = $null
$script:LinkMoving = $false; $script:Linked = $false; $script:MusicAlive = $false; $script:MusicAliveAt = [DateTime]::MinValue
$script:GxDockedUntil = [DateTime]::MinValue; $script:GxHeight = 0.0
function Music-Alive {
    if (((Get-Date) - $script:MusicAliveAt).TotalSeconds -lt 2) { return $script:MusicAlive }
    $script:MusicAliveAt = Get-Date
    $m = $null; $ok = $false
    try { $ok = [Threading.Mutex]::TryOpenExisting('Local\NerdyTeKMusic', [ref]$m) } catch { $ok = $false }
    if ($m) { try { $m.Dispose() } catch { } }
    $script:MusicAlive = [bool]$ok
    return $script:MusicAlive
}
function Sync-Link {
    # while the Music bar is being dragged this runs on every beat of the fast link timer, so the bars move together;
    # the rest of the time it looks about eight times a second
    $hot = ((Get-Date) -lt $script:LinkHotUntil)
    if (-not $hot -and ((Get-Date) - $script:LinkAt).TotalMilliseconds -lt 120) { return }
    $script:LinkAt = Get-Date
    if (-not $hot) { Paint-LinkBtn }
    $script:Linked = $false
    if (-not $Cfg.link -or -not $script:Mini -or -not $script:Mini.IsVisible) { return }
    if (-not (Music-Alive) -or -not (Test-Path $MusicBarPath)) { return }
    $st = [IO.File]::GetLastWriteTimeUtc($MusicBarPath)
    if ($st -ne $script:LinkStamp) {
        $script:LinkHotUntil = (Get-Date).AddMilliseconds(900)         # it is moving: follow closely for a moment
        # (caught mid-write? then try again on the next beat instead of keeping the old place)
        try { $script:LinkRect = [IO.File]::ReadAllText($MusicBarPath) | ConvertFrom-Json; $script:LinkStamp = $st } catch { return }
    }
    $r = $script:LinkRect
    if (-not $r -or -not $r.visible -or [double]$r.w -lt 50) { return }
    $mw = $script:Mini.ActualWidth; $mh = $script:Mini.ActualHeight
    if ($mw -lt 10) { return }
    $x = [double]$r.x + ([double]$r.w - $mw) / 2; $y = [double]$r.y + [double]$r.h + 6
    # the NerdyTeK GoXLR bar already sits there? then go under that one
    try {
        $g = [NtAuWin]::RectOf('NerdyTeK GoXLR mini')
        if ($g) {
            $k = 1.0
            $src = [Windows.PresentationSource]::FromVisual($script:Mini)
            if ($src -and $src.CompositionTarget) { $k = [double]$src.CompositionTarget.TransformToDevice.M11 }
            if ($k -lt 0.5) { $k = 1.0 }
            $gt = $g[1] / $k; $gb = $g[3] / $k
            # docked there? remember it for a moment: while everything is being dragged the mixer bar trails the
            # Music bar a little, and this bar must not jump up into the gap. Its place comes from the Music bar plus
            # the mixer bar's height, not from where the mixer bar is this instant, so it does not trail twice.
            if ([Math]::Abs($gt - $y) -lt 16) { $script:GxDockedUntil = (Get-Date).AddSeconds(2); $script:GxHeight = $gb - $gt }
            if ((Get-Date) -lt $script:GxDockedUntil -and $script:GxHeight -gt 10) { $y = $y + $script:GxHeight + 6 }
        }
    } catch { }
    $bottom = [Windows.SystemParameters]::VirtualScreenTop + [Windows.SystemParameters]::VirtualScreenHeight
    if ($y + $mh -gt $bottom) { $y = [double]$r.y - $mh - 6 }        # no room under it: sit on top of it
    $left = [Windows.SystemParameters]::VirtualScreenLeft; $right = $left + [Windows.SystemParameters]::VirtualScreenWidth
    $x = [Math]::Max($left + 4, [Math]::Min($right - $mw - 4, $x))
    $script:Linked = $true
    if ([Math]::Abs($script:Mini.Left - $x) -gt 0.5 -or [Math]::Abs($script:Mini.Top - $y) -gt 0.5) {
        $far = ([Math]::Abs($script:Mini.Left - $x) + [Math]::Abs($script:Mini.Top - $y)) -gt 300
        $script:LinkMoving = $true
        try { $script:Mini.Left = $x; $script:Mini.Top = $y } finally { $script:LinkMoving = $false }
        # a big jump (the Music bar went to another screen): make sure this bar is still on top there
        if ($far) { Keep-MiniOnTop $true; Log "small bar followed the Music bar to $([int]$x), $([int]$y)" }
    }
}
# about once a second: if Windows has taken "always on top" away from the small bar, put it back.
# Nothing is activated, moved or resized.
$script:TopAt = [DateTime]::MinValue; $script:MiniHwnd = [IntPtr]::Zero
function Keep-MiniOnTop([bool]$force = $false) {
    if (-not $script:Mini -or -not $script:Mini.IsVisible) { return }
    if (-not $force -and ((Get-Date) - $script:TopAt).TotalMilliseconds -lt 1000) { return }
    $script:TopAt = Get-Date
    try {
        if ($script:MiniHwnd -eq [IntPtr]::Zero) { $script:MiniHwnd = (New-Object Windows.Interop.WindowInteropHelper $script:Mini).Handle }
        if ($script:MiniHwnd -eq [IntPtr]::Zero) { return }
        if ([NtAuWin]::KeepOnTop($script:MiniHwnd, $force)) { Log "small bar had lost 'always on top' at $([int]$script:Mini.Left), $([int]$script:Mini.Top): put back" }
    } catch { }
}

# --- Settings page -------------------------------------------------------------------------------------------
$script:LookBtns = @{}; $script:TileBtns = @{}; $script:LinkSwitch = $null; $script:OwnSwitch = $null; $script:OwnNote = $null
function Paint-LookPicker {
    foreach ($k in @($script:LookBtns.Keys)) { $script:LookBtns[$k].Content = $(if ($k -eq [string]$Cfg.theme) { [string][char]0x2713 + ' ' + $Themes[$k].name } else { $Themes[$k].name }) }
}
function Paint-TilePicker { foreach ($k in @($script:TileBtns.Keys)) { Mark $script:TileBtns[$k] ([int]$k -eq [int]$Cfg.appTiles) } }
function Build-Settings {
    $h = $el.SettingsHost; $h.Children.Clear()
    Add $h (New-Header 'Settings' 'Everything that does something by itself starts off.') | Out-Null

    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Help' 'This app is still being built (beta). If anything goes wrong, a report shows exactly what happened.') | Out-Null
    $w = New-Wrap
    $b = New-Btn 'How to use' 'What every button and icon does.'; $b.Margin = Th 0 0 8 0; $b.Add_Click({ Open-Help }); Add $w $b | Out-Null
    $b = New-Btn 'Report a problem' 'Builds one block of text with everything needed to fix a problem, for you to copy. Nothing is sent by itself.'; $b.Margin = Th 0 0 8 0; $b.Add_Click({ Open-Report }); Add $w $b | Out-Null
    $b = New-Btn 'Open the log' 'The plain-text diary this app keeps.'; $b.Add_Click({ try { if (Test-Path $LogPath) { Start-Process notepad.exe $LogPath } } catch { } }); Add $w $b | Out-Null
    Add $sp $w | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null

    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Your sound is safe' '') | Out-Null
    Add $sp (New-Text ("This app only ever changes a volume or a mute, and only when you move a slider, scroll on a tile or press a button. It never changes which device Windows uses, never touches a driver, never records, and never goes online.`n" +
        "When it opens it remembers how every volume was. This button puts them all back.") 13 'Dim') | Out-Null
    $b = New-Btn 'Put every volume back' 'Every device and every app that was open goes back to the volume and mute it had when this app opened. It asks first.'; $b.Margin = Th 0 12 0 0; $b.HorizontalAlignment = 'Left'
    $b.Add_Click({ Put-Back }); Add $sp $b | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null

    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Look' 'The first one follows whatever NerdyTeK Music is set to, if you use that. Then the same looks as the other NerdyTeK apps.') | Out-Null
    $tw = New-Wrap
    foreach ($k in $Themes.Keys) {
        $t = $Themes[$k]
        $b = New-Btn $t.name "Use the $($t.name) colors."; $b.Tag = $k; $b.Margin = Th 0 0 8 8; $b.MinWidth = 96
        $b.Background = Brush $t.card; $b.Foreground = Brush $t.accent
        $b.Add_Click({ param($s, $e) $Cfg.theme = [string]$s.Tag; $script:MusicLook = $null; Save-Cfg; Apply-Theme; Paint-All; Paint-LookPicker })
        Add $tw $b | Out-Null; $script:LookBtns[$k] = $b
    }
    Add $sp $tw | Out-Null
    Paint-LookPicker
    $card.Child = $sp; Add $h $card | Out-Null

    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'The small bar' 'Pick your own tiles, or let the bar pick for you.') | Out-Null
    $x = New-Switch 'Choose my own tiles (up to 5)' 'On: the small bar shows only what you pinned, in the order you pinned it. Off: it shows your main volume, your mic and the apps that are making sound.'; $x.IsChecked = [bool]$Cfg.ownTiles
    $script:OwnSwitch = $x
    $x.Add_Click({ param($s, $e) $Cfg.ownTiles = [bool]$s.IsChecked; Save-Cfg; Paint-Mini; Paint-Own })
    Add $sp $x | Out-Null
    Add $sp (New-Text 'To pick one: press the pin at the end of its line on the Mixer or Devices page. It can be your speakers, a headset, a microphone or any app. Press the pin again to take it off.' 12 'Dim') | Out-Null
    $script:OwnNote = New-Text '' 12 'Gold'; $script:OwnNote.Margin = Th 0 6 0 0
    Add $sp $script:OwnNote | Out-Null
    $b = New-Btn 'Clear my tiles' 'Takes all of your own tiles off the bar and lets it pick for you again.'; $b.HorizontalAlignment = 'Left'; $b.Margin = Th 0 8 0 12
    $b.Add_Click({ $Cfg.tiles = @(); $Cfg.ownTiles = $false; Save-Cfg; Paint-Values; Paint-Mini; Paint-Own; Say 'Your own tiles are cleared. The bar is picking for you.' })
    Add $sp $b | Out-Null
    Add $sp (New-Text 'When the bar picks for you, it always has your main volume and your mic. This is how many app tiles come after them:' 12 'Dim') | Out-Null
    $tw = New-Wrap; $tw.Margin = Th 0 6 0 0
    for ($i = 0; $i -le 6; $i++) {
        $b = New-Btn "$i" $(if ($i -eq 0) { 'No app tiles: just your main volume and your mic.' } else { "Up to $i app tile$(if ($i -gt 1) { 's' })." }); $b.Tag = $i; $b.Margin = Th 0 0 8 8; $b.MinWidth = 44
        $b.Add_Click({ param($s, $e) $Cfg.appTiles = [int]$s.Tag; Save-Cfg; Paint-TilePicker; $null = Update-Slots; Paint-Mini })
        Add $tw $b | Out-Null; $script:TileBtns["$i"] = $b
    }
    Add $sp $tw | Out-Null
    Paint-TilePicker; Paint-Own
    $x = New-Switch 'Open small (the little bar first, the full window when I ask)' 'On: starting NerdyTeK Audio shows the small bar. Its More button opens this full window.'; $x.IsChecked = [bool]$Cfg.startSmall
    $x.Add_Click({ param($s, $e) $Cfg.startSmall = [bool]$s.IsChecked; Save-Cfg })
    Add $sp $x | Out-Null
    $x = New-Switch 'Fade the small bar when my mouse is not on it' 'See-through until you point at it. If NerdyTeK Music is installed it uses the same amount of fade.'; $x.IsChecked = [bool]$Cfg.miniFade
    $x.Add_Click({ param($s, $e) $Cfg.miniFade = [bool]$s.IsChecked; Save-Cfg; Fade-Mini })
    Add $sp $x | Out-Null
    $x = New-Switch 'Link with NerdyTeK Music (the small bar sits right under the Music bar and moves with it)' 'Only does anything while NerdyTeK Music is running. Each app still works on its own.'; $x.IsChecked = [bool]$Cfg.link
    $script:LinkSwitch = $x
    $x.Add_Click({ param($s, $e) Set-Link ([bool]$s.IsChecked) })
    Add $sp $x | Out-Null
    $x = New-Switch 'Turn the edge red while my mic is muted' 'So you can see at a glance that nobody hears you.'; $x.IsChecked = [bool]$Cfg.reactMute
    $x.Add_Click({ param($s, $e) $Cfg.reactMute = [bool]$s.IsChecked; Save-Cfg; Paint-Edge; Paint-Mini })
    Add $sp $x | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null

    $card = New-Card; $sp = New-Stack
    Add $sp (New-Title 'Handy extras') | Out-Null
    $x = New-Switch 'TeK icon by the clock' 'Right-click it to mute your mic or your speakers, or to close the app.'; $x.IsChecked = [bool]$Cfg.tray
    $x.Add_Click({ param($s, $e) $Cfg.tray = [bool]$s.IsChecked; Save-Cfg; if ($script:Tray) { $script:Tray.Visible = $Cfg.tray } })
    Add $sp $x | Out-Null
    $x = New-Switch 'Closing the window keeps it by the clock' 'The X hides the window instead of closing it. Quit from the TeK icon.'; $x.IsChecked = [bool]$Cfg.closeToTray
    $x.Add_Click({ param($s, $e) $Cfg.closeToTray = [bool]$s.IsChecked; Save-Cfg })
    Add $sp $x | Out-Null
    $x = New-Switch 'Start with Windows' 'Opens NerdyTeK Audio when you sign in to Windows.'; $x.IsChecked = [bool]$Cfg.startup
    $x.Add_Click({ param($s, $e) $Cfg.startup = [bool]$s.IsChecked; Save-Cfg; Set-Startup $Cfg.startup })
    Add $sp $x | Out-Null
    $x = New-Switch 'Keep this window on top' 'Keeps NerdyTeK Audio above other windows.'; $x.IsChecked = [bool]$Cfg.onTop
    $x.Add_Click({ param($s, $e) $Cfg.onTop = [bool]$s.IsChecked; $Win.Topmost = $Cfg.onTop; Save-Cfg })
    Add $sp $x | Out-Null
    $card.Child = $sp; Add $h $card | Out-Null
}
function Set-Startup([bool]$on) {
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'NerdyTeK Audio.lnk'
    try {
        if ($on) {
            $sh = New-Object -ComObject WScript.Shell
            $s = $sh.CreateShortcut($lnk)
            $s.TargetPath = Join-Path $Here 'Start NerdyTeK Audio.cmd'; $s.WorkingDirectory = $Here; $s.WindowStyle = 7
            if (Test-Path $IcoPath) { $s.IconLocation = $IcoPath }
            $s.Save()
            Say 'NerdyTeK Audio will open when you sign in to Windows.'
        } elseif (Test-Path $lnk) { Remove-Item $lnk; Say 'NerdyTeK Audio will no longer open with Windows.' }
    } catch { Log "startup: $_"; Say "Couldn't change Start with Windows: $($_.Exception.Message)" }
}

# --- the TeK icon by the clock -------------------------------------------------------------------------------
$script:Tray = $null
$script:Quitting = $false
# the big window comes back the size and place you left it
function Keep-WinPlace {
    try {
        if ($Win.WindowState -ne 'Normal' -or -not $Win.IsVisible) { return }
        $Cfg.winW = [int]$Win.Width; $Cfg.winH = [int]$Win.Height; $Cfg.winX = [int]$Win.Left; $Cfg.winY = [int]$Win.Top
    } catch { }
}
function Use-WinPlace {
    try {
        if ([int]$Cfg.winW -lt 600 -or [int]$Cfg.winH -lt 400) { return }
        $vx = [Windows.SystemParameters]::VirtualScreenLeft; $vy = [Windows.SystemParameters]::VirtualScreenTop
        $vw = [Windows.SystemParameters]::VirtualScreenWidth; $vh = [Windows.SystemParameters]::VirtualScreenHeight
        $Win.Width = [Math]::Min([int]$Cfg.winW, $vw); $Win.Height = [Math]::Min([int]$Cfg.winH, $vh)
        # only if it would still be on a screen
        if ([int]$Cfg.winX -ge $vx - 40 -and [int]$Cfg.winY -ge $vy - 10 -and [int]$Cfg.winX -lt $vx + $vw - 200 -and [int]$Cfg.winY -lt $vy + $vh - 120) {
            $Win.WindowStartupLocation = 'Manual'; $Win.Left = [int]$Cfg.winX; $Win.Top = [int]$Cfg.winY
        }
    } catch { Log "window place: $_" }
}
# --- its own button on the taskbar, with the TeK icon (like NerdyTeK Music) ---------------------------------
# A tiny window kept minimized and out of sight. Clicking its taskbar button opens the big window, or puts it
# away if it is open; right-click > Close window closes NerdyTeK Audio.
$script:TaskWin = $null
function Make-TaskButton {
    if ($script:TaskWin) { return }
    try {
        $tw = New-Object Windows.Window
        $tw.Title = 'NerdyTeK Audio'
        $tw.WindowStyle = 'None'; $tw.AllowsTransparency = $true
        $tw.Background = [Windows.Media.Brushes]::Transparent
        $tw.Width = 1; $tw.Height = 1; $tw.Left = -32000; $tw.Top = -32000
        $tw.ShowInTaskbar = $true; $tw.ShowActivated = $false; $tw.ResizeMode = 'CanMinimize'
        if (Test-Path -LiteralPath $IcoPath) { $tw.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri $IcoPath)) }
        $tw.Add_StateChanged({
            if ($script:TaskWin -and $script:TaskWin.WindowState -ne 'Minimized') {
                $script:TaskWin.Dispatcher.BeginInvoke([Action] { $script:TaskWin.WindowState = 'Minimized' }) | Out-Null
                if ($Win.IsVisible) { Keep-WinPlace; Save-Cfg; if (-not ($script:Mini -and $script:Mini.IsVisible)) { Show-Mini }; $Win.Hide() } else { Show-Main }
            }
        })
        $tw.Add_Closing({ if (-not $script:Quitting) { Quit-App } })
        $tw.WindowState = 'Minimized'
        $tw.Show()
        $script:TaskWin = $tw
    } catch { Log "taskbar button: $_" }
}
function Show-Main { $script:BuiltStruct = '?'; $Win.Show(); if ($Win.WindowState -eq 'Minimized') { $Win.WindowState = 'Normal' }; $Win.Activate() | Out-Null; try { Sync-Sound $true } catch { Log-Once "sound: $_" } }
function Quit-App { $script:Quitting = $true; try { $Win.Close() } catch { }; try { [Windows.Application]::Current.Shutdown() } catch { } }
function Make-Tray {
    try {
        $t = New-Object System.Windows.Forms.NotifyIcon
        $t.Icon = $(if (Test-Path $IcoPath) { New-Object System.Drawing.Icon $IcoPath } else { [System.Drawing.SystemIcons]::Application })
        $t.Text = 'NerdyTeK Audio'
        $m = New-Object System.Windows.Forms.ContextMenuStrip
        $null = $m.Items.Add('Open NerdyTeK Audio', $null, { Show-Main })
        $null = $m.Items.Add('Mute / unmute my mic', $null, { Toggle-Mic })
        $null = $m.Items.Add('Mute / unmute my speakers', $null, { Toggle-Speakers })
        $null = $m.Items.Add('Small bar on / off', $null, { Toggle-Mini })
        $null = $m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $null = $m.Items.Add('Close NerdyTeK Audio', $null, { Quit-App })
        $t.ContextMenuStrip = $m
        $t.Add_MouseClick({ param($s, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-Main } })
        $t.Visible = [bool]$Cfg.tray
        $script:Tray = $t
    } catch { Log "tray: $_" }
}

# --- the small bar: your main volume, your mic and your apps, on top of the game ----------------------------
# Like the NerdyTeK Music bar: it never takes the keyboard from the game. Drag a color bar or scroll on a
# tile to change it, click a tile (or its little speaker) to mute it, More opens the full window.
$TileMax = 8                 # main volume + mic + up to six apps
$TileColours = @('#5B9BFF', '#30D158', '#FF9F0A', '#B37DFF', '#FF6FB5', '#3FD6E0', '#FFD12E', '#FF6A1A')
$script:Mini = $null; $script:MiniUI = @(); $script:MiniLink = $null; $script:WheelAt = [DateTime]::MinValue
# which tiles the small bar shows, in order. Your own (up to five) when that is switched on and you have pinned
# something; otherwise it picks: main volume, mic, then the apps.
function Own-Tiles { return ([bool]$Cfg.ownTiles -and @($Cfg.tiles).Count -gt 0) }
function Tile-Keys {
    if (Own-Tiles) { return @(@($Cfg.tiles) | Select-Object -First 5) }
    return @(@('out', 'mic') + @(@($script:Slots) | ForEach-Object { "a|$_" }))
}
function Tile-Colour([string]$text) { $sum = 0; foreach ($ch in $text.ToCharArray()) { $sum += [int][char]$ch }; return $TileColours[$sum % $TileColours.Count] }
# what a tile controls right now: @{ key; name; full; vol; muted; color; playing; mic }, or $null when it is not
# there at the moment (an app that is closed, a device that is unplugged)
function Tile-For([string]$k) {
    $t = Theme-Of
    if ($k -eq 'out') { $d = $script:S.out; if (-not $d) { return $null }; return @{ key = "d|$([string]$d.Id)"; name = 'Volume'; full = (Short-Device ([string]$d.Name)); vol = [int]$d.Volume; muted = [bool]$d.Muted; colour = $t.accent; playing = $true; mic = $false } }
    if ($k -eq 'mic') { $d = $script:S.mic; if (-not $d) { return $null }; return @{ key = "d|$([string]$d.Id)"; name = 'Mic'; full = (Short-Device ([string]$d.Name)); vol = [int]$d.Volume; muted = [bool]$d.Muted; colour = $t.gold; playing = $true; mic = $true } }
    if ($k.StartsWith('d|')) {
        $id = $k.Substring(2)
        foreach ($d in $script:S.outs) { if ([string]$d.Id -eq $id) { $full = Short-Device ([string]$d.Name); return @{ key = $k; name = (($full -split ' \(')[0]); full = $full; vol = [int]$d.Volume; muted = [bool]$d.Muted; colour = (Tile-Colour $id); playing = $true; mic = $false } } }
        foreach ($d in $script:S.ins) { if ([string]$d.Id -eq $id) { $full = Short-Device ([string]$d.Name); return @{ key = $k; name = (($full -split ' \(')[0]); full = $full; vol = [int]$d.Volume; muted = [bool]$d.Muted; colour = (Tile-Colour $id); playing = $true; mic = $true } } }
        return $null
    }
    if ($k.StartsWith('a|')) {
        $g = $script:S.byKey[$k.Substring(2)]
        if (-not $g) { return $null }
        return @{ key = $k; name = [string]$g.name; full = [string]$g.name; vol = [int]$g.Volume; muted = [bool]$g.Muted; colour = (Tile-Colour ([string]$g.key)); playing = [bool]$g.playing; mic = $false }
    }
    return $null
}
function Tile-Of([int]$i) {
    $keys = @(Tile-Keys)
    if ($i -lt 0 -or $i -ge $keys.Count) { return $null }
    return (Tile-For ([string]$keys[$i]))
}
# pin or unpin something as one of your own tiles
function Tile-Label([string]$k) {
    $f = Tile-For $k
    if ($f) { return $(if ($k -eq 'out' -or $k -eq 'mic') { $f.name } else { $f.full }) }
    if ($k.StartsWith('a|')) { return "$($k.Substring(2)) (closed)" }
    return 'a device that is not plugged in'
}
function Paint-Own {
    if ($script:OwnSwitch) { try { $script:OwnSwitch.IsChecked = [bool]$Cfg.ownTiles } catch { } }
    if ($script:OwnNote) {
        $list = @(@($Cfg.tiles) | ForEach-Object { Tile-Label ([string]$_) })
        $script:OwnNote.Text = $(if ($list.Count -eq 0) { 'None picked yet. Press the pin at the end of any line on the Mixer or Devices page.' } else { "Your tiles ($($list.Count) of 5): $($list -join ', ')." + $(if (-not $Cfg.ownTiles) { ' Switched off: the bar is picking for you.' } else { '' }) })
    }
}
function Toggle-Pin([string]$k) {
    if (-not $k) { return }
    $now = @(@($Cfg.tiles) | Where-Object { $_ })
    if ($now -contains $k) {
        $Cfg.tiles = @($now | Where-Object { $_ -ne $k })
        Say "$(Tile-Label $k) is off the small bar."
    } elseif ($now.Count -ge 5) {
        Say 'Five of your own tiles is the most. Take one off first (press its pin again).'; return
    } else {
        $Cfg.tiles = @($now + $k)
        $was = [bool]$Cfg.ownTiles; $Cfg.ownTiles = $true
        Say "$(Tile-Label $k) is on the small bar$(if (-not $was) { '. The bar now shows your own tiles (Settings can switch back)' })."
    }
    Save-Cfg; Paint-Values; Paint-Mini; Paint-Own
}
function Mini-Wheel($sender, $e) {
    $e.Handled = $true
    $t = Tile-Of ([int]$sender.Tag); if (-not $t -or $t.vol -lt 0) { return }
    # (0.3.3, TeK: no wheel on the Main volume and Mic tiles) the bar sits over the game, so a stray scroll must never
    # change a whole device's volume. Device tiles (main volume, mic, any pinned device) ignore the wheel; app tiles keep it.
    if ([string]$t.key -like 'd|*') { return }
    # 2% a notch, 5% when the wheel is spun fast
    $now = Get-Date
    $fast = (($now - $script:WheelAt).TotalMilliseconds -lt 70)
    $script:WheelAt = $now
    $pc = [Math]::Max(0, [Math]::Min(100, $t.vol + [Math]::Sign($e.Delta) * $(if ($fast) { 5 } else { 2 })))
    if ($pc -ne $t.vol) { Row-Set $t.key $pc }
}
# the color bar on a tile is a slider: press on it and drag
function Mini-Slide($sender, $e) {
    $i = [int]$sender.Tag
    $t = Tile-Of $i; if (-not $t -or $t.vol -lt 0) { return }
    $tr = $script:MiniUI[$i].track
    $w = [double]$tr.ActualWidth; if ($w -lt 10) { return }
    $pc = [int][Math]::Round(100 * [Math]::Max(0.0, [Math]::Min(1.0, $e.GetPosition($tr).X / $w)))
    if ($pc -ne $t.vol) { Row-Set $t.key $pc }
}
function Mini-Mute([int]$i) { $t = Tile-Of $i; if ($t) { Row-Mute $t.key } }
# the link button on the small bar: only there while NerdyTeK Music is running
function Paint-LinkBtn {
    if (-not $script:MiniLink) { return }
    $want = $(if (Music-Alive) { 'Visible' } else { 'Collapsed' })
    if ([string]$script:MiniLink.Visibility -ne $want) { $script:MiniLink.Visibility = $want }
    $on = [bool]$Cfg.link
    $script:MiniLink.Opacity = $(if ($on) { 1.0 } else { 0.45 })
    $script:MiniLink.ToolTip = $(if ($on) { 'Linked: this bar sits under the NerdyTeK Music bar and moves with it. Click to unlink (or just drag this bar away).' } else { 'Not linked: this bar stays where you put it. Click to link it under the NerdyTeK Music bar.' })
}
function Set-Link([bool]$on) {
    $Cfg.link = $on; Save-Cfg
    if (-not $on) { $script:Linked = $false; if ($script:Mini) { $Cfg.miniX = [int]$script:Mini.Left; $Cfg.miniY = [int]$script:Mini.Top; Save-Cfg } }
    if ($script:LinkSwitch) { try { $script:LinkSwitch.IsChecked = $on } catch { } }
    $script:LinkAt = [datetime]::MinValue
    Paint-LinkBtn
}
function Make-Mini {
    if ($script:Mini) { return }
    $o = New-Object Windows.Window
    $o.Title = 'NerdyTeK Audio mini'
    $o.WindowStyle = 'None'; $o.AllowsTransparency = $true; $o.Background = [Windows.Media.Brushes]::Transparent
    $o.Topmost = $true; $o.ShowInTaskbar = $false; $o.ShowActivated = $false
    $o.SizeToContent = 'WidthAndHeight'; $o.ResizeMode = 'NoResize'; $o.FontFamily = $Win.FontFamily
    $o.Resources = $Win.Resources          # the same look as the full window, and it follows look changes
    $card = New-Object Windows.Controls.Border; $card.CornerRadius = New-Object Windows.CornerRadius 18; $card.Padding = Th 12 8 10 8
    $card.BorderThickness = Th 1 1 1 1
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'
    $grip = New-Object Windows.Controls.TextBlock; $grip.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $grip.Text = [string][char]0xE700
    $grip.FontSize = 12; $grip.Margin = Th 0 0 10 0; $grip.VerticalAlignment = 'Center'; $grip.Cursor = [Windows.Input.Cursors]::SizeAll
    $grip.ToolTip = 'Drag to move. (While it is linked with NerdyTeK Music, dragging it away unlinks it. The link button links it again.)'
    $null = $row.Children.Add($grip)
    $script:MiniUI = @()
    for ($i = 0; $i -lt $TileMax; $i++) {
        $tile = New-Object Windows.Controls.StackPanel; $tile.Width = 92
        $cell = New-Object Windows.Controls.Border; $cell.CornerRadius = New-Object Windows.CornerRadius 14; $cell.Padding = Th 10 7 10 7; $cell.Margin = Th 0 0 8 0
        $cell.Child = $tile
        $cell.Tag = $i; $cell.Cursor = [Windows.Input.Cursors]::Hand; $cell.Visibility = 'Collapsed'
        $name = New-Object Windows.Controls.TextBlock; $name.FontSize = 12; $name.FontWeight = [Windows.FontWeights]::SemiBold; $name.TextTrimming = 'CharacterEllipsis'
        $track = New-Object Windows.Controls.Border; $track.Height = 8; $track.CornerRadius = New-Object Windows.CornerRadius 4; $track.VerticalAlignment = 'Center'
        $fill = New-Object Windows.Controls.Border; $fill.Height = 8; $fill.CornerRadius = New-Object Windows.CornerRadius 4; $fill.HorizontalAlignment = 'Left'; $fill.Width = 0
        $track.Child = $fill
        # a taller see-through strip around the thin bar, so it is easy to grab
        $grab = New-Object Windows.Controls.Border; $grab.Background = [Windows.Media.Brushes]::Transparent; $grab.Height = 18; $grab.Margin = Th 0 1 0 0
        $grab.Child = $track; $grab.Tag = $i; $grab.Cursor = [Windows.Input.Cursors]::SizeWE
        $grab.ToolTip = 'Drag to set the volume. (On an app tile, scrolling works too.)'
        $grab.Add_MouseLeftButtonDown({ param($s, $e) $null = $s.CaptureMouse(); Mini-Slide $s $e; $e.Handled = $true })
        $grab.Add_MouseMove({ param($s, $e) if ($s.IsMouseCaptured) { Mini-Slide $s $e } })
        $grab.Add_MouseLeftButtonUp({ param($s, $e) if ($s.IsMouseCaptured) { $s.ReleaseMouseCapture() }; $e.Handled = $true })
        $pct = New-Object Windows.Controls.TextBlock; $pct.FontSize = 11; $pct.VerticalAlignment = 'Center'
        # a small mute button on every tile, next to the percent
        $mb = New-Object Windows.Controls.Border; $mb.Width = 24; $mb.Height = 16; $mb.CornerRadius = New-Object Windows.CornerRadius 8; $mb.Tag = $i
        $mb.Cursor = [Windows.Input.Cursors]::Hand; $mb.VerticalAlignment = 'Center'
        $mi = New-Object Windows.Controls.TextBlock; $mi.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $mi.FontSize = 10
        $mi.HorizontalAlignment = 'Center'; $mi.VerticalAlignment = 'Center'; $mi.IsHitTestVisible = $false
        $mb.Child = $mi
        $mb.Add_MouseLeftButtonDown({ param($s, $e) $e.Handled = $true })
        $mb.Add_MouseLeftButtonUp({ param($s, $e) Mini-Mute ([int]$s.Tag); $e.Handled = $true })
        $foot = New-Object Windows.Controls.DockPanel; $foot.LastChildFill = $true
        [Windows.Controls.DockPanel]::SetDock($mb, 'Right'); $null = $foot.Children.Add($mb); $null = $foot.Children.Add($pct)
        $null = $tile.Children.Add($name); $null = $tile.Children.Add($grab); $null = $tile.Children.Add($foot)
        $cell.Add_MouseWheel({ param($s, $e) Mini-Wheel $s $e })
        $cell.Add_MouseLeftButtonDown({ param($s, $e) $e.Handled = $true })    # a click on a tile mutes it; it does not drag the bar
        $cell.Add_MouseLeftButtonUp({ param($s, $e) Mini-Mute ([int]$s.Tag); $e.Handled = $true })
        $null = $row.Children.Add($cell)
        $script:MiniUI += @{ name = $name; track = $track; fill = $fill; pct = $pct; tile = $tile; cell = $cell; mute = $mb; muteIcon = $mi }
    }
    $lk = New-Object Windows.Controls.Button; $lk.Style = $Win.Resources['Btn']; $lk.Padding = Th 0 0 0 0; $lk.Width = 30; $lk.Height = 30; $lk.FontWeight = [Windows.FontWeights]::Normal; $lk.Margin = Th 0 0 6 0; $lk.Focusable = $false
    $lk.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $lk.Content = [string][char]0xE71B; $lk.Visibility = 'Collapsed'
    $lk.Add_Click({ Set-Link (-not [bool]$Cfg.link) })
    $null = $row.Children.Add($lk); $script:MiniLink = $lk
    $big = New-Object Windows.Controls.Button; $big.Style = $Win.Resources['Btn']; $big.Padding = Th 0 0 0 0; $big.Width = 30; $big.Height = 30; $big.FontWeight = [Windows.FontWeights]::Normal; $big.Margin = Th 0 0 4 0; $big.Focusable = $false
    $big.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $big.Content = [string][char]0xE740
    $big.ToolTip = 'More: open the full window'; $big.Add_Click({ Show-Main })
    $null = $row.Children.Add($big)
    $x = New-Object Windows.Controls.Button; $x.Style = $Win.Resources['Btn']; $x.Padding = Th 0 0 0 0; $x.Width = 30; $x.Height = 30; $x.FontWeight = [Windows.FontWeights]::Normal; $x.Focusable = $false
    $x.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $x.Content = [string][char]0xE711
    $x.ToolTip = 'Close. If the full window is open this only hides the small bar; if not, it closes NerdyTeK Audio. Your sound stays as it is.'; $x.Add_Click({ if ($Win.IsVisible) { Hide-Mini } else { Quit-App } })
    $null = $row.Children.Add($x)
    $card.Child = $row; $o.Content = $card
    # drag it from anywhere that is not a button or a tile; it remembers where
    $card.Add_MouseLeftButtonDown({ param($s, $e)
        if ($e.ClickCount -ge 2) { Show-Main; $e.Handled = $true; return }       # double-click the bar: open the big window
        if ($e.OriginalSource -is [Windows.Controls.TextBlock] -or $e.OriginalSource -is [Windows.Controls.Border]) {
            if ($script:Linked) { Set-Link $false; Say 'Unlinked from NerdyTeK Music. The link button on the small bar links it again.' }
            try { $script:Mini.DragMove() } catch { }
        } })
    # (while it is linked under the Music bar its place is not yours, so it is not remembered)
    $o.Add_LocationChanged({ if ($script:Mini -and -not $script:LinkMoving -and -not $script:Linked) { $Cfg.miniX = [int]$script:Mini.Left; $Cfg.miniY = [int]$script:Mini.Top } })
    $o.Add_SourceInitialized({ param($s, $e) try { [NtAuWin]::NoActivate((New-Object Windows.Interop.WindowInteropHelper $s).Handle) } catch { } })
    $o.Add_ContentRendered({ param($s, $e)
        $wa = [Windows.SystemParameters]::WorkArea
        # a screen to the left of or above the main one has negative places, so only -1,-1 means "never placed"
        $vx = [Windows.SystemParameters]::VirtualScreenLeft; $vy = [Windows.SystemParameters]::VirtualScreenTop
        $vr = $vx + [Windows.SystemParameters]::VirtualScreenWidth; $vb = $vy + [Windows.SystemParameters]::VirtualScreenHeight
        $mx = [int]$Cfg.miniX; $my = [int]$Cfg.miniY
        if (-not ($mx -eq -1 -and $my -eq -1) -and $mx -ge $vx - 40 -and $mx -lt $vr - 60 -and $my -ge $vy - 10 -and $my -lt $vb - 30) { $s.Left = $mx; $s.Top = $my }
        else { $s.Left = $wa.Left + ($wa.Width - $s.ActualWidth) / 2; $s.Top = $wa.Bottom - $s.ActualHeight - 12 }
    })
    # like the NerdyTeK Music bar: see-through until the mouse is on it
    $o.Add_MouseEnter({ if ($script:Mini) { $script:Mini.Opacity = 1.0 } })
    $o.Add_MouseLeave({ Fade-Mini })
    $script:Mini = $o
    $script:MiniCard = $card; $script:MiniGrip = $grip
}
# How see-through the small bar is while the mouse is away. Uses the Music bar's own setting when Music is installed, so the two match.
function Mini-IdleOpacity {
    if (-not $Cfg.miniFade) { return 1.0 }
    $v = 0.6
    try {
        if (Test-Path $MusicCfgPath) {
            $m = Get-Content -Path $MusicCfgPath -Raw | ConvertFrom-Json
            if ($null -ne $m.idleOpacity) { $v = [double]$m.idleOpacity }
        }
    } catch { }
    if ($v -lt 0.3) { $v = 0.3 }; if ($v -gt 1.0) { $v = 1.0 }
    return $v
}
function Fade-Mini {
    if (-not $script:Mini) { return }
    try { $script:Mini.Opacity = $(if ($script:Mini.IsMouseOver) { 1.0 } else { Mini-IdleOpacity }) } catch { }
}
function Show-Mini {
    try { Make-Mini; $Cfg.mini = $true; Save-Cfg; Paint-Mini; $script:Mini.Show(); Fade-Mini; $script:ReadAt = [DateTime]::MinValue } catch { Log "small bar: $_" }
}
function Hide-Mini { $Cfg.mini = $false; Save-Cfg; if ($script:Mini) { $script:Mini.Hide() } }
function Toggle-Mini { if ($script:Mini -and $script:Mini.IsVisible) { Hide-Mini } else { Show-Mini } }
function Paint-Mini {
    if (-not $script:Mini -or $script:MiniUI.Count -lt $TileMax) { return }
    $t = Theme-Of
    $script:MiniCard.Background = Brush ('#F0' + $t.bg.TrimStart('#'))
    $script:MiniCard.BorderBrush = Brush $(if ($Cfg.reactMute -and (Mic-Muted)) { '#FF453A' } elseif ($t.glass) { Mix-Hex $t.card $t.text 0.16 } else { $t.accent })
    $script:MiniGrip.Foreground = Brush $t.dim
    for ($i = 0; $i -lt $TileMax; $i++) {
        $u = $script:MiniUI[$i]; $f = Tile-Of $i
        if (-not $f) { if ([string]$u.cell.Visibility -ne 'Collapsed') { $u.cell.Visibility = 'Collapsed' }; continue }
        if ([string]$u.cell.Visibility -ne 'Visible') { $u.cell.Visibility = 'Visible' }
        $u.name.Text = $f.name
        $u.name.Foreground = Brush $(if ($f.muted) { '#FF6961' } elseif ($f.playing) { $t.text } else { $t.dim })
        $p = [Math]::Max(0, $f.vol)
        $u.pct.Text = $(if ($f.vol -lt 0) { '' } else { "$p%" }); $u.pct.Foreground = Brush $t.dim
        $u.muteIcon.Text = [string][char]$(if ($f.mic) { if ($f.muted) { 0xEC54 } else { 0xE720 } } else { if ($f.muted) { 0xE74F } else { 0xE767 } })
        $u.muteIcon.Foreground = Brush $(if ($f.muted) { '#FFFFFF' } else { $t.dim })
        $u.mute.Background = Brush $(if ($f.muted) { '#FF453A' } else { '#1E' + $t.text.TrimStart('#') })
        $u.mute.ToolTip = $(if ($f.muted) { "$($f.full) is muted. Click to unmute." } else { "Click to mute $($f.full)." })
        $u.cell.ToolTip = $(if ([string]$f.key -like 'd|*') { "$($f.full): drag the color bar to change its volume. A click on the tile mutes it." } else { "$($f.full): drag the color bar or scroll to change its volume. A click on the tile mutes it." })
        $u.track.Background = Brush (Mix-Hex $t.card $t.text 0.16)
        $u.cell.Background = Brush ('#12' + $t.text.TrimStart('#'))
        try { $u.fill.Background = Brush $f.colour } catch { $u.fill.Background = Brush $t.accent }
        $u.fill.Width = 92 * $p / 100.0
        $u.fill.Opacity = $(if ($f.muted) { 0.35 } else { 1.0 })
    }
}

# --- top bar and page switching ------------------------------------------------------------------------------
function Paint-Header {
    $o = $script:S.out; $m = $script:S.mic
    $hint = 'No default speakers'
    if (-not $script:SoundOk) { $hint = 'Could not reach Windows sound on this PC (see the log).' }
    elseif ($o) {
        $hint = Short-Device ([string]$o.Name)
        if ([int]$o.Volume -ge 0) { $hint += $(if ($o.Muted) { ': muted' } else { ': ' + [int]$o.Volume + '%' }) }
    }
    $el.ModeHint.Text = $hint
    $mm = Mic-Muted
    $el.MicQuick.Content = $(if (-not $m) { 'No mic' } elseif ($mm) { 'Mic muted' } else { 'Mic on' })
    $el.MicQuick.IsEnabled = [bool]$m
    if ($mm) { $el.MicQuick.Background = Brush '#FF453A'; $el.MicQuick.Foreground = Brush '#FFFFFF' } else { $el.MicQuick.ClearValue($CtlBG); $el.MicQuick.ClearValue($CtlFG) }
}
function Paint-All { Paint-Header; Paint-Values; Paint-Mini; Paint-TilePicker; Paint-Own }
function Show-Page([string]$p) {
    foreach ($x in $Pages) { $el["Pg$x"].Visibility = $(if ($x -eq $p) { 'Visible' } else { 'Collapsed' }) }
    $Cfg.page = $p
}
foreach ($p in $Pages) {
    $el["Nav$p"].Add_Checked({ param($s, $e) Show-Page ([string]$s.Content); Save-Cfg })
}
$el.MicQuick.Add_Click({ Toggle-Mic })
# "Small" means: go small. Show the little bar and put this big window away.
$el.MiniBtn.Add_Click({ Show-Mini; Keep-WinPlace; Save-Cfg; $Win.Hide() })
$el.HelpBtn.Add_Click({ Open-Help })
# the big window has no taskbar button of its own (the TeK button there opens and closes it), so "minimize" puts it away
$el.MinBtn.Add_Click({ Keep-WinPlace; Save-Cfg; if (-not ($script:Mini -and $script:Mini.IsVisible)) { Show-Mini }; $Win.Hide() })
$el.MaxBtn.Add_Click({ $Win.WindowState = $(if ($Win.WindowState -eq 'Maximized') { 'Normal' } else { 'Maximized' }) })
$el.CloseBtn.Add_Click({ $Win.Close() })
$Win.Add_StateChanged({
    $max = ($Win.WindowState -eq 'Maximized')
    $el.Root.Margin = $(if ($max) { Th 7 7 7 7 } else { Th 0 0 0 0 })
    $el.MaxBtn.Content = $(if ($max) { [string][char]0xE923 } else { [string][char]0xE922 })
})
$Win.Add_Closing({ param($s, $e)
    Keep-WinPlace; Save-Cfg
    if ($script:Quitting) { return }
    # while the small bar is showing, the X only puts the full window away
    if ($script:Mini -and $script:Mini.IsVisible) { $e.Cancel = $true; $Win.Hide(); return }
    if ($Cfg.closeToTray -and $Cfg.tray) { $e.Cancel = $true; $Win.Hide(); Say 'Still running by the clock.' }
})

# (perf) the big window comes up above the small bars while you use it, so a bar can never sit over its X or
# its buttons. When you click away it goes back to how Settings has it (on top or not).
$Win.Add_Activated({ try { $Win.Topmost = $true } catch { } })
$Win.Add_Deactivated({ try { $Win.Topmost = [bool]$Cfg.onTop } catch { } })

# (perf) the app needs about 70-100 MB to run, but .NET keeps every bit of memory it has ever touched until it is
# asked to tidy up, so it used to sit at 280-400 MB. 20 s after it starts, and then every 2 minutes when it has
# grown past 150 MB again: tidy up and hand back what is not in use. Never while a mouse button is down.
$script:MemAt = (Get-Date).AddSeconds(20); $script:MemFirst = $true
function Free-Memory {
    if ((Get-Date) -lt $script:MemAt) { return }
    $script:MemAt = (Get-Date).AddMinutes(2)
    if ([Windows.Input.Mouse]::LeftButton -eq 'Pressed') { $script:MemAt = (Get-Date).AddSeconds(10); return }
    try {
        if (-not $script:MemFirst -and [Diagnostics.Process]::GetCurrentProcess().WorkingSet64 -lt 150MB) { return }
        $script:MemFirst = $false
        [Runtime.GCSettings]::LargeObjectHeapCompactionMode = 'CompactOnce'
        [GC]::Collect()
        [NtAuWin]::Trim()
    } catch { }
}

# --- timer -------------------------------------------------------------------------------------------------
$Tick = New-Object Windows.Threading.DispatcherTimer
$Tick.Interval = [TimeSpan]::FromMilliseconds(80)
$Tick.Add_Tick({
    try {
        if ($ShowSignal.WaitOne(0)) { Show-Main }      # started a second time: come forward
        try { Flow-Tick } catch { }
        try { Sync-Sound } catch { Log-Once "sound: $_" }
        try { Sync-Levels } catch { Log-Once "levels: $_" }
        try { Sync-Link } catch { }
        try { Keep-MiniOnTop } catch { }
        Free-Memory
        if (((Get-Date) - $script:MusicAt).TotalSeconds -ge 3) { $script:MusicAt = Get-Date; try { Sync-MusicLook } catch { Log-Once "music look: $_" } }
    } catch { Log-Once "tick: $_" }
})

# the fast link timer: only does real work while the Music bar is moving (Sync-Link returns at once otherwise)
$script:LinkHotUntil = [DateTime]::MinValue
$LinkTick = New-Object Windows.Threading.DispatcherTimer
$LinkTick.Interval = [TimeSpan]::FromMilliseconds(16)
$LinkTick.Add_Tick({ try { Sync-Link } catch { } })

# --- go ----------------------------------------------------------------------------------------------------
try {
    Apply-Theme
    foreach ($b in $Pages) { Log "build $b"; & "Build-$b" }
    Make-Tray
    if ($script:SoundOk) {
        try { Read-Sound; $null = Update-Slots; $script:Opening = Take-Snapshot; Log "windows sound: $(@($script:S.outs).Count) playback, $(@($script:S.ins).Count) recording, $(@($script:S.apps).Count) apps" }
        catch { Log "first read of Windows sound failed: $($_.Exception.Message)" }
    }
    Paint-Rows; Paint-All
    $Win.Topmost = [bool]$Cfg.onTop
    $start = $(if ($Pages -contains [string]$Cfg.page) { [string]$Cfg.page } else { 'Mixer' })
    $el["Nav$start"].IsChecked = $true; Show-Page $start
    Say $(if ($script:SoundOk) { 'Ready. Nothing changes until you move a slider or press a button.' } else { 'Could not reach Windows sound on this PC. The reason is in the log (Settings, Open the log).' })
    $Tick.Start(); $LinkTick.Start()
    $app = New-Object Windows.Application
    $app.ShutdownMode = 'OnExplicitShutdown'
    # a mistake in one button must never close the app: log it and carry on
    $app.Add_DispatcherUnhandledException({ param($s, $e) Log "error: $($e.Exception.Message)"; Say "Something went wrong there (it's in the log). Your sound is fine."; $e.Handled = $true })
    $Win.Add_Closed({ $Tick.Stop(); $app.Shutdown() })
    Use-WinPlace
    $Win.ShowInTaskbar = $false
    Make-TaskButton
    # small first: the little bar opens, the full window is one click away (Settings can turn this off)
    if ($Cfg.startSmall -or $Cfg.mini) { Show-Mini }
    if (-not $Cfg.startSmall -or -not ($script:Mini -and $script:Mini.IsVisible)) { $Win.Show() }
    Log 'shown'
    $app.Run() | Out-Null
} catch {
    Log "crashed: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    [Windows.MessageBox]::Show("NerdyTeK Audio hit a problem and closed:`n`n$($_.Exception.Message)`n`nYour sound is not affected. The details are in $LogPath", 'NerdyTeK Audio') | Out-Null
} finally {
    try { $Tick.Stop(); $LinkTick.Stop() } catch { }
    try { if ($script:Mini) { $script:Mini.Close() } } catch { }
    try { if ($script:TaskWin) { $script:TaskWin.Close() } } catch { }
    try { if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() } } catch { }
    try { $Mutex.ReleaseMutex() } catch { }
    Log 'closed'
}
