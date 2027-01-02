# Piston extender parity comparison

This extension runs the same piston world and tick-exact test twice, in series:
1. Gluon 3.0.1 + Lithium on Minecraft 26.3 / Fabric Loader 0.20.1.
2. Vanilla-control on Minecraft 26.3 / Fabric Loader 0.20.1, with Fabric API and the MBL Control Agent but without Gluon or Lithium.

Each leg gets a newly provisioned Prism instance with a unique ID and a separate world-save copy. The first Minecraft process is closed before the second is launched. The baseline runs even if the first leg fails.

The world archive is selected once and reused for both runs. Existing Prism instances are not overwritten or modified.

## Vanilla-control qualification

A truly unmodified vanilla instance cannot run the Fabric-based MBL Control Agent that performs normal server-side lever interactions and exact END_SERVER_TICK scheduling. The control profile therefore has Fabric Loader, Fabric API, and the controller agent, but no gameplay optimization mods. It is vanilla game logic, not a completely unmodified vanilla distribution. The report records this qualification.

## Automatic parity attribution

- Both pass: no parity regression detected in this mechanism.
- Vanilla-control passes, Gluon + Lithium fails: regression is associated with the Gluon + Lithium configuration, but this test cannot distinguish which mod or mixin is responsible.
- Vanilla-control fails: the baseline is invalid for attribution.
- Both fail: investigate shared world, controller, and Fabric environment before attributing behavior.

The JSON comparison result references both per-run result files. The host also creates a readable summary.md.

## Instance selection UI

This extension provisions both profiles itself and declares no external instance selection requirement. The instance-selection dialog is app-side, not extension-side; it is intentionally not opened for this self-provisioning comparison. The current host selector remains single-profile and has not been converted into a generic multi-profile comparison selector.

## Test procedure

Each leg uses the same tick-accurate procedure: initial lever OFF and diamond block at 24 -30 16; first lever use through the normal server-side block interaction callback; +1 tick snapshot requiring diamond at 24 -30 116 and no diamond from z=115 through 16; second lever use at +20 ticks; final snapshot at +302 ticks requiring diamond at z=16 and no diamond from z=116 through 17. It sends done on success and closes Minecraft. Failures are recorded and the next leg still runs.

## Lithium version

The runner resolves the latest available Modrinth Fabric build for Minecraft 26.3 and prefers 0.26.6 when available. The resolved version and downloaded mod set are recorded in each result.