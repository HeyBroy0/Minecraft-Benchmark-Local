# MBL Control Agent

A Fabric mod providing a typed, tick-aware control surface for Minecraft Benchmark Local.

## Target versions

- Minecraft Java 26.3
- Fabric Loader 0.20.1 or newer
- Fabric API 0.170.0+26.3
- Java 25

## Security

The agent starts only for an integrated single-player server. It binds exclusively to `127.0.0.1` on an ephemeral TCP port and creates a cryptographically random 256-bit session token. The endpoint and token are written to `config/mbl-control-agent/endpoint.json` for the lifetime of that world and removed when the server stops.

Each request must include the token. Non-loopback clients are rejected. Do not forward the port, change the bind address, or expose the agent to a LAN or the public internet.

## Protocol

One newline-delimited JSON request is accepted per TCP connection. Example:

```json
{"id":"request-id","token":"session-token","op":"status"}
```

Success: `{"ok":true,"data":{...}}`. Error: `{"ok":false,"error":"..."}`. Open a fresh loopback connection for each request, send one JSON line, read one JSON line, then close it.

### Operations

- `status`: protocol version, agent version, current server tick, and connected players.
- `teleportLook`: teleport a player and set the direction the player's eyes face.
- `snapshot`: read up to 4096 overworld block positions, including block IDs and complete state properties. Unloaded chunks are explicitly marked `loaded:false`.
- `interact`: invoke the block's regular `useWithoutItem` callback as a player. It checks the loaded chunk, permission, expected block ID/property preconditions, and a six-block maximum distance. It returns before/after states and the server tick. This is not a raw block-state mutation.
- `chat`: broadcast a system message to all players in the integrated world.
- `schedule`: enqueue a `snapshot` or `interact` at an explicit future server tick.
- `scheduleAfter`: enqueue a `snapshot` or `interact` relative to the server tick when the request reaches the server thread.
- `awaitTask`: wait for and collect a previously scheduled task result.

An `interact` or `snapshot` task can contain `scheduleAfter` children. Children are anchored to the exact `END_SERVER_TICK` at which the parent task executes. This supports sequences such as interact, observe +1 tick, interact +20 ticks, observe +302 ticks.

## Build

From the repository root:

```powershell
gradle -p extensions/mbl-control-agent build
```

The extension packaging workflow uses Java 25 and Gradle 9.6.0, builds the agent, stages the JAR inside the piston validation ZIP, and does not commit generated binaries.
