# Fastest piston extender validation

## Selection

This extension uses the host's explicit instance selector:
- **Use**: adds the required automation bridge mod to the selected profile and installs the test world into that profile's saves folder. This modifies the selected profile.
- **Copy**: creates a unique Prism profile copy, then adds the bridge and test world to the copy. The source profile is not changed.
- **Built-in**: creates a new Prism profile with Minecraft 26.3, Fabric Loader 0.20.1, Gluon 3.0.1 (Fabric), Fabric API, and MCAPIBridge.

The extension will not use a previously selected profile silently. It always opens the instance-selection dialog.

## World archive

The Library archive is not embedded in the extension ZIP. When the test starts, a file picker asks for a local copy of `Fastest piston extender.zip`. Save that archive from the ChatGPT Library to your PC first, then select it. The extension checks for `level.dat` and copies the world into the chosen instance's `saves` directory.

## Automation

MCAPIBridge provides local TCP automation on port 4711. Its upstream documentation warns that the bridge grants connected local programs administrative command access; the extension therefore requires a loopback connection and refuses to connect to a non-local address. Do not expose the bridge port to a LAN or public network.

The extension launches directly into the world using Prism's `--world` option. It then checks the expected starting blocks, positions the player at `24 -31 122`, aims at the lever for an in-game right-click, then returns the view toward `24 -31 118`. The click is sent at the actual game-window crosshair. It checks the first destination and cleared path, then uses a datapack scoreboard incremented by the server's tick function to wait exactly 302 counted server ticks before toggling again and checking the final destination and cleared path. It sends `done` to chat and closes the test client.

## Timing qualification

A bundled world datapack increments a scoreboard once per server tick (Minecraft 26.3 data-pack format 121.0). The test waits for a scoreboard target of +1 tick after the first toggle and +302 ticks after the second toggle; it does not convert seconds into ticks. The external bridge still has request/response latency, so the result records both the exact target and the tick count observed when the bridge returned. `firstTickExact` and `secondTickRangeExact` distinguish an exact observation from a late poll.

## Results

The run writes `result.json` with individual block observations, lever-state observations, timings, pass/fail checks, and warnings. The host also generates a readable `summary.md`.
