# Extension package API (schema 1)

An extension is a ZIP with manifest.json at its root and a PowerShell entry point. It may also contain world folders, config files, data sets, helper scripts, and raw result files.

## Minimal layout

    my-extension.zip
    |-- manifest.json
    |-- run.ps1
    |-- worlds/                 optional, extension-owned data
    |-- config/                 optional benchmark settings
    \-- resources/              optional reference material

Example manifest:

    {
      "schemaVersion": 1,
      "id": "example-worldgen",
      "name": "Example world generation test",
      "version": "1.0.0",
      "description": "A self-contained example workload.",
      "category": "server",
      "entryPoint": "run.ps1",
      "requiresPrismInstance": false
    }

IDs must be lowercase letters, digits, and hyphens. The entry point must be a relative path inside the package. The base importer rejects rooted paths, parent traversal, ZIP symlinks, duplicate IDs, and archives whose expanded size exceeds the safety limit. Import is staged and moved into place only after validation.

A standalone .ps1 can also be imported. The app wraps it in a generated manifest and stores a private copy under its extensions directory.

## Runtime contract

The application starts the entry point using Windows PowerShell:

    powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <entryPoint>

The process inherits these environment variables:

| Variable | Meaning |
| --- | --- |
| MBL_APP_ROOT | Directory containing the portable app |
| MBL_DATA_DIR | App-owned data directory |
| MBL_EXTENSION_DIR | Installed extension directory |
| MBL_RUN_DIR | Unique output directory for this execution |
| MBL_RESULT_PATH | Suggested path for the final result JSON |
| MBL_SETTINGS_PATH | Snapshot of app settings for this run |
| MBL_SELECTED_INSTANCE_ID | Selected Prism profile folder ID, or empty |
| MBL_APP_VERSION | App version |

Extensions should write machine-readable results to MBL_RESULT_PATH and ordinary progress to stdout/stderr. The app captures both streams in the app log and stores a run.json record beside the extension's output. A result file may contain status, summary, metrics, and artifacts; keep values JSON-serializable.

Example result:

    {
      "status": "passed",
      "summary": "Provisioned and launched a cloned profile.",
      "metrics": {
        "provision_seconds": 5.2,
        "window_seconds": 18.4,
        "resources_ready_seconds": 31.7
      }
    }

## Security and lifecycle

Extensions are trusted local code, not sandboxed plugins. A PowerShell script runs with the current Windows user's permissions and can access files and processes allowed to that user. The UI warns before importing and asks for confirmation before every execution. Review the full package source before approval.

An extension must:
- never modify its selected source instance or unrelated files;
- use a unique destination for generated instances and refuse collisions;
- clean up only processes and temporary resources that it created;
- write a result even on failure when practical;
- record its readiness criteria and any heuristic limits;
- leave useful diagnostic logs in its run directory.

The v1 host runner supports PowerShell entry points. The manifest is intentionally small so a future host can add typed .NET adapters, protocol drivers, benchmark discovery, and streaming metric schemas without making the desktop shell workload-specific.
