# Used by windows-wake.ps1. Runs as SYSTEM in session 0, where the background service is: windows of another session can
# neither be seen nor messaged. Writes to $Out how many "Power Monitor" windows the service has, and with -Resume sends it
# the message that follows a sleep.
param([Parameter(Mandatory)] [int]$ServicePid, [Parameter(Mandatory)] [string]$Out, [switch]$Resume)
$ErrorActionPreference = 'Stop'
try {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class PowerWindows {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr w, IntPtr l);
    public static List<IntPtr> Of(uint wanted) {
        var found = new List<IntPtr>();
        for (IntPtr h = IntPtr.Zero; (h = FindWindowExW(IntPtr.Zero, h, "PowerMonitorClass", "Power Monitor")) != IntPtr.Zero; ) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid == wanted) { found.Add(h); }
        }
        return found;
    }
}
'@
    $windows = [PowerWindows]::Of($ServicePid)
    $result = "windows: $($windows.Count)"
    # WM_POWERBROADCAST with PBT_APMRESUMEAUTOMATIC
    # Twice, because the notice can come both directly and as a broadcast. The app must reconnect once.
    if ($Resume -and $windows.Count -gt 0) {
        $sent = 1..2 | ForEach-Object { [PowerWindows]::PostMessageW($windows[0], 0x218, [IntPtr]18, [IntPtr]::Zero) }
        $result += ", sent: $($sent -join ' ')"
    }
} catch { $result = "error: $($_.Exception.Message)" }
Set-Content -LiteralPath "$Out.tmp" -Value $result
Move-Item -LiteralPath "$Out.tmp" -Destination $Out -Force
