# Minecraft Benchmark Local

A portable, Windows-first workbench for repeatable Minecraft Java Edition performance experiments.

## Branch layout

- **app/base-application** — the desktop application, extension contract, and the base Windows build workflow.
- **extensions/addition-builder** — sample benchmark packages and the extension validation/packaging workflow. This branch is based on the base application branch.

The default main branch is kept as the project landing point.

## Design goals

- Portable Windows x64 application; no account, telemetry, remote service, or app-side network requirement.
- Prism Launcher is the instance manager. The app discovers profiles from a selected Prism data root and can target an existing profile.
- Benchmark content is supplied by extension packages. A package can carry worlds, data files, scripts, workload definitions, parsers, and result metadata.
- The base app owns navigation, extension discovery/import, process execution, logs, run records, and result folders. Extensions own the actual workload and measurement procedure.
- Original Prism instances are treated as read-only by the sample provisioner. It creates a new sibling instance folder and never resets or overwrites the selected profile.

## Build

On Windows with the .NET 10 SDK:

    dotnet publish .\src\MinecraftBenchmarkLocal\MinecraftBenchmarkLocal.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -o .\dist

The GitHub Actions workflow on app/base-application builds the same self-contained Windows x64 publish and uploads a ZIP artifact. The executable and its data directory can be kept together; settings, extensions, logs, and results are stored under data beside the executable.

## First use

1. Download and extract the Windows build artifact.
2. Open Settings and select prismlauncher.exe plus the Prism data root (the directory containing instances\).
3. Refresh Instances and select a source profile.
4. Import an extension ZIP or PowerShell script under Extensions.
5. Review its source and permissions, then explicitly confirm each run. Extension code executes as your Windows user; only import code you trust.

See docs/EXTENSION_API.md for the package format and execution contract.

## Benchmarking notes

- Keep Minecraft version, Java runtime, mod set, world seed, view/simulation distance, JVM arguments, and machine power mode fixed between comparable runs.
- Do not compare first-run shader/resource cache costs with warmed runs unless cold-start behavior is the actual metric.
- Record the exact pack/mod versions and workload configuration with every result.
- A launcher smoke test measures provisioning and client startup. It is not a server MSPT, network-throughput, or AI-behavior benchmark.

## Integration catalogue

See **[docs/INTEGRATIONS.md](docs/INTEGRATIONS.md)** for the recommended control/profiling integrations, version-compatibility notes, security boundaries, limitations, and benchmark methodology.

The piston validation extension now uses the MBL Control Agent for authenticated loopback control, exact server-tick scheduling, block-state property reads, and real server-side block-use callbacks. Optional integrations such as Carpet, Spark, Mineflayer, and the Minecraft Server Management Protocol are selected only when a test requires their specific capabilities.

## Related work and integration direction

- MineBench is a Fabric client benchmark with repeatable flight/static/sky cases and FPS/frame-time, memory, GPU-time, and optional Spark tick metrics. It is a natural future client-side adapter: https://modrinth.com/mod/minebench
- Calcite benchmark documentation describes bot load, world generation, client join/flying, lighting, and parallel-region tests: https://github.com/ellipog/calcite/tree/main/bench. Calcite is a separate server implementation and harness, not a Fabric optimization mod to install into a Prism profile.
- Horizon performance notes describe a separate server implementation and bot workloads: https://playhorizon.dev/docs/performance. Treat it as a cross-server comparator, not as a Fabric mod.
- Spark is a useful profiler integration for compatible Fabric servers (tick times, CPU profiles, memory): https://spark.lucko.me/

The project deliberately does not bundle third-party mod JARs or benchmark worlds. Extensions should document licenses, supported Minecraft/loader versions, and provenance for every bundled asset.
