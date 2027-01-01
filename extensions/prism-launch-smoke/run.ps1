$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:GameProcess = $null
$script:CreatedInstancePath = $null
$script:Result = [ordered]@{
    schemaVersion = 1
    status = 'failed'
    summary = 'Benchmark did not complete.'
    startedAtUtc = [DateTime]::UtcNow.ToString('o')
    finishedAtUtc = $null
    sourceInstanceId = $env:MBL_SELECTED_INSTANCE_ID
    createdInstanceId = $null
    createdInstanceName = $null
    provisioned = $false
    launchSucceeded = $false
    gameWindowDetected = $false
    resourcesReadyDetected = $false
    resourceReadyDetection = $null
    gameProcessId = $null
    gameProcessClosed = $false
    metrics = [ordered]@{
        provision_seconds = $null
        window_seconds = $null
        resources_ready_seconds = $null
        ready_after_window_seconds = $null
        game_close_seconds = $null
        total_seconds = $null
    }
    artifacts = @()
    warnings = @()
}

function Write-Log {
    param([string]$Message)
    Write-Output ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Message)
}

function Write-Result {
    param([string]$Path)
    $script:Result.finishedAtUtc = [DateTime]::UtcNow.ToString('o')
    $json = $script:Result | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
}

function Read-SharedText {
    param([string]$Path)
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object System.IO.StreamReader($stream)
        try { return $reader.ReadToEnd() }
        finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Copy-InstanceTree {
    param([string]$Source, [string]$Destination)

    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Source instance contains a reparse point or symbolic link: $($item.FullName). The extension refuses to follow links."
        }
        $target = Join-Path $Destination $item.Name
        if ($item.PSIsContainer) {
            Copy-InstanceTree -Source $item.FullName -Destination $target
        }
        else {
            Copy-Item -LiteralPath $item.FullName -Destination $target
        }
    }
}

function Set-IniValue {
    param([string]$Path, [string]$Key, [string]$Value)

    $lines = New-Object 'System.Collections.Generic.List[string]'
    $found = $false
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=')) {
            if (-not $found) {
                $lines.Add($Key + '=' + $Value)
                $found = $true
            }
        }
        else {
            $lines.Add($line)
        }
    }
    if (-not $found) { $lines.Add($Key + '=' + $Value) }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), [System.Text.UTF8Encoding]::new($false))
}

function Find-TargetGameProcess {
    param([string]$InstancePath, [string]$InstanceId)

    $needle = [System.IO.Path]::GetFullPath($InstancePath).TrimEnd('\')
    $forwardNeedle = $needle.Replace('\', '/')
    $found = Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
        ($_.Name -ieq 'javaw.exe' -or $_.Name -ieq 'java.exe') -and
        $_.CommandLine -and (
            $_.CommandLine.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $_.CommandLine.IndexOf($forwardNeedle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $_.CommandLine.IndexOf($InstanceId, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        )
    } | Select-Object -First 1

    if ($null -eq $found) { return $null }
    return Get-Process -Id ([int]$found.ProcessId) -ErrorAction SilentlyContinue
}

function Close-TargetGameProcess {
    if ($null -eq $script:GameProcess) { return }
    try {
        $script:GameProcess.Refresh()
        if ($script:GameProcess.HasExited) { return }
        if ($script:GameProcess.MainWindowHandle -ne [IntPtr]::Zero) {
            [void]$script:GameProcess.CloseMainWindow()
        }
        if (-not $script:GameProcess.WaitForExit(15000)) {
            Write-Log "The game did not close normally within 15 seconds; stopping only the detected test Java process."
            $script:GameProcess.Kill()
            [void]$script:GameProcess.WaitForExit(10000)
        }
    }
    catch {
        Write-Log "Warning while closing test game process: $($_.Exception.Message)"
    }
}

$overallWatch = [System.Diagnostics.Stopwatch]::StartNew()
$provisionWatch = [System.Diagnostics.Stopwatch]::StartNew()
$launchWatch = $null
$windowDetectedAt = $null
$gameLogPath = $null
$targetInstanceId = $null

try {
    if ([string]::IsNullOrWhiteSpace($env:MBL_SETTINGS_PATH) -or -not (Test-Path -LiteralPath $env:MBL_SETTINGS_PATH)) {
        throw 'The host did not provide a readable settings snapshot.'
    }
    if ([string]::IsNullOrWhiteSpace($env:MBL_SELECTED_INSTANCE_ID)) {
        throw 'Select a Prism profile on the Instances tab before running this extension.'
    }

    $settings = Get-Content -LiteralPath $env:MBL_SETTINGS_PATH -Raw | ConvertFrom-Json
    $prismExecutable = [string]$settings.PrismExecutable
    $dataRoot = [string]$settings.PrismDataRoot
    if (-not (Test-Path -LiteralPath $prismExecutable -PathType Leaf)) {
        throw "Prism Launcher executable was not found: $prismExecutable"
    }
    if (-not (Test-Path -LiteralPath $dataRoot -PathType Container)) {
        throw "Prism data root was not found: $dataRoot"
    }

    $instancesRoot = [System.IO.Path]::GetFullPath((Join-Path $dataRoot 'instances')).TrimEnd('\') + '\'
    if (-not (Test-Path -LiteralPath $instancesRoot -PathType Container)) {
        throw "The selected Prism data root does not contain an instances directory: $instancesRoot"
    }

    $sourceId = [string]$env:MBL_SELECTED_INSTANCE_ID
    if ($sourceId -match '[\\/:]' -or $sourceId -eq '.' -or $sourceId -eq '..') {
        throw 'Selected Prism instance ID contains an invalid path character.'
    }
    $sourcePath = [System.IO.Path]::GetFullPath((Join-Path $instancesRoot $sourceId))
    if (-not $sourcePath.StartsWith($instancesRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'Selected profile path is outside the Prism instances directory.'
    }
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Container)) {
        throw "Selected Prism profile does not exist: $sourcePath"
    }

    $sourceCfg = Join-Path $sourcePath 'instance.cfg'
    $sourcePack = Join-Path $sourcePath 'mmc-pack.json'
    if (-not (Test-Path -LiteralPath $sourceCfg -PathType Leaf) -or -not (Test-Path -LiteralPath $sourcePack -PathType Leaf)) {
        throw 'Selected folder is not a complete Prism instance (instance.cfg or mmc-pack.json is missing).'
    }

    $pack = Get-Content -LiteralPath $sourcePack -Raw | ConvertFrom-Json
    $fabric = @($pack.components | Where-Object { $_.uid -eq 'net.fabricmc.fabric-loader' } | Select-Object -First 1)
    $minecraft = @($pack.components | Where-Object { $_.uid -eq 'net.minecraft' } | Select-Object -First 1)
    if ($fabric.Count -eq 0) {
        throw 'The selected profile does not declare a Fabric Loader component. Choose a Fabric profile.'
    }

    $sourceName = 'Prism profile ' + $sourceId
    foreach ($line in [System.IO.File]::ReadAllLines($sourceCfg)) {
        if ($line -match '^\s*name\s*=(.*)$') { $sourceName = $Matches[1].Trim(); break }
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetInstanceId = "mbl-smoke-$stamp-$suffix"
    $targetName = "MBL Smoke - $sourceName - $stamp"
    $targetPath = Join-Path $instancesRoot $targetInstanceId
    if (Test-Path -LiteralPath $targetPath) {
        throw "Refusing to overwrite existing Prism instance folder: $targetPath"
    }

    Write-Log "Provisioning a new test instance from '$sourceName' ($sourceId)."
    Write-Log "Source is read-only. New instance folder: $targetPath"
    Copy-InstanceTree -Source $sourcePath -Destination $targetPath
    $script:CreatedInstancePath = $targetPath

    $targetCfg = Join-Path $targetPath 'instance.cfg'
    Set-IniValue -Path $targetCfg -Key 'name' -Value $targetName
    Set-IniValue -Path $targetCfg -Key 'uuid' -Value ([guid]::NewGuid().ToString())
    Set-IniValue -Path $targetCfg -Key 'totalTimePlayed' -Value '0'
    Set-IniValue -Path $targetCfg -Key 'lastTimePlayed' -Value '0'
    Set-IniValue -Path $targetCfg -Key 'lastLaunchTime' -Value '0'

    $gameRoot = Join-Path $targetPath 'minecraft'
    if (-not (Test-Path -LiteralPath $gameRoot -PathType Container)) {
        $gameRoot = Join-Path $targetPath '.minecraft'
    }
    foreach ($transientFolder in @('logs', 'crash-reports')) {
        $transientPath = Join-Path $gameRoot $transientFolder
        if (Test-Path -LiteralPath $transientPath) {
            Remove-Item -LiteralPath $transientPath -Recurse -Force
        }
    }

    $provisionWatch.Stop()
    $script:Result.provisioned = $true
    $script:Result.createdInstanceId = $targetInstanceId
    $script:Result.createdInstanceName = $targetName
    $script:Result.metrics.provision_seconds = [math]::Round($provisionWatch.Elapsed.TotalSeconds, 3)
    Write-Log ("Provision complete in {0:N2}s. Minecraft {1}; Fabric Loader {2}." -f $provisionWatch.Elapsed.TotalSeconds, $minecraft[0].version, $fabric[0].version)

    $launchTimeout = 180
    $resourceTimeout = 300
    $stableSeconds = 8
    $fallbackSeconds = 45
    if ($env:MBL_LAUNCH_TIMEOUT_SECONDS) { $launchTimeout = [int]$env:MBL_LAUNCH_TIMEOUT_SECONDS }
    if ($env:MBL_RESOURCE_TIMEOUT_SECONDS) { $resourceTimeout = [int]$env:MBL_RESOURCE_TIMEOUT_SECONDS }
    if ($env:MBL_RESOURCE_STABLE_SECONDS) { $stableSeconds = [int]$env:MBL_RESOURCE_STABLE_SECONDS }
    if ($env:MBL_RESOURCE_FALLBACK_SECONDS) { $fallbackSeconds = [int]$env:MBL_RESOURCE_FALLBACK_SECONDS }

    $cliArguments = '-d "' + $dataRoot + '" -l "' + $targetInstanceId + '"'
    Write-Log "Starting Prism CLI for cloned instance $targetInstanceId."
    $launchWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $launcherProcess = Start-Process -FilePath $prismExecutable -ArgumentList $cliArguments -PassThru
    $script:Result.launchSucceeded = $true
    Write-Log "Prism Launcher process started (PID $($launcherProcess.Id)). Waiting for the test Java window."

    $launchDeadline = (Get-Date).AddSeconds($launchTimeout)
    while ((Get-Date) -lt $launchDeadline) {
        $script:GameProcess = Find-TargetGameProcess -InstancePath $targetPath -InstanceId $targetInstanceId
        if ($null -ne $script:GameProcess) {
            $script:GameProcess.Refresh()
            if ($script:GameProcess.MainWindowHandle -ne [IntPtr]::Zero -and -not [string]::IsNullOrWhiteSpace($script:GameProcess.MainWindowTitle)) {
                $script:Result.gameWindowDetected = $true
                $script:Result.gameProcessId = $script:GameProcess.Id
                $script:Result.metrics.window_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds, 3)
                $windowDetectedAt = Get-Date
                Write-Log "Minecraft window detected: '$($script:GameProcess.MainWindowTitle)' (PID $($script:GameProcess.Id))."
                break
            }
        }
        Start-Sleep -Seconds 1
    }

    if (-not $script:Result.gameWindowDetected) {
        throw "Minecraft window was not detected within $launchTimeout seconds. The clone is retained at $targetPath."
    }

    $candidateLogs = @(
        (Join-Path $gameRoot 'logs\latest.log'),
        (Join-Path $gameRoot 'logs/latest.log')
    )
    $gameLogPath = $candidateLogs | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $gameLogPath) {
        $gameLogPath = $candidateLogs[0]
        Write-Log 'latest.log is not present yet; waiting for the client to create it.'
    }

    $resourceDeadline = (Get-Date).AddSeconds($resourceTimeout)
    $resourceMarkerSeen = $false
    $lastObservedLength = -1L
    $lastObservedWrite = [datetime]::MinValue
    $lastLogChangeAt = Get-Date
    $resourceReady = $false
    $detection = $null

    Write-Log "Waiting for a ResourceManager reload marker and a $stableSeconds-second stable log interval."
    while ((Get-Date) -lt $resourceDeadline) {
        $script:GameProcess.Refresh()
        if ($script:GameProcess.HasExited) {
            throw 'The Minecraft process exited before resource readiness was detected.'
        }

        if (Test-Path -LiteralPath $gameLogPath -PathType Leaf) {
            $info = Get-Item -LiteralPath $gameLogPath
            if ($info.Length -ne $lastObservedLength -or $info.LastWriteTimeUtc -ne $lastObservedWrite) {
                $lastObservedLength = $info.Length
                $lastObservedWrite = $info.LastWriteTimeUtc
                $lastLogChangeAt = Get-Date
            }
            try {
                $text = Read-SharedText -Path $gameLogPath
                if ($text -match '(?i)Reloading ResourceManager|Preparing resource reload|Reloading resources') {
                    $resourceMarkerSeen = $true
                }
            }
            catch {
                Write-Log "Log file is temporarily unavailable: $($_.Exception.Message)"
            }
        }

        $stableFor = ((Get-Date) - $lastLogChangeAt).TotalSeconds
        if ($resourceMarkerSeen -and $stableFor -ge $stableSeconds) {
            $resourceReady = $true
            $detection = 'resource-manager-log-marker-and-stable-log'
            break
        }

        $windowElapsed = ((Get-Date) - $windowDetectedAt).TotalSeconds
        if (-not $resourceMarkerSeen -and $windowElapsed -ge $fallbackSeconds -and $stableFor -ge $stableSeconds) {
            $resourceReady = $true
            $detection = 'fallback-window-visible-and-stable-log-no-resource-marker'
            $script:Result.warnings += 'No ResourceManager reload marker was found; resource readiness used the longer stable-log fallback.'
            break
        }
        Start-Sleep -Seconds 1
    }

    if (-not $resourceReady) {
        throw "Resource readiness was not detected within $resourceTimeout seconds. The test game will be closed; the cloned instance is retained."
    }

    $launchWatch.Stop()
    $script:Result.resourcesReadyDetected = $true
    $script:Result.resourceReadyDetection = $detection
    $script:Result.metrics.resources_ready_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds, 3)
    $script:Result.metrics.ready_after_window_seconds = [math]::Round(((Get-Date) - $windowDetectedAt).TotalSeconds, 3)
    $script:Result.status = 'passed'
    $script:Result.summary = 'A cloned Fabric Prism profile was provisioned, launched, reached a visible Minecraft window, and met the configured resource-ready detection rule.'
    Write-Log ("Resource-ready condition detected at {0:N2}s after CLI launch ({1})." -f $launchWatch.Elapsed.TotalSeconds, $detection)
}
catch {
    $script:Result.status = 'failed'
    $script:Result.summary = $_.Exception.Message
    Write-Log "FAIL: $($_.Exception.Message)"
}
finally {
    if ($null -ne $script:GameProcess) {
        $closeWatch = [System.Diagnostics.Stopwatch]::StartNew()
        Close-TargetGameProcess
        $closeWatch.Stop()
        $script:Result.metrics.game_close_seconds = [math]::Round($closeWatch.Elapsed.TotalSeconds, 3)
        try {
            $script:GameProcess.Refresh()
            $script:Result.gameProcessClosed = $script:GameProcess.HasExited
        }
        catch { $script:Result.gameProcessClosed = $true }
    }
    if ($gameLogPath -and (Test-Path -LiteralPath $gameLogPath)) {
        $script:Result.artifacts += $gameLogPath
    }
    if ($script:CreatedInstancePath) {
        $script:Result.artifacts += (Join-Path $script:CreatedInstancePath 'instance.cfg')
    }
    $overallWatch.Stop()
    $script:Result.metrics.total_seconds = [math]::Round($overallWatch.Elapsed.TotalSeconds, 3)
    try {
        Write-Result -Path $env:MBL_RESULT_PATH
    }
    catch {
        Write-Log "Could not write result JSON: $($_.Exception.Message)"
    }
}

if ($script:Result.status -eq 'passed') { exit 0 } else { exit 1 }
