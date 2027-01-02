$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Log([string]$Message) { Write-Output ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Message) }
$comparisonResultPath = $env:MBL_RESULT_PATH
$started = [DateTime]::UtcNow
$watch = [Diagnostics.Stopwatch]::StartNew()
$comparison = [ordered]@{ schemaVersion=1; status='failed'; summary='Comparison did not complete.'; startedAtUtc=$started.ToString('o'); finishedAtUtc=$null; testPlan='Same piston world and exact tick-boundary procedure for both mod sets.'; variants=@(); parityAnalysis=@{}; warnings=@('Vanilla-control includes Fabric Loader, Fabric API and the MBL Control Agent for automation. It is vanilla game logic, not an unmodified vanilla distribution.') }
try {
    if (-not $env:MBL_SETTINGS_PATH -or -not (Test-Path -LiteralPath $env:MBL_SETTINGS_PATH)) { throw 'Host settings snapshot is missing.' }
    $settings = Get-Content -LiteralPath $env:MBL_SETTINGS_PATH -Raw | ConvertFrom-Json
    $prismExe = [string]$settings.PrismExecutable; $dataRoot = [string]$settings.PrismDataRoot
    if (-not (Test-Path -LiteralPath $prismExe -PathType Leaf)) { throw 'Prism Launcher executable is not configured.' }
    if (-not (Test-Path -LiteralPath (Join-Path $dataRoot 'instances') -PathType Container)) { throw 'Prism instances directory is missing.' }
    $bundled = Join-Path $PSScriptRoot 'world'
    $bundledLevel = if (Test-Path -LiteralPath $bundled) { Get-ChildItem -LiteralPath $bundled -Filter 'level.dat' -File -Recurse | Select-Object -First 1 } else { $null }
    if (-not $bundledLevel) {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object Windows.Forms.OpenFileDialog
        $dialog.Title = 'Select Fastest piston extender.zip (used unchanged for both runs)'
        $dialog.Filter = 'Minecraft world archive (*.zip)|*.zip'; $dialog.CheckFileExists = $true
        if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'World archive selection cancelled.' }
        $env:MBL_WORLD_ARCHIVE = $dialog.FileName
    }
    $childPath = Join-Path $PSScriptRoot 'run-single.ps1'
    if (-not (Test-Path -LiteralPath $childPath -PathType Leaf)) { throw 'Comparison child runner run-single.ps1 is missing.' }
    $variants = @(@{ id='gluon-lithium'; label='Gluon 3.0.1 + Lithium' }, @{ id='vanilla-control'; label='Vanilla 26.3 control' })
    foreach ($variant in $variants) {
        Log "Starting comparison leg: $($variant.label)"
        $resultPath = Join-Path $env:MBL_RUN_DIR ($variant.id + '.json')
        $env:MBL_TEST_VARIANT = $variant.id; $env:MBL_COMPARISON_MODE = '1'
        $env:MBL_RESULT_PATH = $resultPath; $env:MBL_SELECTED_INSTANCE_ID = ''; $env:MBL_SELECTED_INSTANCE_MODE = 'built-in'
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $childPath
        $exitCode = $LASTEXITCODE
        $entry = [ordered]@{ id=$variant.id; label=$variant.label; exitCode=$exitCode; resultPath=$resultPath; status='missing'; summary=''; instanceId=$null; checks=@{}; measurements=@{}; observations=@{} }
        if (Test-Path -LiteralPath $resultPath -PathType Leaf) {
            $r = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
            $entry.status=[string]$r.status; $entry.summary=[string]$r.summary; $entry.instanceId=[string]$r.instanceId
            $entry.checks=$r.checks; $entry.measurements=$r.measurements; $entry.observations=$r.observations
        }
        $comparison.variants += $entry
        if ($entry.status -ne 'passed') { Log "Variant $($variant.id) failed or did not complete; continuing to baseline." }
    }
    $first = $comparison.variants | Where-Object id -eq 'gluon-lithium' | Select-Object -First 1
    $baseline = $comparison.variants | Where-Object id -eq 'vanilla-control' | Select-Object -First 1
    $a = ($first.status -eq 'passed'); $b = ($baseline.status -eq 'passed')
    $attribution = if ($b -and $a) { 'Both passed: no parity regression detected.' } elseif ($b -and -not $a) { 'Vanilla-control passed and Gluon + Lithium failed. The issue is associated with the Gluon + Lithium configuration, but this test cannot identify the responsible mod or mixin.' } elseif (-not $b -and $a) { 'Gluon + Lithium passed but vanilla-control failed. Baseline is invalid; inspect run logs before attributing behavior.' } else { 'Both failed. The test cannot attribute the behavior change; investigate shared world, controller agent, and Fabric baseline.' }
    $comparison.parityAnalysis = [ordered]@{ gluonLithiumBehaviorPassed=$a; vanillaControlBehaviorPassed=$b; attribution=$attribution }
    if ($a -and $b) { $comparison.status='passed'; $comparison.summary='Both configurations passed the piston extender behavior checks.' } else { $comparison.status='completed-with-failures'; $comparison.summary='Both comparison legs were attempted; at least one failed. See per-run results and parity analysis.' }
} catch { $comparison.status='failed'; $comparison.summary=$_.Exception.Message; Log "Comparison setup failed: $($_.Exception.Message)" }
finally {
    $watch.Stop(); $comparison.measurements=[ordered]@{ total_seconds=[math]::Round($watch.Elapsed.TotalSeconds,3) }
    $comparison.finishedAtUtc=[DateTime]::UtcNow.ToString('o')
    [IO.File]::WriteAllText($comparisonResultPath,($comparison | ConvertTo-Json -Depth 32),[Text.UTF8Encoding]::new($false))
}
if ($comparison.status -eq 'passed') { exit 0 } else { exit 1 }