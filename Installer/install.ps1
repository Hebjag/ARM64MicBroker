$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms

$appName = "Swift ARM64 Mic Broker"
$installDir = Join-Path $env:LOCALAPPDATA "Programs\SwiftArm64MicBroker"
$zipPath = Join-Path $PSScriptRoot "payload.zip"

try {
    # Stop existing Arm64MicBroker if running
    Get-Process -Name "Arm64MicBroker" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 400

    # Extract payload
    if (Test-Path $installDir) {
        Remove-Item -Path $installDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $installDir)

    $exePath = Join-Path $installDir "Arm64MicBroker.exe"
    $icoPath = Join-Path $installDir "app.ico"

    # Create Desktop and Start Menu shortcuts
    $ws = New-Object -ComObject WScript.Shell

    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $desktopLnk = $ws.CreateShortcut((Join-Path $desktopDir "$appName.lnk"))
    $desktopLnk.TargetPath = $exePath
    $desktopLnk.WorkingDirectory = $installDir
    $desktopLnk.IconLocation = "$icoPath,0"
    $desktopLnk.Description = "Native ARM64 Swift Mic Broker (http://127.0.0.1:5000)"
    $desktopLnk.Save()

    $startMenuDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
    $startLnk = $ws.CreateShortcut((Join-Path $startMenuDir "$appName.lnk"))
    $startLnk.TargetPath = $exePath
    $startLnk.WorkingDirectory = $installDir
    $startLnk.IconLocation = "$icoPath,0"
    $startLnk.Description = "Native ARM64 Swift Mic Broker (http://127.0.0.1:5000)"
    $startLnk.Save()

    # Write uninstaller script
    $uninstallScript = @"
Get-Process -Name "Arm64MicBroker" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400
Remove-Item -Path "$desktopDir\$appName.lnk" -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$startMenuDir\$appName.lnk" -Force -ErrorAction SilentlyContinue
Remove-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SwiftArm64MicBroker" -Force -ErrorAction SilentlyContinue
Start-Process cmd.exe -ArgumentList '/c timeout /t 2 /nobreak >nul & rmdir /s /q "$installDir"' -WindowStyle Hidden
"@
    $uninstallPs1 = Join-Path $installDir "uninstall.ps1"
    Set-Content -Path $uninstallPs1 -Value $uninstallScript -Encoding UTF8

    # Register in Windows Installed Apps (HKCU - no admin required)
    $regPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SwiftArm64MicBroker"
    New-Item -Path $regPath -Force | Out-Null
    Set-ItemProperty -Path $regPath -Name "DisplayName" -Value $appName
    Set-ItemProperty -Path $regPath -Name "DisplayVersion" -Value "1.0.0"
    Set-ItemProperty -Path $regPath -Name "Publisher" -Value "Custom ARM64 Build"
    Set-ItemProperty -Path $regPath -Name "DisplayIcon" -Value $icoPath
    Set-ItemProperty -Path $regPath -Name "InstallLocation" -Value $installDir
    Set-ItemProperty -Path $regPath -Name "UninstallString" -Value "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$uninstallPs1`""
    Set-ItemProperty -Path $regPath -Name "NoModify" -Value 1 -Type DWord
    Set-ItemProperty -Path $regPath -Name "NoRepair" -Value 1 -Type DWord

    # Launch app now
    Start-Process -FilePath $exePath -WorkingDirectory $installDir

    [System.Windows.Forms.MessageBox]::Show(
        "$appName has been installed to:`n$installDir`n`nA shortcut was added to your Desktop and Start Menu, and the app is now running in the bottom-right system tray.",
        "$appName Setup",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
}
catch {
    [System.Windows.Forms.MessageBox]::Show(
        "Installation failed:`n$($_.Exception.Message)",
        "$appName Setup",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}
