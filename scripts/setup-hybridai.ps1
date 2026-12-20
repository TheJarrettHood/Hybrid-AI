<#
.SYNOPSIS
    HybridAI v0.4.1 - Automated Windows 11 setup for the 3-tier Hybrid AI Coding Stack.
    - Hard 16 GB+ dedicated GPU VRAM gate (accurate 64-bit detection).
    - Preserves chosen local models:
        Tier 1: Qwen3.5 4B (local-swarm, 48K ctx shared by 4 scouts)
        Tier 2: Ternary Bonsai 2.5 27B Q2_0 (local-coder, 16K VRAM-safe default)
    - Supports Gemini Pro OR Claude as Tier 3 Overseer.
    - Non-blocking LM Studio Bionic warning (informs user to edit settings in standard LM Studio).
    - Tests both local models (answers, tool use, GPU memory) before connecting them.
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
    # Both models plus their vision parts need ~16.7 GB with a normal desktop open, so a 16 GB
    # card spills into shared memory and runs ~2.7x slower. The coding agents are text-only.
    param([string[]]$ModelKeys)
    $files = @(Get-ModelVisionFiles -ModelKeys $ModelKeys)
    if ($files.Count -eq 0) { return }
    $sizeGB = [math]::Round((($files | Measure-Object -Property Length -Sum).Sum / 1GB), 1)
    Write-Host ""
    Write-Host "OPTIONAL SPEED-UP: turn off image reading for the local models" -ForegroundColor Yellow
    Write-Host "  Both models can read images, but HybridAI never uses that. It takes $sizeGB GB plus working" -ForegroundColor White
    Write-Host "  memory, which is enough to overfill a 16 GB graphics card and slow both models down a lot." -ForegroundColor White
    Write-Host "  Nothing is deleted: the files are renamed to end in .disabled. Rename them back to undo it." -ForegroundColor Gray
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

function Set-ModelLoadSettings {
    # Saves the settings LM Studio keeps behind a model's gear icon. Returns $false when that
    # cannot be done, so the caller can show the manual steps instead.
    param([string]$ModelKey, [int]$ContextLength, [int]$Parallel, [int]$ThinkingTokens = 0)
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

        $q8 = [ordered]@{ checked = $true; value = "q8_0" }
        $loadSet = [ordered]@{
            "llm.load.contextLength"                    = $ContextLength
            "llm.load.llama.acceleration.offloadRatio"  = 1
            "llm.load.flashAttention"                   = "on"
            "llm.load.llama.flashAttention"             = $true
            "llm.load.numParallelSessions"              = $Parallel
            "llm.load.llama.kCacheQuantizationType"     = $q8
            "llm.load.llama.vCacheQuantizationType"     = $q8
        }
        $loadFields = @($loadFields | Where-Object { $_ -and -not $loadSet.Contains([string]$_.key) })
        foreach ($k in $loadSet.Keys) { $loadFields += [ordered]@{ key = $k; value = $loadSet[$k] } }
        if ($ThinkingTokens -gt 0) {
            $budgetKey = "llm.prediction.reasoning.budgetTokens"
            $operationFields = @($operationFields | Where-Object { $_ -and $_.key -ne $budgetKey })
            $operationFields += [ordered]@{ key = $budgetKey; value = [ordered]@{ checked = $true; value = $ThinkingTokens } }
        }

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
    Write-Host "  HybridAI lets three AIs share your coding work:" -ForegroundColor White
    Write-Host "    Main AI  Gemini or Claude (online). Plans the work and checks the results." -ForegroundColor White
    Write-Host "    Scouts   Qwen3.5 4B (on your PC). Up to 4 at once, searching and reading your code." -ForegroundColor White
    Write-Host "    Coder    Ternary Bonsai 2.5 27B (on your PC). Makes small, well-defined edits." -ForegroundColor White
    Write-Host "  The local models do the bulky work, so you use less of your Gemini or Claude limit." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  What setup will do:" -ForegroundColor White
    Write-Host "    - Install any of these you don't have: Git, Node.js, LM Studio, OpenCode, T3 Code" -ForegroundColor Gray
    Write-Host "      (and Claude Code, if you choose Claude)" -ForegroundColor Gray
    Write-Host "    - Download the two local models, about 11 GB in total" -ForegroundColor Gray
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
        -What "Checking that your graphics card has enough memory to run both local models." `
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
        $tag = if ($g.VramGB -ge 15.0) { "[OK]" } else { "[too small for the local models]" }
        $col = if ($g.VramGB -ge 15.0) { "Green" } else { "DarkGray" }
        Write-Host ("  - {0} | {1} GB memory | driver {2}  {3}" -f $g.Name, $g.VramGB, $g.DriverVersion, $tag) -ForegroundColor $col
    }

    # HARD 16 GB VRAM GATE
    $qualifyingGpus = @($gpus | Where-Object { $_.VramGB -ge 15.0 } | Sort-Object -Property VramGB -Descending)
    if ($qualifyingGpus.Count -eq 0) {
        Write-Host ""
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  SETUP CANNOT CONTINUE: YOUR GRAPHICS CARD NEEDS 16 GB OF MEMORY" -ForegroundColor Red
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  HybridAI keeps two AI models in graphics memory at the same time:" -ForegroundColor White
        Write-Host "    Scouts (Qwen3.5 4B)             about 4 GB" -ForegroundColor White
        Write-Host "    Coder (Ternary Bonsai 2.5 27B)    about 8 GB" -ForegroundColor White
        Write-Host "    Windows and your open apps      about 2 GB" -ForegroundColor White
        Write-Host "  With less than 16 GB they would not fit, and would run too slowly to be useful." -ForegroundColor White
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
              "  LM Studio    runs the two local models",
              "  OpenCode     lets the local models read and edit your code",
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
        -What "LM Studio is the app that runs the two local models. Setup opens it for you." `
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
    Write-Host "       If it offers an update, install it. The coder model needs build b11556 or newer." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  4. Let both models stay loaded together" -ForegroundColor White
    Write-Host "       Open the Developer tab (the terminal icon), then Server Settings." -ForegroundColor Gray
    Write-Host "       Turn OFF 'Only Keep Last JIT Loaded Model'." -ForegroundColor Gray
    Write-Host "       Set 'Idle TTL' to 60 minutes, so unused models free your graphics memory." -ForegroundColor Gray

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

    # =========================================================================
    Write-Step -Number 4 -Title "DOWNLOAD AND LOAD THE LOCAL MODELS" `
        -What "Downloading the scout model (about 3 GB) and the coder model (about 8 GB), then",
              "loading both into your graphics memory. Models you already have are skipped." `
        -You  "Usually just one yes/no question. If the models need downloading, this is the longest wait."

    $lmPort    = 1234
    $swarmCtx  = 49152   # One pool shared by 4 scouts. Needs the Q8 cache saved below to fit on 16 GB
    $scoutCtx  = 16384   # Most that one scout may use
    $coderThink = 3072   # Thinking cap. At 1024 the reviewer loops and may never give a verdict
    $coderCtx  = 16384   # VRAM-safe 16K default (prevents Shared GPU Memory spillover on 16 GB GPUs)
    $ttlSec    = 3600    # 60-min TTL avoids breaking custom aliases on short pauses
    $coderMode = "lmstudio"
    $coderPort = 1234

    Write-Host "--- Finding or downloading the models ---" -ForegroundColor Cyan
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

    $coderKey = Select-ModelKey -Models $downloaded -RoleName "the coder model (Ternary Bonsai 2.5 27B)" -Pattern "bonsai.*2\.5"
    while ([string]::IsNullOrWhiteSpace($coderKey)) {
        Write-Info "Downloading the coder model, Ternary Bonsai 2.5 27B (about 8 GB). Dots mean it is still working..."
        $null = Invoke-LmsQuiet -Arguments @("get", "https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF@Q2_0", "-y") -LogPrefix "lms-get-coder" -TimeoutSeconds 900 -ShowDots
        $downloaded = Get-LmsModelList
        $coderKey = Select-ModelKey -Models $downloaded -RoleName "the coder model (Ternary Bonsai 2.5 27B)" -Pattern "bonsai.*2\.5"
        if ([string]::IsNullOrWhiteSpace($coderKey)) {
            Write-Host ""
            Write-Warn "The automatic download did not finish, so please download it yourself."
            Write-Host "  In LM Studio, open the Discover tab (magnifying glass) and search for 'Ternary Bonsai 2.5 27B'." -ForegroundColor Yellow
            Write-Host "  Download the Q2_0 version (not PQ2_0, PTQ1_0 or any marked mtp)." -ForegroundColor Yellow
            Write-Host "  (Advanced: to run the coder in your own PrismML llama-server on port 1235, type PLANB instead.)" -ForegroundColor DarkGray
            $ans = Read-Host "Press [Enter] when the download has finished"
            if ($ans -match "^(?i)planb") {
                $coderMode = "standalone"
                $coderPort = 1235
                $coderKey  = "local-coder"
                break
            }
            $downloaded = Get-LmsModelList
            $coderKey = Select-ModelKey -Models $downloaded -RoleName "the coder model" -Pattern "bonsai|qwen.*9b|gemma.*12b"
        }
    }

    Write-Host ""
    Write-Ok "Scout model: $swarmKey"
    Write-Ok "Coder model: $(if ($coderMode -eq 'lmstudio') { $coderKey } else { 'your own llama-server' })"
    Write-Host ""
    Write-Host "--- Saving memory and speed settings ---" -ForegroundColor Cyan
    $settingsSaved = Set-ModelLoadSettings -ModelKey $swarmKey -ContextLength $swarmCtx -Parallel 4
    if ($settingsSaved -and $coderMode -eq "lmstudio") {
        $settingsSaved = Set-ModelLoadSettings -ModelKey $coderKey -ContextLength $coderCtx -Parallel 1 -ThinkingTokens $coderThink
    }
    if ($settingsSaved) {
        Write-Ok "Saved in LM Studio. These settings let both models fit in graphics memory together."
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
        Write-Host "             Max Concurrent Predictions  = 4" -ForegroundColor Gray
        Write-Host "             Unified KV Cache            = ON" -ForegroundColor Gray
        Write-Host "             K and V Cache Quantization  = ON, both Q8_0" -ForegroundColor Gray
        if ($coderMode -eq "lmstudio") {
            Write-Host ""
            Write-Host "  Coder model: $coderKey" -ForegroundColor White
            Write-Host "    1. Click the gear icon on its row, then the 'Load' tab." -ForegroundColor Gray
            Write-Host "    2. Set:  Context Length              = $coderCtx" -ForegroundColor Gray
            Write-Host "             GPU Offload                 = Max" -ForegroundColor Gray
            Write-Host "             Flash Attention             = ON" -ForegroundColor Gray
            Write-Host "             Max Concurrent Predictions  = 1" -ForegroundColor Gray
            Write-Host "             K and V Cache Quantization  = ON, both Q8_0" -ForegroundColor Gray
            Write-Host "    3. Open the 'Inference' tab, then Reasoning. Turn on the token budget and set it to $coderThink." -ForegroundColor Gray
        }
        Pause-ForUser "When those settings are saved in LM Studio, press [Enter]"
    }

    Write-Host ""
    Write-Host "--- Starting the models ---" -ForegroundColor Cyan
    Write-Info "Starting LM Studio's local server, so other apps on this PC can use the models..."
    $null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$lmPort") -LogPrefix "lms-server" -TimeoutSeconds 20
    while (-not (Wait-LmsServer -Port $lmPort)) {
        Write-Err "LM Studio's server is not answering (port $lmPort)."
        $retry = Read-Host "In LM Studio, open the Developer tab and start the server. Then press [Enter] to try again, or type Q to quit setup"
        if ($retry -match "^(?i)q") { exit 1 }
        $null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$lmPort") -LogPrefix "lms-server" -TimeoutSeconds 20
    }
    Write-Ok "The server is running."

    Write-Info "Unloading any models LM Studio already has open, to make room..."
    $null = Invoke-LmsQuiet -Arguments @("unload", "--all") -LogPrefix "lms-unload" -TimeoutSeconds 30

    # Cards with 20 GB+ have room for the vision files
    if ($primaryGpu.VramGB -lt 20) {
        Disable-ModelVision -ModelKeys @($swarmKey, $coderKey)
    }

    Write-Host -NoNewline "[INFO] Loading the scout model (shown as 'local-swarm' in LM Studio) " -ForegroundColor Gray
    $load1 = Invoke-LmsQuiet -Arguments @("load", $swarmKey, "--identifier", "local-swarm", "--context-length", "$swarmCtx", "--parallel", "4", "--gpu", "max", "--ttl", "$ttlSec") -LogPrefix "lms-load-swarm" -TimeoutSeconds 180 -ShowDots
    if ($load1.ExitCode -ne 0) {
        Write-Err "LM Studio could not load the scout model (code $($load1.ExitCode)). Close games and other heavy apps, then run setup again."
        Write-Host "  LM Studio said:" -ForegroundColor DarkGray
        foreach ($l in ($load1.FilteredOutput | Select-Object -Last 6)) { Write-Host "  $l" -ForegroundColor DarkGray }
        Write-Info "Full details: $($load1.RawLog)"
        exit 1
    }
    Write-Ok "Scout model loaded."

    if ($coderMode -eq "lmstudio") {
        Write-Host -NoNewline "[INFO] Loading the coder model (shown as 'local-coder' in LM Studio) " -ForegroundColor Gray
        $load2 = Invoke-LmsQuiet -Arguments @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$coderCtx", "--parallel", "1", "--gpu", "max", "--ttl", "$ttlSec") -LogPrefix "lms-load-coder" -TimeoutSeconds 240 -ShowDots
        if ($load2.ExitCode -ne 0) {
            Write-Err "LM Studio could not load the coder model (code $($load2.ExitCode)). Close games and other heavy apps, then run setup again."
            Write-Host "  LM Studio said:" -ForegroundColor DarkGray
            foreach ($l in ($load2.FilteredOutput | Select-Object -Last 6)) { Write-Host "  $l" -ForegroundColor DarkGray }
            Write-Info "Full details: $($load2.RawLog)"
            exit 1
        }
        Write-Ok "Coder model loaded."
    } else {
        Pause-ForUser "Start your PrismML llama-server on port $coderPort, then press [Enter] to test it"
    }

    # =========================================================================
    Write-Step -Number 5 -Title "TEST THE LOCAL MODELS" `
        -What "Making sure both models answer, the coder can use tools, and everything fits in your",
              "graphics memory. The coder thinks before it answers, so its tests can take a minute or two." `
        -You  "Nothing, unless a test fails."

    $phase0Passed = $false
    while (-not $phase0Passed) {
        $swarmOk = $false
        $coderCoherent = $false
        $coderToolOk = $false
        $vramSpill = $false

        Write-Info "Checking that both models are loaded..."
        $exposed = @()
        try {
            $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/models" -TimeoutSec 10
            $exposed = @($mResp.data | ForEach-Object { $_.id })
            foreach ($name in @("local-swarm", "local-coder")) {
                if ($name -eq "local-coder" -and $coderMode -ne "lmstudio") { continue }
                if ($exposed -contains $name) { Write-Ok "$name is loaded." } else { Write-Warn "$name is not loaded." }
            }
        } catch {
            Write-Err "LM Studio is not answering on port $lmPort. Make sure it is open and its server is running."
        }

        Write-Info "Test 1 of 4: asking four scouts to answer at the same time..."
        try {
            $jobs = @()
            for ($i = 1; $i -le 4; $i++) {
                $jobs += Start-Job -ScriptBlock {
                    param($port, $idx)
                    $body = @{
                        model       = "local-swarm"
                        temperature = 0.1
                        max_tokens  = 128
                        messages    = @(@{ role = "user"; content = "Scout $idx check-in. Reply with exactly: SCOUT_${idx}_OK" })
                    } | ConvertTo-Json -Depth 5
                    $r = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/chat/completions" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 60
                    return $r.choices[0].message.content
                } -ArgumentList $lmPort, $i
            }
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $results = @($jobs | Wait-Job -Timeout 90 | Receive-Job)
            $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
            $ErrorActionPreference = $prevEap

            if ($results.Count -eq 4) {
                $swarmOk = $true
                Write-Ok "All four scouts answered."
            } else {
                Write-Warn "Only $($results.Count) of 4 scouts answered."
            }
        } catch {
            Write-Warn "The scout test failed: $($_.Exception.Message)"
        }

        $coderUrl = if ($coderMode -eq "lmstudio") { "http://127.0.0.1:$lmPort/v1/chat/completions" } else { "http://127.0.0.1:$coderPort/v1/chat/completions" }
        Write-Info "Test 2 of 4: asking the coder to write a one-line function..."
        try {
            $swC = [System.Diagnostics.Stopwatch]::StartNew()
            $bodyCoh = @{
                model       = "local-coder"
                temperature = 0.0
                max_tokens  = 4096   # room for the thinking cap plus the answer
                messages    = @(@{ role = "user"; content = "Write a 1-line Python function add(a, b) that returns a + b. No extra commentary." })
            } | ConvertTo-Json -Depth 5
            $rCoh = Invoke-RestMethod -Uri $coderUrl -Method Post -ContentType "application/json" -Body $bodyCoh -TimeoutSec 120
            $swC.Stop()
            $cohChoice = $rCoh.choices[0]
            $cohText = if ($cohChoice.message.content) { ($cohChoice.message.content).Trim() } else { "" }
            Write-Host "  The coder answered in $([math]::Round($swC.Elapsed.TotalSeconds, 1)) seconds: $cohText" -ForegroundColor White
            if ($cohText -match "def\s+add" -and $cohText -match "return") {
                $coderCoherent = $true
                Write-Ok "The coder's answer is correct."
            } elseif ($cohChoice.finish_reason -eq "length" -and ($cohText -match "def\s+add" -or $cohChoice.message.reasoning_content)) {
                Write-Warn "The coder ran out of room while thinking and did not finish its answer."
                Write-Host "  In LM Studio, open Library, My Models, the coder's gear icon, Inference, then Reasoning." -ForegroundColor Yellow
                Write-Host "  Set the token budget to $coderThink." -ForegroundColor Yellow
            } else {
                Write-Err "The coder's answer was wrong or garbled. LM Studio's runtime may be out of date: see step 3, setting 3."
            }
        } catch {
            Write-Err "The coder did not answer: $($_.Exception.Message)"
        }

        Write-Info "Test 3 of 4: checking that the coder can use tools, which it needs to edit files..."
        try {
            $bodyTool = @{
                model       = "local-coder"
                temperature = 0.0
                max_tokens  = 4096   # room for the thinking cap plus the answer
                messages    = @(
                    @{ role = "system"; content = "You are a concise coding agent. Immediately invoke the edit_file tool without lengthy prose." },
                    @{ role = "user"; content = "Update src/config.ts to set timeoutMs to 5000 using edit_file." }
                )
                tools       = @(
                    @{
                        type     = "function"
                        function = @{
                            name        = "edit_file"
                            description = "Apply a scoped edit to a file"
                            parameters  = @{
                                type       = "object"
                                properties = @{
                                    path    = @{ type = "string" }
                                    summary = @{ type = "string" }
                                }
                                required   = @("path", "summary")
                            }
                        }
                    }
                )
                tool_choice = "auto"
            } | ConvertTo-Json -Depth 10
            $rTool = Invoke-RestMethod -Uri $coderUrl -Method Post -ContentType "application/json" -Body $bodyTool -TimeoutSec 120
            $tChoice = $rTool.choices[0]
            $tMsg = $tChoice.message
            if ($tMsg.tool_calls -and $tMsg.tool_calls.Count -gt 0) {
                $coderToolOk = $true
                Write-Ok "The coder can use tools."
            } elseif ($tChoice.finish_reason -eq "length") {
                Write-Warn "The coder ran out of room while thinking. In this model's Inference tab in LM Studio, set the reasoning token budget to $coderThink."
            } else {
                Write-Warn "The coder replied with text instead of using the tool: $($tMsg.content)"
            }
        } catch {
            Write-Warn "The tool test failed: $($_.Exception.Message)"
        }

        Write-Info "Test 4 of 4: checking graphics memory..."
        try {
            $dedGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            $shrGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            Write-Info "In use: $dedGB of $($primaryGpu.VramGB) GB graphics memory, plus $shrGB GB of slower shared memory."
            if ($shrGB -gt 1.5) {
                $vramSpill = $true
                Write-Warn "Your graphics memory is full, so Windows is using slower shared memory. The models will work, but slowly."
                Write-Host "  To fix it, close games and other heavy apps, then choose Stop and Start in the HybridAI Control Panel." -ForegroundColor Yellow
            } else {
                Write-Ok "Both models fit. A little shared memory is normal."
            }
        } catch {
            Write-Info "Windows did not report memory use. To check it yourself, open Task Manager, Performance, GPU: 'Dedicated GPU memory' should stay below about 14.5 GB."
        }

        if ($swarmOk -and $coderCoherent -and $coderToolOk) {
            if ($vramSpill) {
                Write-Warn "Both models work, but they will be slow until some graphics memory is freed (see above)."
                $setupIssues += "Graphics memory is full, so the local models will be slow. Close heavy apps, then choose Stop and Start in the Control Panel."
            } else {
                Write-Ok "All four tests passed."
            }
            $phase0Passed = $true
        } else {
            Write-Host ""
            Write-Warn "At least one test did not pass. The messages above say which one."
            Write-Host "What would you like to do?" -ForegroundColor Yellow
            Write-Host "  [1] Fix it in LM Studio and test again (recommended)"
            Write-Host "  [2] Run the coder in your own PrismML llama-server instead of LM Studio (advanced)"
            Write-Host "  [3] Use a different coder model you have downloaded, such as Qwen3.5 9B or Gemma 4 12B"
            Write-Host "  [4] Continue anyway (the local models may not work)"
            $choice = Read-Host "Type 1, 2, 3 or 4 (press Enter for 1)"
            switch ($choice) {
                "2" {
                    $coderMode = "standalone"
                    $coderPort = 1235
                    $coderKey  = "local-coder"
                    $null = Invoke-LmsQuiet -Arguments @("unload", "local-coder") -LogPrefix "lms-unload" -TimeoutSeconds 30
                    Pause-ForUser "Start your PrismML llama-server on port 1235, then press [Enter] to test it"
                }
                "3" {
                    $coderMode = "lmstudio"
                    $coderPort = $lmPort
                    $null = Invoke-LmsQuiet -Arguments @("unload", "local-coder") -LogPrefix "lms-unload" -TimeoutSeconds 30
                    $downloaded = Get-LmsModelList
                    $newKey = Select-ModelKey -Models $downloaded -RoleName "the replacement coder model" -Pattern "qwen.*9b|gemma.*12b|bonsai"
                    if ($newKey) {
                        $coderKey = $newKey
                        if ($primaryGpu.VramGB -lt 20) { Disable-ModelVision -ModelKeys @($coderKey) }
                        $null = Set-ModelLoadSettings -ModelKey $coderKey -ContextLength $coderCtx -Parallel 1 -ThinkingTokens $coderThink
                        $null = Invoke-LmsQuiet -Arguments @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$coderCtx", "--parallel", "1", "--gpu", "max", "--ttl", "$ttlSec") -LogPrefix "lms-load-fallback" -TimeoutSeconds 240 -ShowDots
                    }
                }
                "4" {
                    $phase0Passed = $true
                    $setupIssues += "The local model tests in step 5 did not all pass. Fix LM Studio, then run setup again."
                }
                default {
                    Show-BionicReminderIfNeeded -Context "changing settings"
                    Pause-ForUser "Make your changes in LM Studio, then press [Enter] to test again"
                }
            }
        }
    }

    # =========================================================================
    Write-Step -Number 6 -Title "CONNECT EVERYTHING" `
        -What "Telling OpenCode about the two models, and adding rules that teach your main AI when to",
              "hand work to them. The rules apply to every project on this PC. Rules you wrote yourself",
              "are kept. Your OpenCode settings file is replaced, and a backup is saved next to it." `
        -You  "Nothing."

    $ocDir = Join-Path $env:USERPROFILE ".config\opencode"
    New-Item -ItemType Directory -Force -Path $ocDir | Out-Null

    $coderProviderRef = if ($coderMode -eq "lmstudio") { "lmstudio/local-coder" } else { "bonsai-standalone/local-coder" }

    # OpenCode lists LM Studio models by their base key only (e.g. qwen3.5-4b), so the
    # local-swarm / local-coder identifiers must be declared or every subagent fails with
    # "Model unavailable". Limits match the loaded context; the default guess is 200K.
    # Sampling goes here because OpenCode 2 does not send the values set in an agent file.
    # Scouts answer as well without thinking and ~5x faster; the coder and reviewer need it.
    $swarmModelDef = [ordered]@{
        name  = "Local Swarm ($swarmKey)"
        limit = [ordered]@{ context = $scoutCtx; output = 4096 }
        body  = [ordered]@{ temperature = 0.1; reasoning_effort = "none" }
    }
    $coderModelDef = [ordered]@{
        name  = "Local Coder ($coderKey)"
        limit = [ordered]@{ context = $coderCtx; output = 6144 }
        body  = [ordered]@{ temperature = 0.6 }   # 0.1 makes it repeat the same command
    }

    # T3 Code runs every delegated task on OpenCode's default "build" agent. These extras take
    # up more than half of its starting prompt and the local models do not use them.
    $buildDeny = @(foreach ($action in @("execute", "generate_image", "generate_video", "classify", "automation*", "opencode*", "skill")) {
        [ordered]@{ action = $action; resource = "*"; effect = "deny" }
    })

    $lmModels = [ordered]@{ "local-swarm" = $swarmModelDef }
    if ($coderMode -eq "lmstudio") { $lmModels["local-coder"] = $coderModelDef }

    $providersBlock = [ordered]@{
        lmstudio = [ordered]@{
            settings = [ordered]@{
                baseURL = "http://127.0.0.1:$lmPort/v1"
            }
            models   = $lmModels
        }
    }
    if ($coderMode -ne "lmstudio") {
        $providersBlock["bonsai-standalone"] = [ordered]@{
            name     = "Bonsai (standalone llama-server)"
            package  = "@opencode/ai/providers/openai-compatible"
            settings = [ordered]@{
                baseURL = "http://127.0.0.1:$coderPort/v1"
            }
            models   = [ordered]@{ "local-coder" = $coderModelDef }
        }
    }

    $ocConfigObj = [ordered]@{
        '$schema'   = "https://opencode.ai/config.json"
        small_model = "lmstudio/local-swarm"
        providers   = $providersBlock
        compaction  = [ordered]@{
            auto   = $true
            # Must stay well below the 16K window, or compaction cannot free any room
            keep   = [ordered]@{ tokens = 4000 }
            buffer = "20%"
        }
        agents      = [ordered]@{
            build           = [ordered]@{ permissions = $buildDeny }
            compaction      = [ordered]@{ model = "lmstudio/local-swarm" }
            "swarm-scout"   = [ordered]@{ model = "lmstudio/local-swarm" }
            "test-triage"   = [ordered]@{ model = "lmstudio/local-swarm" }
            "local-coder"   = [ordered]@{ model = $coderProviderRef }
            "diff-reviewer" = [ordered]@{ model = $coderProviderRef }
        }
    }

    $ocConfigPath = Join-Path $ocDir "opencode.jsonc"
    if (Test-Path $ocConfigPath) {
        $bak = "$ocConfigPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $ocConfigPath $bak -Force
        Write-Info "Your old OpenCode settings were replaced. Backup: $bak"
    }
    Write-Utf8NoBom -Path $ocConfigPath -Content ($ocConfigObj | ConvertTo-Json -Depth 8)
    Write-Ok "OpenCode is set up to use both models."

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
    Invoke-ChildScript -Path $syncScriptInstalled -Arguments @("-RepoUrl", $RulesRepoUrl, "-CoderProviderRef", $coderProviderRef)
    if ($script:ChildExitCode -ne 0) {
        Write-Err "Some AI rules could not be added (code $($script:ChildExitCode)). See the message above."
        $setupIssues += "Some AI rules were not added. Choose [5] Sync AI Rules in the Control Panel to try again."
    }

    if (Get-Command opencode -ErrorAction SilentlyContinue) {
        Write-Info "Checking that OpenCode can see both models..."
        $null = Invoke-NativeSafe -FilePath "opencode" -Arguments @("reload")
        $ocRes = Invoke-NativeSafe -FilePath "opencode" -Arguments @("models")
        foreach ($ref in @("lmstudio/local-swarm", $coderProviderRef)) {
            if (@($ocRes.Output | ForEach-Object { $_.Trim() }) -contains $ref) {
                Write-Ok "OpenCode can see $ref."
            } else {
                Write-Err "OpenCode cannot see $ref, so it cannot use that model."
                $setupIssues += "OpenCode cannot see $ref. Make sure LM Studio is running, then run setup again."
            }
        }
    } else {
        Write-Err "OpenCode is not installed, so the scouts and the coder cannot work."
        $setupIssues += "OpenCode is missing. Install it from https://opencode.ai, then run setup again."
    }

    # =========================================================================
    Write-Step -Number 7 -Title "SIGN IN TO T3 CODE" `
        -What "T3 Code is the app you will work in. Setup opens it for you." `
        -You  "Sign in to $overseer and change two settings in T3 Code, listed below."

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
    Write-Host "  2. Turn on the local models" -ForegroundColor White
    Write-Host "       Under Providers, turn on OpenCode, then click 'Refresh provider status'." -ForegroundColor Gray
    Write-Host "       $overseer and OpenCode should both show as connected." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  3. Let a local model write chat titles and commit messages" -ForegroundColor White
    Write-Host "       This saves a little of your $overseer limit. Under Threads, find 'Text generation model':" -ForegroundColor Gray
    Write-Host "         Endpoint: http://127.0.0.1:$lmPort/v1" -ForegroundColor Gray
    Write-Host "         Model ID: local-swarm" -ForegroundColor Gray
    Pause-ForUser "When you are signed in and both show as connected, press [Enter]"

    # =========================================================================
    Write-Step -Number 8 -Title "FINISHING TOUCHES" `
        -What "Installing the HybridAI Control Panel, a small menu that starts and stops the models." `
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
        coderMode        = $coderMode
        coderPort        = $coderPort
        coderModelKey    = $coderKey
        coderCtx         = $coderCtx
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
        -What "Checking the whole setup once more: apps, graphics memory, AI rules and both models." `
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
| Tier 1 (local-swarm) | $swarmKey (ctx=$swarmCtx, ttl=${ttlSec}s) |
| Tier 2 (local-coder) | $coderKey (mode=$coderMode, port=$coderPort, ctx=$coderCtx, ttl=${ttlSec}s) |
| Tier 3 (Overseer) | $overseerDetail |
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
    Write-Host "       Use a local scout (OpenCode, model lmstudio/local-swarm) to list the main files in this project." -ForegroundColor Green
    Write-Host "  3. To try the coder, paste this and fill in the blanks:" -ForegroundColor White
    Write-Host "       Use the local coder (OpenCode, model $coderProviderRef) to change ___ in the file ___." -ForegroundColor Green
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
