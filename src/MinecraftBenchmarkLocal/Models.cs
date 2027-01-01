using System;
using System.Collections.Generic;

namespace MinecraftBenchmarkLocal;

public sealed class AppSettings
{
    public string PrismExecutable { get; set; } = "";
    public string PrismDataRoot { get; set; } = "";
}

public sealed class ExtensionManifest
{
    public int SchemaVersion { get; set; } = 1;
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Version { get; set; } = "1.0.0";
    public string Description { get; set; } = "";
    public string Category { get; set; } = "general";
    public string EntryPoint { get; set; } = "run.ps1";
    public bool RequiresPrismInstance { get; set; }
    public string InstanceSelectionMode { get; set; } = "none";
    public bool AllowBuiltIn { get; set; }
    public string BuiltInDescription { get; set; } = "";
}

public sealed class ExtensionPackage
{
    public ExtensionManifest Manifest { get; set; } = new();
    public string DirectoryPath { get; set; } = "";
    public string EntryPointPath { get; set; } = "";
}

public sealed class ExtensionGridRow
{
    public string Name { get; set; } = "";
    public string Version { get; set; } = "";
    public string Category { get; set; } = "";
    public string Id { get; set; } = "";
    public string Description { get; set; } = "";
}

public sealed class PrismInstance
{
    public string Name { get; set; } = "";
    public string InstanceId { get; set; } = "";
    public string MinecraftVersion { get; set; } = "";
    public string Loader { get; set; } = "";
    public string LoaderVersion { get; set; } = "";
    public string FolderPath { get; set; } = "";
}

public sealed class RunRecord
{
    public string RunId { get; set; } = "";
    public string ExtensionId { get; set; } = "";
    public string ExtensionName { get; set; } = "";
    public string Status { get; set; } = "";
    public string Summary { get; set; } = "";
    public DateTimeOffset StartedAt { get; set; }
    public double DurationSeconds { get; set; }
    public string RunDirectory { get; set; } = "";
    public int ExitCode { get; set; }
    public string? SelectedInstanceId { get; set; }
}
