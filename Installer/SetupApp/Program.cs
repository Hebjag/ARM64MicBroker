using System.Diagnostics;
using System.IO.Compression;
using System.Reflection;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SetupApp;

internal static class Program
{
    private const string AppName = "Swift ARM64 Mic Broker";

    [STAThread]
    private static void Main(string[] args)
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        bool quiet = args.Any(a => string.Equals(a, "/quiet", StringComparison.OrdinalIgnoreCase)
                                || string.Equals(a, "-quiet", StringComparison.OrdinalIgnoreCase));

        if (!quiet)
        {
            var confirm = MessageBox.Show(
                $"Install {AppName} on this Windows ARM64 computer?\n\nThis will install to your user AppData folder (no admin rights required) and add Desktop & Start Menu shortcuts.",
                $"{AppName} Setup",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Question);

            if (confirm != DialogResult.Yes)
            {
                return;
            }
        }

        string installDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Programs",
            "SwiftArm64MicBroker");

        try
        {
            // Stop any running instance first
            foreach (var proc in Process.GetProcessesByName("Arm64MicBroker"))
            {
                try { proc.Kill(entireProcessTree: true); proc.WaitForExit(3000); } catch { }
            }

            if (Directory.Exists(installDir))
            {
                Directory.Delete(installDir, recursive: true);
            }
            Directory.CreateDirectory(installDir);

            // Extract embedded payload.zip
            using (Stream? zipStream = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
            {
                if (zipStream == null)
                    throw new InvalidOperationException("Embedded payload.zip not found.");

                using var archive = new ZipArchive(zipStream, ZipArchiveMode.Read);
                archive.ExtractToDirectory(installDir, overwriteFiles: true);
            }

            string exePath = Path.Combine(installDir, "Arm64MicBroker.exe");
            string icoPath = Path.Combine(installDir, "app.ico");

            // Create Desktop & Start Menu shortcuts
            string desktopDir = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            string startMenuDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                "Microsoft", "Windows", "Start Menu", "Programs");

            CreateShortcut(Path.Combine(desktopDir, $"{AppName}.lnk"), exePath, installDir, icoPath);
            CreateShortcut(Path.Combine(startMenuDir, $"{AppName}.lnk"), exePath, installDir, icoPath);

            // Create uninstaller PowerShell script
            string uninstallPs1 = Path.Combine(installDir, "uninstall.ps1");
            string uninstallContent = $@"
Get-Process -Name 'Arm64MicBroker' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400
Remove-Item -Path '{Path.Combine(desktopDir, AppName + ".lnk")}' -Force -ErrorAction SilentlyContinue
Remove-Item -Path '{Path.Combine(startMenuDir, AppName + ".lnk")}' -Force -ErrorAction SilentlyContinue
Remove-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SwiftArm64MicBroker' -Force -ErrorAction SilentlyContinue
Start-Process cmd.exe -ArgumentList '/c timeout /t 2 /nobreak >nul & rmdir /s /q ""{installDir}""' -WindowStyle Hidden
";
            File.WriteAllText(uninstallPs1, uninstallContent);

            // Register in Windows Installed Apps (HKCU)
            using (var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\SwiftArm64MicBroker"))
            {
                key.SetValue("DisplayName", AppName);
                key.SetValue("DisplayVersion", "1.0.0");
                key.SetValue("Publisher", "Custom ARM64 Build");
                key.SetValue("DisplayIcon", icoPath);
                key.SetValue("InstallLocation", installDir);
                key.SetValue("UninstallString", $"powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{uninstallPs1}\"");
                key.SetValue("NoModify", 1, RegistryValueKind.DWord);
                key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
            }

            // Launch installed app
            Process.Start(new ProcessStartInfo
            {
                FileName = exePath,
                WorkingDirectory = installDir,
                UseShellExecute = true
            });

            if (!quiet)
            {
                MessageBox.Show(
                    $"{AppName} has been installed to:\n{installDir}\n\nShortcuts were added to your Desktop and Start Menu, and the app is now running in the bottom-right system tray.",
                    $"{AppName} Setup",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
            }
        }
        catch (Exception ex)
        {
            if (!quiet)
            {
                MessageBox.Show(
                    $"Installation failed:\n{ex.Message}",
                    $"{AppName} Setup",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Error);
            }
            Environment.ExitCode = 1;
        }
    }

    private static void CreateShortcut(string shortcutPath, string targetPath, string workingDir, string iconPath)
    {
        Type? shellType = Type.GetTypeFromProgID("WScript.Shell");
        if (shellType == null) return;
        dynamic shell = Activator.CreateInstance(shellType)!;
        dynamic shortcut = shell.CreateShortcut(shortcutPath);
        shortcut.TargetPath = targetPath;
        shortcut.WorkingDirectory = workingDir;
        shortcut.IconLocation = $"{iconPath},0";
        shortcut.Description = "Native ARM64 Swift Mic Broker (http://127.0.0.1:5000)";
        shortcut.Save();
    }
}
