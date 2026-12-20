<#
.SYNOPSIS
    HybridAI v0.4.1 - Automated Windows 11 setup for the 2-tier Hybrid AI Coding Stack.
    - Hard 8 GB+ dedicated GPU VRAM gate (accurate 64-bit detection).
    - Preserves local scout model:
        Tier 1: Qwen3.5 4B (256K pool / 4 parallel @ 64K each, Q8_0 cache on 16 GB+ cards;
                64K pool / 2 parallel @ 32K each on 8-15 GB cards)
    - Supports Gemini Pro OR Claude as Tier 2 Main AI via T3 Code.
    - Non-blocking LM Studio Bionic warning (informs user to edit settings in standard LM Studio).
    - Tests parallel local scouts and GPU memory before connecting them.
    - Global-first AI policies (~/.gemini, ~/.claude, ~/.config/opencode, global .gitignore)
      with automatic GitHub sync from https://github.com/TheJarrettHood/Hybrid-AI.
    - Installs ONE single Desktop shortcut: HybridAI Control Panel.
#>

$ErrorActionPreference = "Stop"
$InstallerVersion = "0.4.1"
$RulesRepoUrl     = "https://github.com/TheJarrettHood/Hybrid-AI.git"

$stackHome         = Join-Path $env:USERPROFILE "HybridAIStack"
$logsDir           = Join-Path $stackHome "logs"
$scriptsInstallDir = Join-Path $stackHome "scripts"
$bundledDir        = Join-Path $stackHome "bundled-defaults"
New-Item -ItemType Directory -Force -Path $logsDir, $scriptsInstallDir, $bundledDir | Out-Null

$logFile = Join-Path $logsDir ("hybridai-v0.4.1-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
$transcriptActive = $false
try {
    Start-Transcript -Path $logFile -Append | Out-Null
    $transcriptActive = $true
} catch { }

$scriptSourceDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$packageRootDir  = Split-Path -Parent $scriptSourceDir

function Write-Banner {
    param([string]$Title)
    Write-Host ""
    Write-Host "============================================================================" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "============================================================================" -ForegroundColor Cyan
}

# Opens each step: what setup is doing, and what the user has to do
function Write-Step {
    param([int]$Number, [string]$Title, [string[]]$What, [string[]]$You)
    Write-Banner "STEP $Number OF 9: $Title"
    Write-Host ""
    foreach ($line in $What) { Write-Host "  $line" -ForegroundColor White }
    Write-Host ""
    $label = "  Your part: "
    foreach ($line in $You) {
        Write-Host "$label$line" -ForegroundColor Yellow
        $label = "             "
    }
    Write-Host ""
}

function Write-Info { param([string]$Msg) Write-Host "[INFO] $Msg" -ForegroundColor Gray }
function Write-Ok   { param([string]$Msg) Write-Host "[OK]   $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Err  { param([string]$Msg) Write-Host "[FAIL] $Msg" -ForegroundColor Red }

function Pause-ForUser {
    param([string]$Prompt = "Press [Enter] when ready to continue")
    Write-Host ""
    Write-Host ">>> YOUR TURN <<<" -ForegroundColor Magenta
    [void](Read-Host $Prompt)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Invoke-NativeSafe {
    param([string]$FilePath, [string[]]$Arguments = @())
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
        return [PSCustomObject]@{
            ExitCode = $code
            Output   = @($out | ForEach-Object { $_.ToString() })
        }
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

# Runs another HybridAI script in this same console, so its output and prompts are visible.
# Never assign or pipe this call: that would hide the child's output. Read $script:ChildExitCode.
function Invoke-ChildScript {
    param([string]$Path, [string[]]$Arguments = @())
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments
        $script:ChildExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

function Start-DetachedGuiApp {
    param(
        [string]$ExePath,
        [string]$ProcessNameHint = ""
    )
    if ([string]::IsNullOrWhiteSpace($ExePath) -or -not (Test-Path $ExePath)) {
        return $false
    }
    # If app is already running, do not spawn a duplicate instance
    if ($ProcessNameHint) {
        $existing = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessName -ieq $ProcessNameHint -and $_.MainWindowHandle -ne 0
        })
        if ($existing.Count -gt 0) {
            return $true
        }
    }
    $workDir = Split-Path -Parent $ExePath
    if (-not $workDir -or -not (Test-Path $workDir)) { $workDir = $env:USERPROFILE }
    # Launching via explorer.exe detaches the Electron app from PowerShell's console
    # (preventing [LMSInternal]/[MultiplexedLLMProvider] console spam) and avoids
    # locking the installer folder as the app's working directory.
    try {
        Start-Process -FilePath "explorer.exe" -ArgumentList ('"' + $ExePath + '"') -WorkingDirectory $workDir | Out-Null
        return $true
    } catch {
        try {
            Start-Process -FilePath $ExePath -WorkingDirectory $workDir | Out-Null
            return $true
        } catch {
            return $false
        }
    }
}

function Invoke-LmsQuiet {
    param(
        [string[]]$Arguments,
        [string]$LogPrefix = "lms",
        [int]$TimeoutSeconds = 180,
        [switch]$ShowDots
    )
    $lmsCmd = Get-Command lms -ErrorAction SilentlyContinue
    if (-not $lmsCmd) {
        return [PSCustomObject]@{ ExitCode = 1; FilteredOutput = @("'lms' CLI not found on PATH."); RawLog = "" }
    }
    $logsFolder = Join-Path $env:USERPROFILE "HybridAIStack\logs"
    if (-not (Test-Path $logsFolder)) { New-Item -ItemType Directory -Force -Path $logsFolder | Out-Null }
    $stamp  = (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + (Get-Random -Maximum 9999)
    $outLog = Join-Path $logsFolder ("{0}-{1}-out.log" -f $LogPrefix, $stamp)
    $errLog = Join-Path $logsFolder ("{0}-{1}-err.log" -f $LogPrefix, $stamp)

    $quotedArgs = @($Arguments | ForEach-Object {
        if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '

    $exitCode = 0
    $timedOutMsg = ""
    try {
        $proc = Start-Process -FilePath $lmsCmd.Source `
            -ArgumentList $quotedArgs `
            -WorkingDirectory $env:USERPROFILE `
            -WindowStyle Hidden `
            -RedirectStandardOutput $outLog `
            -RedirectStandardError $errLog `
            -PassThru
        # PowerShell 5.1: cache the handle now, or $proc.ExitCode is $null after exit
        $null = $proc.Handle

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while (-not $proc.HasExited) {
            if ((Get-Date) -gt $deadline) {
                break
            }
            if ($ShowDots) { Write-Host -NoNewline "." -ForegroundColor DarkGray }
            Start-Sleep -Milliseconds 600
        }
        if ($ShowDots) { Write-Host "" }
        if ($proc.HasExited) {
            $exitCode = $proc.ExitCode
        } else {
            # 124 = timed out. "server start" may keep a background handle, so its callers
            # ignore this code and probe the API instead.
            $exitCode = 124
            $timedOutMsg = "Timed out after $TimeoutSeconds seconds: lms $quotedArgs"
        }
    } catch {
        if ($ShowDots) { Write-Host "" }
        return [PSCustomObject]@{ ExitCode = 1; FilteredOutput = @($_.Exception.Message); RawLog = $errLog }
    }

    $rawLines = @()
    foreach ($lf in @($outLog, $errLog)) {
        if (Test-Path $lf) {
            try {
                $txt = Get-Content -Path $lf -ErrorAction SilentlyContinue
                if ($txt) { $rawLines += $txt }
            } catch { }
        }
    }

    # Append raw details to a rolling debug log, then clean up temporary files when unlocked
    $debugLog = Join-Path $logsFolder "lms-debug.log"
    if ($rawLines.Count -gt 0) {
        try {
            $header = "=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | lms $quotedArgs (exit=$exitCode) ==="
            Add-Content -Path $debugLog -Value (@($header) + $rawLines) -ErrorAction SilentlyContinue
        } catch { }
    }
    foreach ($lf in @($outLog, $errLog)) {
        Remove-Item -Path $lf -Force -ErrorAction SilentlyContinue
    }

    # Strip ANSI escape codes and filter out LM Studio internal daemon/authenticator gibberish
    $cleanLines = @()
    foreach ($line in $rawLines) {
        $s = ($line -replace '\x1b\[[0-9;?]*[A-Za-z]', '').Trim()
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($s -match '\[LMSInternal\]|\[LMSAuthenticator\]|\[MultiplexedLLMProvider\]|\[LMStudio\]') { continue }
        if ($s -match '"query"\s*:|"instanceReference"\s*:|Getting descriptor for|Getting model instance info|Listing loaded models|Listing downloaded models|Getting load config stack') { continue }
        $cleanLines += $s
    }
    if ($timedOutMsg) { $cleanLines += $timedOutMsg }

    return [PSCustomObject]@{
        ExitCode       = $exitCode
        FilteredOutput = $cleanLines
        RawLog         = $debugLog
    }
}

function Wait-LmsServer {
    param([int]$Port, [int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        try {
            $null = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/models" -TimeoutSec 5
            return $true
        } catch { Start-Sleep -Seconds 1 }
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Test-BionicRunning {
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
    })
    return ($procs.Count -gt 0)
}

function Show-BionicReminderIfNeeded {
    param([string]$Context = "changing LM Studio settings")
    if (Test-BionicRunning) {
        Write-Host ""
        Write-Warn "LM Studio Bionic is open. It can stay open, but it is a different app."
        Write-Host "  When $Context, use the regular 'LM Studio' app." -ForegroundColor Yellow
    }
}

function Convert-RegMemoryToBytes {
    param($Value)
    if ($null -eq $Value) { return [uint64]0 }
    if ($Value -is [byte[]]) {
        if ($Value.Length -ge 8) { return [System.BitConverter]::ToUInt64($Value, 0) }
        if ($Value.Length -ge 4) { return [uint64][System.BitConverter]::ToUInt32($Value, 0) }
        return [uint64]0
    }
    try {
        $num = [double]$Value
        if ($num -gt 0) { return [uint64]$num }
    } catch { }
    return [uint64]0
}

function Get-AccurateGpuInventory {
    $regAdapters = @()
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
    if (Test-Path $regPath) {
        $subKeys = Get-ChildItem -Path $regPath -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match "^\d{4}$" }
        foreach ($sk in $subKeys) {
            try {
                $props = Get-ItemProperty -Path $sk.PSPath -ErrorAction Stop
                $desc  = $props.DriverDesc
                if ([string]::IsNullOrWhiteSpace($desc)) { continue }
                $bytes = Convert-RegMemoryToBytes $props.'HardwareInformation.qwMemorySize'
                if ($bytes -eq 0) {
                    $bytes = Convert-RegMemoryToBytes $props.'HardwareInformation.MemorySize'
                }
                $regAdapters += [PSCustomObject]@{
                    DriverDesc       = $desc
                    MatchingDeviceId = if ($props.MatchingDeviceId) { $props.MatchingDeviceId.ToUpper() } else { "" }
                    VramBytes        = $bytes
                }
            } catch { }
        }
    }

    $nvidiaMap = @{}
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $nvRes = Invoke-NativeSafe -FilePath "nvidia-smi" -Arguments @("--query-gpu=name,memory.total", "--format=csv,noheader,nounits")
        if ($nvRes.ExitCode -eq 0) {
            foreach ($line in $nvRes.Output) {
                $parts = $line -split ","
                if ($parts.Count -ge 2) {
                    $nName = $parts[0].Trim()
                    $mib = 0
                    if ([double]::TryParse($parts[1].Trim(), [ref]$mib)) {
                        $nvidiaMap[$nName.ToLower()] = [uint64]($mib * 1MB)
                    }
                }
            }
        }
    }

    $results = @()
    $wmiGpus = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
    foreach ($g in $wmiGpus) {
        $name = if ($g.Name) { $g.Name.Trim() } else { "Unknown GPU" }
        if ($name -match "Microsoft Basic Display|Parsec|Virtual Desktop|Meta Virtual|Oculus|Citrix|IddSample|Remote Display") {
            continue
        }
        $pnpUpper = if ($g.PNPDeviceID) { $g.PNPDeviceID.ToUpper() } else { "" }
        $bytes = [uint64]0

        $matchedReg = @($regAdapters | Where-Object { $_.MatchingDeviceId -and $pnpUpper -and $pnpUpper.StartsWith($_.MatchingDeviceId) })
        if ($matchedReg.Count -eq 0) {
            $matchedReg = @($regAdapters | Where-Object { $_.DriverDesc -eq $name })
        }
        if ($matchedReg.Count -gt 0) {
            $bytes = ($matchedReg | Measure-Object -Property VramBytes -Maximum).Maximum
        }

        foreach ($nk in $nvidiaMap.Keys) {
            if ($name.ToLower() -like "*$nk*" -or $nk -like "*$($name.ToLower())*") {
                if ($nvidiaMap[$nk] -gt $bytes) { $bytes = $nvidiaMap[$nk] }
            }
        }

        if ($bytes -eq 0 -and $g.AdapterRAM) {
            $bytes = [uint64]$g.AdapterRAM
        }

        $vendor = "Other"
        if ($name -match "AMD|Radeon") { $vendor = "AMD" }
        elseif ($name -match "NVIDIA|GeForce|RTX|GTX|Quadro") { $vendor = "NVIDIA" }
        elseif ($name -match "Intel") { $vendor = "Intel" }

        $vramGB = [math]::Round(($bytes / 1GB), 2)
        $results += [PSCustomObject]@{
            Name          = $name
            Vendor        = $vendor
            DriverVersion = $g.DriverVersion
            VramBytes     = $bytes
            VramGB        = $vramGB
        }
    }
    return $results
}

function Refresh-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath    = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $extras = @(
        (Join-Path $env:USERPROFILE ".lmstudio\bin"),
        (Join-Path $env:USERPROFILE ".local\bin"),   # Claude Code's own installer puts it here
        (Join-Path $env:LOCALAPPDATA "Programs\T3 Code"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links"),
        (Join-Path $env:APPDATA "npm")
    ) | Where-Object { Test-Path $_ }

    $parts = @()
    if ($machinePath) { $parts += ($machinePath -split ';') }
    if ($userPath)    { $parts += ($userPath -split ';') }
    $parts += $extras

    $dedup = New-Object System.Collections.Generic.List[string]
    $seen  = @{}
    foreach ($p in $parts) {
        $trimmed = $p.Trim()
        if ($trimmed -and -not $seen.ContainsKey($trimmed.ToLower())) {
            $seen[$trimmed.ToLower()] = $true
            $dedup.Add($trimmed)
        }
    }
    $env:Path = ($dedup -join ';')
}

function Install-WingetPackage {
    param(
        [string]$Id,
        [string]$DisplayName,
        [string]$VerifyCmd = ""
    )
    if ($VerifyCmd -and (Get-Command $VerifyCmd -ErrorAction SilentlyContinue)) {
        Write-Ok "$DisplayName is already installed."
        return $true
    }
    Write-Info "Installing $DisplayName. This can take a few minutes..."
    $wingetArgs = @(
        "install", "--id", $Id, "--exact",
        "--accept-package-agreements", "--accept-source-agreements",
        "--silent"
    )
    $proc = Start-Process -FilePath "winget" -ArgumentList $wingetArgs -Wait -NoNewWindow -PassThru
    Refresh-SessionPath
    if ($proc.ExitCode -eq 0 -or $proc.ExitCode -eq -1978335189) {
        Write-Ok "$DisplayName ready."
        return $true
    }
    Write-Warn "The quiet install of $DisplayName did not work (code $($proc.ExitCode)). Trying again with its installer visible..."
    $wingetArgs2 = @("install", "--id", $Id, "--exact", "--accept-package-agreements", "--accept-source-agreements")
    $proc2 = Start-Process -FilePath "winget" -ArgumentList $wingetArgs2 -Wait -NoNewWindow -PassThru
    Refresh-SessionPath
    if ($proc2.ExitCode -eq 0 -or $proc2.ExitCode -eq -1978335189) {
        Write-Ok "$DisplayName ready."
        return $true
    }
    Write-Warn "$DisplayName could not be installed automatically (code $($proc2.ExitCode))."
    return $false
}

function Get-LmsModelList {
    $models = @()
    $res = Invoke-LmsQuiet -Arguments @("ls", "--json") -LogPrefix "lms-ls" -TimeoutSeconds 30
    $jsonOut = ($res.FilteredOutput -join "`n").Trim()
    if (-not [string]::IsNullOrWhiteSpace($jsonOut)) {
        try {
            $parsed = $jsonOut | ConvertFrom-Json
            foreach ($item in $parsed) {
                $key = if ($item.modelKey) { $item.modelKey } elseif ($item.path) { $item.path } elseif ($item.indexedModelIdentifier) { $item.indexedModelIdentifier } else { $null }
                if ($key) {
                    $sizeGB = if ($item.sizeBytes) { [math]::Round(($item.sizeBytes / 1GB), 2) } else { 0 }
                    $models += [PSCustomObject]@{ Key = $key; SizeGB = $sizeGB; Type = $item.type }
                }
            }
        } catch { }
    }

    if ($models.Count -eq 0) {
        $resPlain = Invoke-LmsQuiet -Arguments @("ls") -LogPrefix "lms-ls-plain" -TimeoutSeconds 30
        foreach ($line in $resPlain.FilteredOutput) {
            if ($line -match "^\s*([a-zA-Z0-9._/\-]+/[a-zA-Z0-9._/\-]+)") {
                $models += [PSCustomObject]@{ Key = $Matches[1]; SizeGB = 0; Type = "llm" }
            }
        }
    }
    return @($models | Where-Object { $_.Type -ne "embedding" })
}

function Get-ModelVisionFiles {
    # Vision projector files (mmproj*.gguf) stored next to the given models
    param([string[]]$ModelKeys)
    $modelsDir = Join-Path $env:USERPROFILE ".lmstudio\models"
    try {
        $lmSettings = [System.IO.File]::ReadAllText((Join-Path $env:USERPROFILE ".lmstudio\settings.json")) | ConvertFrom-Json
        if ($lmSettings.downloadsFolder) { $modelsDir = $lmSettings.downloadsFolder }
    } catch { }
    $res = Invoke-LmsQuiet -Arguments @("ls", "--json") -LogPrefix "lms-ls" -TimeoutSeconds 30
    try { $items = ($res.FilteredOutput -join "`n") | ConvertFrom-Json } catch { return @() }
    $found = @()
    foreach ($item in $items) {
        if ($ModelKeys -notcontains $item.modelKey -or -not $item.path) { continue }
        $folder = Split-Path -Parent (Join-Path $modelsDir $item.path)
        if (Test-Path -LiteralPath $folder) {
            $found += @(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -match "mmproj" -and $_.Extension -eq ".gguf" })
        }
    }
    return $found
}

function Disable-ModelVision {
    # Disables unused image-reading projector files (mmproj*.gguf) on smaller GPUs.
    param([string[]]$ModelKeys)
    $files = @(Get-ModelVisionFiles -ModelKeys $ModelKeys)
    if ($files.Count -eq 0) { return }
    $sizeGB = [math]::Round((($files | Measure-Object -Property Length -Sum).Sum / 1GB), 1)
    Write-Host ""
    Write-Host "OPTIONAL SPEED-UP: turn off image reading for the local scout model" -ForegroundColor Yellow
    Write-Host "  Qwen3.5 4B includes an image-reading file ($sizeGB GB) that HybridAI never uses." -ForegroundColor White
    Write-Host "  Turning it off frees graphics memory for larger scout context." -ForegroundColor White
    Write-Host "  Nothing is deleted: the file is renamed to end in .disabled. Rename it back to undo it." -ForegroundColor Gray
    $ans = Read-Host "Turn image reading off? (recommended) [Y/n]"
    if ($ans -match "^(?i)n") { return }
    foreach ($f in $files) {
        try {
            Move-Item -LiteralPath $f.FullName -Destination ($f.FullName + ".disabled") -Force -ErrorAction Stop
            Write-Ok "Image reading off: $($f.Name)"
        } catch {
            Write-Warn "Could not rename $($f.FullName): $($_.Exception.Message)"
        }
    }
    Start-Sleep -Seconds 5   # let LM Studio re-index the model folders
}

function Set-LmStudioJitSettings {
    # Sets the 60-minute idle TTL so scouts free GPU memory when inactive.
    param([int]$TtlSeconds = 3600)
    $settingsPath = Join-Path $env:USERPROFILE ".lmstudio\settings.json"
    if (-not (Test-Path -LiteralPath $settingsPath)) { return $false }
    try {
        $saved = Join-Path $stackHome "backups"
        New-Item -ItemType Directory -Force -Path $saved | Out-Null
        Copy-Item -LiteralPath $settingsPath -Destination (Join-Path $saved ("lmstudio-settings.{0}.bak" -f (Get-Date -Format "yyyyMMdd-HHmmss"))) -Force
        $cfg = [System.IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json
        if (-not $cfg.developer) {
            $cfg | Add-Member -NotePropertyName "developer" -NotePropertyValue ([PSCustomObject]@{}) -Force
        }
        $cfg.developer | Add-Member -NotePropertyName "jitModelTTL" -NotePropertyValue ([PSCustomObject]@{ enabled = $true; ttlSeconds = $TtlSeconds }) -Force
        Write-Utf8NoBom -Path $settingsPath -Content ($cfg | ConvertTo-Json -Depth 20)
        return $true
    } catch {
        Write-Warn "Could not update LM Studio settings.json: $($_.Exception.Message)"
        return $false
    }
}

function Set-ModelLoadSettings {
    # Saves the settings LM Studio keeps behind a model's gear icon (UTF-8 without BOM).
    # Returns $false when that cannot be done, so the caller can show the manual steps instead.
    param([string]$ModelKey, [int]$ContextLength, [int]$Parallel, [bool]$UseQ8Kv = $true)
    try {
        $res = Invoke-LmsQuiet -Arguments @("ls", "--json") -LogPrefix "lms-ls" -TimeoutSeconds 30
        $items = ($res.FilteredOutput -join "`n") | ConvertFrom-Json
        $item = $items | Where-Object { $_.modelKey -eq $ModelKey } | Select-Object -First 1
        $configRoot = Join-Path $env:USERPROFILE ".lmstudio\.internal\user-concrete-model-default-config"
        if (-not $item -or $item.path -notlike "*.gguf" -or -not (Test-Path -LiteralPath $configRoot)) { return $false }
        $file = Join-Path $configRoot ($item.path.Replace("/", "\") + ".json")

        $config = $null
        if (Test-Path -LiteralPath $file) {
            $config = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json
            $saved = Join-Path $stackHome "backups"
            New-Item -ItemType Directory -Force -Path $saved | Out-Null
            Copy-Item -LiteralPath $file -Destination (Join-Path $saved ("lmstudio-{0}.{1}.bak" -f (Split-Path -Leaf $file), (Get-Date -Format "yyyyMMdd-HHmmss"))) -Force
        }
        $loadFields = @(); $operationFields = @(); $preset = ""
        if ($config) {
            if ($config.load)      { $loadFields      = @($config.load.fields) }
            if ($config.operation) { $operationFields = @($config.operation.fields) }
            if ($config.preset)    { $preset = $config.preset }
        }

        $kv = [ordered]@{ checked = $UseQ8Kv; value = "q8_0" }
        $loadSet = [ordered]@{
            "llm.load.contextLength"                    = $ContextLength
            "llm.load.llama.acceleration.offloadRatio"  = 1
            "llm.load.flashAttention"                   = "on"
            "llm.load.llama.flashAttention"             = $true
            "llm.load.numParallelSessions"              = $Parallel
            "llm.load.llama.kCacheQuantizationType"     = $kv
            "llm.load.llama.vCacheQuantizationType"     = $kv
        }
        $loadFields = @($loadFields | Where-Object { $_ -and -not $loadSet.Contains([string]$_.key) })
        foreach ($k in $loadSet.Keys) { $loadFields += [ordered]@{ key = $k; value = $loadSet[$k] } }

        $new = [ordered]@{
            preset    = $preset
            operation = [ordered]@{ fields = @($operationFields | Where-Object { $_ }) }
            load      = [ordered]@{ fields = @($loadFields) }
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $file) | Out-Null
        Write-Utf8NoBom -Path $file -Content ($new | ConvertTo-Json -Depth 20)
        return $true
    } catch {
        Write-Warn "Could not save LM Studio settings for ${ModelKey}: $($_.Exception.Message)"
        return $false
    }
}

function Select-ModelKey {
    param(
        [array]$Models,
        [string]$RoleName,
        [string]$Pattern
    )
    $matchedModels = @($Models | Where-Object { $_.Key -match $Pattern })
    if ($matchedModels.Count -eq 1) {
        return $matchedModels[0].Key
    }
    if ($matchedModels.Count -gt 1) {
        Write-Host ""
        Write-Host "You have more than one model that could be $RoleName. Which one should HybridAI use?" -ForegroundColor Yellow
        for ($i = 0; $i -lt $matchedModels.Count; $i++) {
            Write-Host ("  [{0}] {1} ({2} GB)" -f ($i + 1), $matchedModels[$i].Key, $matchedModels[$i].SizeGB)
        }
        $sel = Read-Host "Type a number (press Enter for 1)"
        $idx = 0
        if ($sel -match "^\d+$") {
            $tryIdx = [int]$sel - 1
            if ($tryIdx -ge 0 -and $tryIdx -lt $matchedModels.Count) { $idx = $tryIdx }
        }
        return $matchedModels[$idx].Key
    }

    if ($Models.Count -gt 0) {
        Write-Host ""
        Write-Host "Setup could not find $RoleName. These are the models LM Studio has now:" -ForegroundColor Yellow
        for ($i = 0; $i -lt $Models.Count; $i++) {
            Write-Host ("  [{0}] {1} ({2} GB)" -f ($i + 1), $Models[$i].Key, $Models[$i].SizeGB)
        }
        Write-Host "  [0] None of these: download the recommended one (choose this if unsure)"
        $sel = Read-Host "Type a number (press Enter for 0)"
        if ($sel -match "^\d+$" -and [int]$sel -gt 0 -and [int]$sel -le $Models.Count) {
            return $Models[[int]$sel - 1].Key
        }
    }
    return ""
}

function Create-DesktopShortcut {
    param([string]$Name, [string]$TargetPath, [string]$Description)
    try {
        $desktop = [Environment]::GetFolderPath("Desktop")
        $lnkPath = Join-Path $desktop "$Name.lnk"
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($lnkPath)
        $sc.TargetPath = $TargetPath
        $sc.WorkingDirectory = Split-Path -Parent $TargetPath
        $sc.Description = $Description
        $sc.Save()
        Write-Ok "Added the '$Name' shortcut to your desktop."
    } catch {
        Write-Warn "Could not add the desktop shortcut: $($_.Exception.Message)"
    }
}

$setupIssues = @()

try {
    Refresh-SessionPath

    # =========================================================================
    Write-Banner "WELCOME TO HYBRIDAI v$InstallerVersion"
    Write-Host ""
    Write-Host "  HybridAI lets two AIs share your coding work:" -ForegroundColor White
    Write-Host "    Main AI  Gemini or Claude (online). Plans, edits, and checks all code directly." -ForegroundColor White
    Write-Host "    Scouts   Qwen3.5 4B (on your PC). Up to 4 at once (64K each on 16 GB+ cards), reading logs and code." -ForegroundColor White
    Write-Host "  The free local scouts handle bulky discovery, so you use less of your Gemini or Claude limit." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  What setup will do:" -ForegroundColor White
    Write-Host "    - Install any of these you don't have: Git, Node.js, LM Studio, OpenCode, T3 Code" -ForegroundColor Gray
    Write-Host "      (and Claude Code, if you choose Claude)" -ForegroundColor Gray
    Write-Host "    - Download the local scout model (Qwen3.5 4B), about 3 GB" -ForegroundColor Gray
    Write-Host "    - Add AI rules to your Gemini, Claude and OpenCode settings (your own rules are kept)" -ForegroundColor Gray
    Write-Host "    - Replace your OpenCode settings file, if you have one (a backup is saved)" -ForegroundColor Gray
    Write-Host "    - Put its own files in $stackHome" -ForegroundColor Gray
    Write-Host ""
    Write-Host "  There are 9 steps. Setup stops and shows '>>> YOUR TURN <<<' when it needs you to do" -ForegroundColor White
    Write-Host "  something in another app. In a [Y/n] question, Enter picks the capital letter." -ForegroundColor White
    Write-Host ""
    [void](Read-Host "Press [Enter] to start, or close this window to cancel")

    # =========================================================================
    Write-Step -Number 1 -Title "CHECK YOUR PC" `
        -What "Checking that your graphics card has enough memory to run Qwen3.5 4B scouts." `
        -You  "Answer two short questions: graphics driver, and Gemini or Claude."

    $osInfo = Get-CimInstance Win32_OperatingSystem
    Write-Info "Windows version: $($osInfo.Caption) (Build $($osInfo.BuildNumber))"

    $gpus = @(Get-AccurateGpuInventory)
    if ($gpus.Count -eq 0) {
        Write-Err "Setup could not find a graphics card in this PC, so it cannot continue. Nothing was installed."
        exit 1
    }

    Write-Host ""
    Write-Host "Graphics cards found:" -ForegroundColor White
    foreach ($g in $gpus) {
        $tag = if ($g.VramGB -ge 7.5) { "[OK]" } else { "[too small for local scouts]" }
        $col = if ($g.VramGB -ge 7.5) { "Green" } else { "DarkGray" }
        Write-Host ("  - {0} | {1} GB memory | driver {2}  {3}" -f $g.Name, $g.VramGB, $g.DriverVersion, $tag) -ForegroundColor $col
    }

    # HARD 8 GB VRAM GATE
    $qualifyingGpus = @($gpus | Where-Object { $_.VramGB -ge 7.5 } | Sort-Object -Property VramGB -Descending)
    if ($qualifyingGpus.Count -eq 0) {
        Write-Host ""
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  SETUP CANNOT CONTINUE: YOUR GRAPHICS CARD NEEDS 8 GB+ OF MEMORY" -ForegroundColor Red
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  HybridAI runs Qwen3.5 4B scouts locally:" -ForegroundColor White
        Write-Host "    8-15 GB card:  64K pool / 2 parallel @ 32K each (about 6.5 GB)" -ForegroundColor White
        Write-Host "    16 GB+ card:  256K pool / 4 parallel @ 64K each (about 10.5 GB)" -ForegroundColor White
        Write-Host ""
        Write-Host "  Nothing was installed." -ForegroundColor White
        exit 1
    }

    $primaryGpu = $qualifyingGpus[0]
    $secondaryIGpus = @($gpus | Where-Object { $_.Name -ne $primaryGpu.Name -and $_.VramGB -lt 6.0 })
    Write-Host ""
    Write-Ok "HybridAI will use: $($primaryGpu.Name) ($($primaryGpu.VramGB) GB)"

    if ($secondaryIGpus.Count -gt 0) {
        Write-Info "Your PC also has a smaller graphics chip: $(($secondaryIGpus | ForEach-Object { $_.Name }) -join ', ')"
        Write-Info "Step 3 shows how to keep LM Studio from using it."
    }

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Err "Windows' app installer (WinGet) is missing. Install 'App Installer' from the Microsoft Store, then run this setup again."
        exit 1
    }

    $driverUrl = switch ($primaryGpu.Vendor) {
        "AMD"    { "https://www.amd.com/en/support/download/drivers.html" }
        "NVIDIA" { "https://www.nvidia.com/Download/index.aspx" }
        "Intel"  { "https://www.intel.com/content/www/us/en/download-center/home.html" }
        default  { "" }
    }
    $driverLabel = switch ($primaryGpu.Vendor) {
        "AMD"    { "AMD Adrenalin graphics drivers" }
        "NVIDIA" { "NVIDIA graphics drivers" }
        "Intel"  { "Intel Arc graphics drivers" }
        default  { "graphics drivers" }
    }

    Write-Host ""
    Write-Host "QUESTION 1 OF 2: Are your $driverLabel up to date?" -ForegroundColor Yellow
    Write-Host "  Old drivers can make local models run slowly or fail to load." -ForegroundColor Gray
    $drvAnswer = Read-Host "Type N to open the download page, or press Enter if they are up to date [Y/n]"
    if ($drvAnswer -match "^(?i)n" -and $driverUrl) {
        Start-Process $driverUrl
        Pause-ForUser "Install the driver, then press [Enter] here. If it asks you to restart, do that and run this setup again"
    }

    Write-Host ""
    Write-Host "QUESTION 2 OF 2: Which online AI should be your main AI?" -ForegroundColor Yellow
    Write-Host "  Pick the one you already have an account with. You will sign in later, in step 7." -ForegroundColor Gray
    Write-Host "  [1] Gemini (Google account)" -ForegroundColor White
    Write-Host "  [2] Claude (Anthropic account)" -ForegroundColor White
    $ovChoice = Read-Host "Type 1 or 2 (press Enter for 1)"
    $overseer = if ($ovChoice -eq "2") { "Claude" } else { "Gemini" }
    Write-Ok "Main AI: $overseer"

    # =========================================================================
    Write-Step -Number 2 -Title "INSTALL THE APPS" `
        -What "Installing the apps HybridAI needs. Anything you already have is skipped:",
              "  Git          keeps track of changes to your code",
              "  Node.js      runs developer tools",
              "  LM Studio    runs the local scout model",
              "  OpenCode     lets the local scouts read files and run commands",
              "  T3 Code      the app you will work in" `
        -You  "Nothing, unless Windows asks for permission. If it does, choose Yes."

    Install-WingetPackage -Id "Git.Git" -DisplayName "Git" -VerifyCmd "git" | Out-Null
    Install-WingetPackage -Id "OpenJS.NodeJS.LTS" -DisplayName "Node.js LTS" -VerifyCmd "node" | Out-Null

    if (Get-Command node -ErrorAction SilentlyContinue) {
        $nVer = (Invoke-NativeSafe -FilePath "node" -Arguments @("-v")).Output | Select-Object -First 1
        Write-Info "Node.js version: $nVer"
    }

    $lmsExe = Join-Path $env:LOCALAPPDATA "Programs\LM Studio\LM Studio.exe"
    if (Test-Path $lmsExe) {
        Write-Ok "LM Studio is already installed."
    } else {
        Install-WingetPackage -Id "ElementLabs.LMStudio" -DisplayName "LM Studio" | Out-Null
    }

    if (Get-Command opencode -ErrorAction SilentlyContinue) {
        $ocV = (Invoke-NativeSafe -FilePath "opencode" -Arguments @("--version")).Output | Select-Object -First 1
        Write-Ok "OpenCode is already installed: $ocV"
    } else {
        $ocOk = Install-WingetPackage -Id "Anomaly.OpenCode" -DisplayName "OpenCode" -VerifyCmd "opencode"
        if (-not $ocOk -and -not (Get-Command opencode -ErrorAction SilentlyContinue)) {
            Write-Info "Trying another way to install OpenCode (npm)..."
            $null = Invoke-NativeSafe -FilePath "npm" -Arguments @("install", "-g", "@opencode/cli", "--loglevel=error", "--no-fund", "--no-audit")
            Refresh-SessionPath
        }
    }

    if ($overseer -eq "Claude") {
        if (Get-Command claude -ErrorAction SilentlyContinue) {
            $clV = (Invoke-NativeSafe -FilePath "claude" -Arguments @("--version")).Output | Select-Object -First 1
            Write-Ok "Claude Code is already installed: $clV"
        } else {
            Write-Info "Installing Claude Code..."
            $null = Invoke-NativeSafe -FilePath "npm" -Arguments @("install", "-g", "@anthropic-ai/claude-code", "--loglevel=error", "--no-fund", "--no-audit")
            Refresh-SessionPath
            if (Get-Command claude -ErrorAction SilentlyContinue) {
                Write-Ok "Claude Code installed."
            } else {
                Write-Warn "Setup could not confirm that Claude Code installed. You can still sign in to Claude inside T3 Code in step 7."
            }
        }
    }

    $t3ExeCandidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\T3 Code\T3 Code.exe"),
        (Join-Path $env:LOCALAPPDATA "T3 Code\T3 Code.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\t3code\T3 Code.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\t3code\T3 Code (Beta).exe")
    )
    $t3Installed = ($t3ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1)
    if ($t3Installed -or (Get-Command t3 -ErrorAction SilentlyContinue)) {
        Write-Ok "T3 Code is already installed."
    } else {
        Write-Info "Installing T3 Code from https://t3.codes..."
        try {
            Invoke-RestMethod -Uri "https://t3.codes/install.ps1" | Invoke-Expression
            Refresh-SessionPath
            Write-Ok "T3 Code installed."
        } catch {
            Write-Warn "T3 Code could not be installed automatically: $($_.Exception.Message)"
            Write-Warn "Please download and install it yourself from https://t3.codes"
            Pause-ForUser "Press [Enter] when T3 Code is installed"
        }
    }

    # =========================================================================
    Write-Step -Number 3 -Title "SET UP LM STUDIO" `
        -What "LM Studio is the app that runs the local scout model. Setup opens it for you." `
        -You  "Change four settings in LM Studio, listed below. You only do this once."

    Show-BionicReminderIfNeeded -Context "changing the settings below"

    Refresh-SessionPath
    if (Test-Path $lmsExe) {
        Write-Info "Opening LM Studio..."
        $null = Start-DetachedGuiApp -ExePath $lmsExe -ProcessNameHint "LM Studio"
    } else {
        Write-Warn "Setup could not find LM Studio. If it is installed, please open it from the Start menu."
    }

    $runtimeTip = switch ($primaryGpu.Vendor) {
        "AMD"    { "ROCm llama.cpp (or Vulkan llama.cpp)" }
        "NVIDIA" { "CUDA llama.cpp" }
        default  { "Vulkan llama.cpp" }
    }

    Write-Host ""
    Write-Host "In LM Studio:" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1. Show the advanced options" -ForegroundColor White
    Write-Host "       Bottom-left corner: switch from 'User' to 'Developer'." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  2. Use the right graphics card" -ForegroundColor White
    Write-Host "       Press Ctrl and the comma key together, then open Hardware." -ForegroundColor Gray
    Write-Host "       Turn on '$($primaryGpu.Name)' and turn off any other card." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  3. Run models on the graphics card, not the processor" -ForegroundColor White
    Write-Host "       Open Runtime, in the same settings window or the Developer tab." -ForegroundColor Gray
    Write-Host "       For GGUF, choose: $runtimeTip. Do not choose the CPU one." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  4. Free graphics memory when idle" -ForegroundColor White
    Write-Host "       Open the Developer tab (the terminal icon), then Server Settings." -ForegroundColor Gray
    Write-Host "       Set 'Idle TTL' to 60 minutes, so an unused scout model frees your graphics memory." -ForegroundColor Gray

    $lmsReady = $false
    while (-not $lmsReady) {
        Pause-ForUser "When all four settings are done in LM Studio, press [Enter]"
        Refresh-SessionPath
        if (Get-Command lms -ErrorAction SilentlyContinue) {
            $lmsVerCheck = (Invoke-NativeSafe -FilePath "lms" -Arguments @("--version")).Output | Select-Object -First 1
            $lmsReady = $true
            Write-Ok "Setup can control LM Studio."
        } else {
            Write-Warn "Setup cannot control LM Studio yet. Open the Developer tab in LM Studio once, which turns on its 'lms' command."
            $retry = Read-Host "Press [Enter] to check again, or type Q to quit setup"
            if ($retry -match "^(?i)q") { exit 1 }
        }
    }
    if (Set-LmStudioJitSettings -TtlSeconds 3600) {
        Write-Ok "Confirmed 60-minute idle TTL in LM Studio settings.json."
    }

    # =========================================================================
    Write-Step -Number 4 -Title "DOWNLOAD AND LOAD THE SCOUT MODEL" `
        -What "Downloading Qwen3.5 4B (about 3 GB), saving scout memory settings, and warming",
              "the scout model. If you already have it downloaded, downloading is skipped." `
        -You  "Usually nothing, unless LM Studio needs a manual download."

    $lmPort = 1234
    if ($primaryGpu.VramGB -ge 15.0) {
        $swarmCtx      = 262144  # 256K pool shared by 4 scouts (~10.5 GB VRAM with Q8_0 cache)
        $swarmParallel = 4
        $scoutCtx      = 65536   # Per-scout context slot (262144 / 4)
        $useQ8Kv       = $true
        $kvCacheMode   = "q8_0"
    } else {
        $swarmCtx      = 65536   # 64K pool shared by 2 scouts (~6.5 GB VRAM on 8-15 GB GPUs)
        $swarmParallel = 2
        $scoutCtx      = 32768
        $useQ8Kv       = $true
        $kvCacheMode   = "q8_0"
    }
    $ttlSec = 3600

    Write-Host "--- Finding or downloading Qwen3.5 4B ---" -ForegroundColor Cyan
    $downloaded = Get-LmsModelList

    $swarmKey = Select-ModelKey -Models $downloaded -RoleName "the scout model (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
    while ([string]::IsNullOrWhiteSpace($swarmKey)) {
        Write-Info "Downloading the scout model, Qwen3.5 4B (about 3 GB). Dots mean it is still working..."
        $null = Invoke-LmsQuiet -Arguments @("get", "qwen3.5-4b", "-y") -LogPrefix "lms-get-swarm" -TimeoutSeconds 600 -ShowDots
        $downloaded = Get-LmsModelList
        $swarmKey = Select-ModelKey -Models $downloaded -RoleName "the scout model (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
        if ([string]::IsNullOrWhiteSpace($swarmKey)) {
            Write-Warn "The automatic download did not finish, so please download it yourself."
            Write-Host "  In LM Studio, open the Discover tab (magnifying glass) and search for 'Qwen3.5 4B'." -ForegroundColor Yellow
            Write-Host "  Download the Q4_K_M version." -ForegroundColor Yellow
            Pause-ForUser "Press [Enter] when the download has finished"
            $downloaded = Get-LmsModelList
            $swarmKey = Select-ModelKey -Models $downloaded -RoleName "the scout model (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
        }
    }

    Write-Host ""
    Write-Ok "Scout model: $swarmKey ($($swarmCtx / 1024)K pool / $swarmParallel parallel @ $($scoutCtx / 1024)K each, $kvCacheMode KV cache)"
    Write-Host ""
    Write-Host "--- Saving memory and speed settings ---" -ForegroundColor Cyan
    $settingsSaved = Set-ModelLoadSettings -ModelKey $swarmKey -ContextLength $swarmCtx -Parallel $swarmParallel -UseQ8Kv $useQ8Kv
    if ($settingsSaved) {
        Write-Ok "Saved in LM Studio (BOM-free UTF-8)."
    } else {
        Show-BionicReminderIfNeeded -Context "changing the settings below"
        Write-Warn "Setup could not save these settings for you, so please set them by hand."
        Write-Host "In LM Studio, click Library, then My Models." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Scout model: $swarmKey" -ForegroundColor White
        Write-Host "    1. Click the gear icon on its row, then the 'Load' tab." -ForegroundColor Gray
        Write-Host "    2. Set:  Context Length              = $swarmCtx" -ForegroundColor Gray
        Write-Host "             GPU Offload                 = Max" -ForegroundColor Gray
        Write-Host "             Flash Attention             = ON" -ForegroundColor Gray
        Write-Host "             Max Concurrent Predictions  = $swarmParallel" -ForegroundColor Gray
        Write-Host "             Unified KV Cache            = ON" -ForegroundColor Gray
        Write-Host "             K and V Cache Quantization  = ON, both Q8_0" -ForegroundColor Gray
        Pause-ForUser "When those settings are saved in LM Studio, press [Enter]"
    }

    Write-Host ""
    Write-Host "--- Starting LM Studio server and warming scouts ---" -ForegroundColor Cyan
    Write-Info "Starting LM Studio's local server..."
    $null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$lmPort") -LogPrefix "lms-server" -TimeoutSeconds 20
    while (-not (Wait-LmsServer -Port $lmPort)) {
        Write-Err "LM Studio's server is not answering (port $lmPort)."
        $retry = Read-Host "In LM Studio, open the Developer tab and start the server. Then press [Enter] to try again, or type Q to quit setup"
        if ($retry -match "^(?i)q") { exit 1 }
        $null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$lmPort") -LogPrefix "lms-server" -TimeoutSeconds 20
    }
    Write-Ok "The server is running."

    $null = Invoke-LmsQuiet -Arguments @("unload", "--all") -LogPrefix "lms-unload" -TimeoutSeconds 30

    if ($primaryGpu.VramGB -lt 12) {
        Disable-ModelVision -ModelKeys @($swarmKey)
    }

    Write-Info "Warming scout model '$swarmKey'..."
    try {
        $warmBody = @{
            model            = $swarmKey
            temperature      = 0.1
            max_tokens       = 16
            reasoning_effort = "none"
            messages         = @(@{ role = "user"; content = "Reply: OK" })
        } | ConvertTo-Json -Depth 5
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/chat/completions" -Method Post -ContentType "application/json" -Body $warmBody -TimeoutSec 120
        Write-Ok "Scout model warmed and ready."
    } catch {
        Write-Warn "Scout warm-up failed ($($_.Exception.Message)). Step 5 will test loading directly."
    }

    # =========================================================================
    Write-Step -Number 5 -Title "TEST THE SCOUT MODEL" `
        -What "Making sure $swarmParallel parallel scouts answer cleanly and fit in graphics memory." `
        -You  "Nothing, unless a test fails."

    $phase0Passed = $false
    while (-not $phase0Passed) {
        $swarmOk = $false
        $vramSpill = $false

        Write-Info "Checking that LM Studio sees $swarmKey..."
        $exposed = @()
        try {
            $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/api/v0/models" -TimeoutSec 10
            $exposed = @($mResp.data | ForEach-Object { $_.id })
        } catch {
            try {
                $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/models" -TimeoutSec 10
                $exposed = @($mResp.data | ForEach-Object { $_.id })
            } catch {
                Write-Err "LM Studio is not answering on port $lmPort. Make sure it is open and its server is running."
            }
        }
        if ($exposed -contains $swarmKey) { Write-Ok "$swarmKey is available." } else { Write-Warn "$swarmKey was not listed by LM Studio." }

        Write-Info "Test 1 of 2: asking $swarmParallel scouts to answer at the same time ($($scoutCtx / 1024)K slot each)..."
        try {
            $jobs = @()
            for ($i = 1; $i -le $swarmParallel; $i++) {
                $jobs += Start-Job -ScriptBlock {
                    param($port, $idx, $modelId)
                    $body = @{
                        model            = $modelId
                        temperature      = 0.1
                        max_tokens       = 64
                        reasoning_effort = "none"
                        messages         = @(@{ role = "user"; content = "Scout $idx check-in. Reply with exactly: SCOUT_${idx}_OK" })
                    } | ConvertTo-Json -Depth 5
                    $r = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/chat/completions" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 90
                    return $r.choices[0].message.content
                } -ArgumentList $lmPort, $i, $swarmKey
            }
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $results = @($jobs | Wait-Job -Timeout 120 | Receive-Job)
            $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
            $ErrorActionPreference = $prevEap

            if ($results.Count -eq $swarmParallel) {
                $swarmOk = $true
                Write-Ok "All $swarmParallel scouts answered."
            } else {
                Write-Warn "Only $($results.Count) of $swarmParallel scouts answered."
            }
        } catch {
            Write-Warn "The scout test failed: $($_.Exception.Message)"
        }

        Write-Info "Test 2 of 2: checking graphics memory..."
        try {
            $dedGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            $shrGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            Write-Info "In use: $dedGB of $($primaryGpu.VramGB) GB graphics memory, plus $shrGB GB of slower shared memory."
            if ($shrGB -gt 1.5) {
                $vramSpill = $true
                Write-Warn "Your graphics memory is full, so Windows is using slower shared memory. Close heavy apps, then choose Stop and Start."
            } else {
                Write-Ok "Scouts fit cleanly in graphics memory. A little shared memory is normal."
            }
        } catch {
            Write-Info "Windows did not report memory use. Check Task Manager, Performance, GPU."
        }

        if ($swarmOk) {
            if ($vramSpill) {
                Write-Warn "Scouts answered, but graphics memory is full (see above)."
                $setupIssues += "Graphics memory is full, so scouts may run slowly. Close heavy apps, then choose Stop and Start in the Control Panel."
            } else {
                Write-Ok "Both tests passed."
            }
            $phase0Passed = $true
        } else {
            Write-Host ""
            Write-Warn "The scout test did not pass."
            Write-Host "What would you like to do?" -ForegroundColor Yellow
            Write-Host "  [1] Fix it in LM Studio and test again (recommended)"
            Write-Host "  [2] Continue anyway (local scouts may not work)"
            $choice = Read-Host "Type 1 or 2 (press Enter for 1)"
            if ($choice -eq "2") {
                $phase0Passed = $true
                $setupIssues += "The scout test in step 5 did not pass. Fix LM Studio, then run setup again."
            } else {
                Show-BionicReminderIfNeeded -Context "changing settings"
                Pause-ForUser "Make your changes in LM Studio, then press [Enter] to test again"
            }
        }
    }

    # =========================================================================
    Write-Step -Number 6 -Title "CONNECT EVERYTHING" `
        -What "Telling OpenCode about the scout model, and adding rules that teach your main AI when",
              "to send searches, logs, and tests to local scouts. Rules you wrote yourself are kept.",
              "Your OpenCode settings file is replaced, and a backup is saved next to it." `
        -You  "Nothing."

    $ocDir = Join-Path $env:USERPROFILE ".config\opencode"
    New-Item -ItemType Directory -Force -Path $ocDir | Out-Null

    $swarmProviderRef = "lmstudio/$swarmKey"

    $swarmModelDef = [ordered]@{
        name  = "Qwen3.5 4B (Swarm Scout)"
        limit = [ordered]@{ context = $scoutCtx; output = 4096 }
        body  = [ordered]@{ temperature = 0.1; reasoning_effort = "none" }
    }
    $swarmAliasDef = [ordered]@{
        name  = "Local Swarm ($swarmKey)"
        limit = [ordered]@{ context = $scoutCtx; output = 4096 }
        body  = [ordered]@{ temperature = 0.1; reasoning_effort = "none" }
    }

    # T3 Code injects session-level allow rules, so top-level policies are required to strip
    # T3 MCP tools, skills, and unused tools from OpenCode's starting prompt.
    $buildDeny = @(foreach ($action in @("execute", "generate_image", "generate_video", "classify", "automation*", "opencode*", "skill")) {
        [ordered]@{ action = $action; resource = "*"; effect = "deny" }
    })
    $ocPolicies = @(
        [ordered]@{ action = "mcp.use";       resource = "t3-code-*";        effect = "deny" },
        [ordered]@{ action = "mcp.use";       resource = "t3u-*";            effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "execute*";         effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "generate_image*";  effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "generate_video*";  effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "classify*";        effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "automation*";      effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "opencode*";        effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "browser*";         effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "skill*";           effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "webfetch*";        effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "question*";        effect = "deny" },
        [ordered]@{ action = "tool.use";      resource = "subagent*";        effect = "deny" },
        [ordered]@{ action = "skill.use";     resource = "*";                effect = "deny" },
        [ordered]@{ action = "websearch.use"; resource = "*";                effect = "deny" }
    )

    $lmModels = [ordered]@{}
    $lmModels[$swarmKey] = $swarmModelDef
    $lmModels["local-swarm"] = $swarmAliasDef

    $providersBlock = [ordered]@{
        lmstudio = [ordered]@{
            settings = [ordered]@{
                baseURL = "http://127.0.0.1:$lmPort/v1"
            }
            models   = $lmModels
        }
    }

    $ocConfigObj = [ordered]@{
        '$schema'    = "https://opencode.ai/config.json"
        experimental = [ordered]@{
            codemode_vm     = $false
            full_codemode   = $false
            codemode_repl   = $false
            codemode_agents = $false
        }
        tools        = [ordered]@{
            execute        = $false
            generate_image = $false
            generate_video = $false
            classify       = $false
            browser        = $false
            question       = $false
            subagent       = $false
            webfetch       = $false
            skill          = $false
        }
        providers    = $providersBlock
        policies     = $ocPolicies
        compaction   = [ordered]@{
            auto   = $false
            keep   = [ordered]@{ tokens = 6000 }
            buffer = "5%"
        }
        agents       = [ordered]@{
            build         = [ordered]@{
                steps       = 25
                permissions = $buildDeny
            }
            "swarm-scout" = [ordered]@{ model = $swarmProviderRef }
            "test-triage" = [ordered]@{ model = $swarmProviderRef }
        }
    }

    $ocConfigPath = Join-Path $ocDir "opencode.jsonc"
    if (Test-Path $ocConfigPath) {
        $bak = "$ocConfigPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $ocConfigPath $bak -Force
        Write-Info "Your old OpenCode settings were replaced. Backup: $bak"
    }
    Write-Utf8NoBom -Path $ocConfigPath -Content ($ocConfigObj | ConvertTo-Json -Depth 8)
    Write-Ok "OpenCode is set up to use the scout model."

    foreach ($sub in @("rules", "agents", "templates")) {
        $srcSub = Join-Path $packageRootDir $sub
        $dstSub = Join-Path $bundledDir $sub
        if (Test-Path $srcSub) {
            if (Test-Path $dstSub) { Remove-Item $dstSub -Recurse -Force }
            Copy-Item -Path $srcSub -Destination $dstSub -Recurse -Force
        }
    }

    foreach ($helper in @("start-ai-stack.ps1", "stop-ai-stack.ps1", "check-ai-stack.ps1", "sync-ai-rules.ps1", "apply-repo-policies.ps1", "hybridai-menu.ps1", "publish-to-github.ps1")) {
        $src = Join-Path $scriptSourceDir $helper
        $dst = Join-Path $scriptsInstallDir $helper
        if (Test-Path $src) {
            Copy-Item $src $dst -Force
        }
    }

    Write-Info "Adding the AI rules..."
    $syncScriptInstalled = Join-Path $scriptsInstallDir "sync-ai-rules.ps1"
    Invoke-ChildScript -Path $syncScriptInstalled -Arguments @("-RepoUrl", $RulesRepoUrl, "-SwarmProviderRef", $swarmProviderRef)
    if ($script:ChildExitCode -ne 0) {
        Write-Err "Some AI rules could not be added (code $($script:ChildExitCode)). See the message above."
        $setupIssues += "Some AI rules were not added. Choose [5] Sync AI Rules in the Control Panel to try again."
    }

    $ocExe = Get-Command opencode.cmd -ErrorAction SilentlyContinue
    if (-not $ocExe) { $ocExe = Get-Command opencode -ErrorAction SilentlyContinue }
    if ($ocExe) {
        Write-Info "Checking that OpenCode can see the scout model..."
        $null = Invoke-NativeSafe -FilePath $ocExe.Source -Arguments @("reload")
        $ocRes = Invoke-NativeSafe -FilePath $ocExe.Source -Arguments @("models")
        if (@($ocRes.Output | ForEach-Object { $_.Trim() }) -contains $swarmProviderRef) {
            Write-Ok "OpenCode can see $swarmProviderRef."
        } else {
            Write-Err "OpenCode cannot see $swarmProviderRef, so scouts cannot run."
            $setupIssues += "OpenCode cannot see $swarmProviderRef. Make sure LM Studio is running, then run setup again."
        }
    } else {
        Write-Err "OpenCode is not installed, so the scouts cannot work."
        $setupIssues += "OpenCode is missing. Install it from https://opencode.ai, then run setup again."
    }

    # =========================================================================
    Write-Step -Number 7 -Title "SIGN IN TO T3 CODE" `
        -What "T3 Code is the app you will work in. Setup opens it for you." `
        -You  "Sign in to $overseer and enable OpenCode in T3 Code, listed below."

    $t3Exe = $t3ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($t3Exe) {
        Write-Info "Opening T3 Code..."
        $null = Start-DetachedGuiApp -ExePath $t3Exe -ProcessNameHint ([System.IO.Path]::GetFileNameWithoutExtension($t3Exe))
    } else {
        Write-Warn "Setup could not find T3 Code. If it is installed, please open it from the Start menu."
    }

    Write-Host ""
    Write-Host "In T3 Code, open Settings:" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1. Sign in to $overseer" -ForegroundColor White
    if ($overseer -eq "Claude") {
        Write-Host "       Under Providers, turn on Claude and sign in with your Anthropic account." -ForegroundColor Gray
        Write-Host "       (Or type 'claude' in a terminal window and sign in there.)" -ForegroundColor Gray
    } else {
        Write-Host "       Under Providers, sign in with your Google account (it may be listed as Antigravity)." -ForegroundColor Gray
    }
    Write-Host ""
    Write-Host "  2. Turn on the local scout model" -ForegroundColor White
    Write-Host "       Under Providers, turn on OpenCode, then click 'Refresh provider status'." -ForegroundColor Gray
    Write-Host "       $overseer and OpenCode should both show as connected." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  3. Optional: let local scouts write chat titles and commit messages" -ForegroundColor White
    Write-Host "       This saves a little of your $overseer limit. Under Threads, find 'Text generation model':" -ForegroundColor Gray
    Write-Host "         Endpoint: http://127.0.0.1:$lmPort/v1" -ForegroundColor Gray
    Write-Host "         Model ID: $swarmKey" -ForegroundColor Gray
    Pause-ForUser "When you are signed in and both show as connected, press [Enter]"

    # =========================================================================
    Write-Step -Number 8 -Title "FINISHING TOUCHES" `
        -What "Installing the HybridAI Control Panel, a small menu that starts and stops the scouts." `
        -You  "Answer three yes/no questions. Press Enter for the suggested answer."

    $stateObj = [ordered]@{
        installerVersion = $InstallerVersion
        installedAt      = (Get-Date -Format "o")
        overseer         = $overseer
        rulesRepoUrl     = $RulesRepoUrl
        gpuName          = $primaryGpu.Name
        gpuVendor        = $primaryGpu.Vendor
        gpuVramGB        = $primaryGpu.VramGB
        lmStudioPort     = $lmPort
        swarmModelKey    = $swarmKey
        swarmCtx         = $swarmCtx
        swarmParallel    = $swarmParallel
        scoutCtx         = $scoutCtx
        kvCacheMode      = $kvCacheMode
        ttlSeconds       = $ttlSec
    }
    $statePath = Join-Path $stackHome "stack-state.json"
    Write-Utf8NoBom -Path $statePath -Content ($stateObj | ConvertTo-Json -Depth 5)
    Write-Ok "Saved your setup choices."

    $menuBat = "@echo off`r`ntitle HybridAI Control Panel`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0scripts\hybridai-menu.ps1`"`r`n"
    $menuBatPath = Join-Path $stackHome "HybridAI-Control-Panel.bat"
    Write-Utf8NoBom -Path $menuBatPath -Content $menuBat
    Write-Ok "Control Panel installed."

    Write-Host ""
    Write-Host "QUESTION 1 OF 3: Add a 'HybridAI' shortcut to your desktop?" -ForegroundColor Yellow
    Write-Host "  It opens the Control Panel. Start the models there before coding; stop them before gaming." -ForegroundColor Gray
    $wantShortcut = Read-Host "Add the shortcut? [Y/n]"
    if ($wantShortcut -notmatch "^(?i)n") {
        Create-DesktopShortcut -Name "HybridAI" -TargetPath $menuBatPath -Description "HybridAI Control Panel: start, stop and check your local AI models"
    }

    Write-Host ""
    Write-Host "QUESTION 2 OF 3: Update the AI rules automatically when you sign in to Windows?" -ForegroundColor Yellow
    Write-Host "  It downloads the latest rules from HybridAI's GitHub page, in the background." -ForegroundColor Gray
    Write-Host "  If you say no, they still update each time you choose Start in the Control Panel." -ForegroundColor Gray
    $wantLogonSync = Read-Host "Update at sign-in? [Y/n]"
    if ($wantLogonSync -notmatch "^(?i)n") {
        try {
            $taskAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$syncScriptInstalled`" -Quiet"
            $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            Register-ScheduledTask -TaskName "HybridAI-SyncRules" -Action $taskAction -Trigger $taskTrigger -Description "Updates the HybridAI rules from https://github.com/TheJarrettHood/Hybrid-AI" -Force | Out-Null
            Write-Ok "Automatic updates are on. To turn them off, delete 'HybridAI-SyncRules' in Windows Task Scheduler."
        } catch {
            Write-Warn "Could not turn on updates at sign-in, but the rules will still update when you choose Start. ($($_.Exception.Message))"
        }
    }

    Write-Host ""
    Write-Host "QUESTION 3 OF 3: Prepare one of your projects now? (optional)" -ForegroundColor Yellow
    Write-Host "  HybridAI already works in every project. This adds two files to one Git project: a list of its" -ForegroundColor Gray
    Write-Host "  files (REPO_MAP.md), so the AI finds things faster, and shortcuts for T3 Code (t3.json)." -ForegroundColor Gray
    Write-Host "  You can do this any time from the Control Panel." -ForegroundColor Gray
    $wireRepo = Read-Host "Prepare a project now? [y/N]"
    if ($wireRepo -match "^(?i)y") {
        $applyScript = Join-Path $scriptsInstallDir "apply-repo-policies.ps1"
        Invoke-ChildScript -Path $applyScript
    }

    # =========================================================================
    Write-Step -Number 9 -Title "FINAL CHECK" `
        -What "Checking the whole setup once more: apps, graphics memory, AI rules and scouts." `
        -You  "Nothing. This can take a minute or two."

    $gitVer    = if (Get-Command git -ErrorAction SilentlyContinue)      { (Invoke-NativeSafe "git" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $nodeVer   = if (Get-Command node -ErrorAction SilentlyContinue)     { (Invoke-NativeSafe "node" @("-v")).Output | Select-Object -First 1 } else { "N/A" }
    $lmsVer    = if (Get-Command lms -ErrorAction SilentlyContinue)      { (Invoke-NativeSafe "lms" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $ocVer     = if (Get-Command opencode -ErrorAction SilentlyContinue) { (Invoke-NativeSafe "opencode" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $claudeVer = if ($overseer -eq "Claude" -and (Get-Command claude -ErrorAction SilentlyContinue)) { (Invoke-NativeSafe "claude" @("--version")).Output | Select-Object -First 1 } else { "N/A" }

    $overseerDetail = if ($overseer -eq "Claude") { "Claude via T3 Code (CLI: $claudeVer)" } else { "Gemini Pro via T3 Code (Google Antigravity)" }

    $versionsMd = @"
# HybridAI Stack - Recorded Versions
Installed with: HybridAI v$InstallerVersion
Captured: $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")

Stabilization Rule: Run for 2-4 weeks to catch any early driver / llama.cpp
issues, update this snapshot once stable, then freeze app updates for ~6 months.

| Component | Recorded Value |
| :--- | :--- |
| OS | $($osInfo.Caption) (Build $($osInfo.BuildNumber)) |
| Primary GPU | $($primaryGpu.Name) ($($primaryGpu.VramGB) GB VRAM, Driver: $($primaryGpu.DriverVersion)) |
| Git | $gitVer |
| Node.js | $nodeVer |
| LM Studio CLI (lms) | $lmsVer |
| OpenCode CLI | $ocVer |
| Tier 1 (Scouts) | $swarmKey (ctx=$swarmCtx, parallel=$swarmParallel, slot=$scoutCtx, kv=$kvCacheMode, ttl=${ttlSec}s) |
| Tier 2 (Main AI) | $overseerDetail |
| Global Rules Repo | $RulesRepoUrl |
"@

    $versionsPath = Join-Path $stackHome "STACK_VERSIONS.md"
    Write-Utf8NoBom -Path $versionsPath -Content $versionsMd
    Write-Ok "Saved a list of installed versions, useful if something breaks later: $versionsPath"

    Write-Host ""
    $checkScript = Join-Path $scriptsInstallDir "check-ai-stack.ps1"
    Invoke-ChildScript -Path $checkScript -Arguments @("-LivePing")
    if ($script:ChildExitCode -ne 0) {
        $setupIssues += "The final check found problems. Look for the [FAIL] lines above."
    }

    if ($setupIssues.Count -eq 0) {
        Write-Banner "ALL DONE - HYBRIDAI IS READY"
    } else {
        Write-Banner "HYBRIDAI IS INSTALLED, BUT NEEDS YOUR ATTENTION"
        Write-Host ""
        Write-Host "Things to fix: $($setupIssues.Count)" -ForegroundColor Yellow
        foreach ($issue in $setupIssues) { Write-Warn $issue }
        Write-Host ""
    }
    Write-Host ""
    Write-Host "TRY IT:" -ForegroundColor Cyan
    Write-Host "  1. Open a project in T3 Code and start a new $overseer thread." -ForegroundColor White
    Write-Host "  2. To try the scouts, paste this:" -ForegroundColor White
    Write-Host "       Use a local scout (OpenCode, model $swarmProviderRef) to list the main files in this project." -ForegroundColor Green
    Write-Host ""
    Write-Host "EVERY DAY:" -ForegroundColor Cyan
    Write-Host "  Before coding   Open the HybridAI Control Panel and choose [1] Start." -ForegroundColor White
    Write-Host "  Before gaming   Choose [2] Stop, to free your graphics memory." -ForegroundColor White
    Write-Host "  If it breaks    Choose [3] Health Check." -ForegroundColor White
    Write-Host ""
    Write-Host "Control Panel: $menuBatPath" -ForegroundColor Gray
    Write-Host "Setup log:     $logFile" -ForegroundColor Gray
}
finally {
    if ($transcriptActive) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}

# 2 = installed, but with problems listed above
if ($setupIssues.Count -gt 0) { exit 2 }
exit 0
