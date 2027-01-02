$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:GameProcess = $null
$script:TestVariant = if ($env:MBL_TEST_VARIANT) { [string]$env:MBL_TEST_VARIANT } else { 'gluon-lithium' }
$script:Result = [ordered]@{
    testVariant = $script:TestVariant
    modSet = @()
    schemaVersion = 2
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
    timingMode = 'fabric-control-agent-end-server-tick'
    checks = [ordered]@{}
    observations = [ordered]@{}
    measurements = [ordered]@{}
    warnings = @()
    artifacts = @()
}

function Log([string]$Message) {
    Write-Output ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Message)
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
    $stem = [IO.Path]::GetFileNameWithoutExtension($Name)
    if (-not (Get-ChildItem -LiteralPath $Mods -Filter "*$stem*.jar" -File -ErrorAction SilentlyContinue)) {
        $target = Join-Path $Mods $Name
        Download-File $Url $target
    }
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


function Invoke-Agent([System.Collections.IDictionary]$Payload) {
    if (-not $script:AgentToken -or $script:AgentPort -lt 1) { throw 'The MBL Control Agent session is not initialized.' }
    $request = [ordered]@{ id = [guid]::NewGuid().ToString('N'); token = $script:AgentToken }
    foreach ($key in $Payload.Keys) { $request[$key] = $Payload[$key] }
    $json = ConvertTo-Json -InputObject $request -Depth 32 -Compress
    $client = New-Object Net.Sockets.TcpClient
    try {
        $client.ReceiveTimeout = 125000
        $client.SendTimeout = 10000
        $client.Connect($script:AgentHost,[int]$script:AgentPort)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 125000
        $stream.WriteTimeout = 10000
        $writer = New-Object IO.StreamWriter($stream,[Text.UTF8Encoding]::new($false))
        $reader = New-Object IO.StreamReader($stream,[Text.UTF8Encoding]::new($false))
        try {
            $writer.WriteLine($json)
            $writer.Flush()
            $line = $reader.ReadLine()
            if ([string]::IsNullOrWhiteSpace($line)) { throw 'The MBL Control Agent closed the connection without a response.' }
            $response = ConvertFrom-Json -InputObject $line
            if (-not $response.ok) { throw "MBL Control Agent error: $($response.error)" }
            return $response.data
        }
        finally {
            $reader.Dispose()
            $writer.Dispose()
        }
    }
    finally { $client.Close() }
}

function Initialize-Agent([string]$EndpointPath,[int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $EndpointPath -PathType Leaf) {
            try {
                $endpoint = Get-Content -LiteralPath $EndpointPath -Raw | ConvertFrom-Json
                if ($endpoint.host -ne '127.0.0.1' -or [int]$endpoint.protocolVersion -ne 1 -or
                    [int]$endpoint.port -lt 1 -or [string]::IsNullOrWhiteSpace([string]$endpoint.token)) {
                    throw 'Agent endpoint did not match the expected loopback protocol.'
                }
                $script:AgentHost = [string]$endpoint.host
                $script:AgentPort = [int]$endpoint.port
                $script:AgentToken = [string]$endpoint.token
                $status = Invoke-Agent ([ordered]@{ op = 'status' })
                if ([int]$status.protocolVersion -ne 1) { throw "Unsupported agent protocol: $($status.protocolVersion)" }
                if (@($status.players).Count -lt 1) { throw 'The integrated server has no connected player.' }
                $script:Result.observations.agent = [ordered]@{
                    protocolVersion = $status.protocolVersion
                    agentVersion = $status.agentVersion
                    serverTickAtHandshake = $status.serverTick
                    players = $status.players
                    endpointHost = $script:AgentHost
                    endpointPort = $script:AgentPort
                }
                return $status
            }
            catch {
                Log "Waiting for MBL Control Agent readiness: $($_.Exception.Message)"
            }
        }
        Start-Sleep -Milliseconds 300
    }
    throw 'The MBL Control Agent did not publish a valid endpoint and player-ready handshake before timeout.'
}

function Wait-ForWorldReadiness([string]$StatusPath,[string]$SessionId,[long]$MinimumServerTick,[int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $nextServerCheck = [DateTime]::MinValue
    $lastLog = [DateTime]::MinValue
    $latestClient = $null
    $latestServer = $null
    $serverReady = $false
    $clientReady = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $StatusPath -PathType Leaf) {
            try {
                $candidate = Get-Content -LiteralPath $StatusPath -Raw | ConvertFrom-Json
                if ([string]$candidate.sessionId -eq $SessionId) {
                    $latestClient = $candidate
                    $clientReady = [bool]$candidate.ready -and
                        [int]$candidate.loadedTargetChunkCount -eq [int]$candidate.targetChunkCount -and
                        [int]$candidate.stableLoadedTicks -ge [int]$candidate.minimumStableTicks -and
                        [int]$candidate.renderedFramesWithTargetsLoaded -ge [int]$candidate.minimumRenderedFrames
                }
            } catch {
                $clientReady = $false
            }
        }

        if ((Get-Date) -ge $nextServerCheck) {
            $latestServer = Invoke-Agent ([ordered]@{ op = 'status' })
            $serverReady = [long]$latestServer.serverTick -ge $MinimumServerTick
            $nextServerCheck = (Get-Date).AddSeconds(1)
        }

        if ($clientReady -and $serverReady) {
            $script:Result.observations.clientReadiness = $latestClient
            $script:Result.observations.serverReadiness = [ordered]@{
                serverTick = $latestServer.serverTick
                requiredServerTick = $MinimumServerTick
                warmupTicksAfterChunkPreparation = [long]$latestServer.serverTick - [long]$script:Result.observations.chunkPreparation.serverTick
                allRequestedChunksForceLoaded = $true
            }
            return
        }

        if (((Get-Date) - $lastLog).TotalSeconds -ge 5) {
            $loaded = if ($latestClient) { "$($latestClient.loadedTargetChunkCount)/$($latestClient.targetChunkCount)" } else { 'no client report yet' }
            $stable = if ($latestClient) { $latestClient.stableLoadedTicks } else { 0 }
            $frames = if ($latestClient) { $latestClient.renderedFramesWithTargetsLoaded } else { 0 }
            $tick = if ($latestServer) { $latestServer.serverTick } else { 'unknown' }
            Log "Waiting for world readiness: client chunks $loaded, stable client ticks $stable, rendered frames $frames, server tick $tick/$MinimumServerTick."
            $lastLog = Get-Date
        }
        Start-Sleep -Milliseconds 250
    }

    $clientDetails = if ($latestClient) { $latestClient | ConvertTo-Json -Compress -Depth 8 } else { 'client status file was not created' }
    $serverTick = if ($latestServer) { $latestServer.serverTick } else { 'unknown' }
    throw "World readiness timed out. Server tick=$serverTick (required $MinimumServerTick); client=$clientDetails"
}

function New-BlockPosition([int]$X,[int]$Y,[int]$Z) {
    return [ordered]@{ x = $X; y = $Y; z = $Z }
}

function Get-SnapshotBlock($Snapshot,[int]$X,[int]$Y,[int]$Z) {
    foreach ($block in $Snapshot.blocks) {
        if ([int]$block.x -eq $X -and [int]$block.y -eq $Y -and [int]$block.z -eq $Z) { return $block }
    }
    throw "Snapshot omitted requested block position $X $Y $Z."
}

function Assert-LoadedBlock($Block,[string]$Name) {
    if (-not $Block.loaded) { throw "Block observation '$Name' unavailable: chunk is not loaded." }
    if (-not $Block.state) { throw "Block observation '$Name' did not contain a block state." }
}

function Get-DiamondZ($Snapshot,[int]$FromZ,[int]$ToZ) {
    $found = New-Object 'System.Collections.Generic.List[int]'
    for ($z=$FromZ; $z -ge $ToZ; $z--) {
        $block = Get-SnapshotBlock $Snapshot 24 -30 $z
        Assert-LoadedBlock $block "path-z$z"
        if ($block.state.blockId -eq 'minecraft:diamond_block') { $found.Add($z) }
    }
    return @($found.ToArray())
}

function Get-AgentTask($ScheduledTask,[string]$Name) {
    foreach ($task in $ScheduledTask) {
        if ($task.name -eq $Name) { return $task }
    }
    throw "The MBL Control Agent did not return scheduled task '$Name'."
}

function Wait-AgentTask($Task,[string]$Name) {
    if (-not $Task.taskId) { throw "Scheduled task '$Name' has no taskId." }
    Log "Waiting for '$Name' at server tick $($Task.targetTick)."
    return Invoke-Agent ([ordered]@{ op = 'awaitTask'; taskId = [string]$Task.taskId })
}

$watch = [Diagnostics.Stopwatch]::StartNew()
$provisionWatch = [Diagnostics.Stopwatch]::StartNew()
$gameRoot = $null
$instancePath = $null
$instanceId = $null
$worldFolder = $null
$testSucceeded = $false

try {
    if (-not $env:MBL_SETTINGS_PATH -or -not (Test-Path $env:MBL_SETTINGS_PATH)) { throw 'Host settings snapshot is missing.' }
    $settings = Get-Content -LiteralPath $env:MBL_SETTINGS_PATH -Raw | ConvertFrom-Json
    $prismExe = [string]$settings.PrismExecutable
    $dataRoot = [string]$settings.PrismDataRoot
    if (-not (Test-Path -LiteralPath $prismExe -PathType Leaf)) { throw 'Prism Launcher executable is not configured.' }
    $instancesRoot = Join-Path $dataRoot 'instances'
    if (-not (Test-Path -LiteralPath $instancesRoot -PathType Container)) { throw 'Prism instances folder is missing.' }

    # Prefer the world shipped inside the extension. Keep a ZIP fallback until the source world has been added to source control.
    $bundledWorldRoot = Join-Path $PSScriptRoot 'world'
    $worldLevel = $null
    if (Test-Path -LiteralPath $bundledWorldRoot -PathType Container) {
        $worldLevel = Get-ChildItem -LiteralPath $bundledWorldRoot -Filter 'level.dat' -File -Recurse | Select-Object -First 1
    }
    if ($worldLevel) {
        $worldSource = $worldLevel.Directory.FullName
        $script:Result.observations.worldSource = 'bundled-extension-world'
        Log "Using bundled world from $worldSource."
    }
    elseif ($env:MBL_WORLD_ARCHIVE -and (Test-Path -LiteralPath $env:MBL_WORLD_ARCHIVE -PathType Leaf)) {
        $worldArchive = $env:MBL_WORLD_ARCHIVE
        $script:Result.artifacts += $worldArchive
        $extract = Join-Path $env:MBL_RUN_DIR ('world-extract-' + $script:TestVariant)
        Expand-Archive -LiteralPath $worldArchive -DestinationPath $extract -Force
        $worldLevel = Get-ChildItem -LiteralPath $extract -Filter 'level.dat' -File -Recurse | Select-Object -First 1
        if (-not $worldLevel) { throw 'Selected archive does not contain a Minecraft level.dat.' }
        $worldSource = $worldLevel.Directory.FullName
        $script:Result.observations.worldSource = 'selected-zip-fallback'
    }
    else {
        Add-Type -AssemblyName System.Windows.Forms
        $worldDialog = New-Object Windows.Forms.OpenFileDialog
        $worldDialog.Title = 'Select Fastest piston extender.zip (temporary fallback; embed world in extension for automatic loading)'
        $worldDialog.Filter = 'Minecraft world archive (*.zip)|*.zip'
        $worldDialog.CheckFileExists = $true
        if ($worldDialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'No bundled world/level.dat was found and world archive selection was cancelled.' }
        $worldArchive = $worldDialog.FileName
        $script:Result.artifacts += $worldArchive
        $extract = Join-Path $env:MBL_RUN_DIR 'world-extract'
        Expand-Archive -LiteralPath $worldArchive -DestinationPath $extract -Force
        $worldLevel = Get-ChildItem -LiteralPath $extract -Filter 'level.dat' -File -Recurse | Select-Object -First 1
        if (-not $worldLevel) { throw 'Selected archive does not contain a Minecraft level.dat.' }
        $worldSource = $worldLevel.Directory.FullName
        $script:Result.observations.worldSource = 'selected-zip-fallback'
    }

    $mode = [string]$env:MBL_SELECTED_INSTANCE_MODE
    if ($mode -eq 'built-in' -or [string]::IsNullOrWhiteSpace($env:MBL_SELECTED_INSTANCE_ID)) {
        $instanceId = 'mbl-piston-' + $script:TestVariant + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,6)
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
name=MBL Piston $($script:TestVariant) 26.3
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
    Set-Option $optionsPath 'simulationDistance' '12'
    Set-Option $optionsPath 'renderDistance' '16'
    $script:Result.observations.clientSettings = [ordered]@{
        narrator = 'disabled'
        masterVolume = '0.0'
        simulationDistance = '12'
        renderDistance = '16'
        optionsFile = $optionsPath
    }
    Log 'Disabled narrator, muted master volume, and set simulation distance to 12 chunks.'

    $apiUri = 'https://api.modrinth.com/v2/project/P7dR8mSH/version?game_versions=%5B%2226.3%22%5D&loaders=%5B%22fabric%22%5D'
    $apiVersions = Invoke-RestMethod -Uri $apiUri
    if (-not $apiVersions -or $apiVersions.Count -eq 0) { throw 'Could not resolve Fabric API for Minecraft 26.3.' }
    $apiRelease = @($apiVersions | Select-Object -First 1)
    $apiFile = @($apiRelease[0].files | Where-Object primary | Select-Object -First 1)
    if ($apiFile.Count -eq 0) { $apiFile = @($apiRelease[0].files | Select-Object -First 1) }
    if ($apiFile.Count -eq 0) { throw 'Fabric API release has no downloadable file.' }
    $installedApi = @(Get-ChildItem -LiteralPath $mods -Filter '*fabric-api*.jar' -File -ErrorAction SilentlyContinue)
    if ($installedApi.Count -eq 0) {
        $apiTarget = Join-Path $mods 'fabric-api-26.3.jar'
        Download-File $apiFile[0].url $apiTarget
        $script:Result.observations.fabricApi = (Get-Item -LiteralPath $apiTarget).Name
    } else {
        $script:Result.observations.fabricApi = $installedApi[0].Name
    }

    $agentSource = Join-Path $PSScriptRoot 'lib\MblControlAgent.jar'
    if (-not (Test-Path -LiteralPath $agentSource -PathType Leaf)) {
        throw 'The bundled MBL Control Agent JAR is missing. Rebuild the extension ZIP through GitHub Actions.'
    }
    $agentTarget = Join-Path $mods 'mbl-control-agent-0.1.0.jar'
    Copy-Item -LiteralPath $agentSource -Destination $agentTarget -Force
    $script:Result.observations.controlAgentJar = [IO.Path]::GetFileName($agentTarget)

    if ($script:Result.instanceMode -eq 'built-in' -and $script:TestVariant -eq 'gluon-lithium') {
        Ensure-Mod $mods 'Gluon-Fabric-3.0.1.jar' 'https://www.curseforge.com/api/v1/mods/1508245/files/9964962/download'
        $lithiumVersions = Invoke-RestMethod -Uri 'https://api.modrinth.com/v2/project/gvQqBUqZ/version?game_versions=%5B%2226.3%22%5D&loaders=%5B%22fabric%22%5D'
        $lithiumVersion = @($lithiumVersions | Where-Object { $_.version_number -like '*0.26.6*' } | Select-Object -First 1)
        if ($lithiumVersion.Count -eq 0) { $lithiumVersion = @($lithiumVersions | Select-Object -First 1) }
        if ($lithiumVersion.Count -eq 0) { throw 'Could not resolve a Lithium Fabric release for Minecraft 26.3.' }
        $lithiumFile = @($lithiumVersion[0].files | Where-Object primary | Select-Object -First 1)
        if ($lithiumFile.Count -eq 0) { $lithiumFile = @($lithiumVersion[0].files | Select-Object -First 1) }
        if ($lithiumFile.Count -eq 0) { throw 'Lithium release did not include a downloadable file.' }
        Ensure-Mod $mods ('lithium-fabric-' + $lithiumVersion[0].version_number + '-mc26.3.jar') $lithiumFile[0].url
        $script:Result.modSet = @('Gluon-Fabric-3.0.1', 'Lithium-Fabric-' + $lithiumVersion[0].version_number, 'MBL-Control-Agent')
    }
    elseif ($script:Result.instanceMode -eq 'built-in' -and $script:TestVariant -eq 'vanilla-control') {
        $script:Result.modSet = @('Fabric-Loader', 'Fabric-API', 'MBL-Control-Agent')
        $script:Result.observations.baselineQualification = 'Vanilla game logic with Fabric loader/API and the benchmark control agent; not an unmodified vanilla client.'
    } else {
        $script:Result.warnings += 'Keep mod versions identical when comparing runs that use the Control Agent.'
    }

    if (-not $worldSource -or -not (Test-Path -LiteralPath (Join-Path $worldSource 'level.dat') -PathType Leaf)) {
        throw 'The bundled or selected world folder does not contain level.dat.'
    }
    $worldFolder = Split-Path $worldSource -Leaf
    $saves = Join-Path $gameRoot 'saves'
    New-Item -ItemType Directory -Path $saves -Force | Out-Null
    $worldTarget = Join-Path $saves $worldFolder
    if (Test-Path -LiteralPath $worldTarget) { $worldFolder = $worldFolder + '-mbl-' + [guid]::NewGuid().ToString('N').Substring(0,5); $worldTarget = Join-Path $saves $worldFolder }
    Copy-Tree $worldSource $worldTarget
    $script:Result.worldName = $worldFolder
    $script:Result.instanceId = $instanceId
    $script:Result.artifacts += $worldTarget
    $provisionWatch.Stop()
    $script:Result.measurements.provision_seconds = [math]::Round($provisionWatch.Elapsed.TotalSeconds,3)
    Log "Provisioned $instanceId with world $worldFolder."

    # Prepare a unique client-side readiness request before launch. The client mod reports only after
    # every target chunk is present in the client world and the target region has survived real render frames.
    $agentConfigDir = Join-Path $gameRoot 'config\mbl-control-agent'
    New-Item -ItemType Directory -Path $agentConfigDir -Force | Out-Null
    $endpointPath = Join-Path $agentConfigDir 'endpoint.json'
    $clientStatusPath = Join-Path $agentConfigDir 'client-status.json'
    $visualTargetsPath = Join-Path $agentConfigDir 'visual-targets.json'
    if (Test-Path -LiteralPath $endpointPath) { Remove-Item -LiteralPath $endpointPath -Force }
    if (Test-Path -LiteralPath $clientStatusPath) { Remove-Item -LiteralPath $clientStatusPath -Force }
    $visualSessionId = [guid]::NewGuid().ToString('N')
    $visualChunks = @(1..7 | ForEach-Object { [ordered]@{ x = 1; z = $_ } })
    $visualTargets = [ordered]@{
        sessionId = $visualSessionId
        dimension = 'minecraft:overworld'
        y = -30
        chunks = $visualChunks
        minimumStableTicks = 100
        minimumRenderedFrames = 60
    }
    [IO.File]::WriteAllText($visualTargetsPath,($visualTargets | ConvertTo-Json -Depth 8),[Text.UTF8Encoding]::new($false))

    $launchWatch = [Diagnostics.Stopwatch]::StartNew()
    $args = '-d "' + $dataRoot + '" -l "' + $instanceId + '" -w "' + $worldFolder + '"'
    $launcher = Start-Process -FilePath $prismExe -ArgumentList $args -PassThru
    Wait-ForWindow $instancePath 300
    $script:Result.gameProcessId = $script:GameProcess.Id
    $script:Result.measurements.window_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds,3)

    $status = Initialize-Agent $endpointPath 300
    $script:Result.measurements.agent_ready_seconds = [math]::Round($launchWatch.Elapsed.TotalSeconds,3)
    Log "MBL Control Agent ready at server tick $($status.serverTick)."
    $playerName = [string](@($status.players)[0].name)
    if ([string]::IsNullOrWhiteSpace($playerName)) { throw 'Could not determine a player name from the agent handshake.' }
    $script:Result.observations.testPlayer = $playerName

    $teleport = Invoke-Agent ([ordered]@{
        op = 'teleportLook'
        player = $playerName
        x = 24.5; y = -31.0; z = 122.5
        targetX = 24.5; targetY = -30.0; targetZ = 67.0
    })
    $script:Result.observations.playerPosition = $teleport

    # The test corridor spans several chunks and may extend beyond the current simulation distance.
    # Explicitly load every unique target chunk before reading or timing the machine.
    $allTestPositions = New-Object 'System.Collections.Generic.List[object]'
    $allTestPositions.Add((New-BlockPosition 24 -32 118))
    for ($z=16; $z -le 118; $z++) { $allTestPositions.Add((New-BlockPosition 24 -30 $z)) }
    $chunkPreparation = Invoke-Agent ([ordered]@{
        op = 'prepareChunks'
        player = $playerName
        positions = @($allTestPositions.ToArray())
    })
    $script:Result.observations.chunkPreparation = $chunkPreparation
    $unloadedChunks = @($chunkPreparation.chunks | Where-Object { -not $_.loaded })
    if ($unloadedChunks.Count -gt 0) {
        throw "Chunk preparation failed; these chunks remain unavailable: $($unloadedChunks | ConvertTo-Json -Compress -Depth 5)"
    }
    Log "Prepared and force-loaded $($chunkPreparation.requestedChunkCount) test chunks at server tick $($chunkPreparation.serverTick)."

    # Do not start the machine until the server has advanced 100 warm-up ticks and
    # the client has all seven target chunks loaded for 100 consecutive ticks plus 60 completed world renders.
    $requiredWarmupTick = [long]$chunkPreparation.serverTick + 100
    Wait-ForWorldReadiness $clientStatusPath $visualSessionId $requiredWarmupTick 300
    Log "Server and client world are stable and visibly rendering the complete piston corridor."

    $initial = Invoke-Agent ([ordered]@{
        op = 'snapshot'
        player = $playerName
        positions = @((New-BlockPosition 24 -32 118),(New-BlockPosition 24 -30 16))
    })
    $initialLever = Get-SnapshotBlock $initial 24 -32 118
    $initialDiamond = Get-SnapshotBlock $initial 24 -30 16
    Assert-LoadedBlock $initialLever 'initial-lever'
    Assert-LoadedBlock $initialDiamond 'initial-diamond'
    $initialLeverPowered = [string]$initialLever.state.properties.powered
    $script:Result.observations.initial = [ordered]@{
        serverTick = $initial.serverTick
        lever = $initialLever.state
        diamondAtZ16 = $initialDiamond.state.blockId
    }
    $script:Result.checks.initialLeverOff = ($initialLever.state.blockId -eq 'minecraft:lever' -and $initialLeverPowered -eq 'false')
    $script:Result.checks.initialDiamondAtZ16 = ($initialDiamond.state.blockId -eq 'minecraft:diamond_block')
    if (-not $script:Result.checks.initialLeverOff) { throw "Expected lever OFF at 24 -32 118; observed $($initialLever.state | ConvertTo-Json -Compress -Depth 8)." }
    if (-not $script:Result.checks.initialDiamondAtZ16) { throw "Expected diamond block at 24 -30 16; observed $($initialDiamond.state.blockId)." }

    $firstPositions = New-Object 'System.Collections.Generic.List[object]'
    $firstPositions.Add((New-BlockPosition 24 -32 118))
    $firstPositions.Add((New-BlockPosition 24 -30 116))
    for ($z=115; $z -ge 16; $z--) { $firstPositions.Add((New-BlockPosition 24 -30 $z)) }

    $finalPositions = New-Object 'System.Collections.Generic.List[object]'
    $finalPositions.Add((New-BlockPosition 24 -32 118))
    $finalPositions.Add((New-BlockPosition 24 -30 16))
    $finalPositions.Add((New-BlockPosition 24 -30 116))
    for ($z=115; $z -ge 17; $z--) { $finalPositions.Add((New-BlockPosition 24 -30 $z)) }

    # First interaction runs through ServerPlayerGameMode.useItemOn on an END_SERVER_TICK boundary.
    $firstToggleTask = Invoke-Agent ([ordered]@{
        op = 'scheduleAfter'
        afterTicks = 1
        task = [ordered]@{
            op = 'interact'
            name = 'first-toggle'
            player = $playerName
            x = 24; y = -32; z = 118
            expectedBlock = 'minecraft:lever'
            expectedProperties = [ordered]@{ powered = 'false' }
            scheduleAfter = @(
                [ordered]@{
                    afterTicks = 1
                    task = [ordered]@{ op = 'snapshot'; name = 'first-observation'; positions = @($firstPositions.ToArray()) }
                }
            )
        }
    })
    $firstToggle = Wait-AgentTask $firstToggleTask 'first-toggle'
    if (-not $firstToggle.accepted) { throw "First lever interaction was not accepted: $($firstToggle.interactionResult)." }
    $script:Result.observations.firstInteraction = $firstToggle
    $script:Result.measurements.firstToggleTick = $firstToggle.executedTick

    $firstTask = Get-AgentTask $firstToggle.scheduledTasks 'first-observation'
    $firstObservation = Wait-AgentTask $firstTask 'first-observation'
    $script:Result.observations.firstPhaseSnapshot = $firstObservation
    $firstLever = Get-SnapshotBlock $firstObservation 24 -32 118
    $firstDestination = Get-SnapshotBlock $firstObservation 24 -30 116
    Assert-LoadedBlock $firstLever 'first-phase-lever'
    Assert-LoadedBlock $firstDestination 'first-phase-destination'
    $firstDiamondZ = Get-DiamondZ $firstObservation 115 16
    $script:Result.observations.firstPathDiamondZ = $firstDiamondZ
    $script:Result.checks.firstTickExact = ([bool]$firstObservation.tickExact -and [long]$firstObservation.executedTick -eq ([long]$firstToggle.executedTick + 1))
    $script:Result.checks.firstLeverOn = ($firstLever.state.blockId -eq 'minecraft:lever' -and [string]$firstLever.state.properties.powered -eq 'true')
    $script:Result.checks.firstDiamondAtZ116 = ($firstDestination.state.blockId -eq 'minecraft:diamond_block')
    $script:Result.checks.firstPathClear = ($firstDiamondZ.Count -eq 0)
    $script:Result.checks.firstPhasePassed = ($script:Result.checks.firstTickExact -and $script:Result.checks.firstLeverOn -and $script:Result.checks.firstDiamondAtZ116 -and $script:Result.checks.firstPathClear)
    if (-not $script:Result.checks.firstTickExact) { $script:Result.warnings += 'First observation missed the exact +1 server-tick target.' }

    if (-not $script:Result.checks.firstPhasePassed) {
        # Continue observing through the full 20-tick extension window, but do not retract
        # a machine that did not satisfy the expected extension state at tick +1.
        $diagnosticTask = Invoke-Agent ([ordered]@{
            op = 'schedule'
            targetTick = ([long]$firstToggle.executedTick + 20)
            task = [ordered]@{ op = 'snapshot'; name = 'pre-retraction-diagnostic'; positions = @($finalPositions.ToArray()) }
        })
        $diagnosticSnapshot = Wait-AgentTask $diagnosticTask 'pre-retraction-diagnostic'
        $script:Result.observations.preRetractionDiagnosticSnapshot = $diagnosticSnapshot
        $script:Result.measurements.preRetractionDiagnosticDelta = [long]$diagnosticSnapshot.executedTick - [long]$firstToggle.executedTick
        throw 'First phase failed its +1-tick check. The machine was observed through tick +20, but the second lever toggle was skipped so a failed extension would not be retracted.'
    }

    # Only schedule retraction after the +1-tick extension check passes.
    # Targeting the original interaction tick +20 preserves the required minimum dwell time exactly.
    $secondToggleTask = Invoke-Agent ([ordered]@{
        op = 'schedule'
        targetTick = ([long]$firstToggle.executedTick + 20)
        task = [ordered]@{
            op = 'interact'
            name = 'second-toggle'
            player = $playerName
            x = 24; y = -32; z = 118
            expectedBlock = 'minecraft:lever'
            expectedProperties = [ordered]@{ powered = 'true' }
            scheduleAfter = @(
                [ordered]@{
                    afterTicks = 302
                    task = [ordered]@{
                        op = 'snapshot'
                        player = $playerName
                        name = 'final-observation'
                        positions = @($finalPositions.ToArray())
                    }
                }
            )
        }
    })
    $secondToggle = Wait-AgentTask $secondToggleTask 'second-toggle'
    $script:Result.observations.secondInteraction = $secondToggle
    $script:Result.measurements.secondToggleTick = $secondToggle.executedTick
    $script:Result.checks.secondToggleTickExact = ([bool]$secondToggle.tickExact -and [long]$secondToggle.executedTick -eq ([long]$firstToggle.executedTick + 20))
    $script:Result.checks.secondInteractionAccepted = [bool]$secondToggle.accepted
    $script:Result.checks.secondLeverOff = ([string]$secondToggle.after.properties.powered -eq 'false')
    if (-not $secondToggle.accepted) { throw 'Second lever interaction was not accepted.' }

    $finalTask = Get-AgentTask $secondToggle.scheduledTasks 'final-observation'
    $finalObservation = Wait-AgentTask $finalTask 'final-observation'
    $script:Result.observations.finalPhaseSnapshot = $finalObservation
    $finalLever = Get-SnapshotBlock $finalObservation 24 -32 118
    $finalDiamond = Get-SnapshotBlock $finalObservation 24 -30 16
    Assert-LoadedBlock $finalLever 'final-phase-lever'
    Assert-LoadedBlock $finalDiamond 'final-phase-destination'
    $finalDiamondZ = Get-DiamondZ $finalObservation 116 17
    $script:Result.observations.finalPathDiamondZ = $finalDiamondZ
    $script:Result.checks.secondTickExact = ([bool]$finalObservation.tickExact -and [long]$finalObservation.executedTick -eq ([long]$secondToggle.executedTick + 302))
    $script:Result.checks.finalLeverOff = ($finalLever.state.blockId -eq 'minecraft:lever' -and [string]$finalLever.state.properties.powered -eq 'false')
    $script:Result.checks.finalDiamondAtZ16 = ($finalDiamond.state.blockId -eq 'minecraft:diamond_block')
    $script:Result.checks.finalPathClear = ($finalDiamondZ.Count -eq 0)
    $script:Result.checks.finalPhasePassed = ($script:Result.checks.secondTickExact -and $script:Result.checks.finalLeverOff -and $script:Result.checks.finalDiamondAtZ16 -and $script:Result.checks.finalPathClear)

    $script:Result.measurements.firstTickDelta = [long]$firstObservation.executedTick - [long]$firstToggle.executedTick
    $script:Result.measurements.secondToggleDelta = [long]$secondToggle.executedTick - [long]$firstToggle.executedTick
    $script:Result.measurements.finalTickDelta = [long]$finalObservation.executedTick - [long]$secondToggle.executedTick
    $script:Result.checks.behaviorPassed = ($script:Result.checks.firstPhasePassed -and $script:Result.checks.secondToggleTickExact -and $script:Result.checks.secondInteractionAccepted -and $script:Result.checks.secondLeverOff -and $script:Result.checks.finalPhasePassed)
    if (-not $script:Result.checks.behaviorPassed) { throw 'One or more piston extender timing, lever-state, destination, or path-clearance checks failed.' }

    Invoke-Agent ([ordered]@{ op = 'chat'; player = $playerName; message = 'done' }) | Out-Null
    $script:Result.status = 'passed'
    $script:Result.summary = 'Piston extender behavior passed. Both lever uses ran through the normal server-side block-use callback, and observations ran on exact integrated-server tick boundaries.'
    Log 'Piston extender behavior validation passed.'
}

catch {
    $script:Result.status = 'failed'
    $script:Result.summary = $_.Exception.Message
    Log "FAIL: $($_.Exception.Message)"
}
finally {
    if ($script:Result.status -eq 'passed' -or $env:MBL_COMPARISON_MODE -eq '1') {
        Close-TestGame
    }
    elseif ($null -ne $script:GameProcess) {
        Log 'Leaving Minecraft open because the test failed, so the world can be inspected visually.'
        $script:Result.warnings += 'Minecraft was left open after failure for visual diagnosis.'
    }
    $watch.Stop()
    $script:Result.measurements.total_seconds = [math]::Round($watch.Elapsed.TotalSeconds,3)
    $script:Result.finishedAtUtc = [DateTime]::UtcNow.ToString('o')
    try {
        $json = $script:Result | ConvertTo-Json -Depth 16
        [IO.File]::WriteAllText($env:MBL_RESULT_PATH,$json,[Text.UTF8Encoding]::new($false))
    } catch { Log "Could not write result JSON: $($_.Exception.Message)" }
}
if ($script:Result.status -eq 'passed') { exit 0 } else { exit 1 }
