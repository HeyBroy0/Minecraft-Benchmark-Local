# Benchmark integrations and tool selection

This document is the repository's reference for integrations that can support Minecraft Benchmark Local (MBL). Select tools by the measurement or automation problem; do not install every integration into every test.

## Default architecture

**Use the MBL Control Agent as the primary local-world control and observation adapter.** It is a small Fabric mod that runs on the integrated single-player server and exposes an authenticated JSON protocol bound to `127.0.0.1`. Its server-thread operations include exact server-tick scheduling, full block-state/property snapshots, player positioning, ordinary block-use callbacks, and task acknowledgements.

This is the preferred foundation for behavior tests that need reproducible tick offsets or state verification. It avoids command-output parsing, log scraping, blind retries of non-idempotent interactions, and desktop mouse automation. The agent reports loaded/unloaded state and observed tick numbers so a test can distinguish an actual state from an unavailable chunk or late observation. The first interaction is itself scheduled on an `END_SERVER_TICK` boundary; subsequent actions and observations are anchored to the exact tick of the preceding interaction.

Security requirements:

- Bind to loopback only and use a fresh session token for every integrated-server session.
- Do not forward the port, bind to a LAN interface, or expose the agent to the public internet.
- Keep each command explicit and auditable. A block-use action must check the expected target block and observe the resulting state.
- Never retry an interaction automatically after a timeout. Query state first because an interaction may have succeeded even if the client missed its acknowledgement.
- Keep the test agent/mod set consistent across benchmark comparisons and record the instrumentation in result metadata.

## Integration catalogue

### MBL Control Agent — primary automation and tick observations

**Use for:** local single-player benchmark setup, deterministic server-tick scheduling, player control, typed block-state reads, and block interactions.

**Strengths:** executes on the Minecraft server thread; `ServerTickEvents.END_SERVER_TICK` provides a server-tick boundary; snapshots include block properties; requests and scheduled operations have explicit acknowledgements; local access is token-authenticated.

**Limitations:** it is intended for integrated single-player worlds, not a remote or dedicated-server management product. It is instrumentation and can affect measured performance, so it must be present consistently in runs being compared. It does not replace a profiler.

### Fabric API — in-process event foundation

**Use for:** server lifecycle, tick callbacks, player and world event instrumentation, and building small focused Fabric agents.

**Strengths:** directly integrates with the target server and avoids polling external logs for events that already exist in the game lifecycle.

**Limitations:** callbacks and mappings can change with Minecraft versions; pin the Minecraft, Loader, Fabric API, Loom, and Java versions together and validate against the exact target release.

### MCAPIBridge — optional legacy adapter

**Use for:** existing adapters or older extensions that need its supported query surface.

**Important limitation:** its `server.runCommand` path suppresses command output and does not provide a query response. The `world.getBlock` response returns a block identifier, not the complete block-state property map. Do not use command feedback in `latest.log` as an acknowledgement channel, tick counter, or lever-state detector. It is not the selected control channel for the piston validation test.

### Carpet — optional diagnostics and controlled tick experiments

**Use for:** manual diagnostics such as tick health, entity counts, and controlled stepping/freezing experiments in a compatible Fabric world.

**Strengths:** offers useful commands for observing tick health and exploring tick-sensitive behavior.

**Limitations:** freezing or stepping changes the workload and is not representative of normal real-time performance. Use it for deterministic debugging, not as the default timing mechanism in a performance run. Verify the exact release supports the target Minecraft version before adding it.

### Spark — optional profiling and health reporting

**Use for:** profiling CPU hot paths, inspecting memory/heap behaviour, observing garbage collection, and investigating server health.

**Strengths:** provides profiling and diagnostic output that complements a benchmark's own timing and result collection.

**Limitations:** profiler activity has overhead. Prefer a separate diagnostic pass after the behavior test or use a documented, identical profiling window across all comparison runs. Do not mix profiled and unprofiled results as if they were directly comparable.

### Minecraft Server Management Protocol (MSMP/MCSMP) — dedicated-server lifecycle

**Use for:** management workflows around a dedicated Minecraft server, such as server settings, player/allowlist administration, save/stop operations, and management notifications.

**Strengths:** protocol-based management is more structured than parsing console logs and is suitable for remote server lifecycle automation when deliberately configured.

**Limitations:** it is not the chosen interface for an integrated single-player world, exact per-tick callbacks, or complete block-state reads. Do not assume that a dedicated-server management endpoint exists in a Prism single-player instance.

### Mineflayer — optional network-client/load generation

**Use for:** experiments requiring real protocol clients, player-like network load, or connection behaviour.

**Strengths:** models a client communicating through the Minecraft network protocol rather than mutating server state directly.

**Limitations:** client physics timers are not authoritative server tick counters. Minecraft 26.3 protocol compatibility must be verified against a pinned compatible release/fork before use; do not make it a core dependency until login, play-state, and interaction packets are validated on the target version.

### MineBench — possible client-side benchmark adapter

**Use for:** repeatable client-side cases where FPS, frame-time, memory, and GPU timing are the target rather than server redstone behaviour.

**Limitations:** keep this separate from server-side piston tests. A client benchmark result is not a substitute for server tick or block-state measurements. Pin the exact compatible release and record its instrumentation.

### Catalyst — architectural reference, not a dependency

**Use for:** design ideas for isolated benchmark stages, repeatable trials, median reporting, world ownership/safety markers, and keeping profiling outside the measured window.

**Limitations:** it is not a drop-in Fabric integration for this project. Treat it as a reference for test structure and result methodology rather than a library to install.

### Calcite and Horizon — cross-server comparators

These projects provide useful reference material for server-side workload categories, bot/client load, world generation, join/flying, lighting, and other performance scenarios. They are separate server implementations/harnesses, not Fabric mods to install into the Prism test profile. Use them as comparative research and design references only.

## Benchmark methodology

- Separate **behaviour validation** (did the intended game mechanic happen?) from **performance measurement** (how quickly and efficiently did it happen?).
- Prefer 3–5 repetitions and report the median alongside the individual runs. Do not discard failed runs silently; preserve failure reasons.
- Keep Minecraft version, loader, mod set, JVM arguments, world, simulation distance, render distance, power mode, and background workload fixed when comparing runs.
- Measure cold launch and warm launch separately. Record provisioning, process/window readiness, world readiness, and test-window duration as separate phases.
- Record the agent/profiler version and whether diagnostic instrumentation was enabled.
- If profiling is enabled, use the same profiler configuration and measured window for each comparison or move the profiler pass outside the scored window.
- Keep server tick counts separate from wall-clock seconds. Record both the intended server tick and the actual tick at which an observation ran.
- Treat unloaded chunks and missing entities as explicit unavailable/error states, not as empty-world results.
- Prefer authenticated local protocols and structured JSON over log scraping, fixed sleeps, and desktop mouse coordinates.

## Version maintenance

Every integration must declare the Minecraft versions/loaders it supports, a pinned version or compatible version-selection rule, setup/teardown steps, and its effect on the measured workload. Test version upgrades in CI where possible and keep optional tools out of a test's profile unless the extension explicitly requires them.
