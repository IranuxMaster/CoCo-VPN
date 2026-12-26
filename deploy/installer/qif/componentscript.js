
function appName()
{
    return installer.value("Name")
}

function appDisplayName()
{
    return "CoCo VPN"
}

function serviceName()
{
    return (appName() + "-service")
}

function appExecutableFileName()
{
    if (runningOnWindows()) {
        return appName() + ".exe";
    } else {
        return appName();
    }
}

function runningOnWindows()
{
    return (systemInfo.kernelType === "winnt");
}

function runningOnMacOS()
{
    return (systemInfo.kernelType === "darwin");
}

function runningOnLinux()
{
    return (systemInfo.kernelType === "linux");
}

function vcRuntimeIsInstalled()
{
    return (installer.findPath("msvcp140.dll", [installer.value("RootDir")+ "\\Windows\\System32\\"]).length !== 0)
}

function Component()
{
    component.loaded.connect(this, Component.prototype.componentLoaded);
    installer.installationFinished.connect(this, Component.prototype.protectLastFiles);
    installer.installationFinished.connect(this, Component.prototype.installationFinishedPageIsShown);
    installer.finishButtonClicked.connect(this, Component.prototype.installationFinished);
}

Component.prototype.componentLoaded = function ()
{

}

Component.prototype.installationFinishedPageIsShown = function()
{
    if (installer.isInstaller() && installer.status === QInstaller.Success) {
        gui.clickButton(buttons.FinishButton);
    }
}

// CoCo: the installer writes the files of the uninstaller after all operations and moves some of them here from the folder for
// temporary files, with the rights they had there. So the files take over the rights of the folder once more. This also runs
// when CoCo is installed from the command line.
Component.prototype.protectLastFiles = function()
{
    if (!runningOnWindows() || !installer.isInstaller() || installer.status !== QInstaller.Success) {
        return;
    }
    const folder = installer.value("TargetDir").replace(/\//g, '\\');
    installer.gainAdminRights();
    const owner = installer.execute(icacls(), [folder, "/setowner", "*S-1-5-32-544", "/T", "/L", "/Q"]);
    const rights = installer.execute(icacls(), [folder + "\\*", "/reset", "/T", "/L", "/Q"]);
    installer.dropAdminRights();
    console.log("The rights of the last files are set: " + owner[1] + ", " + rights[1]);
}

function icacls()
{
    return installer.environmentVariable("SystemRoot") + "\\System32\\icacls.exe"
}

// CoCo: sets the rights of the installation folder, and of others that matter for changing or removing CoCo later
// (protect-folders.ps1, which cmake/CPack.cmake puts in here). This runs when the folder exists and before the files are
// put there: all files are unpacked before any operation of createOperations(). An error ends the installation.
Component.prototype.beginInstallation = function()
{
    component.beginInstallation();
    if (!runningOnWindows()) {
        return;
    }
    if (!installer.gainAdminRights()) {
        throw new Error("The rights of the installation folder cannot be set without administrator rights.");
    }
    const quoted = function(text) { return "'" + text.replace(/'/g, "''") + "'"; };
    const folder = installer.value("TargetDir").replace(/\//g, '\\');
    // The installer writes its log into the installation folder at the end, also when it stops here. Until the rights of the
    // folder are set, the log goes elsewhere, so that a refused folder stays as it was.
    installer.setValue("LogFileName", installer.environmentVariable("SystemRoot").replace(/\\/g, '/') + "/Logs/CoCoVPN-installation.txt");
    const fixed = [COCO_FIXED_FOLDERS];
    const command = "$bytes = [byte[]]('COCO_PROTECT_FOLDERS_HEX' -split '(..)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) }); "
            + "& ([scriptblock]::Create([Text.Encoding]::UTF8.GetString($bytes))) -Target " + quoted(folder)
            + (fixed.length > 0 ? " -Fixed " + fixed.map(quoted).join(", ") : ""); // no at sign: the installer reads it as a name
    const powershell = installer.environmentVariable("SystemRoot") + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
    const result = installer.execute(powershell, ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", command]);
    const code = result.length < 2 ? -1 : Number(result[1]);
    if (code === 2) {
        throw new Error("The folder " + folder + " is not empty and other users of this PC can change it. Choose a new or an empty folder.");
    }
    if (code !== 0) {
        throw new Error("The rights of the installation folder cannot be set (" + code + "). " + (result.length < 1 ? "" : result[0]));
    }
    installer.setValue("LogFileName", "InstallationLog.txt");
    console.log("The rights of the installation folder are set");
}

Component.prototype.createOperations = function()
{
    component.createOperations();

    if (runningOnWindows()) {

        component.addOperation("CreateShortcut", "@TargetDir@/" + appExecutableFileName(),
                               QDesktopServices.storageLocation(QDesktopServices.DesktopLocation) + "/" + appDisplayName() + ".lnk",
                               "workingDirectory=@TargetDir@", "iconPath=@TargetDir@\\" + appExecutableFileName(), "iconId=0");


        component.addElevatedOperation("CreateShortcut", "@TargetDir@/" + appExecutableFileName(),
                                       installer.value("AllUsersStartMenuProgramsPath") + "/" + appDisplayName() + ".lnk",
                                       "workingDirectory=@TargetDir@", "iconPath=@TargetDir@\\" + appExecutableFileName(), "iconId=0");

        if (!vcRuntimeIsInstalled()) {
            var vcRedistFileName = (systemInfo.currentCpuArchitecture.search("64") < 0) ? "vc_redist.x86.exe"
                                                                                       : "vc_redist.x64.exe";
            if (installer.findPath(vcRedistFileName, [installer.value("TargetDir").replace(/\//g, '\\')]).length !== 0) {
                component.addElevatedOperation("Execute", "@TargetDir@\\" + vcRedistFileName, "/install", "/quiet", "/norestart", "/log", "vc_redist.log");
            } else {
                console.log(vcRedistFileName + " is not bundled, relying on the application-local MSVC runtime");
            }
        } else {
            console.log("Microsoft Visual C++ Redistributable already installed");
        }

        let pu_path = installer.value("TargetDir").replace(/\//g, '\\') + "\\"
        // Everything in the folder takes over its rights, also what was there before.
        component.addElevatedOperation("Execute", icacls(), pu_path.slice(0, -1), "/setowner", "*S-1-5-32-544", "/T", "/L", "/Q");
        component.addElevatedOperation("Execute", icacls(), pu_path + "*", "/reset", "/T", "/L", "/Q");
        component.addElevatedOperation("Execute",
                                       ["sc", "create", serviceName(), "binpath=", "\"" + pu_path + serviceName() + ".exe\"",
                                        "start=", "auto", "depend=", "BFE/nsi"],
                                        "UNDOEXECUTE", "cmd", "/c", pu_path + "post_uninstall.cmd");
										
        // Windows starts the service again when it ends unexpectedly. Here and not after the last page, which an
        // installation from the command line does not have.
        component.addElevatedOperation("Execute", "sc", "failure", serviceName(), "reset=", "86400",
                                       "actions=", "restart/2000/restart/2000/restart/2000");

        component.addElevatedOperation("Execute", "cmd", "/c", pu_path + "post_install.cmd");
    } else if (runningOnMacOS()) {
        component.addElevatedOperation("Execute", "@TargetDir@/post_install.sh", "UNDOEXECUTE", "@TargetDir@/post_uninstall.sh");
    } else if (runningOnLinux()) {
        component.addElevatedOperation("Execute", "bash", "@TargetDir@/post_install.sh", "UNDOEXECUTE", "bash", "@TargetDir@/post_uninstall.sh");
    }
}

Component.prototype.installationFinished = function()
{
    var command = "";
    var args = [];

    if ((installer.status === QInstaller.Success) && (installer.isInstaller() || installer.isUpdater())) {

        if (!installer.gainAdminRights()) {
            console.log("Fatal error! Cannot get admin rights!")
            return
        }

        if (runningOnWindows()) {
            command = "@TargetDir@/" + appExecutableFileName()

            var status1 = installer.execute("net", ["start", serviceName()])
            console.log(("%1 started with status: %2 ").arg(serviceName()).arg(status1))

        } else if (runningOnMacOS()) {
            command = "/Applications/" + appName() + ".app/Contents/MacOS/" + appName();
        } else if (runningOnLinux()) {
	    command = "@TargetDir@/client/" + appName();
	}

        installer.dropAdminRights()

        processStatus = installer.executeDetached(command, args, installer.value("TargetDir"));
    }
}
