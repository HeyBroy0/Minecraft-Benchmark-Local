using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace MinecraftBenchmarkLocal.Services;

public sealed class AppPaths
{
    public string Root { get; } = AppContext.BaseDirectory;
    public string DataDirectory => Path.Combine(Root, "data");
    public string ExtensionsDirectory => Path.Combine(DataDirectory, "extensions");
    public string RunsDirectory => Path.Combine(DataDirectory, "runs");
    public string LogsDirectory => Path.Combine(DataDirectory, "logs");
    public string SettingsFile => Path.Combine(DataDirectory, "settings.json");
    public string LogFile => Path.Combine(LogsDirectory, "application.log");

    public void EnsureCreated()
    {
        Directory.CreateDirectory(DataDirectory);
        Directory.CreateDirectory(ExtensionsDirectory);
        Directory.CreateDirectory(RunsDirectory);
        Directory.CreateDirectory(LogsDirectory);
    }
}

public sealed class AppLogger
{
    private readonly string _filePath;
    private readonly object _gate = new();
    public event Action<string>? MessageWritten;

    public AppLogger(string filePath) => _filePath = filePath;
    public void Info(string message) => Write("INFO", message);
    public void Warn(string message) => Write("WARN", message);
    public void Error(string message) => Write("ERROR", message);

    private void Write(string level, string message)
    {
        var line = $"[{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff zzz}] [{level}] {message}";
        lock (_gate)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_filePath)!);
            File.AppendAllText(_filePath, line + Environment.NewLine, new UTF8Encoding(false));
        }
        MessageWritten?.Invoke(line);
    }
}

public static class SettingsStore
{
    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true, PropertyNameCaseInsensitive = true };

    public static AppSettings Load(AppPaths paths)
    {
        AppSettings? settings = null;
        try
        {
            if (File.Exists(paths.SettingsFile))
                settings = JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(paths.SettingsFile), JsonOptions);
        }
        catch { /* An unreadable settings file is treated as first-run configuration. */ }

        settings ??= new AppSettings();
        if (string.IsNullOrWhiteSpace(settings.PrismDataRoot))
        {
            var roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            var candidate = Path.Combine(roaming, "PrismLauncher");
            if (Directory.Exists(Path.Combine(candidate, "instances")))
                settings.PrismDataRoot = candidate;
            else if (Directory.Exists(Path.Combine(paths.Root, "instances")))
                settings.PrismDataRoot = paths.Root;
        }

        if (string.IsNullOrWhiteSpace(settings.PrismExecutable))
        {
            var candidates = new[]
            {
                Path.Combine(settings.PrismDataRoot, "prismlauncher.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "PrismLauncher", "prismlauncher.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Prism Launcher", "prismlauncher.exe")
            };
            settings.PrismExecutable = candidates.FirstOrDefault(File.Exists) ?? "";
        }
        return settings;
    }

    public static void Save(AppPaths paths, AppSettings settings)
    {
        Directory.CreateDirectory(paths.DataDirectory);
        File.WriteAllText(paths.SettingsFile, JsonSerializer.Serialize(settings, JsonOptions), new UTF8Encoding(false));
    }
}

public sealed class ExtensionPackageService
{
    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true, WriteIndented = true };
    private static readonly Regex IdPattern = new("^[a-z0-9][a-z0-9-]{1,63}$", RegexOptions.Compiled);
    private const long MaxExpandedBytes = 1_500_000_000;
    private const int MaxEntries = 20_000;

    private readonly AppPaths _paths;
    private readonly AppLogger _log;

    public ExtensionPackageService(AppPaths paths, AppLogger log)
    {
        _paths = paths;
        _log = log;
    }

    public IReadOnlyList<ExtensionPackage> Discover()
    {
        var packages = new List<ExtensionPackage>();
        foreach (var directory in Directory.EnumerateDirectories(_paths.ExtensionsDirectory))
        {
            var manifestPath = Path.Combine(directory, "manifest.json");
            if (!File.Exists(manifestPath)) continue;
            try
            {
                var manifest = JsonSerializer.Deserialize<ExtensionManifest>(File.ReadAllText(manifestPath), JsonOptions)
                    ?? throw new InvalidDataException("Manifest is empty.");
                ValidateManifest(manifest);
                var entry = ResolveEntryPoint(directory, manifest.EntryPoint);
                if (!File.Exists(entry)) throw new FileNotFoundException("Extension entry point is missing.", entry);
                packages.Add(new ExtensionPackage { Manifest = manifest, DirectoryPath = directory, EntryPointPath = entry });
            }
            catch (Exception ex)
            {
                _log.Warn($"Skipped extension folder '{Path.GetFileName(directory)}': {ex.Message}");
            }
        }
        return packages.OrderBy(p => p.Manifest.Name, StringComparer.OrdinalIgnoreCase).ToList();
    }

    public ExtensionPackage Import(string sourceFile)
    {
        var extensionId = "";
        var staging = Path.Combine(_paths.ExtensionsDirectory, ".staging-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(staging);
        try
        {
            var extensionName = Path.GetFileNameWithoutExtension(sourceFile);
            if (Path.GetExtension(sourceFile).Equals(".ps1", StringComparison.OrdinalIgnoreCase))
            {
                extensionId = MakeUniqueScriptId(extensionName);
                var manifest = new ExtensionManifest
                {
                    Id = extensionId,
                    Name = extensionName,
                    Description = "Imported standalone PowerShell script. Review its source before execution.",
                    Category = "script",
                    EntryPoint = "run.ps1"
                };
                File.Copy(sourceFile, Path.Combine(staging, "run.ps1"));
                File.WriteAllText(Path.Combine(staging, "manifest.json"), JsonSerializer.Serialize(manifest, JsonOptions), new UTF8Encoding(false));
            }
            else if (Path.GetExtension(sourceFile).Equals(".zip", StringComparison.OrdinalIgnoreCase))
            {
                using var archive = ZipFile.OpenRead(sourceFile);
                if (archive.Entries.Count > MaxEntries)
                    throw new InvalidDataException($"Archive has too many entries (limit {MaxEntries}).");

                long expanded = 0;
                foreach (var entry in archive.Entries)
                {
                    expanded = checked(expanded + entry.Length);
                    if (expanded > MaxExpandedBytes)
                        throw new InvalidDataException("Archive expands beyond the 1.5 GB package limit.");

                    var unixType = (entry.ExternalAttributes >> 16) & 0xF000;
                    if (unixType == 0xA000)
                        throw new InvalidDataException("Symbolic links are not accepted in extension archives.");

                    var relative = entry.FullName.Replace('/', Path.DirectorySeparatorChar);
                    if (Path.IsPathRooted(relative))
                        throw new InvalidDataException("Archive contains a rooted path.");

                    var destination = Path.GetFullPath(Path.Combine(staging, relative));
                    var stagingPrefix = Path.GetFullPath(staging) + Path.DirectorySeparatorChar;
                    if (!destination.StartsWith(stagingPrefix, StringComparison.OrdinalIgnoreCase) &&
                        !destination.Equals(Path.GetFullPath(staging), StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException("Archive contains a path outside its package folder.");

                    if (string.IsNullOrWhiteSpace(entry.Name))
                    {
                        Directory.CreateDirectory(destination);
                        continue;
                    }

                    Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                    using var input = entry.Open();
                    using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                    input.CopyTo(output);
                }

                var manifestPath = Path.Combine(staging, "manifest.json");
                if (!File.Exists(manifestPath))
                    throw new InvalidDataException("manifest.json must be at the ZIP root.");
                var manifest = JsonSerializer.Deserialize<ExtensionManifest>(File.ReadAllText(manifestPath), JsonOptions)
                    ?? throw new InvalidDataException("manifest.json is empty.");
                ValidateManifest(manifest);
                extensionId = manifest.Id;
            }
            else
            {
                throw new InvalidDataException("Only .zip extension packages and .ps1 scripts are supported.");
            }

            var finalDirectory = Path.Combine(_paths.ExtensionsDirectory, extensionId);
            if (Directory.Exists(finalDirectory))
                throw new IOException($"Extension '{extensionId}' is already installed. Existing packages are never overwritten.");

            var stagedManifest = JsonSerializer.Deserialize<ExtensionManifest>(
                File.ReadAllText(Path.Combine(staging, "manifest.json")), JsonOptions)
                ?? throw new InvalidDataException("Manifest is invalid.");
            var finalEntry = ResolveEntryPoint(staging, stagedManifest.EntryPoint);
            if (!File.Exists(finalEntry))
                throw new FileNotFoundException("The manifest entryPoint does not exist inside the archive.", finalEntry);

            Directory.Move(staging, finalDirectory);
            var installedEntry = ResolveEntryPoint(finalDirectory, stagedManifest.EntryPoint);
            _log.Info($"Imported extension '{stagedManifest.Name}' ({stagedManifest.Id}).");
            return new ExtensionPackage { Manifest = stagedManifest, DirectoryPath = finalDirectory, EntryPointPath = installedEntry };
        }
        catch
        {
            if (Directory.Exists(staging)) Directory.Delete(staging, true);
            throw;
        }
    }

    private static string MakeUniqueScriptId(string fileName)
    {
        var slug = Regex.Replace(fileName.ToLowerInvariant(), "[^a-z0-9]+", "-").Trim('-');
        if (slug.Length < 2) slug = "script";
        if (slug.Length > 40) slug = slug[..40].Trim('-');
        return $"script-{slug}-{Guid.NewGuid().ToString("N")[..8]}";
    }

    private static void ValidateManifest(ExtensionManifest manifest)
    {
        if (manifest.SchemaVersion != 1)
            throw new InvalidDataException($"Unsupported extension schemaVersion '{manifest.SchemaVersion}'.");
        if (!IdPattern.IsMatch(manifest.Id))
            throw new InvalidDataException("Extension id must be 2-64 lowercase letters, digits, or hyphens and start with a letter or digit.");
        if (string.IsNullOrWhiteSpace(manifest.Name))
            throw new InvalidDataException("Extension name is required.");
        if (string.IsNullOrWhiteSpace(manifest.EntryPoint))
            throw new InvalidDataException("Extension entryPoint is required.");
        if (!manifest.EntryPoint.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("The v1 host runner currently supports PowerShell (.ps1) entry points only.");
        _ = ResolveEntryPoint(Path.GetTempPath(), manifest.EntryPoint);
    }

    private static string ResolveEntryPoint(string packageDirectory, string relativePath)
    {
        var normalized = relativePath.Replace('/', Path.DirectorySeparatorChar);
        if (Path.IsPathRooted(normalized))
            throw new InvalidDataException("The manifest entryPoint must be relative.");
        var packageRoot = Path.GetFullPath(packageDirectory);
        var fullPath = Path.GetFullPath(Path.Combine(packageRoot, normalized));
        var prefix = packageRoot.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        if (!fullPath.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("The manifest entryPoint escapes the package folder.");
        return fullPath;
    }
}

public sealed class PrismInstanceService
{
    public IReadOnlyList<PrismInstance> Discover(AppSettings settings)
    {
        var root = settings.PrismDataRoot;
        var instancesRoot = Path.Combine(root, "instances");
        if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(instancesRoot))
            return Array.Empty<PrismInstance>();

        var list = new List<PrismInstance>();
        foreach (var folder in Directory.EnumerateDirectories(instancesRoot))
        {
            var id = Path.GetFileName(folder);
            var cfgPath = Path.Combine(folder, "instance.cfg");
            var packPath = Path.Combine(folder, "mmc-pack.json");
            if (!File.Exists(cfgPath) || !File.Exists(packPath)) continue;

            var cfg = File.ReadAllLines(cfgPath);
            var name = ReadIniValue(cfg, "name") ?? id;
            var minecraft = "";
            var loader = "Unknown";
            var loaderVersion = "";
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(packPath));
                if (doc.RootElement.TryGetProperty("components", out var components) && components.ValueKind == JsonValueKind.Array)
                {
                    foreach (var component in components.EnumerateArray())
                    {
                        var componentId = component.TryGetProperty("uid", out var uid) ? uid.GetString() : null;
                        var version = component.TryGetProperty("version", out var versionNode) ? versionNode.GetString() : null;
                        if (componentId == "net.minecraft") minecraft = version ?? "";
                        else if (componentId == "net.fabricmc.fabric-loader") { loader = "Fabric"; loaderVersion = version ?? ""; }
                        else if (componentId == "org.quiltmc.quilt-loader") { loader = "Quilt"; loaderVersion = version ?? ""; }
                        else if (componentId == "net.minecraftforge") { loader = "Forge"; loaderVersion = version ?? ""; }
                        else if (componentId == "net.neoforged") { loader = "NeoForge"; loaderVersion = version ?? ""; }
                    }
                }
            }
            catch { loader = "Unknown"; }

            list.Add(new PrismInstance
            {
                Name = name,
                InstanceId = id,
                MinecraftVersion = minecraft,
                Loader = loader,
                LoaderVersion = loaderVersion,
                FolderPath = folder
            });
        }
        return list.OrderBy(x => x.Name, StringComparer.OrdinalIgnoreCase).ToList();
    }

    private static string? ReadIniValue(string[] lines, string key)
    {
        foreach (var raw in lines)
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#") || line.StartsWith(";")) continue;
            var separator = line.IndexOf('=');
            if (separator <= 0) continue;
            if (line[..separator].Trim().Equals(key, StringComparison.OrdinalIgnoreCase))
                return line[(separator + 1)..].Trim();
        }
        return null;
    }
}

public sealed class ExtensionRunner
{
    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true, PropertyNameCaseInsensitive = true };
    private readonly AppPaths _paths;
    private readonly AppLogger _log;

    private static void WriteSummaryMarkdown(string runDirectory, RunRecord record)
    {
        var resultPath = Path.Combine(runDirectory, "result.json");
        var lines = new List<string>
        {
            "# Benchmark run summary",
            "",
            $"- **Test:** {record.ExtensionName} (`{record.ExtensionId}`)",
            $"- **Run ID:** `{record.RunId}`",
            $"- **Status:** {record.Status}",
            $"- **Started:** {record.StartedAt:O}",
            $"- **Duration:** {record.DurationSeconds:F3} seconds",
            $"- **Selected instance:** {record.SelectedInstanceId ?? "(built-in / none)"}",
            "",
            "## Summary",
            "",
            record.Summary,
            ""
        };
        if (File.Exists(resultPath))
        {
            try
            {
                using var document = JsonDocument.Parse(File.ReadAllText(resultPath));
                var root = document.RootElement;
                foreach (var section in new[] { "testPlan", "variants", "parityAnalysis", "observations", "validation", "measurements", "analysis", "metrics", "artifacts", "warnings" })
                {
                    if (!root.TryGetProperty(section, out var value)) continue;
                    lines.Add("## " + char.ToUpperInvariant(section[0]) + section[1..]);
                    lines.Add("");
                    if (value.ValueKind == JsonValueKind.Object)
                    {
                        foreach (var property in value.EnumerateObject())
                            lines.Add($"- **{property.Name}:** {property.Value}");
                    }
                    else if (value.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var item in value.EnumerateArray()) lines.Add("- " + item);
                    }
                    else lines.Add(value.ToString());
                    lines.Add("");
                }
            }
            catch (Exception ex)
            {
                lines.Add("## Result parsing note");
                lines.Add("");
                lines.Add("Could not parse result.json: " + ex.Message);
            }
        }
        else
        {
            lines.Add("## Result data");
            lines.Add("");
            lines.Add("The extension did not create result.json. See the application log and extension output.");
        }
        File.WriteAllText(Path.Combine(runDirectory, "summary.md"), string.Join(Environment.NewLine, lines), new UTF8Encoding(false));
    }

    public ExtensionRunner(AppPaths paths, AppLogger log)
    {
        _paths = paths;
        _log = log;
    }

    public async Task<RunRecord> RunAsync(
        ExtensionPackage package,
        AppSettings settings,
        string? selectedInstanceId,
        string? selectedInstanceMode,
        CancellationToken cancellationToken)
    {
        var runId = DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..8];
        var runDirectory = Path.Combine(_paths.RunsDirectory, runId);
        Directory.CreateDirectory(runDirectory);
        var started = DateTimeOffset.Now;
        var timer = Stopwatch.StartNew();
        var exitCode = -1;
        var status = "failed";
        var summary = "Extension did not complete.";
        _log.Info($"Starting extension '{package.Manifest.Name}' in run {runId}.");

        try
        {
            var settingsSnapshot = Path.Combine(runDirectory, "settings.json");
            File.WriteAllText(settingsSnapshot, JsonSerializer.Serialize(settings, JsonOptions), new UTF8Encoding(false));
            var psi = new ProcessStartInfo
            {
                FileName = Environment.GetEnvironmentVariable("MBL_POWERSHELL_PATH") ?? "powershell.exe",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                WorkingDirectory = package.DirectoryPath
            };
            psi.ArgumentList.Add("-NoLogo");
            psi.ArgumentList.Add("-NoProfile");
            psi.ArgumentList.Add("-NonInteractive");
            psi.ArgumentList.Add("-ExecutionPolicy");
            psi.ArgumentList.Add("Bypass");
            psi.ArgumentList.Add("-File");
            psi.ArgumentList.Add(package.EntryPointPath);
            psi.Environment["MBL_APP_ROOT"] = _paths.Root;
            psi.Environment["MBL_DATA_DIR"] = _paths.DataDirectory;
            psi.Environment["MBL_EXTENSION_DIR"] = package.DirectoryPath;
            psi.Environment["MBL_RUN_DIR"] = runDirectory;
            psi.Environment["MBL_RESULT_PATH"] = Path.Combine(runDirectory, "result.json");
            psi.Environment["MBL_SETTINGS_PATH"] = settingsSnapshot;
            psi.Environment["MBL_SELECTED_INSTANCE_ID"] = selectedInstanceId ?? "";
            psi.Environment["MBL_SELECTED_INSTANCE_MODE"] = selectedInstanceMode ?? (selectedInstanceId is null ? "built-in" : "copy");

            psi.Environment["MBL_APP_VERSION"] = "0.1.0";

            using var process = new Process { StartInfo = psi, EnableRaisingEvents = true };
            process.OutputDataReceived += (_, e) => { if (e.Data is not null) _log.Info($"[{package.Manifest.Id}] {e.Data}"); };
            process.ErrorDataReceived += (_, e) => { if (e.Data is not null) _log.Warn($"[{package.Manifest.Id}] {e.Data}"); };
            if (!process.Start())
                throw new InvalidOperationException("Windows PowerShell process could not be started.");
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();

            try
            {
                await process.WaitForExitAsync(cancellationToken);
            }
            catch (OperationCanceledException)
            {
                try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { }
                await process.WaitForExitAsync();
                status = "cancelled";
                summary = "Extension execution was cancelled.";
            }
            exitCode = process.ExitCode;

            var resultPath = Path.Combine(runDirectory, "result.json");
            if (File.Exists(resultPath))
            {
                try
                {
                    using var resultDoc = JsonDocument.Parse(File.ReadAllText(resultPath));
                    var root = resultDoc.RootElement;
                    if (root.TryGetProperty("status", out var statusNode) && statusNode.ValueKind == JsonValueKind.String)
                        status = statusNode.GetString() ?? status;
                    if (root.TryGetProperty("summary", out var summaryNode) && summaryNode.ValueKind == JsonValueKind.String)
                        summary = summaryNode.GetString() ?? summary;
                }
                catch (Exception ex)
                {
                    _log.Warn($"Could not parse extension result.json: {ex.Message}");
                }
            }
            else if (status != "cancelled")
            {
                status = exitCode == 0 ? "completed" : "failed";
                summary = exitCode == 0 ? "Extension completed without a result.json summary." : $"Extension exited with code {exitCode}.";
            }
        }
        catch (Exception ex)
        {
            summary = ex.Message;
            _log.Error($"Extension '{package.Manifest.Id}' failed: {ex}");
        }
        finally
        {
            timer.Stop();
        }

        var record = new RunRecord
        {
            RunId = runId,
            ExtensionId = package.Manifest.Id,
            ExtensionName = package.Manifest.Name,
            Status = status,
            Summary = summary,
            StartedAt = started,
            DurationSeconds = Math.Round(timer.Elapsed.TotalSeconds, 3),
            RunDirectory = runDirectory,
            ExitCode = exitCode,
            SelectedInstanceId = selectedInstanceId
        };
        File.WriteAllText(Path.Combine(runDirectory, "run.json"), JsonSerializer.Serialize(record, JsonOptions), new UTF8Encoding(false));
        WriteSummaryMarkdown(runDirectory, record);
        _log.Info($"Run {runId} finished: {status} in {record.DurationSeconds:F2}s. {summary}");
        return record;
    }
}
