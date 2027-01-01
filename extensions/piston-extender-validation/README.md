# Fastest piston extender validation

## Selection

The host opens its instance selector for each run:

- **Use** installs the MBL Control Agent and any missing test dependency into the selected Prism profile. This modifies that profile.
- **Copy** makes a unique Prism profile copy before installing the agent and world. The selected source profile is left unchanged.
- **Built-in** creates a new Minecraft 26.3 + Fabric Loader 0.20.1 profile, then installs Fabric API, Gluon 3.0.1, and the MBL Control Agent.

The selected profile must be Minecraft 26.3 with Fabric Loader. The built-in profile is the most reproducible starting point for this test.

## World archive

The world archive is not embedded in source control. When the extension starts, a file picker asks for a local copy of **Fastest piston extender.zip**. Select the archive that contains the target world and its level.dat. The extension copies that world into the selected profile's saves directory and does not overwrite an existing save with the same folder name.

## Control and timing

The package contains the MBL Control Agent Fabric mod. It starts only on an integrated single-player server, binds only to 127.0.0.1 on an ephemeral port, and publishes a fresh random session token in the profile's config/mbl-control-agent/endpoint.json. The extension uses that token for newline-delimited JSON requests. It does not install or rely on MCAPIBridge, scoreboard output in latest.log, or desktop mouse simulation.

The agent performs the lever action through the normal server-side block-use callback, checking the expected lever state first. It schedules both actions and observations on ServerTickEvents.END_SERVER_TICK:

1. Invoke the first lever interaction at a server tick boundary.
2. Observe the lever and diamond-block path exactly 1 server tick later. The diamond block must be at 24 -30 116, and there must be no diamond block from z=115 through z=16.
3. Invoke the second lever interaction exactly 20 server ticks after the first interaction.
4. Observe the final state exactly 302 server ticks after the second interaction. The diamond block must be back at 24 -30 16, and there must be no diamond block from z=116 through z=17.

The player is positioned at 24 -31 122 and looks toward the lever/machine. The test checks the initial lever at 24 -32 118 is off and the initial diamond block is at 24 -30 16. Narrator is disabled, master volume is set to 0.0, and simulation distance is set to 12 chunks. Before the initial snapshot, the agent explicitly loads every chunk intersecting the piston corridor (including the distant z=16 endpoint) and verifies that each requested chunk is available. This avoids treating a still-loading or out-of-simulation-distance chunk as air. On success, the agent broadcasts “done” in world chat and the game is closed.

An observation reports the actual END_SERVER_TICK number, requested target tick, and whether they match. Unloaded chunks are explicit failures rather than silently interpreted as air. Chunk preparation has a longer timeout because disk reads or terrain generation can take longer than ordinary control requests.

The agent temporarily force-loads the distinct corridor chunks before snapshots and records whether each was already force-loaded or added by the agent. Only tickets added by the agent are released when the integrated server shuts down, so pre-existing user force-load settings are preserved.
 Non-idempotent interactions are not blindly retried after a timeout; the extension reads state and fails with diagnostic data.

## Building

GitHub Actions builds the Fabric Control Agent using Java 25 and Gradle 9.6.0, stages its JAR in lib/, validates the PowerShell entrypoint, and packages this extension alone. The generated agent JAR is not committed as source.

See ../../docs/INTEGRATIONS.md for the integration catalogue, rationale, limitations, and benchmark methodology.
