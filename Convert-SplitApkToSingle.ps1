<#
.SYNOPSIS
    Pulls split APKs for an Android app via ADB, merges them into a single APK,
    signs it, uninstalls the original app, and installs the single APK.

.DESCRIPTION
    Requires:
      - adb (Android Platform Tools) in PATH
      - java (JRE/JDK 11+) in PATH
      - APKEditor.jar and uber-apk-signer.jar (auto-downloaded from GitHub if missing)

.PARAMETER AppName
    Package name (e.g. com.example.app) or a partial name to search installed packages.

.PARAMETER WorkDir
    Directory where pulled APKs and the final signed APK are saved.
    Defaults to ".\output" next to the script.

.PARAMETER ToolsDir
    Directory for APKEditor.jar and uber-apk-signer.jar.
    Defaults to ".\tools" next to the script.

.PARAMETER DeviceSerial
    Optional ADB device serial (-s) if multiple devices are connected.

.PARAMETER Force
    Skip the confirmation prompt before uninstalling the original app.

.PARAMETER KeepWorkFiles
    Keep temporary pulled split APKs and the intermediate unsigned APK.

.EXAMPLE
    .\Convert-SplitApkToSingle.ps1 -AppName "com.spotify.music"

.EXAMPLE
    .\Convert-SplitApkToSingle.ps1 "spotify" -Force
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$AppName,

    [string]$WorkDir = (Join-Path $PSScriptRoot "output"),

    [string]$ToolsDir = (Join-Path $PSScriptRoot "tools"),

    [string]$DeviceSerial,

    [switch]$Force,

    [switch]$KeepWorkFiles
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Invoke-Adb {
    param([string[]]$Arguments)
    $allArgs = @()
    if ($DeviceSerial) {
        $allArgs += @("-s", $DeviceSerial)
    }
    $allArgs += $Arguments

    # Temporarily use Continue so stderr progress output from adb (e.g. adb pull)
    # does not trigger a terminating NativeCommandError in Windows PowerShell 5.1.
    $prevPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & adb @allArgs 2>&1 | ForEach-Object { $_.ToString() }
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevPreference
    }

    if ($exitCode -ne 0) {
        $text = ($output -join [Environment]::NewLine).Trim()
        throw "adb $($Arguments -join ' ') failed (exit $exitCode): $text"
    }
    return $output
}

function Ensure-GitHubTool {
    param(
        [string]$Name,
        [string]$Repo,
        [string]$FilePattern,
        [string]$TargetDir
    )

    if (-not (Test-Path $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }

    $existing = Get-ChildItem -Path $TargetDir -Filter $FilePattern -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($existing) {
        return $existing.FullName
    }

    Write-Host "$Name not found in '$TargetDir'. Downloading latest release from GitHub ($Repo)..." -ForegroundColor Yellow
    $releaseUrl = "https://api.github.com/repos/$Repo/releases/latest"
    $headers = @{ "User-Agent" = "PowerShell-SplitApkConverter" }
    $release = Invoke-RestMethod -Uri $releaseUrl -Headers $headers

    $asset = $release.assets | Where-Object { $_.name -like $FilePattern } | Select-Object -First 1
    if (-not $asset) {
        throw "Could not find an asset matching '$FilePattern' in latest release of $Repo."
    }

    $destPath = Join-Path $TargetDir $asset.name
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $destPath -Headers $headers
    Write-Host "Downloaded $($asset.name)" -ForegroundColor Green
    return $destPath
}

function Resolve-PackageName {
    param([string]$Query)

    $rawPackages = Invoke-Adb -Arguments @("shell", "pm", "list", "packages")
    $packages = $rawPackages |
        ForEach-Object { ($_ -replace '^package:', '').Trim() } |
        Where-Object { $_ }

    if ($packages -contains $Query) {
        return $Query
    }

    $matches = @($packages | Where-Object { $_ -like "*$Query*" } | Sort-Object)
    if ($matches.Count -eq 0) {
        throw "No installed package matched '$Query'."
    }
    if ($matches.Count -eq 1) {
        Write-Host "Matched package: $($matches[0])" -ForegroundColor Green
        return $matches[0]
    }

    Write-Host "Multiple packages matched '$Query':" -ForegroundColor Yellow
    for ($i = 0; $i -lt $matches.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $matches[$i])
    }

    $choice = Read-Host "Enter number (1-$($matches.Count))"
    $index = 0
    if (-not [int]::TryParse($choice, [ref]$index) -or $index -lt 1 -or $index -gt $matches.Count) {
        throw "Invalid selection '$choice'."
    }
    return $matches[$index - 1]
}

# --- 1. Preflight checks ---
Write-Step "Checking prerequisites"
foreach ($cmd in @("adb", "java")) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        throw "Required command '$cmd' was not found in PATH."
    }
}

$devicesOutput = & adb devices 2>&1
$connectedDevices = @(
    $devicesOutput |
    Select-Object -Skip 1 |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and ($_ -match '^(\S+)\s+device$') } |
    ForEach-Object { $Matches[1] }
)

if ($connectedDevices.Count -eq 0) {
    throw "No authorized Android device found. Enable USB debugging and authorize this PC."
}
if (-not $DeviceSerial -and $connectedDevices.Count -gt 1) {
    throw "Multiple devices connected ($($connectedDevices -join ', ')). Re-run with -DeviceSerial <id>."
}
if ($DeviceSerial -and ($connectedDevices -notcontains $DeviceSerial)) {
    throw "Device '$DeviceSerial' is not connected/authorized. Connected: $($connectedDevices -join ', ')"
}

# --- 2. Resolve package and APK paths ---
Write-Step "Resolving package '$AppName'"
$packageName = Resolve-PackageName -Query $AppName

$rawPaths = Invoke-Adb -Arguments @("shell", "pm", "path", $packageName)
$remotePaths = @(
    $rawPaths |
    ForEach-Object { ($_ -replace '^package:', '').Trim() } |
    Where-Object { $_ }
)

if ($remotePaths.Count -eq 0) {
    throw "No APK paths returned for '$packageName'."
}
if ($remotePaths.Count -eq 1) {
    Write-Host "Note: '$packageName' already has a single APK on the device. Downloading it without merging or reinstalling..." -ForegroundColor Yellow
    if (-not (Test-Path $WorkDir)) {
        New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    }
    $singleApkPath = Join-Path $WorkDir "$packageName.apk"
    Invoke-Adb -Arguments @("pull", $remotePaths[0], $singleApkPath) | Out-Null
    Write-Host "Downloaded single APK: $singleApkPath" -ForegroundColor Green
    return
}

$apkEditorJar = Ensure-GitHubTool -Name "APKEditor" -Repo "REAndroid/APKEditor" -FilePattern "APKEditor-*.jar" -TargetDir $ToolsDir
$apkSignerJar = Ensure-GitHubTool -Name "uber-apk-signer" -Repo "patrickfav/uber-apk-signer" -FilePattern "uber-apk-signer-*.jar" -TargetDir $ToolsDir

Write-Host "Found $($remotePaths.Count) split APKs for '$packageName'."

# --- 3. Pull split APKs ---
Write-Step "Pulling split APKs"
if (-not (Test-Path $WorkDir)) {
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
}

$splitDir = Join-Path $WorkDir "$packageName-splits"
if (Test-Path $splitDir) {
    Remove-Item -Path $splitDir -Recurse -Force
}
New-Item -ItemType Directory -Path $splitDir -Force | Out-Null

foreach ($remotePath in $remotePaths) {
    $fileName = [System.IO.Path]::GetFileName($remotePath)
    $localPath = Join-Path $splitDir $fileName
    Write-Host "  Pulling $fileName..."
    Invoke-Adb -Arguments @("pull", $remotePath, $localPath) | Out-Null
}

# --- 4. Merge split APKs into a single APK ---
Write-Step "Merging split APKs with APKEditor"
$mergedUnsignedApk = Join-Path $WorkDir "$packageName-merged-unsigned.apk"
if (Test-Path $mergedUnsignedApk) {
    Remove-Item -Path $mergedUnsignedApk -Force
}

& java -jar $apkEditorJar m -i $splitDir -o $mergedUnsignedApk
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $mergedUnsignedApk)) {
    throw "APKEditor failed to merge split APKs (exit $LASTEXITCODE)."
}

# --- 5. Sign the merged APK ---
Write-Step "Signing merged APK with uber-apk-signer"
$signedOutDir = Join-Path $WorkDir "$packageName-signed"
if (Test-Path $signedOutDir) {
    Remove-Item -Path $signedOutDir -Recurse -Force
}
New-Item -ItemType Directory -Path $signedOutDir -Force | Out-Null

& java -jar $apkSignerJar --apks $mergedUnsignedApk --out $signedOutDir --allowResign
if ($LASTEXITCODE -ne 0) {
    throw "uber-apk-signer failed (exit $LASTEXITCODE)."
}

$signedApk = Get-ChildItem -Path $signedOutDir -Filter "*.apk" -File | Select-Object -First 1
if (-not $signedApk) {
    throw "Signed APK was not produced in '$signedOutDir'."
}

$finalApk = Join-Path $WorkDir "$packageName-single-signed.apk"
Move-Item -Path $signedApk.FullName -Destination $finalApk -Force
Remove-Item -Path $signedOutDir -Recurse -Force
Write-Host "Created signed single APK: $finalApk" -ForegroundColor Green

# --- 6. Uninstall original and install single APK ---
Write-Step "Replacing app on device"
if (-not $Force) {
    Write-Host "WARNING: Uninstalling '$packageName' will erase its local app data on the device." -ForegroundColor Yellow
    $confirm = Read-Host "Proceed with uninstall and reinstall? (y/N)"
    if ($confirm -notin @("y", "Y", "yes", "YES")) {
        Write-Host "Aborted before uninstall. Your single APK is saved at: $finalApk" -ForegroundColor Yellow
        return
    }
}

Write-Host "Uninstalling '$packageName'..."
Invoke-Adb -Arguments @("uninstall", $packageName) | Out-Null

Write-Host "Installing '$finalApk'..."
Invoke-Adb -Arguments @("install", $finalApk) | Out-Null

if (-not $KeepWorkFiles) {
    Remove-Item -Path $splitDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $mergedUnsignedApk -Force -ErrorAction SilentlyContinue
}

Write-Host "`nDone! '$packageName' is now installed as a single APK." -ForegroundColor Green
