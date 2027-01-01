# Fastest piston extender validation

## Selection

The host opens its instance selector for each run:

- **Use** installs the MBL Control Agent and any missing test dependency into the selected Prism profile. This modifies that profile.
- **Copy** makes a unique Prism profile copy before installing the agent and world. The selected source profile is left unchanged.
- **Built-in** creates a new Minecraft 26.3 + Fabric Loader 0.20.1 profile, then installs Fabric API, Gluon 3.0.1, and the MBL Control Agent.

The selected profile must be Minecraft 26.3 with Fabric Loader. The built-in profile is the most reproducible starting point for this test.

## World archive

The extension loads its world automatically from its own `world/` directory. The actual world save should be committed under `world/Fastest piston extender/` with `level.dat`, `region/`, and the remaining save folders directly inside it; the extension then copies that save into the selected profile's `saves/` directory. It never overwrites an existing save with the same folder name. Until the source world save is added to that directory, a ZIP file picker remains as a temporary fallback.

## Control and timing

The package contains the MBL Control Agent Fabric mod. It starts only on an integrated single-player server, binds only to 127.0.0.1 on an ephemeral port, and publishes a fresh random session token in the profile's config/mbl-control-agent/endpoint.json. The extension uses that token for newline-delimited JSON requests. It does not install or rely on MCAPIBridge, scoreboard output in latest.log, or desktop mouse simulation.

The agent performs the lever action through `ServerPlayerGameMode.useItemOn`, with the hit face computed from the player's actual side of the target block and the expected lever state checked first. This follows the vanilla server interaction path instead of calling the block-use method directly. It schedules both actions and observations on ServerTickEvents.END_SERVER_TICK:

1. Invoke the first lever interaction at a server tick boundary.
2. Observe the lever and diamond-block path exactly 1 server tick later. The diamond block must be at 24 -30 116, and there must be no diamond block from z=115 through z=16.
3. Invoke the second lever interaction exactly 20 server ticks after the first interaction.
4. Observe the final state exactly 302 server ticks after the second interaction. The diamond block must be back at 24 -30 16, and there must be no diamond block from z=116 through z=17.

The player is positioned at 24 -31 122 and looks down the piston corridor toward its midpoint (z≈67), rather than staring only at the lever. Client render distance is set to 16 chunks. Before the initial snapshot, the extension waits for all seven target chunks to be present in the client world for at least 100 consecutive client ticks and for at least 60 completed world-render frames with those chunks loaded. It also waits for at least 100 integrated-server ticks after chunk preparation. The client readiness report records loaded target chunks, stable ticks, render frames, and chunk load/unload events. The test checks the initial lever at 24 -32 118 is off and the initial diamond block is at 24 -30 16. Narrator is disabled, master volume is set to 0.0, and simulation distance is set to 12 chunks. Before the initial snapshot, the agent force-loads every chunk intersecting the piston corridor (including the distant z=16 endpoint), without relying on the player's current chunk position. Those temporary world-level force-load tickets remain in place if the player moves and are removed on server shutdown only when the agent itself added them. This is separate from client visibility: the client monitor independently verifies that the relevant chunks have arrived and been rendered.

An observation reports the actual END_SERVER_TICK number, requested target tick, and whether they match. Unloaded chunks are explicit failures rather than silently interpreted as air. Chunk preparation has a longer timeout because disk reads or terrain generation can take longer than ordinary control requests.

The agent temporarily force-loads the distinct corridor chunks before snapshots and records whether each was already force-loaded or added by the agent. Only tickets added by the agent are released when the integrated server shuts down, so pre-existing user force-load settings are preserved.
 Non-idempotent interactions are not blindly retried after a timeout; the extension reads state and fails with diagnostic data. The second lever interaction is not even scheduled unless the +1-tick extension check passes. If the first check fails, the extension observes the mechanism again at +20 ticks but deliberately skips retraction, then leaves Minecraft open for visual inspection. Any later-phase failure also leaves the world open; successful runs close the game normally.

## Building

GitHub Actions builds the server and client Fabric Control Agent using Java 25 and Gradle 9.6.0, stages its JAR in lib/, validates the PowerShell entrypoint, and publishes a single direct-import artifact: the downloaded ZIP has `manifest.json`, `run.ps1`, `lib/`, and `world/` at its root (there is no nested extension ZIP). The generated agent JAR is not committed as source.

See ../../docs/INTEGRATIONS.md for the integration catalogue, rationale, limitations, and benchmark methodology.
