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

The extension launches directly into the world using Prism's `--world` option. It then checks the expected starting blocks, aims the player at the lever and performs an in-game right-click, checks the first destination and cleared path, waits 20 nominal ticks, toggles again, and checks the final destination and cleared path. It sends `done` to chat and closes the test client.

## Timing qualification

The first post-toggle check is made on the first bridge round-trip after a 50 ms tick interval. The second phase uses a 15.0–15.15 second nominal 20 TPS window. These are wall-clock approximations, not a hard server-tick counter. The JSON result records actual elapsed times and marks the timing mode as approximate. A future tick-counter adapter is needed before claiming cycle-exact tick validation on a lagging world.

## Results

The run writes `result.json` with individual block observations, lever-state observations, timings, pass/fail checks, and warnings. The host also generates a readable `summary.md`.
