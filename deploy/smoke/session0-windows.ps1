# Runs as SYSTEM in session 0, where the background service is: windows of another session cannot be seen or messaged.
# Lists the service's windows, or sends its "Power Monitor" window what Windows sends after sleep.
param([string]$Action, [int]$ServicePid, [string]$Out)
$ErrorActionPreference = 'Stop'
$lines = @()
try {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class Session0 {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("wlanapi.dll")] static extern uint WlanOpenHandle(uint v, IntPtr r, out uint n, out IntPtr h);
    [DllImport("wlanapi.dll")] static extern uint WlanRegisterNotification(IntPtr h, uint src, bool ignore, IntPtr cb, IntPtr ctx, IntPtr r, out uint prev);
    public static string Wlan() {
        uint n; IntPtr h; uint prev;
        uint open = WlanOpenHandle(2, IntPtr.Zero, out n, out h);
        return "WlanOpenHandle " + open + (open == 0 ? ", WlanRegisterNotification " + WlanRegisterNotification(h, 0, true, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out prev) : "");
    }
    public static List<KeyValuePair<IntPtr, string>> Windows(uint wanted) {
        var found = new List<KeyValuePair<IntPtr, string>>();
        EnumWindows((h, l) => {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid == wanted) {
                var c = new StringBuilder(256); var t = new StringBuilder(256);
                GetClassNameW(h, c, 256); GetWindowTextW(h, t, 256);
                found.Add(new KeyValuePair<IntPtr, string>(h, c + " | " + t));
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
    $windows = [Session0]::Windows($ServicePid)
    if ($Action -eq 'list') {
        $lines += "session $((Get-Process -Id $PID).SessionId), service session $((Get-Process -Id $ServicePid).SessionId)"
        $lines += [Session0]::Wlan()
        $lines += "windows of the service: $($windows.Count)"
        $lines += $windows | ForEach-Object { "  $($_.Value)" }
    } else {
        $power = @($windows | Where-Object { $_.Value -eq 'PowerMonitorClass | Power Monitor' })
        # WM_POWERBROADCAST, PBT_APMRESUMESUSPEND
        $lines += if ($power.Count -eq 1) { "sent: $([Session0]::PostMessageW($power[0].Key, 0x218, [IntPtr]7, [IntPtr]::Zero))" } else { 'no Power Monitor window' }
    }
} catch { $lines += "error: $($_.Exception.Message)" }
Set-Content -LiteralPath "$Out.tmp" -Value $lines
Move-Item -LiteralPath "$Out.tmp" -Destination $Out -Force
