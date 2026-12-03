# Run only on a clean Windows desktop. Launches the actual release executable.
param(
    [string] $Executable = (Join-Path $PSScriptRoot '..\target\release\BTM.exe'),
    [ValidateRange(1, 120)] [int] $DwellSeconds = 10
)
$ErrorActionPreference = 'Stop'
$Executable = (Resolve-Path -LiteralPath $Executable).Path

Add-Type @'
using System;
using System.Runtime.InteropServices;

public static class BtmCaptionProbe {
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    struct TitleBar {
        public uint Size;
        public Rect Bounds;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 6)]
        public uint[] State;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern bool IsZoomed(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hwnd, int command);
    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern bool InvalidateRect(IntPtr hwnd, IntPtr rect, bool erase);
    [DllImport("user32.dll")]
    static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")]
    static extern bool GetTitleBarInfo(IntPtr hwnd, ref TitleBar title);
    [DllImport("user32.dll")]
    static extern bool ClientToScreen(IntPtr hwnd, ref Point point);
    [DllImport("user32.dll")]
    static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam,
        uint flags, uint milliseconds, out IntPtr result);

    public static void AssertNativeControls(IntPtr hwnd) {
        var previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); // Per-monitor v2
        if (previous == IntPtr.Zero)
            throw new InvalidOperationException("Could not select per-monitor DPI awareness.");
        try { AssertNativeControlsCore(hwnd); }
        finally { SetThreadDpiAwarenessContext(previous); }
    }

    static void AssertNativeControlsCore(IntPtr hwnd) {
        var title = new TitleBar { Size = (uint)Marshal.SizeOf(typeof(TitleBar)), State = new uint[6] };
        if (!GetTitleBarInfo(hwnd, ref title))
            throw new InvalidOperationException("Could not read the native title bar.");
        if (((title.State[2] | title.State[3] | title.State[5]) & 0x18001) != 0)
            throw new InvalidOperationException("Windows reports a caption button hidden, off-screen or disabled.");

        var origin = new Point();
        if (!ClientToScreen(hwnd, ref origin))
            throw new InvalidOperationException("Could not locate the BTM client area.");
        var r = title.Bounds;
        if (r.Bottom > origin.Y || r.Bottom <= r.Top || r.Right <= r.Left)
            throw new InvalidOperationException("The native caption overlaps BTM's client paint area.");

        // Find close, maximize/restore and minimize within the trailing part of the title bar.
        var y = r.Top + (r.Bottom - r.Top) / 2;
        bool close = false, maximize = false, minimize = false;
        for (int x = r.Right - 2; x >= Math.Max(r.Left, r.Right - (r.Bottom - r.Top) * 5); x -= 3) {
            int pos = ((y & 0xffff) << 16) | (x & 0xffff);
            IntPtr hit;
            if (SendMessageTimeout(hwnd, 0x0084, IntPtr.Zero, new IntPtr(pos), 2, 1500, out hit) == IntPtr.Zero)
                throw new InvalidOperationException("BTM did not answer WM_NCHITTEST.");
            close |= hit.ToInt64() == 20; // HTCLOSE
            maximize |= hit.ToInt64() == 9; // HTMAXBUTTON
            minimize |= hit.ToInt64() == 8; // HTMINBUTTON
            if (close && maximize && minimize) return;
        }
        throw new InvalidOperationException(
            String.Format("Caption hit targets: close={0}, maximize={1}, minimize={2}.", close, maximize, minimize));
    }
}
'@

function Wait-Until([scriptblock] $Condition, [string] $Failure) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 50
    } while ($clock.Elapsed.TotalSeconds -lt 15)
    throw $Failure
}

function Send-SystemCommand([IntPtr] $Window, [int] $Command) {
    if (-not [BtmCaptionProbe]::PostMessage($Window, 0x0112, [IntPtr] $Command, [IntPtr]::Zero)) {
        throw ('Could not send caption command {0:X}.' -f $Command)
    }
}

$class = 'BetterTaskManager.Window'
if ([BtmCaptionProbe]::FindWindow($class, 'Better Task Manager') -ne [IntPtr]::Zero) {
    throw 'Close the existing Better Task Manager before running this test.'
}
$process = Start-Process -FilePath $Executable -PassThru
try {
    Wait-Until {
        $window = [BtmCaptionProbe]::FindWindow($class, 'Better Task Manager')
        [uint32] $owner = 0
        [void] [BtmCaptionProbe]::GetWindowThreadProcessId($window, [ref] $owner)
        ($owner -eq $process.Id) -and [BtmCaptionProbe]::IsWindowVisible($window)
    } 'The test executable did not show its main window.'
    $window = [BtmCaptionProbe]::FindWindow($class, 'Better Task Manager')
    $startedMaximized = [BtmCaptionProbe]::IsZoomed($window)
    [void] [BtmCaptionProbe]::ShowWindowAsync($window, 9) # SW_RESTORE
    Wait-Until { -not [BtmCaptionProbe]::IsIconic($window) -and -not [BtmCaptionProbe]::IsZoomed($window) } 'Restore timed out.'
    [BtmCaptionProbe]::AssertNativeControls($window)
    Send-SystemCommand $window 0xF030 # SC_MAXIMIZE
    Wait-Until { [BtmCaptionProbe]::IsZoomed($window) } 'Maximize timed out.'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        [void] [BtmCaptionProbe]::InvalidateRect($window, [IntPtr]::Zero, $false)
        [BtmCaptionProbe]::AssertNativeControls($window)
        Start-Sleep -Milliseconds 500
    } while ($clock.Elapsed.TotalSeconds -lt $DwellSeconds)
    Send-SystemCommand $window 0xF020 # SC_MINIMIZE
    Wait-Until { [BtmCaptionProbe]::IsIconic($window) } 'Minimize timed out.'
    Send-SystemCommand $window 0xF120 # SC_RESTORE
    Wait-Until { -not [BtmCaptionProbe]::IsIconic($window) } 'Restore from minimize timed out.'
    [BtmCaptionProbe]::AssertNativeControls($window)
    if (-not $startedMaximized -and [BtmCaptionProbe]::IsZoomed($window)) {
        Send-SystemCommand $window 0xF120
        Wait-Until { -not [BtmCaptionProbe]::IsZoomed($window) } 'Final restore timed out.'
    }
    Send-SystemCommand $window 0xF060 # SC_CLOSE
    if (-not $process.WaitForExit(10000) -or $process.ExitCode -ne 0) {
        throw 'The caption close command did not exit BTM successfully.'
    }
    "Native controls remained available during ${DwellSeconds}s of refreshes and after minimize/restore."
}
finally {
    if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
    $process.Dispose()
}
