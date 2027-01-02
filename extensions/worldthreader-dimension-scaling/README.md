# Worldthreader dimension scaling comparison

This extension provisions two new Prism profiles from the same Minecraft 26.3 / Fabric 0.20.1 baseline:

- **Control:** Fabric API + MBL Control Agent, without Worldthreader.
- **Worldthreader:** the same files plus Worldthreader 3.2.0 (Modrinth version hqEvFrrM).

It asks once for an existing world folder containing level.dat, then copies that source world into both new profiles. The selected source is not modified.

## Campaign

Each profile is launched once. The Minecraft process remains open while all nine scenarios run in sequence:

| Active dimensions | Workloads |
| --- | --- |
| Overworld | Light, medium, heavy |
| Overworld + Nether | Light, medium, heavy |
| Overworld + Nether + End | Light, medium, heavy |

Each active dimension receives the same workload level. Increasing the active dimension count therefore increases total declared work while preserving the per-dimension fixture. The campaign produces 18 observations (nine per profile).

The bounded workload combines:
- Force-loaded chunks in each selected dimension, without requiring a player in that dimension.
- Villager AI.
- Wheat random ticks.
- Hopper block entities.
- Flowing water / scheduled fluid updates.
- Repeated sea-lantern toggles to keep light-engine updates active.

Each observation uses a fixed 20-second wall-clock measurement window. There is deliberately no warm-up phase or randomized order in this first screening pass. The control profile runs first, then the Worldthreader profile, so order effects are not controlled.

## Measurements

The agent records:
- Integrated-server ticks and ticks per second.
- Per-dimension world tick counts and average tick callback time.
- Server-thread CPU time and CPU time from threads observed executing dimension tick callbacks.
- Total JVM thread CPU time.
- Distinct dimension tick threads, maximum overlapping dimension tick callbacks, and completed light updates.
- Chunk preparation, fixture counts, active dimension set, and validation status.

Worldthreader may fall back to serial ticking. The report therefore does not infer parallelism from the mod being present: it reports actual thread IDs/names and observed overlap. A run with no overlap is reported as “no parallel execution observed,” not as a multithreaded speedup.

## Running

1. Configure the Prism Launcher executable and data root in the app.
2. Import the generated ZIP extension and run it.
3. Select a disposable Minecraft world folder when prompted. The extension makes a fresh copy for each profile.
4. Keep the app open while the extension provisions and runs both profiles.

New Prism profiles and worlds are retained for inspection. The run folder contains comparison-report.md, scenario-results.csv, and the structured result.json.

## Scope and caveats

This is an initial single-pass screening comparison, not a statistical performance claim. It measures an integrated single-player server, not a dedicated multiplayer server. The MBL Control Agent is present in both profiles; it is identical in the compared configurations. Worldthreader is pinned to the published Fabric 26.3 build.

The test uses a capped, fixed-time workload. It does not use /tick sprint and does not run both profiles simultaneously, avoiding deliberate system-wide saturation or two-server CPU contention.
