$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:GameProcess = $null
$script:AgentHost = '127.0.0.1'
$script:AgentPort = 0
$script:AgentToken = ''
$script:Result = [ordered]@{
    schemaVersion = 1
    status = 'failed'
    summary = 'Worldthreader comparison did not complete.'
    startedAtUtc = [DateTime]::UtcNow.ToString('o')
    finishedAtUtc = $null
    testPlan = 'Matched fixed workload per active dimension across 1, 2, and 3 dimensions and light, medium, and heavy load tiers. One persistent process is used for each profile.'
    variants = @()
    parityAnalysis = [ordered]@{}
    observations = [ordered]@{}
    validation = [ordered]@{}
    measurements = [ordered]@{}
    analysis = [ordered]@{}
    metrics = [ordered]@{}
    artifacts = @()
    warnings = @(
        'Single-pass screening only. No warm-up, randomized order, or repeated paired blocks are used.',
        'Control runs first and Worldthreader second. JIT, cache, temperature, and run-order effects are uncontrolled.',
        'Worldthreader can fall back to serial ticking. Parallelism is reported only when separate dimension tick threads and overlapping callbacks are observed.'
    )
    rawProfiles = @()
    rawPairs = @()
}

function Log([string]$Message) {
    Write-Output ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Message)
}

function Copy-Tree([string]$Source, [string]$Destination) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    foreach ($entry in Get-ChildItem -LiteralPath $Source -Force) {
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to follow a link in the selected world: $($entry.FullName)"
        }
        $target = Join-Path $Destination $entry.Name
        if ($entry.PSIsContainer) { Copy-Tree $entry.FullName $target }
        else { Copy-Item -LiteralPath $entry.FullName -Destination $target }
    }
}

function Set-Cfg([string]$Path, [string]$Key, [string]$Value) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $found = $false
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=')) {
                if (-not $found) { $lines.Add($Key + '=' + $Value); $found = $true }
            } else { $lines.Add($line) }
        }
    }
    if (-not $found) { $lines.Add($Key + '=' + $Value) }
    [IO.File]::WriteAllLines($Path, $lines.ToArray(), [Text.UTF8Encoding]::new($false))
}

function Set-Option([string]$Path, [string]$Key, [string]$Value) {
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
    [IO.File]::WriteAllLines($Path, $lines.ToArray(), [Text.UTF8Encoding]::new($false))
}

function Download-File([string]$Url, [string]$Path) {
    Log "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -lt 1024) {
        throw "Download failed or file is unexpectedly small: $Url"
    }
}

function Get-SelectedWorldFolder {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Select a disposable Minecraft world folder containing level.dat. It will be copied into both new profiles.'
    $dialog.ShowNewFolderButton = $false
    if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) {
        throw 'World folder selection was cancelled.'
    }
    $selected = $dialog.SelectedPath
    if (-not (Test-Path -LiteralPath (Join-Path $selected 'level.dat') -PathType Leaf)) {
        throw 'The selected folder must be the actual world save folder with level.dat at its root.'
    }
    return (Get-Item -LiteralPath $selected).FullName
}

function New-PrismProfile([string]$DataRoot, [string]$InstanceId, [string]$DisplayName, [string]$Variant) {
    $instancePath = Join-Path (Join-Path $DataRoot 'instances') $InstanceId
    if (Test-Path -LiteralPath $instancePath) { throw "Refusing to overwrite existing Prism instance '$InstanceId'." }
    $gameRoot = Join-Path $instancePath 'minecraft'
    $mods = Join-Path $gameRoot 'mods'
    New-Item -ItemType Directory -Path $mods -Force | Out-Null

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
name=$DisplayName
InstanceType=OneSix
iconKey=default
"@ | Set-Content -LiteralPath (Join-Path $instancePath 'instance.cfg') -Encoding UTF8

    return [pscustomobject]@{
        id = $InstanceId
        path = $instancePath
        gameRoot = $gameRoot
        mods = $mods
        displayName = $DisplayName
        variant = $Variant
        worldName = 'MBL-Worldthreader-Comparison'
        scenarios = @()
    }
}

function Install-CommonMods($Profile) {
    if (-not $script:FabricApiCachePath) {
        $apiVersions = Invoke-RestMethod -Uri 'https://api.modrinth.com/v2/project/P7dR8mSH/version?game_versions=%5B%2226.3%22%5D&loaders=%5B%22fabric%22%5D'
        $apiList = @($apiVersions)
        if ($apiList.Count -eq 0) { throw 'Could not resolve Fabric API for Minecraft 26.3.' }
        $apiRelease = $apiList[0]
        $apiFiles = @($apiRelease.files | Where-Object { $_.primary } | Select-Object -First 1)
        if ($apiFiles.Count -eq 0) { $apiFiles = @($apiRelease.files | Select-Object -First 1) }
        if ($apiFiles.Count -eq 0) { throw 'Fabric API release did not include a downloadable file.' }
        $sharedMods = Join-Path $env:MBL_RUN_DIR 'shared-mods'
        New-Item -ItemType Directory -Path $sharedMods -Force | Out-Null
        $script:FabricApiFilename = [string]$apiFiles[0].filename
        $script:FabricApiVersion = [string]$apiRelease.version_number
        $script:FabricApiCachePath = Join-Path $sharedMods $script:FabricApiFilename
        Download-File ([string]$apiFiles[0].url) $script:FabricApiCachePath
        $script:FabricApiSha256 = (Get-FileHash -LiteralPath $script:FabricApiCachePath -Algorithm SHA256).Hash
    }
    $apiPath = Join-Path $Profile.mods $script:FabricApiFilename
    Copy-Item -LiteralPath $script:FabricApiCachePath -Destination $apiPath -Force

    $agentSource = Join-Path $PSScriptRoot 'lib\MblControlAgent.jar'
    if (-not (Test-Path -LiteralPath $agentSource -PathType Leaf)) {
        throw 'The bundled MBL Control Agent JAR is missing. Import the extension ZIP produced by its GitHub Actions build.'
    }
    $agentTarget = Join-Path $Profile.mods 'mbl-control-agent-0.1.0.jar'
    Copy-Item -LiteralPath $agentSource -Destination $agentTarget -Force
    $Profile | Add-Member -NotePropertyName fabricApiJar -NotePropertyValue ([IO.Path]::GetFileName($apiPath))
    $Profile | Add-Member -NotePropertyName fabricApiVersion -NotePropertyValue $script:FabricApiVersion
    $Profile | Add-Member -NotePropertyName fabricApiSha256 -NotePropertyValue $script:FabricApiSha256
    $Profile | Add-Member -NotePropertyName agentJar -NotePropertyValue ([IO.Path]::GetFileName($agentTarget))
    return $Profile
}

function Install-Worldthreader($Profile) {
    $version = Invoke-RestMethod -Uri 'https://api.modrinth.com/v2/version/hqEvFrrM'
    $files = @($version.files | Where-Object { $_.primary } | Select-Object -First 1)
    if ($files.Count -eq 0) { $files = @($version.files | Select-Object -First 1) }
    if ($files.Count -eq 0) { throw 'Pinned Worldthreader 3.2.0 release has no downloadable file.' }
    $target = Join-Path $Profile.mods ([string]$files[0].filename)
    Download-File ([string]$files[0].url) $target
    $Profile | Add-Member -NotePropertyName worldthreaderJar -NotePropertyValue ([IO.Path]::GetFileName($target))
    $Profile | Add-Member -NotePropertyName worldthreaderSha256 -NotePropertyValue ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash)
    return $Profile
}

function Install-WorldCopy($Profile, [string]$WorldSource) {
    $saves = Join-Path $Profile.gameRoot 'saves'
    New-Item -ItemType Directory -Path $saves -Force | Out-Null
    $target = Join-Path $saves $Profile.worldName
    if (Test-Path -LiteralPath $target) { throw "World destination already exists: $target" }
    Copy-Tree $WorldSource $target
    $Profile | Add-Member -NotePropertyName worldPath -NotePropertyValue $target
    return $Profile
}

function Wait-ForWindow([string]$InstancePath, [int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $needle = [IO.Path]::GetFullPath($InstancePath).TrimEnd('\')
    while ((Get-Date) -lt $deadline) {
        $found = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -ieq 'javaw.exe' -or $_.Name -ieq 'java.exe') -and $_.CommandLine -and
            ($_.CommandLine.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
             $_.CommandLine.IndexOf($needle.Replace('\', '/'), [StringComparison]::OrdinalIgnoreCase) -ge 0)
        } | Select-Object -First 1
        if ($found) {
            $process = Get-Process -Id ([int]$found.ProcessId) -ErrorAction SilentlyContinue
            if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero -and $process.MainWindowTitle) {
                $script:GameProcess = $process
                return
            }
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'Minecraft window was not detected. Check the Prism instance log for a launch error.'
}

function Close-TestGame {
    if ($null -eq $script:GameProcess) { return }
    try {
        $script:GameProcess.Refresh()
        if (-not $script:GameProcess.HasExited) {
            if ($script:GameProcess.MainWindowHandle -ne [IntPtr]::Zero) {
                [void]$script:GameProcess.CloseMainWindow()
            }
            if (-not $script:GameProcess.WaitForExit(15000)) {
                $script:GameProcess.Kill()
                [void]$script:GameProcess.WaitForExit(10000)
            }
        }
    } catch {
        Log "Game shutdown warning: $($_.Exception.Message)"
    }
    $script:GameProcess = $null
}

function Invoke-Agent([System.Collections.IDictionary]$Payload) {
    if (-not $script:AgentToken -or $script:AgentPort -lt 1) {
        throw 'The MBL Control Agent session is not initialized.'
    }
    $request = [ordered]@{ id = [guid]::NewGuid().ToString('N'); token = $script:AgentToken }
    foreach ($key in $Payload.Keys) { $request[$key] = $Payload[$key] }
    $json = ConvertTo-Json -InputObject $request -Depth 32 -Compress
    $client = New-Object Net.Sockets.TcpClient
    try {
        $client.ReceiveTimeout = 95000
        $client.SendTimeout = 10000
        $client.Connect($script:AgentHost, [int]$script:AgentPort)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 95000
        $stream.WriteTimeout = 10000
        $writer = New-Object IO.StreamWriter($stream, [Text.UTF8Encoding]::new($false))
        $reader = New-Object IO.StreamReader($stream, [Text.UTF8Encoding]::new($false))
        try {
            $writer.WriteLine($json)
            $writer.Flush()
            $line = $reader.ReadLine()
            if ([string]::IsNullOrWhiteSpace($line)) { throw 'The MBL Control Agent closed the connection without a response.' }
            $response = ConvertFrom-Json -InputObject $line
            if (-not $response.ok) { throw "MBL Control Agent error: $($response.error)" }
            return $response.data
        } finally {
            $reader.Dispose()
            $writer.Dispose()
        }
    } finally {
        $client.Close()
    }
}

function Initialize-Agent([string]$EndpointPath, [int]$TimeoutSeconds) {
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
                if ([int]$status.protocolVersion -ne 1) { throw 'Unsupported agent protocol version.' }
                if (@($status.players).Count -lt 1) { throw 'No player is connected to the integrated server.' }
                return $status
            } catch {
                Log "Waiting for control agent readiness: $($_.Exception.Message)"
            }
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'The MBL Control Agent did not publish a valid endpoint before timeout.'
}

function Start-ProfileGame($Profile, [string]$PrismExecutable, [string]$DataRoot) {
    $optionsPath = Join-Path $Profile.gameRoot 'options.txt'
    Set-Option $optionsPath 'narrator' '0'
    Set-Option $optionsPath 'soundCategory_master' '0.0'
    Set-Option $optionsPath 'renderDistance' '8'
    Set-Option $optionsPath 'simulationDistance' '10'
    Set-Option $optionsPath 'maxFps' '30'
    Set-Option $optionsPath 'enableVsync' 'false'

    $endpointPath = Join-Path $Profile.gameRoot 'config\mbl-control-agent\endpoint.json'
    if (Test-Path -LiteralPath $endpointPath) { Remove-Item -LiteralPath $endpointPath -Force }
    $arguments = '-d "' + $DataRoot + '" -l "' + $Profile.id + '" -w "' + $Profile.worldName + '"'
    Start-Process -FilePath $PrismExecutable -ArgumentList $arguments | Out-Null
    Wait-ForWindow $Profile.path 300
    $status = Initialize-Agent $endpointPath 300
    Log "Agent ready for $($Profile.variant); integrated server tick $($status.serverTick)."
    return $status
}

function Invoke-Scenario($Profile, [int]$ScenarioIndex, [int]$DimensionCount, $Workload, [string[]]$DimensionOrder) {
    $scenarioId = ([string]$DimensionCount) + 'd-' + [string]$Workload.id
    $baseX = 10008 + ($ScenarioIndex * 256)
    $baseZ = 10008
    $centerChunkX = [int][math]::Floor($baseX / 16)
    $centerChunkZ = [int][math]::Floor($baseZ / 16)
    $activeDimensions = @($DimensionOrder | Select-Object -First $DimensionCount)
    $dimensionSpecs = New-Object 'System.Collections.Generic.List[object]'
    $fixtureNotes = New-Object 'System.Collections.Generic.List[string]'
    $setupWatch = [Diagnostics.Stopwatch]::StartNew()
    $chunkPreparationSeconds = 0.0
    $measurement = $null
    $measurementStarted = $false
    $measurementStopped = $false
    $measurementWatch = $null

    try {
        foreach ($dimension in $activeDimensions) {
            $chunkList = New-Object 'System.Collections.Generic.List[object]'
            for ($dx = -[int]$Workload.chunkRadius; $dx -le [int]$Workload.chunkRadius; $dx++) {
                for ($dz = -[int]$Workload.chunkRadius; $dz -le [int]$Workload.chunkRadius; $dz++) {
                    $chunkList.Add([ordered]@{ x = $centerChunkX + $dx; z = $centerChunkZ + $dz })
                }
            }
            $chunkWatch = [Diagnostics.Stopwatch]::StartNew()
            $prepared = Invoke-Agent ([ordered]@{
                op = 'prepareDimensionChunks'
                dimension = $dimension
                chunks = @($chunkList.ToArray())
            })
            $chunkWatch.Stop()
            $chunkPreparationSeconds += $chunkWatch.Elapsed.TotalSeconds
            $expectedChunks = (2 * [int]$Workload.chunkRadius + 1) * (2 * [int]$Workload.chunkRadius + 1)
            if ([int]$prepared.requestedChunkCount -ne $expectedChunks -or @($prepared.chunks).Count -ne $expectedChunks) {
                throw "Chunk preparation count mismatch for $dimension in $scenarioId."
            }
            $unloaded = @($prepared.chunks | Where-Object { -not $_.loaded })
            if ($unloaded.Count -gt 0) { throw "Some chunks did not load in $dimension for $scenarioId." }

            $commands = New-Object 'System.Collections.Generic.List[string]'
            $minX = $baseX - 4
            $maxX = $baseX + 4
            $minZ = $baseZ - 4
            $maxZ = $baseZ + 4
            $commands.Add("fill $minX 63 $minZ $maxX 63 $maxZ minecraft:stone")
            $commands.Add("fill $minX 64 $minZ $maxX 68 $maxZ minecraft:air")
            $commands.Add("fill $($baseX - 3) 63 $($baseZ - 3) $($baseX + 3) 63 $($baseZ + 3) minecraft:farmland")
            $commands.Add("setblock $baseX 64 $baseZ minecraft:water")
            $commands.Add('gamerule randomTickSpeed 3')
            $commands.Add("setblock $($baseX + 7) 63 $baseZ minecraft:stone")
            $commands.Add("setblock $($baseX + 7) 64 $baseZ minecraft:chest")
            $commands.Add("setblock $($baseX + 8) 63 $baseZ minecraft:stone")
            $commands.Add("setblock $($baseX + 8) 64 $baseZ minecraft:hopper[facing=west]")

            for ($i = 0; $i -lt [int]$Workload.cropCount; $i++) {
                $cropX = $baseX - 3 + ($i % 7)
                $cropZ = $baseZ - 3 + [int][math]::Floor($i / 7)
                if ($cropX -eq $baseX -and $cropZ -eq $baseZ) { continue }
                $commands.Add("setblock $cropX 64 $cropZ minecraft:wheat[age=0]")
            }

            for ($i = 0; $i -lt [int]$Workload.hopperCount; $i++) {
                $hopperX = $baseX + 7 + ($i % 3)
                $hopperZ = $baseZ + 2 + [int][math]::Floor($i / 3)
                $commands.Add("setblock $hopperX 63 $hopperZ minecraft:stone")
                $commands.Add("setblock $hopperX 64 $hopperZ minecraft:hopper[facing=down]")
            }

            $lights = New-Object 'System.Collections.Generic.List[object]'
            for ($i = 0; $i -lt [int]$Workload.lightCount; $i++) {
                $lightX = $baseX - 3 + (($i % 4) * 2)
                $lightZ = $baseZ + 1 + ([int][math]::Floor($i / 4) * 2)
                $lights.Add([ordered]@{ x = $lightX; y = 66; z = $lightZ })
                $commands.Add("setblock $lightX 66 $lightZ minecraft:sea_lantern")
            }

            for ($i = 0; $i -lt [int]$Workload.waterSources; $i++) {
                $waterX = $baseX - 4 + ($i * 2)
                $waterZ = $baseZ + 4
                $commands.Add("setblock $waterX 64 $waterZ minecraft:water")
            }

            for ($i = 0; $i -lt [int]$Workload.entityCount; $i++) {
                $entityX = $baseX - 3 + (($i % 4) * 2)
                $entityZ = $baseZ + 2 + [int][math]::Floor($i / 4)
                $commands.Add("summon minecraft:villager $entityX 64 $entityZ")
            }

            if ($commands.Count -gt 128) { throw "Fixture for $scenarioId exceeds the agent command limit." }
            $built = Invoke-Agent ([ordered]@{
                op = 'runCommands'
                dimension = $dimension
                commands = @($commands.ToArray())
            })
            $countResult = Invoke-Agent ([ordered]@{
                op = 'countVillagers'
                dimension = $dimension
                minX = $baseX - 5
                maxX = $baseX + 6
                minY = 60
                maxY = 76
                minZ = $baseZ - 5
                maxZ = $baseZ + 8
            })
            $spawned = [int]$countResult.villagerCount
            if ($spawned -lt [int]$Workload.entityCount) {
                throw "Expected at least $($Workload.entityCount) villagers in $dimension but found $spawned in the test area."
            }
            $fixtureNotes.Add("$($dimension): $expectedChunks force-loaded chunks; $spawned villagers; $($Workload.cropCount) wheat plants requested; $($Workload.hopperCount) additional hoppers; $($lights.Count) active light positions; $($Workload.waterSources) water sources.")
            $dimensionSpecs.Add([ordered]@{ dimension = $dimension; lights = @($lights.ToArray()) })
        }

        $setupWatch.Stop()
        $measurementStart = Invoke-Agent ([ordered]@{
            op = 'benchmarkStart'
            dimensions = @($dimensionSpecs.ToArray())
        })
        $measurementStarted = $true
        $measurementWatch = [Diagnostics.Stopwatch]::StartNew()
        Start-Sleep -Seconds 20
        $measurement = Invoke-Agent ([ordered]@{ op = 'benchmarkStop' })
        $measurementStopped = $true
        $measurementWatch.Stop()

        $release = Invoke-Agent ([ordered]@{
            op = 'releaseDimensionChunks'
            dimensions = @($activeDimensions)
        })

        $dimensionMetrics = @($measurement.dimensions)
        $valid = ($dimensionMetrics.Count -eq $DimensionCount -and [long]$measurement.serverTickDelta -gt 0)
        foreach ($dimensionMetric in $dimensionMetrics) {
            if ([long]$dimensionMetric.worldTicks -le 0 -or [long]$dimensionMetric.lightUpdatesCompleted -le 0) { $valid = $false }
        }
        $scenarioStatus = if ($valid) { 'measured' } else { 'invalid' }

        return [ordered]@{
            scenarioId = $scenarioId
            dimensionCount = $DimensionCount
            workload = [string]$Workload.id
            workloadLabel = [string]$Workload.label
            activeDimensions = $activeDimensions
            status = $scenarioStatus
            error = $null
            setupSeconds = [math]::Round($setupWatch.Elapsed.TotalSeconds, 3)
            chunkPreparationSeconds = [math]::Round($chunkPreparationSeconds, 3)
            sampleSeconds = if ($null -eq $measurementWatch) { 0 } else { [math]::Round($measurementWatch.Elapsed.TotalSeconds, 3) }
            fixture = @($fixtureNotes.ToArray())
            chunkRelease = $release
            measurementStart = $measurementStart
            measurement = $measurement
        }
    } catch {
        return [ordered]@{
            scenarioId = $scenarioId
            dimensionCount = $DimensionCount
            workload = [string]$Workload.id
            workloadLabel = [string]$Workload.label
            activeDimensions = $activeDimensions
            status = 'invalid'
            error = $_.Exception.Message
            setupSeconds = [math]::Round($setupWatch.Elapsed.TotalSeconds, 3)
            chunkPreparationSeconds = [math]::Round($chunkPreparationSeconds, 3)
            sampleSeconds = if ($null -eq $measurementWatch) { 0 } else { [math]::Round($measurementWatch.Elapsed.TotalSeconds, 3) }
            fixture = @($fixtureNotes.ToArray())
            measurement = $measurement
        }
    } finally {
        if ($measurementStarted -and -not $measurementStopped) {
            try { $null = Invoke-Agent ([ordered]@{ op = 'benchmarkStop' }) } catch { Log "Could not stop failed measurement cleanly: $($_.Exception.Message)" }
        }
        try { $null = Invoke-Agent ([ordered]@{ op = 'releaseDimensionChunks'; dimensions = @($activeDimensions) }) } catch { }
    }
}

function Get-Number([object]$Value, [int]$Decimals = 2) {
    if ($null -eq $Value) { return 'n/a' }
    try { return ([double]$Value).ToString("F$Decimals", [Globalization.CultureInfo]::InvariantCulture) }
    catch { return 'n/a' }
}

function Get-PercentChange([double]$Baseline, [double]$Candidate) {
    if ([math]::Abs($Baseline) -lt 0.000001) { return $null }
    return [math]::Round((($Candidate - $Baseline) / $Baseline) * 100.0, 2)
}

function Get-ScenarioById($Profile, [string]$ScenarioId) {
    foreach ($scenario in @($Profile.scenarios)) {
        if ([string]$scenario.scenarioId -eq $ScenarioId) { return $scenario }
    }
    return $null
}

function New-ComparisonAnalysis {
    $profiles = @($script:Result.rawProfiles)
    $baseline = @($profiles | Where-Object { $_.variant -eq 'control' } | Select-Object -First 1)
    $candidate = @($profiles | Where-Object { $_.variant -eq 'worldthreader' } | Select-Object -First 1)
    if ($baseline.Count -eq 0 -or $candidate.Count -eq 0) {
        $script:Result.parityAnalysis = [ordered]@{
            outcome = 'Incomplete'
            explanation = 'Both profile runs were not available. Review rawProfiles and profile errors.'
        }
        return
    }

    $base = $baseline[0]
    $world = $candidate[0]
    $script:Result.variants = @(
        "Control: $($base.status); instance $($base.instanceId); measured scenarios $(@($base.scenarios | Where-Object status -eq 'measured').Count)/9."
        "Worldthreader 3.2.0: $($world.status); instance $($world.instanceId); measured scenarios $(@($world.scenarios | Where-Object status -eq 'measured').Count)/9."
    )

    $pairs = New-Object 'System.Collections.Generic.List[object]'
    foreach ($dimensionCount in 1..3) {
        foreach ($workloadId in @('light', 'medium', 'heavy')) {
            $scenarioId = ([string]$dimensionCount) + 'd-' + $workloadId
            $b = Get-ScenarioById $base $scenarioId
            $w = Get-ScenarioById $world $scenarioId
            if ($null -eq $b -or $null -eq $w) { continue }

            $bm = $b.measurement
            $wm = $w.measurement
            if ($null -eq $bm -or $null -eq $wm) {
                $script:Result.observations[$scenarioId] = 'One or both profiles did not produce measurement data.'
                $script:Result.analysis[$scenarioId] = 'No paired analysis available.'
                continue
            }

            $tpsChange = Get-PercentChange ([double]$bm.serverTicksPerSecond) ([double]$wm.serverTicksPerSecond)
            $mainCpuChange = Get-PercentChange ([double]$bm.serverThreadCpuMilliseconds) ([double]$wm.serverThreadCpuMilliseconds)
            $totalCpuChange = Get-PercentChange ([double]$bm.totalThreadCpuMilliseconds) ([double]$wm.totalThreadCpuMilliseconds)
            $parallelObserved = ([int]$wm.maxConcurrentDimensionTicks -gt 1 -and [int]$wm.distinctDimensionTickThreads -gt 1)
            $dimLines = @($wm.dimensions | ForEach-Object {
                $threadText = @($_.tickThreads | ForEach-Object { "$($_.threadName)#$($_.threadId)" }) -join ', '
                "$($_.dimension): $($_.worldTicks) ticks, $(Get-Number $_.averageWorldTickMilliseconds 3) ms average, light updates $($_.lightUpdatesCompleted), threads $threadText"
            })
            $script:Result.observations[$scenarioId] = "Control: $(Get-Number $bm.serverTicksPerSecond) ticks/s; main-thread CPU $(Get-Number $bm.serverThreadCpuMilliseconds) ms; total JVM thread CPU $(Get-Number $bm.totalThreadCpuMilliseconds) ms. Worldthreader: $(Get-Number $wm.serverTicksPerSecond) ticks/s; main-thread CPU $(Get-Number $wm.serverThreadCpuMilliseconds) ms; dimension-worker CPU $(Get-Number $wm.dimensionWorkerCpuMilliseconds) ms; total JVM thread CPU $(Get-Number $wm.totalThreadCpuMilliseconds) ms; max overlap $($wm.maxConcurrentDimensionTicks); distinct dimension tick threads $($wm.distinctDimensionTickThreads)."
            $script:Result.analysis[$scenarioId] = "TPS change $(if ($null -eq $tpsChange) {'n/a'} else {"$tpsChange%"}); main-thread CPU change $(if ($null -eq $mainCpuChange) {'n/a'} else {"$mainCpuChange%"}); total JVM CPU change $(if ($null -eq $totalCpuChange) {'n/a'} else {"$totalCpuChange%"}); parallel dimension ticking $(if ($parallelObserved) {'observed'} else {'not observed'}). " + ($dimLines -join '; ')

            $pairs.Add([pscustomobject]@{
                scenarioId = $scenarioId
                control = $b
                worldthreader = $w
                tpsChangePercent = $tpsChange
                mainThreadCpuChangePercent = $mainCpuChange
                totalThreadCpuChangePercent = $totalCpuChange
                parallelDimensionTickingObserved = $parallelObserved
            })
        }
    }
    $script:Result.rawPairs = @($pairs.ToArray())
    $validPairs = @($pairs | Where-Object { $_.control.status -eq 'measured' -and $_.worldthreader.status -eq 'measured' })
    $parallelPairs = @($validPairs | Where-Object parallelDimensionTickingObserved)
    $script:Result.parityAnalysis = [ordered]@{
        pairedObservations = $validPairs.Count
        expectedPairedObservations = 9
        worldthreaderParallelTickingObserved = "$($parallelPairs.Count) of $($validPairs.Count) valid paired observations"
        interpretation = if ($parallelPairs.Count -gt 0) {
            'Separate dimension tick threads overlapped in at least one measured scenario. Compare per-scenario throughput and CPU; overlap alone does not establish a general speedup.'
        } else {
            'No overlapping dimension tick callbacks were observed. This run does not demonstrate parallel dimension execution, even though the Worldthreader JAR was installed.'
        }
    }
    if ($validPairs.Count -lt 9) { $script:Result.warnings += "Only $($validPairs.Count) of the expected nine pairs were measurable." }
}

function Write-ComparisonFiles {
    $reportPath = Join-Path $env:MBL_RUN_DIR 'comparison-report.md'
    $csvPath = Join-Path $env:MBL_RUN_DIR 'scenario-results.csv'
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('# Worldthreader dimension scaling comparison')
    $lines.Add('')
    $lines.Add($script:Result.summary)
    $lines.Add('')
    $lines.Add('## Test design')
    $lines.Add('')
    $lines.Add('- Minecraft 26.3; Fabric Loader 0.20.1; matched Fabric API and MBL Control Agent.')
    $lines.Add('- Control has no Worldthreader; candidate has Worldthreader 3.2.0.')
    $lines.Add('- One persistent game process per profile; nine scenarios per profile.')
    $lines.Add('- Chunk force-load preparation is timed separately; the fixed 20-second measurement window captures dimension ticking and mixed ongoing world work.')
    $lines.Add('- Fixed work per active dimension, so total work increases with dimension count.')
    $lines.Add('- Dimension set: Overworld, Nether, and End.')
    $lines.Add('')
    $lines.Add('## Paired measurements')
    $lines.Add('')
    $lines.Add('| Scenario | Control TPS | Worldthreader TPS | Control main CPU ms | WT main CPU ms | Control JVM CPU ms | WT JVM CPU ms | WT max overlap |')
    $lines.Add('|---|---:|---:|---:|---:|---:|---:|---:|')
    foreach ($pair in @($script:Result.rawPairs)) {
        $bm = $pair.control.measurement
        $wm = $pair.worldthreader.measurement
        $lines.Add("| $($pair.scenarioId) | $(Get-Number $bm.serverTicksPerSecond) | $(Get-Number $wm.serverTicksPerSecond) | $(Get-Number $bm.serverThreadCpuMilliseconds) | $(Get-Number $wm.serverThreadCpuMilliseconds) | $(Get-Number $bm.totalThreadCpuMilliseconds) | $(Get-Number $wm.totalThreadCpuMilliseconds) | $($wm.maxConcurrentDimensionTicks) |")
    }
    $lines.Add('')
    $lines.Add('## Per-scenario observations')
    $lines.Add('')
    foreach ($pair in @($script:Result.rawPairs)) {
        $lines.Add("### $($pair.scenarioId)")
        $lines.Add('')
        $lines.Add("Parallel dimension ticking observed: **$($pair.parallelDimensionTickingObserved)**.")
        foreach ($profileName in @('control', 'worldthreader')) {
            $scenario = $pair.$profileName
            if ($null -eq $scenario.measurement) {
                $lines.Add("- **${profileName}:** $($scenario.status). $($scenario.error)")
                continue
            }
            $m = $scenario.measurement
            $lines.Add("- **${profileName}:** status $($scenario.status); setup $($scenario.setupSeconds)s; chunk preparation $($scenario.chunkPreparationSeconds)s; measured $(Get-Number ($m.elapsedMilliseconds / 1000.0))s; server ticks $($m.serverTickDelta); TPS $(Get-Number $m.serverTicksPerSecond); main-thread CPU $(Get-Number $m.serverThreadCpuMilliseconds) ms; dimension-worker CPU $(Get-Number $m.dimensionWorkerCpuMilliseconds) ms; total JVM thread CPU $(Get-Number $m.totalThreadCpuMilliseconds) ms; max overlap $($m.maxConcurrentDimensionTicks); distinct dimension tick threads $($m.distinctDimensionTickThreads).")
            foreach ($fixture in @($scenario.fixture)) { $lines.Add("  - Fixture: $fixture") }
            foreach ($d in @($m.dimensions)) {
                $threadText = @($d.tickThreads | ForEach-Object { "$($_.threadName)#$($_.threadId)" }) -join ', '
                $lines.Add("  - $($d.dimension): $($d.worldTicks) dimension ticks; average callback $(Get-Number $d.averageWorldTickMilliseconds 3) ms; light updates $($d.lightUpdatesCompleted); threads $threadText.")
            }
        }
        $lines.Add('')
    }
    $lines.Add('## Interpretation limits')
    $lines.Add('')
    $lines.Add('- This is one sequential pass, not a repeated statistical benchmark. Treat differences as screening evidence.')
    $lines.Add('- Control ran first and Worldthreader second; run-order, JIT, cache, and thermal effects were not controlled.')
    $lines.Add('- The test uses an integrated single-player world, not a dedicated multiplayer server.')
    $lines.Add('- Worldthreader being installed is not proof of parallel execution; the report uses observed thread IDs and callback overlap.')
    $lines.Add('- Thread CPU counters are JVM thread counters. A missing CPU value means the JVM did not expose thread CPU-time support for that run.')
    [IO.File]::WriteAllText($reportPath, ($lines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))

    $csvRows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($pair in @($script:Result.rawPairs)) {
        foreach ($profileName in @('control', 'worldthreader')) {
            $scenario = $pair.$profileName
            $m = $scenario.measurement
            $csvRows.Add([pscustomobject]@{
                scenario = $pair.scenarioId
                profile = $profileName
                status = $scenario.status
                dimensions = ($scenario.activeDimensions -join ';')
                setup_seconds = $scenario.setupSeconds
                chunk_preparation_seconds = $scenario.chunkPreparationSeconds
                elapsed_ms = if ($null -eq $m) { $null } else { $m.elapsedMilliseconds }
                server_ticks = if ($null -eq $m) { $null } else { $m.serverTickDelta }
                server_tps = if ($null -eq $m) { $null } else { $m.serverTicksPerSecond }
                main_thread_cpu_ms = if ($null -eq $m) { $null } else { $m.serverThreadCpuMilliseconds }
                dimension_worker_cpu_ms = if ($null -eq $m) { $null } else { $m.dimensionWorkerCpuMilliseconds }
                total_thread_cpu_ms = if ($null -eq $m) { $null } else { $m.totalThreadCpuMilliseconds }
                max_concurrent_dimension_ticks = if ($null -eq $m) { $null } else { $m.maxConcurrentDimensionTicks }
                distinct_dimension_tick_threads = if ($null -eq $m) { $null } else { $m.distinctDimensionTickThreads }
            })
        }
    }
    if ($csvRows.Count -gt 0) {
        $csvRows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
        $script:Result.artifacts = @('comparison-report.md', 'scenario-results.csv')
    } else {
        $script:Result.artifacts = @('comparison-report.md')
    }
}

try {
    if (-not $env:MBL_SETTINGS_PATH -or -not (Test-Path -LiteralPath $env:MBL_SETTINGS_PATH)) {
        throw 'The host settings snapshot is missing.'
    }
    $settings = Get-Content -LiteralPath $env:MBL_SETTINGS_PATH -Raw | ConvertFrom-Json
    $prismExe = [string]$settings.PrismExecutable
    $dataRoot = [string]$settings.PrismDataRoot
    if (-not (Test-Path -LiteralPath $prismExe -PathType Leaf)) { throw 'Prism Launcher executable is not configured.' }
    $instancesRoot = Join-Path $dataRoot 'instances'
    if (-not (Test-Path -LiteralPath $instancesRoot -PathType Container)) { throw 'The configured Prism data root has no instances folder.' }

    $worldSource = Get-SelectedWorldFolder
    $sourceName = Split-Path $worldSource -Leaf
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
    $controlId = "mbl-wt-control-$timestamp-$suffix"
    $worldthreaderId = "mbl-wt-enabled-$timestamp-$suffix"

    $control = New-PrismProfile $dataRoot $controlId 'MBL Worldthreader Control 26.3' 'control'
    $control = Install-CommonMods $control
    $control = Install-WorldCopy $control $worldSource

    $worldthreader = New-PrismProfile $dataRoot $worldthreaderId 'MBL Worldthreader 3.2.0 26.3' 'worldthreader'
    $worldthreader = Install-CommonMods $worldthreader
    $worldthreader = Install-Worldthreader $worldthreader
    $worldthreader = Install-WorldCopy $worldthreader $worldSource

    $script:Result.measurements = [ordered]@{
        minecraftVersion = '26.3'
        fabricLoaderVersion = '0.20.1'
        fabricApiControl = $control.fabricApiJar
        fabricApiWorldthreader = $worldthreader.fabricApiJar
        fabricApiVersion = $script:FabricApiVersion
        fabricApiSha256 = $script:FabricApiSha256
        controlAgentJar = $control.agentJar
        worldthreaderVersion = '3.2.0'
        worldthreaderVersionId = 'hqEvFrrM'
        worldthreaderSha256 = $worldthreader.worldthreaderSha256
        sourceWorldFolder = $sourceName
        sampleSeconds = 20
        profileOrder = 'control-then-worldthreader'
        persistentProcessPerProfile = $true
        scenariosPerProfile = 9
        expectedTotalObservations = 18
    }

    $dimensionOrder = @('minecraft:overworld', 'minecraft:the_nether', 'minecraft:the_end')
    $workloads = @(
        [ordered]@{ id = 'light'; label = 'Light'; chunkRadius = 0; entityCount = 4; cropCount = 8; hopperCount = 2; lightCount = 2; waterSources = 1 },
        [ordered]@{ id = 'medium'; label = 'Medium'; chunkRadius = 1; entityCount = 8; cropCount = 16; hopperCount = 4; lightCount = 4; waterSources = 2 },
        [ordered]@{ id = 'heavy'; label = 'Heavy'; chunkRadius = 2; entityCount = 12; cropCount = 32; hopperCount = 6; lightCount = 8; waterSources = 4 }
    )

    foreach ($profile in @($control, $worldthreader)) {
        $profileResult = [ordered]@{
            variant = $profile.variant
            status = 'failed'
            instanceId = $profile.id
            displayName = $profile.displayName
            modSet = if ($profile.variant -eq 'worldthreader') { @('Fabric API', 'MBL Control Agent', 'Worldthreader 3.2.0') } else { @('Fabric API', 'MBL Control Agent') }
            scenarios = @()
            error = $null
        }
        Log "Launching one persistent profile: $($profile.variant) ($($profile.id))."
        try {
            $null = Start-ProfileGame $profile $prismExe $dataRoot
            $scenarioList = New-Object 'System.Collections.Generic.List[object]'
            $scenarioIndex = 0
            foreach ($dimensionCount in 1..3) {
                foreach ($workload in $workloads) {
                    $scenarioIndex++
                    $scenario = Invoke-Scenario $profile $scenarioIndex $dimensionCount $workload $dimensionOrder
                    $scenarioList.Add($scenario)
                    Log "$($profile.variant): $($scenario.scenarioId) -> $($scenario.status); $($scenario.error)"
                }
            }
            $profileResult.scenarios = @($scenarioList.ToArray())
            $measuredCount = @($profileResult.scenarios | Where-Object status -eq 'measured').Count
            $profileResult.status = if ($measuredCount -eq 9) { 'passed' } else { 'completed-with-invalid-scenarios' }
        } catch {
            $profileResult.error = $_.Exception.Message
            $profileResult.status = 'failed'
            Log "Profile $($profile.variant) failed: $($_.Exception.Message)"
        } finally {
            Close-TestGame
            $script:AgentHost = '127.0.0.1'
            $script:AgentPort = 0
            $script:AgentToken = ''
        }
        $script:Result.rawProfiles += $profileResult
    }

    New-ComparisonAnalysis
    $profilesComplete = @($script:Result.rawProfiles | Where-Object { $_.status -eq 'passed' }).Count -eq 2
    $validPairs = @($script:Result.rawPairs | Where-Object {
        $_.control.status -eq 'measured' -and $_.worldthreader.status -eq 'measured'
    }).Count
    if ($profilesComplete -and $validPairs -eq 9) {
        $script:Result.status = 'passed'
        $script:Result.summary = 'All 18 observations completed across two persistent profiles. See paired per-scenario TPS, CPU measurements, dimension tick threads, and overlap in the report.'
    } else {
        $script:Result.status = 'completed-with-failures'
        $script:Result.summary = "The campaign produced $validPairs of 9 valid paired scenarios. Review profile errors and invalid observations before drawing conclusions."
    }

    $script:Result.validation = [ordered]@{
        expectedObservationCount = 18
        validPairedScenarioCount = $validPairs
        correctnessGate = 'Each active dimension must report world ticks and completed light updates; each fixture must confirm the requested villager count.'
        parallelEvidence = 'Distinct thread IDs and overlapping dimension tick callbacks; mod presence alone is not accepted as proof.'
    }
    $script:Result.metrics = [ordered]@{
        pairedScenarios = $validPairs
        expectedPairs = 9
        sampleWindowSeconds = 20
        activeDimensions = '1, 2, 3'
        workloadLevels = 'light, medium, heavy'
    }
} catch {
    $script:Result.status = 'failed'
    $script:Result.summary = $_.Exception.Message
    Log "Campaign setup failed: $($_.Exception.Message)"
} finally {
    Close-TestGame
    $script:Result.finishedAtUtc = [DateTime]::UtcNow.ToString('o')
    try {
        Write-ComparisonFiles
    } catch {
        $script:Result.warnings += "Report generation failed: $($_.Exception.Message)"
        Log "Report generation failed: $($_.Exception.Message)"
    }
    try {
        [IO.File]::WriteAllText($env:MBL_RESULT_PATH, ($script:Result | ConvertTo-Json -Depth 48), [Text.UTF8Encoding]::new($false))
    } catch {
        Log "Could not write result JSON: $($_.Exception.Message)"
    }
}

if ($script:Result.status -eq 'passed') { exit 0 } else { exit 1 }
