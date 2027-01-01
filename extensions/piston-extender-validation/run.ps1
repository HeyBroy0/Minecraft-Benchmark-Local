$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:GameProcess = $null
$script:BridgeClient = $null
$script:Result = [ordered]@{
    schemaVersion = 1
    status = 'failed'
    summary = 'Piston extender validation did not complete.'
    startedAtUtc = [DateTime]::UtcNow.ToString('o')
    finishedAtUtc = $null
    sourceInstanceId = $env:MBL_SELECTED_INSTANCE_ID
    instanceMode = $env:MBL_SELECTED_INSTANCE_MODE
    instanceId = $null
    worldName = $null
    gameProcessId = $null
    gameProcessClosed = $false
    timingMode = 'server-tick-scoreboard'
    checks = [ordered]@{}
    observations = [ordered]@{}
    measurements = [ordered]@{}
    warnings = @()
    artifacts = @()
}

function Log([string]$Message) {
    Write-Output ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Message)
}
function Read-SharedText([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $reader = New-Object IO.StreamReader($fs)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $fs.Dispose() }
}
function Copy-Tree([string]$Source,[string]$Destination) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    foreach ($entry in Get-ChildItem -LiteralPath $Source -Force) {
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Refusing to follow a link in profile: $($entry.FullName)" }
        $target = Join-Path $Destination $entry.Name
        if ($entry.PSIsContainer) { Copy-Tree $entry.FullName $target } else { Copy-Item -LiteralPath $entry.FullName -Destination $target }
    }
}
function Get-ProfileName([string]$Cfg,[string]$Fallback) {
    foreach ($line in [IO.File]::ReadAllLines($Cfg)) { if ($line -match '^\s*name\s*=(.*)$') { return $Matches[1].Trim() } }
    return $Fallback
}
function Set-Option([string]$Path,[string]$Key,[string]$Value) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $found = $false
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*[:=]')) {
                if (-not $found) { $lines.Add($Key + ':' + $Value); $found = $true }
            } else { $lines.Add($line) }
        }
    }
    if (-not $found) { $lines.Add($Key + ':' + $Value) }
    [IO.File]::WriteAllLines($Path,$lines.ToArray(),[Text.UTF8Encoding]::new($false))
}
function Set-Cfg([string]$Path,[string]$Key,[string]$Value) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $found = $false
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=')) {
            if (-not $found) { $lines.Add($Key + '=' + $Value); $found = $true }
        } else { $lines.Add($line) }
    }
    if (-not $found) { $lines.Add($Key + '=' + $Value) }
    [IO.File]::WriteAllLines($Path,$lines.ToArray(),[Text.UTF8Encoding]::new($false))
}
function Download-File([string]$Url,[string]$Path) {
    Log "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing
    if (-not (Test-Path -LiteralPath $Path) -or (Get-Item $Path).Length -lt 1024) { throw "Download failed or file is unexpectedly small: $Url" }
}
function Ensure-Mod([string]$Mods,[string]$Name,[string]$Url) {
    New-Item -ItemType Directory -Path $Mods -Force | Out-Null
    if (-not (Get-ChildItem -LiteralPath $Mods -Filter "*$Name*.jar" -ErrorAction SilentlyContinue)) {
        $target = Join-Path $Mods $Name
        Download-File $Url $target
    }
}
function Get-Block([int]$X,[int]$Y,[int]$Z) {
    $command = "world.getBlock($X,$Y,$Z)"
    $script:BridgeWriter.WriteLine($command)
    $value = $script:BridgeReader.ReadLine()
    if ([string]::IsNullOrWhiteSpace($value)) { return 'minecraft:air' }
    return $value.Trim()
}
function Bridge-Send([string]$Command) {
    $script:BridgeWriter.WriteLine($Command)
}
function Wait-ForBridge([int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $client = New-Object Net.Sockets.TcpClient
            $client.ReceiveTimeout = 5000
            $client.SendTimeout = 5000
            $client.Connect('127.0.0.1',4711)
            $script:BridgeClient = $client
            $stream = $client.GetStream()
            $script:BridgeWriter = New-Object IO.StreamWriter($stream,[Text.UTF8Encoding]::new($false)) 
            $script:BridgeWriter.AutoFlush = $true
            $script:BridgeReader = New-Object IO.StreamReader($stream,[Text.UTF8Encoding]::new($false))
            return
        } catch { Start-Sleep -Milliseconds 500 }
    }
    throw 'MCAPIBridge did not open its local port 4711 before timeout.'
}
function Wait-ForWindow([string]$InstancePath,[int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $needle = [IO.Path]::GetFullPath($InstancePath).TrimEnd('\')
    while ((Get-Date) -lt $deadline) {
        $found = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -ieq 'javaw.exe' -or $_.Name -ieq 'java.exe') -and $_.CommandLine -and
            ($_.CommandLine.IndexOf($needle,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_.CommandLine.IndexOf($needle.Replace('\','/'),[StringComparison]::OrdinalIgnoreCase) -ge 0)
        } | Select-Object -First 1
        if ($found) {
            $p = Get-Process -Id ([int]$found.ProcessId) -ErrorAction SilentlyContinue
            if ($p -and $p.MainWindowHandle -ne [IntPtr]::Zero -and $p.MainWindowTitle) { $script:GameProcess = $p; return }
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'Minecraft window was not detected.'
}
function Wait-LogMarker([string]$LogPath,[string]$Marker,[int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ((Read-SharedText $LogPath).Contains($Marker)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}
function Get-TickCount([string]$LogPath) {
    $before = (Read-SharedText $LogPath).Length
    Bridge-Send 'server.runCommand(scoreboard players get #mbl_ticks mbl_clock)'
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        $current = Read-SharedText $LogPath
        if ($current.Length -gt $before) {
            $tail = $current.Substring($before)
            $matches = [regex]::Matches($tail, '(?:score of #mbl_ticks is|#mbl_ticks has) ([0-9]+)(?: \[mbl_clock\])?')
            if ($matches.Count -gt 0) { return [int]$matches[$matches.Count - 1].Groups[1].Value }
        }
        Start-Sleep -Milliseconds 20
    }
    throw 'Could not read the datapack server tick counter from latest.log.'
}
function Wait-ForTick([int]$Target,[string]$LogPath,[int]$TimeoutSeconds=30) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $observed = -1
    while ((Get-Date) -lt $deadline) {
        $observed = Get-TickCount $LogPath
        if ($observed -ge $Target) { return $observed }
        Start-Sleep -Milliseconds 20
    }
    throw "Timed out waiting for server tick $Target; last observed $observed."
}
function Assert-LeverState([string]$Name,[bool]$Powered,[string]$LogPath) {
    $token = 'MBL_LEVER_' + [guid]::NewGuid().ToString('N')
    $state = if ($Powered) { 'true' } else { 'false' }
    Bridge-Send "server.runCommand(execute if block 24 -32 118 minecraft:lever[powered=$state] run say $token)"
    $passed = Wait-LogMarker $LogPath $token 4
    $script:Result.observations[$Name] = [ordered]@{ expectedPowered = $Powered; passed = $passed }
    return $passed
}
function Assert-Block([string]$Name,[int]$X,[int]$Y,[int]$Z,[string]$Expected) {
    $actual = Get-Block $X $Y $Z
    $script:Result.observations[$Name] = [ordered]@{ position = "$X $Y $Z"; expected = $Expected; actual = $actual; passed = ($actual -eq $Expected) }
    return ($actual -eq $Expected)
}
function Assert-NoDiamond([string]$Name,[int]$FromZ,[int]$ToZ) {
    $found = @()
    for ($z=$FromZ; $z -ge $ToZ; $z--) {
        $block = Get-Block 24 -30 $z
        if ($block -eq 'minecraft:diamond_block') { $found += $z }
    }
    $script:Result.observations[$Name] = [ordered]@{ scanned = "24 -30 $FromZ through 24 -30 $ToZ"; diamondBlockZ = $found; passed = ($found.Count -eq 0) }
    return ($found.Count -eq 0)
}
function Close-TestGame {
    if ($null -eq $script:GameProcess) { return }
    try {
        $script:GameProcess.Refresh()
        if (-not $script:GameProcess.HasExited) {
            if ($script:GameProcess.MainWindowHandle -ne [IntPtr]::Zero) { [void]$script:GameProcess.CloseMainWindow() }
            if (-not $script:GameProcess.WaitForExit(15000)) { $script:GameProcess.Kill(); [void]$script:GameProcess.WaitForExit(10000) }
        }
        $script:Result.gameProcessClosed = $script:GameProcess.HasExited
    } catch { $script:Result.warnings += "Game shutdown: $($_.Exception.Message)" }
}

$watch = [Diagnostics.Stopwatch]::StartNew()
$provisionWatch = [Diagnostics.Stopwatch]::StartNew()
$gameRoot = $null
$instancePath = $null
$instanceId = $null
$worldFolder = $null
$gameLog = $null
$testSucceeded = $false

try {
    if (-not $env:MBL_SETTINGS_PATH -or -not (Test-Path $env:MBL_SETTINGS_PATH)) { throw 'Host settings snapshot is missing.' }
    $settings = Get-Content -LiteralPath $env:MBL_SETTINGS_PATH -Raw | ConvertFrom-Json
    $prismExe = [string]$settings.PrismExecutable
    $dataRoot = [string]$settings.PrismDataRoot
    if (-not (Test-Path -LiteralPath $prismExe -PathType Leaf)) { throw 'Prism Launcher executable is not configured.' }
    $instancesRoot = Join-Path $dataRoot 'instances'
    if (-not (Test-Path -LiteralPath $instancesRoot -PathType Container)) { throw 'Prism instances folder is missing.' }

    Add-Type -AssemblyName System.Windows.Forms
    $worldDialog = New-Object Windows.Forms.OpenFileDialog
    $worldDialog.Title = 'Select Fastest piston extender.zip'
    $worldDialog.Filter = 'Minecraft world archive (*.zip)|*.zip'
    $worldDialog.CheckFileExists = $true
    if ($worldDialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'World archive selection was cancelled.' }
    $worldArchive = $worldDialog.FileName
    $script:Result.artifacts += $worldArchive

    $mode = [string]$env:MBL_SELECTED_INSTANCE_MODE
    if ($mode -eq 'built-in' -or [string]::IsNullOrWhiteSpace($env:MBL_SELECTED_INSTANCE_ID)) {
        $instanceId = 'mbl-piston-263-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,6)
        $instancePath = Join-Path $instancesRoot $instanceId
        New-Item -ItemType Directory -Path (Join-Path $instancePath 'minecraft\mods') -Force | Out-Null
        @'
{
  "formatVersion": 1,
  "components": [
    { "uid": "net.minecraft", "version": "26.3" },
    { "uid": "net.fabricmc.fabric-loader", "version": "0.20.1" }
  ]
}
'@ | Set-Content -LiteralPath (Join-Path $instancePath 'mmc-pack.json') -Encoding UTF8
        @"
name=MBL Piston Extender 26.3
InstanceType=OneSix
iconKey=default
"@ | Set-Content -LiteralPath (Join-Path $instancePath 'instance.cfg') -Encoding UTF8
        $script:Result.instanceMode = 'built-in'
        $script:Result.warnings += 'Built-in profile created with Minecraft 26.3 and Fabric Loader 0.20.1. Gluon and Fabric API are added as mods.'
    }
    else {
        $sourceId = [string]$env:MBL_SELECTED_INSTANCE_ID
        if ($sourceId -match '[\\/:]' -or $sourceId -in @('.','..')) { throw 'Invalid selected Prism instance ID.' }
        $sourcePath = Join-Path $instancesRoot $sourceId
        if (-not (Test-Path -LiteralPath $sourcePath -PathType Container)) { throw 'Selected Prism profile no longer exists.' }
        $sourcePack = Get-Content -LiteralPath (Join-Path $sourcePath 'mmc-pack.json') -Raw | ConvertFrom-Json
        $components = @($sourcePack.components)
        $mc = @($components | Where-Object uid -eq 'net.minecraft' | Select-Object -First 1)
        $fabric = @($components | Where-Object uid -eq 'net.fabricmc.fabric-loader' | Select-Object -First 1)
        if ($mc.Count -eq 0 -or $fabric.Count -eq 0 -or $mc[0].version -ne '26.3') { throw 'Selected profile must be Minecraft 26.3 with Fabric Loader. Use Built-in or select a compatible Fabric 26.3 profile.' }
        if ($mode -eq 'copy') {
            $instanceId = $sourceId + '-mbl-' + [guid]::NewGuid().ToString('N').Substring(0,6)
            $instancePath = Join-Path $instancesRoot $instanceId
            Copy-Tree $sourcePath $instancePath
            Set-Cfg (Join-Path $instancePath 'instance.cfg') 'name' ((Get-ProfileName (Join-Path $sourcePath 'instance.cfg') $sourceId) + ' - MBL Piston Test')
            Set-Cfg (Join-Path $instancePath 'instance.cfg') 'uuid' ([guid]::NewGuid().ToString())
            $script:Result.instanceMode = 'copy'
        } else {
            $instanceId = $sourceId
            $instancePath = $sourcePath
            $script:Result.instanceMode = 'use'
            $script:Result.warnings += 'Use mode installs the automation bridge and world into the selected profile.'
        }
    }

    $gameRoot = Join-Path $instancePath 'minecraft'
    if (-not (Test-Path -LiteralPath $gameRoot -PathType Container)) { $gameRoot = Join-Path $instancePath '.minecraft' }
    if (-not (Test-Path -LiteralPath $gameRoot -PathType Container)) { New-Item -ItemType Directory -Path $gameRoot -Force | Out-Null }
    $mods = Join-Path $gameRoot 'mods'
    New-Item -ItemType Directory -Path $mods -Force | Out-Null

    # Keep the run quiet and prevent narrator speech from obscuring the test.
    $optionsPath = Join-Path $gameRoot 'options.txt'
    Set-Option $optionsPath 'narrator' '0'
    Set-Option $optionsPath 'soundCategory_master' '0.0'
    $script:Result.observations.clientSettings = [ordered]@{
        narrator = 'disabled'
        masterVolume = '0.0'
        optionsFile = $optionsPath
    }
    Log 'Disabled narrator and set master volume to zero.'

    $bridgeVersion = Invoke-RestMethod -Uri 'https://api.modrinth.com/v2/version/yPBGX7LO'
    $bridgeFile = @($bridgeVersion.files | Where-Object primary | Select-Object -First 1)
    if ($bridgeFile.Count -eq 0) { $bridgeFile = @($bridgeVersion.files | Select-Object -First 1) }
    if ($bridgeFile.Count -eq 0) { throw 'Could not resolve the MCAPIBridge 26.3 Fabric file.' }
    Ensure-Mod $mods 'mcapibridge-26.3.jar' $bridgeFile[0].url

    if ($script:Result.instanceMode -eq 'built-in') {
        $apiUri = 'https://api.modrinth.com/v2/project/P7dR8mSH/version?game_versions=%5B%2226.3%22%5D&loaders=%5B%22fabric%22%5D'
        $apiVersions = Invoke-RestMethod -Uri $apiUri
        $apiFile = @($apiVersions[0].files | Where-Object primary | Select-Object -First 1)
        if ($apiFile.Count -eq 0) { $apiFile = @($apiVersions[0].files | Select-Object -First 1) }
        if ($apiFile.Count -eq 0) { throw 'Could not resolve Fabric API for Minecraft 26.3.' }
        Ensure-Mod $mods 'fabric-api-26.3.jar' $apiFile[0].url
        Ensure-Mod $mods 'Gluon-Fabric-3.0.1.jar' 'https://www.curseforge.com/api/v1/mods/1508245/files/9964962/download'
    } else {
        $script:Result.warnings += 'Existing-profile comparison runs add MCAPIBridge instrumentation. Keep this instrumentation consistent across compared runs.'
        if (-not (Get-ChildItem -LiteralPath $mods -Filter '*fabric-api*.jar' -ErrorAction SilentlyContinue)) {
            $apiUri = 'https://api.modrinth.com/v2/project/P7dR8mSH/version?game_versions=%5B%2226.3%22%5D&loaders=%5B%22fabric%22%5D'
            $apiVersions = Invoke-RestMethod -Uri $apiUri
            $apiFile = @($apiVersions[0].files | Where-Object primary | Select-Object -First 1)
            if ($apiFile.Count -eq 0) { $apiFile = @($apiVersions[0].files | Select-Object -First 1) }
            Ensure-Mod $mods 'fabric-api-26.3.jar' $apiFile[0].url
        }
    }

    $extract = Join-Path $env:MBL_RUN_DIR 'world-extract'
    Expand-Archive -LiteralPath $worldArchive -DestinationPath $extract -Force
    $level = Get-ChildItem -LiteralPath $extract -Filter 'level.dat' -File -Recurse | Select-Object -First 1
    if (-not $level) { throw 'Selected archive does not contain a Minecraft level.dat.' }
    $worldSource = $level.Directory.FullName
    $worldFolder = Split-Path $worldSource -Leaf
    $saves = Join-Path $gameRoot 'saves'
    New-Item -ItemType Directory -Path $saves -Force | Out-Null
    $worldTarget = Join-Path $saves $worldFolder
    if (Test-Path -LiteralPath $worldTarget) { $worldFolder = $worldFolder + '-mbl-' + [guid]::NewGuid().ToString('N').Substring(0,5); $worldTarget = Join-Path $saves $worldFolder }
    Copy-Tree $worldSource $worldTarget
    # Count real game ticks with a tiny 26.3 datapack tick function.
    $tickPack = Join-Path $worldTarget 'datapacks\mbl_tick_counter'
    New-Item -ItemType Directory -Path (Join-Path $tickPack 'data\mbl\function') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $tickPack 'data\minecraft\tags\function') -Force | Out-Null
    @'
{
  "pack": {
    "description": "MBL exact server tick counter",
    "min_format": [121, 0],
    "max_format": 121
  }
}
'@ | Set-Content -LiteralPath (Join-Path $tickPack 'pack.mcmeta') -Encoding UTF8
    'scoreboard players add #mbl_ticks mbl_clock 1' | Set-Content -LiteralPath (Join-Path $tickPack 'data\mbl\function\tick.mcfunction') -Encoding UTF8
    '{"values":["mbl:tick"]}' | Set-Content -LiteralPath (Join-Path $tickPack 'data\minecraft\tags\function\tick.json') -Encoding UTF8
    $script:Result.worldName = $worldFolder
    $script:Result.instanceId = $instanceId
    $script:Result.artifacts += $worldTarget
    $provisionWatch.Stop()
    $script:Result.measurements.provision_seconds = [math]::Round($provisionWatch.Elapsed.TotalSeconds,3)
    Log "Provisioned $instanceId with world $worldFolder."

    $gameLog = Join-Path $gameRoot 'logs\latest.log'
    $launchWatch = [Diagnostics.Stopwatch]::StartNew()
    $args = '-d "' + $dataRoot + '" -l "' + $instanceId + '" -w "' + $worldFolder + '"'
    $launcher = Start-Process -FilePath $prismExe -ArgumentList $args -PassThru
    Wait-ForWindow $instancePath 300
    $script:Result.gameProcessId = $script:GameProcess.Id
    $script:Result.measurements.window_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds,3)
    if (-not (Wait-LogMarker $gameLog 'Reloading ResourceManager' 300)) {
        $script:Result.warnings += 'ResourceManager marker was not observed before bridge startup.'
    }
    Wait-ForBridge 180
    $script:Result.measurements.bridge_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds,3)
    Log 'Minecraft window and MCAPIBridge detected.'
    Bridge-Send 'server.runCommand(reload)'
    Start-Sleep -Seconds 2
    Bridge-Send 'server.runCommand(scoreboard objectives add mbl_clock dummy)'
    Bridge-Send 'server.runCommand(scoreboard players set #mbl_ticks mbl_clock 0)'
    Start-Sleep -Milliseconds 500
    $tickStart = Get-TickCount $gameLog
    $script:Result.observations.tickCounter = [ordered]@{
        objective = 'mbl_clock'
        fakePlayer = '#mbl_ticks'
        initialValue = $tickStart
        datapack = 'mbl_tick_counter'
        datapackFormat = '121.0 (Minecraft 26.3)'
    }
    Log "Server tick counter active at $tickStart."

    Bridge-Send 'server.runCommand(tp @p 24 -31 122 facing 24.5 -31.5 118.5)'
    Start-Sleep -Milliseconds 500
    $script:Result.observations.playerView = [ordered]@{
        position = '24 -31 122'
        facingTarget = '24.5 -30.5 118.5'
        leverClickTarget = '24.5 -31.5 118.5'
        note = 'Player is at the requested position and looks at the block above the lever between interactions.'
    }

    if (-not (Assert-Block 'initialLever' 24 -32 118 'minecraft:lever')) { throw 'Expected lever missing at 24 -32 118.' }
    if (-not (Assert-LeverState 'initialLeverOff' $false $gameLog)) { throw 'Lever is not confirmed to be OFF at the start.' }
    if (-not (Assert-Block 'initialDiamond' 24 -30 16 'minecraft:diamond_block')) { throw 'Expected initial diamond block missing at 24 -30 16.' }

    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class MblMouse {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left,Top,Right,Bottom; }
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd,out RECT rect);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd,ref System.Drawing.Point point);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint dx,uint dy,uint data,UIntPtr extra);
  public static void AimAtCrosshairAndRightClick(IntPtr hWnd) {
    RECT r; if (!GetClientRect(hWnd,out r)) throw new Exception("GetClientRect failed");
    var p = new System.Drawing.Point((r.Right-r.Left)/2,(r.Bottom-r.Top)/2);
    if (!ClientToScreen(hWnd,ref p)) throw new Exception("ClientToScreen failed");
    if (!SetCursorPos(p.X,p.Y)) throw new Exception("SetCursorPos failed");
    mouse_event(0x0008,0,0,0,UIntPtr.Zero); mouse_event(0x0010,0,0,0,UIntPtr.Zero);
  }
}
'@
    function Invoke-LeverClick {
        [void][MblMouse]::SetForegroundWindow($script:GameProcess.MainWindowHandle)
        Bridge-Send 'server.runCommand(tp @p 24 -31 122 facing 24.5 -31.5 118.5)'
        Start-Sleep -Milliseconds 400
        [MblMouse]::AimAtCrosshairAndRightClick($script:GameProcess.MainWindowHandle)
        Start-Sleep -Milliseconds 100
        Bridge-Send 'server.runCommand(tp @p 24 -31 122 facing 24.5 -30.5 118.5)'
    }
    $firstTickBaseline = Get-TickCount $gameLog
    Invoke-LeverClick
    $firstTargetTick = $firstTickBaseline + 1
    $firstObservedTick = Wait-ForTick $firstTargetTick $gameLog 10
    $script:Result.checks.firstToggleObserved = $true
    $script:Result.measurements.firstTickBaseline = $firstTickBaseline
    $script:Result.measurements.firstTargetTick = $firstTargetTick
    $script:Result.measurements.firstObservedTick = $firstObservedTick
    $script:Result.measurements.firstObservedTickDelta = $firstObservedTick - $firstTickBaseline
    $script:Result.checks.firstTickExact = ($firstObservedTick -eq $firstTargetTick)
    if (-not $script:Result.checks.firstTickExact) { $script:Result.warnings += 'The counter is exact, but the bridge response arrived after the target tick.' }
    $firstLeverOn = Assert-LeverState 'firstLeverOn' $true $gameLog
    $firstOk = Assert-Block 'firstDestination' 24 -30 116 'minecraft:diamond_block'
    $firstClear = Assert-NoDiamond 'firstPathClear' 115 16
    $script:Result.checks.firstPhasePassed = ($firstLeverOn -and $firstOk -and $firstClear)

    Start-Sleep -Seconds 1
    $secondTickBaseline = Get-TickCount $gameLog
    Invoke-LeverClick
    $secondTargetTick = $secondTickBaseline + 302
    $secondObservedTick = Wait-ForTick $secondTargetTick $gameLog 60
    $script:Result.measurements.secondTickBaseline = $secondTickBaseline
    $script:Result.measurements.secondTargetTick = $secondTargetTick
    $script:Result.measurements.secondObservedTick = $secondObservedTick
    $script:Result.measurements.secondObservedTickDelta = $secondObservedTick - $secondTickBaseline
    $script:Result.checks.secondTickRangeExact = ($secondObservedTick -eq $secondTargetTick)
    if (-not $script:Result.checks.secondTickRangeExact) { $script:Result.warnings += 'The counter is exact, but the bridge response arrived after the 302-tick target.' }
    $secondLeverOff = Assert-LeverState 'secondLeverOff' $false $gameLog
    $finalOk = Assert-Block 'finalDestination' 24 -30 16 'minecraft:diamond_block'
    $finalClear = Assert-NoDiamond 'finalPathClear' 116 17
    $script:Result.checks.finalPhasePassed = ($secondLeverOff -and $finalOk -and $finalClear)

    Bridge-Send 'chat.post(done)'
    Start-Sleep -Seconds 1
    $testSucceeded = ($script:Result.checks.firstPhasePassed -and $script:Result.checks.finalPhasePassed)
    if (-not $testSucceeded) { throw 'One or more piston extender behavior checks failed.' }
    $script:Result.status = 'passed'
    $script:Result.summary = 'The lever interaction and both diamond-block position/path checks passed. A datapack scoreboard counted actual server ticks; the result records whether observation landed on the target tick.'
}
catch {
    $script:Result.status = 'failed'
    $script:Result.summary = $_.Exception.Message
    Log "FAIL: $($_.Exception.Message)"
}
finally {
    if ($script:BridgeClient) { try { $script:BridgeClient.Close() } catch {} }
    Close-TestGame
    $watch.Stop()
    $script:Result.measurements.total_seconds = [math]::Round($watch.Elapsed.TotalSeconds,3)
    $script:Result.finishedAtUtc = [DateTime]::UtcNow.ToString('o')
    if ($gameLog -and (Test-Path -LiteralPath $gameLog)) { $script:Result.artifacts += $gameLog }
    try {
        $json = $script:Result | ConvertTo-Json -Depth 16
        [IO.File]::WriteAllText($env:MBL_RESULT_PATH,$json,[Text.UTF8Encoding]::new($false))
    } catch { Log "Could not write result JSON: $($_.Exception.Message)" }
}
if ($script:Result.status -eq 'passed') { exit 0 } else { exit 1 }
