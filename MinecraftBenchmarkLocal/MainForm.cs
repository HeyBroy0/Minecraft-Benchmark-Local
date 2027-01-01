using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Windows.Forms;
using MinecraftBenchmarkLocal.Services;

namespace MinecraftBenchmarkLocal;

public sealed class MainForm : Form
{
    private readonly AppPaths _paths;
    private readonly AppLogger _log;
    private readonly ExtensionPackageService _packages;
    private readonly PrismInstanceService _prism = new();
    private readonly ExtensionRunner _runner;
    private readonly TabControl _tabs = new() { Dock = DockStyle.Fill };
    private readonly DataGridView _extensionGrid = CreateGrid();
    private readonly DataGridView _instanceGrid = CreateGrid();
    private readonly DataGridView _runGrid = CreateGrid();
    private readonly TextBox _logBox = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Dock = DockStyle.Fill };
    private readonly TextBox _prismExeBox = new() { Width = 520 };
    private readonly TextBox _prismRootBox = new() { Width = 520 };
    private readonly Label _dashboardText = new() { AutoSize = true, MaximumSize = new Size(850, 0), Font = new Font("Segoe UI", 10F) };
    private readonly Label _status = new() { AutoSize = true, Text = "Ready" };
    private List<ExtensionPackage> _extensions = new();
    private List<PrismInstance> _instances = new();
    private CancellationTokenSource? _runCancellation;
    private AppSettings _settings = new();

    public MainForm(AppPaths paths, AppLogger log)
    {
        _paths = paths;
        _log = log;
        _packages = new ExtensionPackageService(paths, log);
        _runner = new ExtensionRunner(paths, log);

        Text = "Minecraft Benchmark Local";
        StartPosition = FormStartPosition.CenterScreen;
        MinimumSize = new Size(980, 660);
        Size = new Size(1180, 780);
        BackColor = Color.FromArgb(25, 29, 36);
        ForeColor = Color.FromArgb(228, 233, 241);
        Font = new Font("Segoe UI", 9F);
        _tabs.Font = new Font("Segoe UI", 9F);
        _tabs.TabPages.Add(BuildDashboardPage());
        _tabs.TabPages.Add(BuildExtensionsPage());
        _tabs.TabPages.Add(BuildInstancesPage());
        _tabs.TabPages.Add(BuildRunsPage());
        _tabs.TabPages.Add(BuildLogsPage());
        _tabs.TabPages.Add(BuildSettingsPage());

        var statusStrip = new StatusStrip { Dock = DockStyle.Bottom, BackColor = Color.FromArgb(34, 40, 49), ForeColor = ForeColor };
        statusStrip.Items.Add(new ToolStripStatusLabel { Text = "LOCAL • PORTABLE • EXTENSIBLE" });
        statusStrip.Items.Add(new ToolStripStatusLabel { Spring = true });
        statusStrip.Items.Add(new ToolStripControlHost(_status));
        Controls.Add(_tabs);
        Controls.Add(statusStrip);
        _log.MessageWritten += OnLogMessage;
        Shown += (_, _) => RefreshAll();
        FormClosing += (_, _) => _runCancellation?.Cancel();
    }

    private TabPage BuildDashboardPage()
    {
        var page = NewPage("Dashboard");
        var panel = new Panel { Dock = DockStyle.Fill, Padding = new Padding(28) };
        var title = new Label { Text = "Benchmark workbench", AutoSize = true, Font = new Font("Segoe UI Semibold", 22F), ForeColor = Color.White, Location = new Point(28, 28) };
        _dashboardText.Location = new Point(32, 92);
        _dashboardText.Text = "Loading local configuration…";
        var refresh = Button("Refresh", (_, _) => RefreshAll());
        refresh.Location = new Point(28, 210);
        var note = new Label
        {
            AutoSize = true,
            MaximumSize = new Size(850, 0),
            Location = new Point(32, 270),
            ForeColor = Color.FromArgb(166, 178, 194),
            Text = "The host manages extensions, Prism profiles, execution, logs, and results. Each extension owns its workload and measurements. Imported scripts run with your Windows-user permissions; inspect code before approving it."
        };
        panel.Controls.Add(title);
        panel.Controls.Add(_dashboardText);
        panel.Controls.Add(refresh);
        panel.Controls.Add(note);
        page.Controls.Add(panel);
        return page;
    }

    private TabPage BuildExtensionsPage()
    {
        var page = NewPage("Extensions");
        var toolbar = Toolbar(
            Button("Import ZIP / Script", ImportExtension),
            Button("Refresh", (_, _) => RefreshExtensions()),
            Button("Run selected", RunSelectedExtension),
            Button("Cancel run", (_, _) => _runCancellation?.Cancel())
        );
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 2, ColumnCount = 1, Padding = new Padding(10) };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.Controls.Add(toolbar, 0, 0);
        layout.Controls.Add(_extensionGrid, 0, 1);
        page.Controls.Add(layout);
        return page;
    }

    private TabPage BuildInstancesPage()
    {
        var page = NewPage("Instances");
        var toolbar = Toolbar(
            Button("Refresh Prism profiles", (_, _) => RefreshInstances()),
            Button("Open selected folder", (_, _) => OpenSelectedInstanceFolder())
        );
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 2, ColumnCount = 1, Padding = new Padding(10) };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.Controls.Add(toolbar, 0, 0);
        layout.Controls.Add(_instanceGrid, 0, 1);
        page.Controls.Add(layout);
        return page;
    }

    private TabPage BuildRunsPage()
    {
        var page = NewPage("Results");
        var toolbar = Toolbar(
            Button("Refresh results", (_, _) => RefreshRuns()),
            Button("Open selected run folder", (_, _) => OpenSelectedRunFolder())
        );
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 2, ColumnCount = 1, Padding = new Padding(10) };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.Controls.Add(toolbar, 0, 0);
        layout.Controls.Add(_runGrid, 0, 1);
        page.Controls.Add(layout);
        return page;
    }

    private TabPage BuildLogsPage()
    {
        var page = NewPage("Logs");
        _logBox.BackColor = Color.FromArgb(16, 19, 24);
        _logBox.ForeColor = Color.FromArgb(205, 215, 228);
        _logBox.Font = new Font("Consolas", 9F);
        _logBox.Text = File.Exists(_paths.LogFile) ? File.ReadAllText(_paths.LogFile) : "";
        page.Controls.Add(_logBox);
        return page;
    }

    private TabPage BuildSettingsPage()
    {
        var page = NewPage("Settings");
        var form = new TableLayoutPanel
        {
            Dock = DockStyle.Top,
            AutoSize = true,
            ColumnCount = 3,
            RowCount = 4,
            Padding = new Padding(24),
            BackColor = Color.FromArgb(25, 29, 36)
        };
        form.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        form.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        form.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        AddSettingRow(form, 0, "Prism Launcher executable", _prismExeBox, Button("Browse…", BrowsePrismExecutable));
        AddSettingRow(form, 1, "Prism data root (contains instances)", _prismRootBox, Button("Browse…", BrowsePrismRoot));
        var save = Button("Save settings", SaveSettings);
        save.Margin = new Padding(4, 14, 4, 4);
        form.Controls.Add(save, 1, 2);
        var hint = new Label
        {
            Text = "For Prism portable mode, choose the portable data directory that contains the instances folder. The executable and data root are separate settings.",
            AutoSize = true,
            MaximumSize = new Size(800, 0),
            ForeColor = Color.FromArgb(166, 178, 194),
            Margin = new Padding(4, 18, 4, 4)
        };
        form.Controls.Add(hint, 1, 3);
        page.Controls.Add(form);
        return page;
    }

    private void AddSettingRow(TableLayoutPanel table, int row, string labelText, Control input, Control browse)
    {
        table.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        table.Controls.Add(new Label { Text = labelText, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(4, 12, 14, 4) }, 0, row);
        input.Anchor = AnchorStyles.Left | AnchorStyles.Right;
        input.Margin = new Padding(4, 8, 4, 4);
        table.Controls.Add(input, 1, row);
        browse.Margin = new Padding(8, 4, 4, 4);
        table.Controls.Add(browse, 2, row);
    }

    private static TabPage NewPage(string title) => new(title)
    {
        BackColor = Color.FromArgb(25, 29, 36),
        ForeColor = Color.FromArgb(228, 233, 241),
        Padding = new Padding(4)
    };

    private static FlowLayoutPanel Toolbar(params Control[] controls)
    {
        var toolbar = new FlowLayoutPanel
        {
            AutoSize = true,
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.LeftToRight,
            WrapContents = true,
            Padding = new Padding(2, 2, 2, 10)
        };
        toolbar.Controls.AddRange(controls);
        return toolbar;
    }

    private static Button Button(string text, EventHandler click)
    {
        var button = new Button
        {
            Text = text,
            AutoSize = true,
            BackColor = Color.FromArgb(48, 61, 78),
            ForeColor = Color.White,
            FlatStyle = FlatStyle.Flat,
            Padding = new Padding(12, 6, 12, 6),
            Margin = new Padding(4),
            Cursor = Cursors.Hand
        };
        button.FlatAppearance.BorderColor = Color.FromArgb(69, 86, 108);
        button.Click += click;
        return button;
    }

    private static DataGridView CreateGrid()
    {
        return new DataGridView
        {
            Dock = DockStyle.Fill,
            ReadOnly = true,
            AllowUserToAddRows = false,
            AllowUserToDeleteRows = false,
            AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill,
            SelectionMode = DataGridViewSelectionMode.FullRowSelect,
            MultiSelect = false,
            RowHeadersVisible = false,
            BackgroundColor = Color.FromArgb(16, 19, 24),
            BorderStyle = BorderStyle.None,
            GridColor = Color.FromArgb(48, 57, 69),
            EnableHeadersVisualStyles = false,
            ColumnHeadersDefaultCellStyle = new DataGridViewCellStyle { BackColor = Color.FromArgb(41, 49, 61), ForeColor = Color.White, Font = new Font("Segoe UI Semibold", 9F) },
            DefaultCellStyle = new DataGridViewCellStyle { BackColor = Color.FromArgb(24, 29, 36), ForeColor = Color.FromArgb(220, 227, 236), SelectionBackColor = Color.FromArgb(55, 82, 111), SelectionForeColor = Color.White },
            AlternatingRowsDefaultCellStyle = new DataGridViewCellStyle { BackColor = Color.FromArgb(29, 35, 43) },
            AutoGenerateColumns = true
        };
    }

    private void RefreshAll()
    {
        LoadSettingsIntoForm();
        RefreshExtensions();
        RefreshInstances();
        RefreshRuns();
        RefreshDashboard();
        SetStatus("Ready");
    }

    private void LoadSettingsIntoForm()
    {
        _settings = SettingsStore.Load(_paths);
        _prismExeBox.Text = _settings.PrismExecutable;
        _prismRootBox.Text = _settings.PrismDataRoot;
    }

    private void SaveSettings(object? sender, EventArgs e)
    {
        _settings.PrismExecutable = _prismExeBox.Text.Trim();
        _settings.PrismDataRoot = _prismRootBox.Text.Trim();
        SettingsStore.Save(_paths, _settings);
        _log.Info("Settings saved.");
        RefreshInstances();
        RefreshDashboard();
        SetStatus("Settings saved");
    }

    private void BrowsePrismExecutable(object? sender, EventArgs e)
    {
        using var dialog = new OpenFileDialog { Filter = "Prism Launcher (prismlauncher.exe)|prismlauncher.exe|Executable files (*.exe)|*.exe", CheckFileExists = true };
        if (dialog.ShowDialog(this) == DialogResult.OK) _prismExeBox.Text = dialog.FileName;
    }

    private void BrowsePrismRoot(object? sender, EventArgs e)
    {
        using var dialog = new FolderBrowserDialog { Description = "Select the Prism data root containing the instances folder", UseDescriptionForTitle = true };
        if (Directory.Exists(_prismRootBox.Text)) dialog.SelectedPath = _prismRootBox.Text;
        if (dialog.ShowDialog(this) == DialogResult.OK) _prismRootBox.Text = dialog.SelectedPath;
    }

    private void RefreshExtensions()
    {
        _extensions = _packages.Discover().ToList();
        _extensionGrid.DataSource = null;
        _extensionGrid.DataSource = _extensions.Select(p => new ExtensionGridRow
        {
            Name = p.Manifest.Name,
            Version = p.Manifest.Version,
            Category = p.Manifest.Category,
            Id = p.Manifest.Id,
            Description = p.Manifest.Description
        }).ToList();
        RefreshDashboard();
    }

    private void RefreshInstances()
    {
        _settings.PrismExecutable = _prismExeBox.Text.Trim();
        _settings.PrismDataRoot = _prismRootBox.Text.Trim();
        _instances = _prism.Discover(_settings).ToList();
        _instanceGrid.DataSource = null;
        _instanceGrid.DataSource = _instances;
        RefreshDashboard();
        if (_instances.Count == 0) SetStatus("No Prism profiles found. Check Settings.");
        else SetStatus($"{_instances.Count} Prism profile(s) found");
    }

    private void RefreshRuns()
    {
        var records = new List<RunRecord>();
        foreach (var file in Directory.EnumerateFiles(_paths.RunsDirectory, "run.json", SearchOption.AllDirectories))
        {
            try
            {
                var run = JsonSerializer.Deserialize<RunRecord>(File.ReadAllText(file));
                if (run is not null) records.Add(run);
            }
            catch (Exception ex) { _log.Warn($"Skipping invalid run record {file}: {ex.Message}"); }
        }
        _runGrid.DataSource = null;
        _runGrid.DataSource = records.OrderByDescending(x => x.StartedAt).ToList();
        RefreshDashboard();
    }

    private void RefreshDashboard()
    {
        _dashboardText.Text =
            $"Extensions installed: {_extensions.Count}\r\n" +
            $"Prism profiles discovered: {_instances.Count}\r\n" +
            $"Saved run records: {CountRunRecords()}\r\n\r\n" +
            $"Prism executable: {(_settings.PrismExecutable.Length == 0 ? "Not configured" : _settings.PrismExecutable)}\r\n" +
            $"Prism data root: {(_settings.PrismDataRoot.Length == 0 ? "Not configured" : _settings.PrismDataRoot)}\r\n\r\n" +
            $"Portable app data: {_paths.DataDirectory}";
    }

    private int CountRunRecords() => Directory.EnumerateFiles(_paths.RunsDirectory, "run.json", SearchOption.AllDirectories).Count();

    private void ImportExtension(object? sender, EventArgs e)
    {
        using var dialog = new OpenFileDialog
        {
            Filter = "Extension package or PowerShell script (*.zip;*.ps1)|*.zip;*.ps1|ZIP packages (*.zip)|*.zip|PowerShell scripts (*.ps1)|*.ps1",
            CheckFileExists = true,
            Multiselect = false
        };
        if (dialog.ShowDialog(this) != DialogResult.OK) return;

        var answer = MessageBox.Show(
            "Extensions are executable local code, not sandboxed plugins. Importing a package stores it locally; running it later executes it with your Windows-user permissions. Only import code you trust. Continue?",
            "Review extension trust",
            MessageBoxButtons.YesNo,
            MessageBoxIcon.Warning);
        if (answer != DialogResult.Yes) return;

        try
        {
            var package = _packages.Import(dialog.FileName);
            _log.Info($"Imported: {package.Manifest.Name}. Review files at {package.DirectoryPath} before running.");
            RefreshExtensions();
            SetStatus($"Imported {package.Manifest.Id}");
        }
        catch (Exception ex)
        {
            _log.Error($"Import failed: {ex}");
            MessageBox.Show(this, ex.Message, "Import failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private async void RunSelectedExtension(object? sender, EventArgs e)
    {
        if (_runCancellation is not null)
        {
            MessageBox.Show(this, "An extension is already running.", "Run in progress", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return;
        }

        var row = _extensionGrid.CurrentRow?.DataBoundItem as ExtensionGridRow;
        var package = row is null ? null : _extensions.FirstOrDefault(x => x.Manifest.Id == row.Id);
        if (package is null)
        {
            MessageBox.Show(this, "Select an extension first.", "No extension selected", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return;
        }

        var selected = _instanceGrid.CurrentRow?.DataBoundItem as PrismInstance;
        if (package.Manifest.RequiresPrismInstance && selected is null)
        {
            MessageBox.Show(this, "Select a Prism profile on the Instances tab first.", "Profile required", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return;
        }

        var answer = MessageBox.Show(
            this,
            $"Run '{package.Manifest.Name}'?\r\n\r\nEntry point: {package.EntryPointPath}\r\nExtension code executes with your Windows-user permissions.\r\nSelected Prism profile: {selected?.InstanceId ?? "(none)"}",
            "Confirm extension execution",
            MessageBoxButtons.YesNo,
            MessageBoxIcon.Warning);
        if (answer != DialogResult.Yes) return;

        _runCancellation = new CancellationTokenSource();
        SetStatus($"Running {package.Manifest.Name}…");
        try
        {
            var settings = new AppSettings { PrismExecutable = _prismExeBox.Text.Trim(), PrismDataRoot = _prismRootBox.Text.Trim() };
            var record = await _runner.RunAsync(package, settings, selected?.InstanceId, _runCancellation.Token);
            _log.Info($"Run folder: {record.RunDirectory}");
            RefreshRuns();
            RefreshDashboard();
            SetStatus($"{record.Status}: {record.Summary}");
            MessageBox.Show(this, $"{record.Status}\r\n{record.Summary}\r\n\r\nDuration: {record.DurationSeconds:F2}s\r\nRun folder: {record.RunDirectory}", "Extension run finished",
                MessageBoxButtons.OK, record.Status.Equals("passed", StringComparison.OrdinalIgnoreCase) ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
        }
        finally
        {
            _runCancellation.Dispose();
            _runCancellation = null;
        }
    }

    private void OpenSelectedInstanceFolder()
    {
        var selected = _instanceGrid.CurrentRow?.DataBoundItem as PrismInstance;
        if (selected is null) return;
        OpenFolder(selected.FolderPath);
    }

    private void OpenSelectedRunFolder()
    {
        if (_runGrid.CurrentRow?.DataBoundItem is not RunRecord run) return;
        OpenFolder(run.RunDirectory);
    }

    private void OpenFolder(string path)
    {
        if (!Directory.Exists(path))
        {
            MessageBox.Show(this, $"Folder does not exist: {path}", "Open folder", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return;
        }
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo { FileName = path, UseShellExecute = true });
    }

    private void OnLogMessage(string line)
    {
        if (IsDisposed || !IsHandleCreated) return;
        if (InvokeRequired)
        {
            BeginInvoke(new Action(() => OnLogMessage(line)));
            return;
        }
        _logBox.AppendText(line + Environment.NewLine);
    }

    private void SetStatus(string text) => _status.Text = text;
}
