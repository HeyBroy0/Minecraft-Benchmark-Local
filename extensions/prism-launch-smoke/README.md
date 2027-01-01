# Prism profile provisioning and launch smoke test

This extension is a small end-to-end validation workload for the desktop host.

## Inputs

- Select a Fabric profile in the app's Instances tab.
- Configure the Prism Launcher executable and the Prism data root in Settings.
- The source profile must be a local Prism instance under the selected data root's instances directory.
- The source profile must not be moved or deleted while the benchmark runs.

Optional environment overrides:

- MBL_LAUNCH_TIMEOUT_SECONDS (default 180)
- MBL_RESOURCE_TIMEOUT_SECONDS (default 300)
- MBL_RESOURCE_STABLE_SECONDS (default 8)
- MBL_RESOURCE_FALLBACK_SECONDS (default 45)

## What it does

1. Validates the selected source profile and its Fabric loader metadata.
2. Creates a unique sibling profile under Prism's instances directory.
3. Copies the profile contents to the new folder. It refuses symbolic links rather than following an external path.
4. Updates only the copied instance.cfg name, UUID, and play-time counters. It removes copied log/crash-report folders so readiness detection uses the new run.
5. Starts Prism Launcher with -d <data-root> -l <new-instance-id>.
6. Finds the Java process whose command line references the newly created instance, then records when its window becomes visible.
7. Waits for the client's resource reload marker and a configurable quiet interval in latest.log. If no marker appears, it uses a longer window-visible/log-stable fallback and records that weaker criterion in the result.
8. Closes only the Java process identified for the new instance. It first requests a normal window close, then force-closes that same process only if it does not exit.

The cloned profile is intentionally retained for inspection and later use. It is never automatically removed. The selected source profile is never modified.

## Measurements

The result JSON includes:
- provisioning duration;
- time from Prism CLI launch to visible Minecraft window;
- time from Prism CLI launch to resource-ready detection;
- time from visible window to ready detection;
- launch and readiness flags;
- selected source profile, created profile ID, game process ID, log path, and detection method.

This is a launcher smoke test, not a performance benchmark. It does not measure FPS, server MSPT, AI behavior, network throughput, or steady-state memory.

## Readiness limitations

Minecraft log formats differ across versions and mod loaders. The primary readiness signal is a logged ResourceManager reload followed by a stable log interval while the game window remains present. When that marker is absent, the fallback waits for a longer stable interval and labels the signal as heuristic. Treat the readiness metric as a first-start diagnostic, not a universal proof that every shader, resource pack, or asynchronous mod task has completed.
