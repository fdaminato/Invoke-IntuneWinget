# ============================================================
# New-WingetIntunePackage.ps1
# Generates Install.ps1, Uninstall.ps1, and Check.ps1
# for Intune winget deployments from a single App ID prompt.
# ============================================================

Write-Host ""
Write-Host "╔══════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║   📦  Intune Winget Package Creator  📦     ║" -ForegroundColor Cyan
Write-Host "║   🛠️  Automate your Win32 app deployments   ║" -ForegroundColor Cyan
Write-Host "║                                              ║" -ForegroundColor Cyan
Write-Host "║       ✍️  Made by Florian Daminato           ║" -ForegroundColor DarkCyan
Write-Host "╚══════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

# ── Locate winget ─────────────────────────────────────────────
$winget = $null
try {
    $appx = Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller |
            Sort-Object Version -Descending | Select-Object -First 1
    if ($appx -and $appx.InstallLocation) {
        $candidate = Join-Path $appx.InstallLocation "winget.exe"
        if (Test-Path $candidate) { $winget = $candidate }
    }
} catch {}

if (-not $winget) {
    $winget = Get-ChildItem -Path 'C:\Program Files\WindowsApps\' -Filter winget.exe -Recurse -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending |
              Select-Object -First 1 -ExpandProperty FullName
}

if (-not $winget) {
    Write-Host "❌ winget.exe not found. Please install App Installer from the Microsoft Store." -ForegroundColor Red
    exit 1
}

# ── Search loop ───────────────────────────────────────────────
$Selected = $null

do {
    do {
        $SearchTerm = Read-Host "Enter app name to search (e.g. Adobe Acrobat)"
        $SearchTerm = $SearchTerm.Trim()
        if (-not $SearchTerm) {
            Write-Host "Search term cannot be empty. Please try again." -ForegroundColor Red
        }
    } while (-not $SearchTerm)

    Write-Host "🔎 Searching winget for '$SearchTerm'..." -ForegroundColor Yellow

    # Run winget search and capture raw output (strip ANSI colour codes)
    $rawLines = & $winget search $SearchTerm --accept-source-agreements 2>&1 |
                ForEach-Object { $_ -replace '\x1B\[[0-9;]*m', '' }

    # Locate the header line to derive exact column positions
    $headerLine = $rawLines | Where-Object { $_ -match '^Name\s+Id\s+Version' } | Select-Object -First 1

    $results = $null
    if ($headerLine) {
        $colName    = $headerLine.IndexOf('Name')
        $colId      = $headerLine.IndexOf('Id')
        $colVersion = $headerLine.IndexOf('Version')
        $colSource  = $headerLine.LastIndexOf('Source')

        $headerIdx = [array]::IndexOf($rawLines, $headerLine)
        $dataLines = $rawLines | Select-Object -Skip ($headerIdx + 2)   # skip header + separator

        $results = foreach ($line in $dataLines) {
            if ($line.Length -lt $colVersion) { continue }
            $name    = $line.Substring($colName,    $colId      - $colName).Trim()
            $id      = $line.Substring($colId,      $colVersion - $colId).Trim()
            $version = if ($colSource -gt 0) { $line.Substring($colVersion, $colSource - $colVersion).Trim() }
                       else                  { $line.Substring($colVersion).Trim() }
            $source  = if ($colSource -gt 0 -and $line.Length -gt $colSource) { $line.Substring($colSource).Trim() }
                       else { '' }
            if ($id) {
                [PSCustomObject]@{
                    Name    = $name
                    Id      = $id
                    Version = $version
                    Source  = $source
                }
            }
        }
    }

    if (-not $results) {
        Write-Host "No results found for '$SearchTerm'. Please try a different search term." -ForegroundColor Red
        continue
    }

    # Show results in Out-GridView — user picks one
    $Selected = $results | Out-GridView -Title "Select an application (search: '$SearchTerm') — pick ONE then click OK" -OutputMode Single

    if (-not $Selected) {
        $Retry = Read-Host "Nothing selected. Search again? (Y/N)"
        if ($Retry -notmatch '^[Yy]') {
            Write-Host "Aborted." -ForegroundColor Red
            exit 0
        }
    }

} while (-not $Selected)

$AppId = $Selected.Id
Write-Host ""
Write-Host "✅ Selected: $($Selected.Name)  |  ID: $AppId" -ForegroundColor Green

# ── Output folder ────────────────────────────────────────────
$OutputDir = Join-Path -Path $PSScriptRoot -ChildPath $AppId

if (-not (Test-Path -LiteralPath $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir | Out-Null
}

Write-Host ""
Write-Host "⚙️  Generating scripts for: " -NoNewline
Write-Host $AppId -ForegroundColor Green
Write-Host "Output folder: $OutputDir"
Write-Host ""

# ============================================================
# Install.ps1
# ============================================================
$InstallScript = @"
# Purpose: Clean, unattended app installs during Autopilot or on-field by listing Winget IDs.
# Tip: Find IDs with "winget search <AppName>". Troubleshoot in Event Viewer > Application (source: "Winget App Install").
# References:
# - Winget: https://aka.ms/winget
# - SYSTEM context requirements: https://aka.ms/winget-system-requirements

# =========================
# 1) ENTER DESIRED APP IDs
# =========================
`$AppIds = @(
    "$AppId"
)

# =========================
# 2) Logging
# =========================
`$logSource = "Winget App Install"
`$logFile = "C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Winget_`$AppIds-Install.log"

# Ensure log directory exists (defensive)
`$logDir = Split-Path `$logFile -Parent
try {
    if (Test-Path -LiteralPath `$logDir -PathType Leaf) {
        Write-Output "Log path exists as a file and cannot be used as a directory: `$logDir"
        exit 1
    }
    if (-not (Test-Path -LiteralPath `$logDir -PathType Container)) {
        [System.IO.Directory]::CreateDirectory(`$logDir) | Out-Null
    }
} catch {
    Write-Output ("Failed to ensure log directory: " + `$_)
    exit 1
}

function Log-Event {
    param(
        [string]`$Message,
        [string]`$Type = "Information",
        [int]`$EventId = 3000
    )
    try {
        Write-EventLog -LogName Application -Source `$logSource -EntryType `$Type -EventId `$EventId -Message `$Message
    } catch {
        # Ignore event log write issues and always write to file
    }
    Add-Content -Path `$logFile -Value "[`$Type][`$EventId][`$((Get-Date).ToString('s'))] `$Message"
}

# Ensure Event Log source exists (do before first Write-EventLog)
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists(`$logSource)) {
        New-EventLog -LogName Application -Source `$logSource
    }
} catch {
    Write-Output ("Could not create EventLog source: " + `$_)
}

# =========================
# 3) Networking prerequisites
# =========================

# Ensure TLS1.2 for Invoke-WebRequest on older configurations
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch {
    Log-Event "Failed to set TLS 1.2, proceeding with defaults: `$(`$_)" "Warning" 1010
}

# =========================
# 4) Winget download/cache dir
# =========================
`$wingetDir    = "C:\Intune\Winget"
`$wingetBundle = Join-Path `$wingetDir "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle"
`$vcRedistExe  = Join-Path `$wingetDir "vc_redist.x64.exe"

# Hardened creation of C:\Intune\Winget
try {
    if (Test-Path -LiteralPath `$wingetDir -PathType Leaf) {
        Log-Event "`${wingetDir} exists as a file; cannot create directory structure." "Error" 1000
        exit 1
    }
    if (-not (Test-Path -LiteralPath `$wingetDir -PathType Container)) {
        [System.IO.Directory]::CreateDirectory(`$wingetDir) | Out-Null
        Log-Event "Created `${wingetDir} directory." "Information" 1001
    } else {
        Log-Event "`${wingetDir} already exists." "Information" 1003
    }
} catch {
    Log-Event ("Failed to create directory `${wingetDir}: " + `$_) "Error" 1002
    exit 1
}

# =========================
# 5) Retry helpers (DNS + downloads)
# =========================

# Tunables
`$MaxDnsAttempts          = 8    # total DNS tries per host
`$InitialDnsBackoffSec    = 5    # first wait after a DNS failure
`$MaxDownloadAttempts     = 6    # total download tries per file
`$InitialDownloadBackoffSec = 5
`$BackoffFactor           = 1.7  # exponential factor
`$JitterPercent           = 0.30 # +/- jitter as a fraction of base delay

function Get-BackoffDelaySec {
    param(
        [int]`$AttemptNumber,        # 1-based
        [int]`$InitialSeconds,
        [double]`$Factor,
        [double]`$JitterFraction
    )
    `$base      = [math]::Ceiling(`$InitialSeconds * [math]::Pow(`$Factor, (`$AttemptNumber - 1)))
    `$jitterMax = [math]::Max([int]([math]::Round(`$base * `$JitterFraction)), 1)
    `$jitter    = Get-Random -Minimum 0 -Maximum `$jitterMax
    return (`$base + `$jitter)
}

function Resolve-HostWithRetry {
    param(
        [Parameter(Mandatory=`$true)][string]`$DnsHost
    )
    for (`$i = 1; `$i -le `$MaxDnsAttempts; `$i++) {
        try {
            [void][System.Net.Dns]::GetHostAddresses(`$DnsHost)
            if (`$i -gt 1) { Log-Event "DNS resolved `${DnsHost} on attempt `${i}." "Information" 1052 }
            return `$true
        } catch {
            `$msg = `$_.Exception.Message
            Log-Event "DNS resolve failed for `${DnsHost} (attempt `${i}/`${MaxDnsAttempts}): `${msg}" "Warning" 1051
            if (`$i -ge `$MaxDnsAttempts) { throw }
            `$delay = Get-BackoffDelaySec -AttemptNumber (`$i) -InitialSeconds `$InitialDnsBackoffSec -Factor `$BackoffFactor -JitterFraction `$JitterPercent
            Log-Event "Retrying DNS for `${DnsHost} in `${delay}s..." "Information" 1053
            Start-Sleep -Seconds `$delay
        }
    }
}

function Ensure-ParentDir {
    param([Parameter(Mandatory=`$true)][string]`$FilePath)
    `$parent = Split-Path -Parent `$FilePath
    if (-not `$parent) { return }
    if (Test-Path -LiteralPath `$parent -PathType Leaf) {
        throw "Path exists as a file and cannot be used as a directory: `${parent}"
    }
    if (-not (Test-Path -LiteralPath `$parent -PathType Container)) {
        [System.IO.Directory]::CreateDirectory(`$parent) | Out-Null
        Log-Event "Created download parent dir: `${parent}" "Information" 1109
    }
}

function Download-FileWithRetry {
    param(
        [Parameter(Mandatory=`$true)][string]`$Url,
        [Parameter(Mandatory=`$true)][string]`$Destination
    )
    `$dnsHost = ([uri]`$Url).Host

    # DNS resolve with retries first
    Resolve-HostWithRetry -DnsHost `$dnsHost | Out-Null

    for (`$i = 1; `$i -le `$MaxDownloadAttempts; `$i++) {
        try {
            Ensure-ParentDir -FilePath `$Destination

            # Prefer Invoke-WebRequest, fallback to BITS if available and IWR fails in this attempt
            try {
                Invoke-WebRequest -Uri `$Url -OutFile `$Destination -UseBasicParsing -ErrorAction Stop
            } catch {
                if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
                    Start-BitsTransfer -Source `$Url -Destination `$Destination -DisplayName "Winget deps download" -ErrorAction Stop
                } else {
                    throw
                }
            }

            if (Test-Path -LiteralPath `$Destination) {
                `$size = (Get-Item -LiteralPath `$Destination).Length
                if (`$size -gt 0) {
                    if (`$i -gt 1) { Log-Event "Downloaded `${Url} successfully on attempt `${i}." "Information" 1112 }
                    return `$true
                }
            }
            throw "Downloaded file is missing or empty after attempt `${i}."
        } catch {
            `$msg = `$_.Exception.Message
            Log-Event "Download failed (`${Url}) attempt `${i}/`${MaxDownloadAttempts}: `${msg}" "Warning" 1113
            if (`$i -ge `$MaxDownloadAttempts) { throw }
            `$delay = Get-BackoffDelaySec -AttemptNumber (`$i) -InitialSeconds `$InitialDownloadBackoffSec -Factor `$BackoffFactor -JitterFraction `$JitterPercent
            Log-Event "Retrying download in `${delay}s..." "Information" 1115
            Start-Sleep -Seconds `$delay
        }
    }
}

# =========================
# 6) Download dependencies (with retries)
# =========================
`$downloads = @(
    @{ Path=`$wingetBundle; Name="App Installer (winget) bundle"; Url="https://aka.ms/getwinget" },
    @{ Path=`$vcRedistExe;  Name="VC++ x64 Redistributable";    Url="https://aka.ms/vs/17/release/vc_redist.x64.exe" }
)

foreach (`$item in `$downloads) {
    if (-not (Test-Path -LiteralPath `$item.Path)) {
        Log-Event "Downloading `$(`$item.Name) from `$(`$item.Url) to `$(`$item.Path)" "Information" 1111
        try {
            Download-FileWithRetry -Url `$item.Url -Destination `$item.Path | Out-Null
            Log-Event "Downloaded `$(`$item.Name) to `$(`$item.Path)" "Information" 1116
        } catch {
            Log-Event ("Failed to download `$(`$item.Name) from `$(`$item.Url): " + `$_.Exception.Message) "Error" 1117
            exit 1
        }
    } else {
        Log-Event "`$(`$item.Name) already cached at `$(`$item.Path); skipping download." "Information" 1114
    }
}

# =========================
# 7) Install dependencies
# =========================

# VC++ x64 Redistributable (system-wide, silent)
if (Test-Path `$vcRedistExe) {
    Log-Event "Installing VC++ Redistributable from `${vcRedistExe}" "Information" 1200
    try {
        `$proc = Start-Process -FilePath `$vcRedistExe -ArgumentList "/install /quiet /norestart" -Wait -PassThru
        if (`$proc.ExitCode -eq 0) {
            Log-Event "VC++ Redistributable installed successfully." "Information" 1201
        } else {
            Log-Event "VC++ Redistributable installer returned ExitCode `$(`$proc.ExitCode)." "Warning" 1202
        }
    } catch {
        Log-Event ("VC++ Redistributable install failed: " + `$_) "Error" 1203
    }
} else {
    Log-Event "VC++ installer not found at `${vcRedistExe}; skipping VC++ installation." "Warning" 1204
}

# Provision App Installer (stages package and provisions for future users)
if (Test-Path `$wingetBundle) {
    Log-Event "Provisioning App Installer from `${wingetBundle}" "Information" 1210
    try {
        Add-AppxProvisionedPackage -Online -PackagePath `$wingetBundle -SkipLicense -ErrorAction Stop | Out-Null
        Log-Event "Provisioned App Installer successfully." "Information" 1211
    } catch {
        Log-Event ("Provisioning failed for App Installer at `${wingetBundle}: " + `$_) "Warning" 1212
        # Continue even if it fails; winget might already be in-box on recent Windows
    }
} else {
    Log-Event "App Installer bundle missing at `${wingetBundle}; skipping provisioning." "Warning" 1213
}

Log-Event "Waiting 5 seconds for provisioning to settle..." "Information" 1301
Start-Sleep -Seconds 5

# =========================
# 8) Locate latest winget.exe
# =========================
`$winget = `$null

try {
    `$appx = Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller | Sort-Object Version -Descending | Select-Object -First 1
    if (`$appx -and `$appx.InstallLocation) {
        `$candidate = Join-Path `$appx.InstallLocation "winget.exe"
        if (Test-Path `$candidate) { `$winget = `$candidate }
    }
} catch {
    Log-Event ("Get-AppxPackage lookup failed: " + `$_) "Warning" 1400
}

if (-not `$winget) {
    try {
        `$winget = Get-ChildItem -Path 'C:\Program Files\WindowsApps\' -Filter winget.exe -Recurse -ErrorAction SilentlyContinue |
                   Sort-Object -Property LastWriteTime -Descending |
                   Select-Object -First 1 -ExpandProperty FullName
    } catch {
        Log-Event ("Error during recursive winget search: " + `$_) "Error" 1401
    }
}

if (-not `$winget -or -not (Test-Path `$winget)) {
    Log-Event "winget.exe not found; aborting." "Error" 1403
    exit 1
}

Log-Event "Using winget at: `${winget}" "Information" 1404

# Log winget version and update sources
try {
    `$verInfo = & `$winget --version 2>&1
    Log-Event "winget version: `$verInfo" "Information" 1410
} catch {
    Log-Event ("Unable to query winget version: " + `$_) "Warning" 1411
}

try {
    `$srcUpdate = & `$winget source update --disable-interactivity 2>&1
    Log-Event "winget source update output:n`$srcUpdate" "Information" 1412
} catch {
    Log-Event ("winget source update failed: " + `$_) "Warning" 1413
}

# =========================
# 9) Install each app
# =========================
foreach (`$AppId in `$AppIds) {
    Log-Event "Starting install for AppID: `${AppId}" "Information" 1501
    try {
        `$processInfo = New-Object System.Diagnostics.ProcessStartInfo
        `$processInfo.FileName = `$winget
        # --scope machine installs per-device when supported. --source winget avoids MS Store unless needed.
        `$processInfo.Arguments              = "install --id ""`$AppId"" --source winget --silent --accept-package-agreements --accept-source-agreements --exact --scope machine --disable-interactivity"
        `$processInfo.RedirectStandardOutput = `$true
        `$processInfo.RedirectStandardError  = `$true
        `$processInfo.UseShellExecute        = `$false

        `$proc   = [System.Diagnostics.Process]::Start(`$processInfo)
        `$stdOut = `$proc.StandardOutput.ReadToEnd()
        `$stdErr = `$proc.StandardError.ReadToEnd()
        `$proc.WaitForExit()
        `$exitCode = `$proc.ExitCode

        Add-Content -Path `$logFile -Value "n==== Install output for `${AppId} at `$((Get-Date).ToString('s')) ===="
        Add-Content -Path `$logFile -Value `$stdOut
        Add-Content -Path `$logFile -Value "n==== Install errors for `${AppId} ===="
        Add-Content -Path `$logFile -Value `$stdErr

        if (`$exitCode -eq 0) {
            Log-Event "Successfully installed `${AppId}. ExitCode: `${exitCode}" "Information" 1502
        } elseif (`$exitCode -eq -1073741515) {
            Log-Event "Failed to install `${AppId}. ExitCode: `${exitCode} (DLL not found - missing dependencies for SYSTEM context; see https://aka.ms/winget-system-requirements)" "Error" 1599
        } else {
            Log-Event "Failed to install `${AppId}. ExitCode: `${exitCode}nStdOut:n`$stdOutnStdErr:n`$stdErr" "Error" 1503
        }
    } catch {
        Log-Event ("Exception during install of `${AppId}: " + `$_) "Error" 1504
    }
}
"@

# ============================================================
# Uninstall.ps1
# ============================================================
$UninstallScript = @"
`$ProgramName = "$AppId"

Start-Transcript -Path "`$env:ProgramData\Microsoft\IntuneManagementExtension\Logs\Winget_`$ProgramName-Uninstall.log" -Force

# resolve winget_exe
`$winget_exe = Resolve-Path "C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe"

if (`$winget_exe.count -gt 1){
    `$winget_exe = `$winget_exe[-1].Path
}

if (!`$winget_exe){Write-Error "Winget not installed"}

& `$winget_exe uninstall --exact --id `$ProgramName --silent --accept-source-agreements --scope machine --disable-interactivity

Stop-Transcript
"@

# ============================================================
# Check.ps1
# ============================================================
$CheckScript = @"
`$ProgramName = "$AppId"

# resolve winget_exe
`$winget_exe = Resolve-Path "C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe"

if (`$winget_exe.count -gt 1){
    `$winget_exe = `$winget_exe[-1].Path
}

if (!`$winget_exe){
    Write-Error "Winget not installed"
}else{
    `$wingetPrg_Existing = & `$winget_exe list --id `$ProgramName --exact --accept-source-agreements
    if (`$wingetPrg_Existing -like "*`$ProgramName*"){
        Write-Host "Found it!"
    }
}
"@

# ── Write files ──────────────────────────────────────────────
$files = @{
    "Install.ps1"   = $InstallScript
    "Uninstall.ps1" = $UninstallScript
    "Check.ps1"     = $CheckScript
}

foreach ($file in $files.GetEnumerator()) {
    $filePath = Join-Path $OutputDir $file.Key
    Set-Content -Path $filePath -Value $file.Value -Encoding UTF8
    Write-Host "  📄 Created: $filePath" -ForegroundColor Green
}

Write-Host ""
Write-Host "✅ Done! All 3 scripts created in:" -ForegroundColor Cyan
Write-Host "  $OutputDir" -ForegroundColor White
Write-Host ""

# =========================
# Download App Logo (Flaticon)
# =========================
Write-Host "╔══════════════════════════════════════════════╗" -ForegroundColor Yellow
Write-Host "║   🖼️  Downloading App Logo from Flaticon    ║" -ForegroundColor Yellow
Write-Host "╚══════════════════════════════════════════════╝" -ForegroundColor Yellow
Write-Host ""

$logoPath  = Join-Path $OutputDir "logo.png"
$logoFound = $false

try {
    # Use the app name (first word(s) make a better search term than the full winget ID)
    $searchTerm  = ($Selected.Name -replace '\(.*\)', '').Trim()   # strip e.g. "(64-bit)"
    $searchEncoded = [Uri]::EscapeUriString($searchTerm)
    $flatIconUrl = "https://www.flaticon.com/search?word=$searchEncoded"

    Write-Host "  🔎 Searching Flaticon for: $searchTerm" -ForegroundColor Yellow
    Write-Host "     $flatIconUrl" -ForegroundColor DarkGray

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $headers = @{
        "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
        "Accept"     = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        "Accept-Language" = "en-US,en;q=0.9"
    }

    $response = Invoke-WebRequest -Uri $flatIconUrl -Headers $headers -UseBasicParsing -ErrorAction Stop

    # Extract CDN PNG URLs from the page (512px versions preferred)
    $pngMatches = [regex]::Matches($response.Content, 'https://cdn-icons-png\.flaticon\.com/\d+/\d+/\d+\.png')

    if ($pngMatches.Count -gt 0) {
        # Prefer 512px icons
        $pngUrl = $pngMatches |
                  Where-Object { $_.Value -match '/512/' } |
                  Select-Object -First 1 -ExpandProperty Value

        # Fallback to any size if no 512px found
        if (-not $pngUrl) {
            $pngUrl = $pngMatches[0].Value
        }

        Write-Host "  ⬇️  Downloading: $pngUrl" -ForegroundColor Yellow
        Invoke-WebRequest -Uri $pngUrl -OutFile $logoPath -Headers $headers -UseBasicParsing -ErrorAction Stop

        if ((Test-Path $logoPath) -and (Get-Item $logoPath).Length -gt 1kb) {
            Write-Host "  ✅ Logo saved: $logoPath" -ForegroundColor Green
            $logoFound = $true
        } else {
            Remove-Item $logoPath -Force -ErrorAction SilentlyContinue
            Write-Host "  ⚠️  Downloaded file was empty or invalid." -ForegroundColor DarkYellow
        }
    } else {
        Write-Host "  ⚠️  No PNG icons found in Flaticon results." -ForegroundColor DarkYellow
    }
} catch {
    Write-Host "  ⚠️  Flaticon search failed: $_" -ForegroundColor DarkYellow
}

if (-not $logoFound) {
    Write-Host "  ℹ️  Could not download logo automatically." -ForegroundColor DarkYellow
    Write-Host "     Browse manually: https://www.flaticon.com/search?word=$([Uri]::EscapeUriString($Selected.Name))" -ForegroundColor White
    Write-Host "     Then save as logo.png in: $OutputDir" -ForegroundColor White
}
Write-Host ""

# =========================
# Create .intunewin package
# =========================
Write-Host "╔══════════════════════════════════════════════╗" -ForegroundColor Magenta
Write-Host "║   📁  Creating .intunewin Package           ║" -ForegroundColor Magenta
Write-Host "╚══════════════════════════════════════════════╝" -ForegroundColor Magenta
Write-Host ""

# IntuneWinAppUtil.exe location (next to this script)
$intuneWinUtil = Join-Path $PSScriptRoot "IntuneWinAppUtil.exe"

# Download if not present
if (-not (Test-Path $intuneWinUtil)) {
    Write-Host "⬇️  IntuneWinAppUtil.exe not found. Downloading..." -ForegroundColor Yellow
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri "https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool/raw/master/IntuneWinAppUtil.exe" `
                          -OutFile $intuneWinUtil -UseBasicParsing -ErrorAction Stop
        Write-Host "  Downloaded IntuneWinAppUtil.exe to $intuneWinUtil" -ForegroundColor Green
    } catch {
        Write-Host "  Failed to download IntuneWinAppUtil.exe: $_" -ForegroundColor Red
        Write-Host "  Download it manually from: https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool" -ForegroundColor Yellow
        exit 1
    }
} else {
    Write-Host "  IntuneWinAppUtil.exe found at $intuneWinUtil" -ForegroundColor Green
}

# Run packaging
# -c : source folder   -s : setup file   -o : output folder   -q : quiet
Write-Host "📦 Packaging '$AppId'..." -ForegroundColor Yellow
try {
    $proc = Start-Process -FilePath $intuneWinUtil `
                          -ArgumentList "-c `"$OutputDir`" -s `"install.ps1`" -o `"$OutputDir`" -q" `
                          -Wait -PassThru -NoNewWindow
    if ($proc.ExitCode -eq 0) {
        $intunewinFile    = Join-Path $OutputDir "install.intunewin"
        $intunewinRenamed = Join-Path $OutputDir "$AppId.intunewin"
        if (Test-Path $intunewinFile) {
            Rename-Item -Path $intunewinFile -NewName "$AppId.intunewin" -Force
        }
        Write-Host ""
        Write-Host "  ✅ .intunewin file created:" -ForegroundColor Green
        Write-Host "  $intunewinRenamed" -ForegroundColor White
    } else {
        Write-Host "  IntuneWinAppUtil.exe exited with code $($proc.ExitCode)" -ForegroundColor Red
    }
} catch {
    Write-Host "  Failed to run IntuneWinAppUtil.exe: $_" -ForegroundColor Red
}
Write-Host ""

# =========================
# Summary
# =========================
Write-Host "╔══════════════════════════════════════════════╗" -ForegroundColor Green
Write-Host "║   🚀  Intune Command Lines                  ║" -ForegroundColor Green
Write-Host "╚══════════════════════════════════════════════╝" -ForegroundColor Green
Write-Host ""
Write-Host "📥 Install command:" -ForegroundColor Yellow
Write-Host "  %SystemRoot%\sysnative\WindowsPowerShell\v1.0\powershell.exe -windowstyle hidden -executionpolicy bypass -command .\install.ps1" -ForegroundColor White
Write-Host ""
Write-Host "🗑️  Uninstall command:" -ForegroundColor Yellow
Write-Host "  %SystemRoot%\sysnative\WindowsPowerShell\v1.0\powershell.exe -windowstyle hidden -executionpolicy bypass -command .\uninstall.ps1" -ForegroundColor White
Write-Host ""
Write-Host "🔍 Detection script path:" -ForegroundColor Yellow
Write-Host "  $(Join-Path $OutputDir 'Check.ps1')" -ForegroundColor White
Write-Host ""
Write-Host "╔══════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║   ✅  All done! Ready to upload to Intune   ║" -ForegroundColor Cyan
Write-Host "║       ✍️  Made by Florian Daminato           ║" -ForegroundColor DarkCyan
Write-Host "╚══════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""
