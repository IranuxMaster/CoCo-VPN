// A harmless stand-in for an installed AmneziaVPN and for an older CoCo VPN build (windows-beside-amnezia.ps1).
// What it does depends on the name it is copied to:
//   maintenancetool.exe  leaves a mark that it ran, then acts like the uninstaller of its folder: runs post_uninstall.cmd
//                        and removes the folder. Without that script it only leaves the mark.
//   any other name       holds the pipes named on its command line until it is stopped, as a service (first argument
//                        "service") or as a plain process.
// Built with the C# compiler that is part of Windows, so C# 5 only.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Threading;

class StandIn : ServiceBase
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateNamedPipeW(string name, uint openMode, uint pipeMode, uint maxInstances, uint outSize,
                                          uint inSize, uint timeout, IntPtr security);

    static int Main(string[] args)
    {
        string exe = Assembly.GetExecutingAssembly().Location;
        if (Path.GetFileNameWithoutExtension(exe) == "maintenancetool")
        {
            return Uninstall(Path.GetDirectoryName(exe));
        }
        bool isService = args.Length > 0 && args[0] == "service";
        for (int i = isService ? 1 : 0; i < args.Length; i++)
        {
            // Duplex, one instance only: a second program can neither create this pipe nor share it.
            if (CreateNamedPipeW(@"\\.\pipe\" + args[i], 3, 0, 1, 512, 512, 0, IntPtr.Zero) == new IntPtr(-1))
            {
                return 2;
            }
        }
        if (isService)
        {
            ServiceBase.Run(new StandIn());
        }
        else
        {
            Thread.Sleep(Timeout.Infinite);
        }
        return 0;
    }

    static int Uninstall(string folder)
    {
        string marks = Path.Combine(Environment.GetEnvironmentVariable("ProgramData"), "coco-smoke");
        Directory.CreateDirectory(marks);
        File.WriteAllText(Path.Combine(marks, "uninstalled " + Path.GetFileName(folder) + ".txt"), DateTime.Now.ToString("s"));

        string script = Path.Combine(folder, "post_uninstall.cmd");
        if (!File.Exists(script))
        {
            return 0;
        }
        File.Copy(script, Path.Combine(marks, "script that ran.txt"), true);
        Start("/c \"" + script + "\"").WaitForExit();
        Start("/c ping -n 3 127.0.0.1 >nul & rmdir /S /Q \"" + folder + "\"");
        return 0;
    }

    static Process Start(string arguments)
    {
        ProcessStartInfo info = new ProcessStartInfo("cmd.exe", arguments);
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.WorkingDirectory = Path.GetTempPath();
        return Process.Start(info);
    }
}
