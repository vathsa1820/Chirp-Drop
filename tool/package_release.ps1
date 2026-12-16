param(
    [string]$OutputDir = "E:\ChirpDrop2_build\release_packages",
    [switch]$SkipAndroidInspect,
    [switch]$SkipWindowsPackage
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

if (-not $SkipWindowsPackage) {
    $winReleaseDir = Join-Path $ProjectRoot "build\windows\x64\runner\Release"
    if (-not (Test-Path $winReleaseDir)) {
        throw "Windows release directory not found at $winReleaseDir. Run 'flutter build windows --release' first."
    }

    $requiredWinFiles = @(
        "chirpdrop.exe",
        "flutter_windows.dll",
        "ggwave.dll",
        "vcruntime140.dll",
        "msvcp140.dll",
        "data\icudtl.dat",
        "data\app.so"
    )
    foreach ($rel in $requiredWinFiles) {
        $p = Join-Path $winReleaseDir $rel
        if (-not (Test-Path $p)) {
            throw "Required Windows release file missing: $p"
        }
    }

    $winStageDir = Join-Path $OutputDir "ChirpDrop2-windows-x64"
    if (Test-Path $winStageDir) {
        Remove-Item -Recurse -Force $winStageDir
    }
    Copy-Item -Recurse -Force $winReleaseDir $winStageDir

    $launchNotes = @"
ChirpDrop 2.0 - Windows x64 Release Bundle
===========================================

Contents:
- chirpdrop.exe        Main Flutter desktop application executable
- flutter_windows.dll  Flutter engine shared library
- ggwave.dll           Native GGWave acoustic text FFI library
- vcruntime140*.dll / msvcp140*.dll / concrt140.dll  Bundled MSVC runtime DLLs
- data\                Flutter assets, ICU data (icudtl.dat), and AOT snapshot (app.so)

Requirements & Launch:
1. Keep the entire folder intact when moving or distributing (do not move chirpdrop.exe alone).
2. Double-click chirpdrop.exe (or run .\chirpdrop.exe from this directory).
3. Ensure a working microphone and speaker are enabled in Windows Sound settings (48 kHz mono supported).
4. Note: This bundle is an unsigned portable directory/ZIP archive (no MSIX/MSI installer or Authenticode signature).
   Windows SmartScreen may prompt "Windows protected your PC" -> More info -> Run anyway.
"@
    Set-Content -Path (Join-Path $winStageDir "INSTALL_AND_LAUNCH.txt") -Value $launchNotes -Encoding UTF8

    $winZip = Join-Path $OutputDir "ChirpDrop2-windows-x64.zip"
    if (Test-Path $winZip) {
        Remove-Item -Force $winZip
    }
    Compress-Archive -Path (Join-Path $winStageDir "*") -DestinationPath $winZip -CompressionLevel Optimal

    $zipInfo = Get-Item $winZip
    Write-Host "Windows bundle packaged: $winStageDir"
    Write-Host "Windows ZIP archive: $($zipInfo.FullName) ($($zipInfo.Length) bytes)"
}

if (-not $SkipAndroidInspect) {
    $apkRelease = Join-Path $ProjectRoot "build\app\outputs\flutter-apk\app-release.apk"
    $apkDebug = Join-Path $ProjectRoot "build\app\outputs\flutter-apk\app-debug.apk"
    foreach ($apk in @($apkRelease, $apkDebug)) {
        if (-not (Test-Path $apk)) {
            throw "Expected APK missing: $apk"
        }
    }

    $jarExe = "E:\Android\Android Studio\jbr\bin\jar.exe"
    $apkSignerExe = Get-ChildItem "E:\Android\Sdk\build-tools" -Recurse -Filter apksigner.bat -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    $apkOutDir = Join-Path $OutputDir "android"
    New-Item -ItemType Directory -Force -Path $apkOutDir | Out-Null
    Copy-Item -Force $apkRelease (Join-Path $apkOutDir "chirpdrop-android-release.apk")

    Write-Host "Android Release APK: $apkRelease ($((Get-Item $apkRelease).Length) bytes)"
    Write-Host "Android Debug APK:   $apkDebug ($((Get-Item $apkDebug).Length) bytes)"

    if (Test-Path $jarExe) {
        $entries = & $jarExe tf $apkRelease
        $ggwaveLibs = $entries | Where-Object { $_ -match "libggwave\.so$" -or $_ -match "libflutter\.so$" }
        Write-Host "Packaged native libraries in release APK:"
        $ggwaveLibs | ForEach-Object { Write-Host "  $_" }
    }
    if ($apkSignerExe -and (Test-Path $apkSignerExe)) {
        if (-not $env:JAVA_HOME -or -not (Test-Path $env:JAVA_HOME)) {
            $env:JAVA_HOME = "E:\Android\Android Studio\jbr"
        }
        Write-Host "Release APK signature verification ($apkSignerExe):"
        & $apkSignerExe verify --print-certs $apkRelease | ForEach-Object { Write-Host "  $_" }
    }
}
