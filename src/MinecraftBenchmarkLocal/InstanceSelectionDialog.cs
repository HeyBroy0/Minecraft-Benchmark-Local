using System;
using System.Collections.Generic;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;

namespace MinecraftBenchmarkLocal;

public sealed class InstanceSelectionResult
{
    public string? InstanceId { get; init; }
    public string Mode { get; init; } = "built-in";
}

public sealed class InstanceSelectionDialog : Form
{
    private readonly ComboBox _profiles = new() { DropDownStyle = ComboBoxStyle.DropDownList, Dock = DockStyle.Fill };
    private readonly RadioButton _use = new() { Text = "Use selected profile (do not modify it)", AutoSize = true };
    private readonly RadioButton _copy = new() { Text = "Create and use a separate copy", AutoSize = true };
    private readonly RadioButton _builtIn = new() { Text = "Built-in: create a fresh instance", AutoSize = true };
    public InstanceSelectionResult Selection { get; private set; } = new();

    public InstanceSelectionDialog(IReadOnlyList<PrismInstance> instances, ExtensionManifest manifest)
    {
        Text = "Select Minecraft instance";
        StartPosition = FormStartPosition.CenterParent;
        MinimumSize = new Size(640, 360);
        Size = new Size(760, 440);
        BackColor = Color.FromArgb(25, 29, 36);
        ForeColor = Color.FromArgb(228, 233, 241);
        Font = new Font("Segoe UI", 9F);

        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(18), ColumnCount = 1, RowCount = 6 };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));

        var heading = new Label { Text = $"Choose how '{manifest.Name}' obtains its instance.", AutoSize = true, Font = new Font("Segoe UI Semibold", 12F), ForeColor = Color.White, Margin = new Padding(2, 2, 2, 12) };
        layout.Controls.Add(heading, 0, 0);
        _profiles.DataSource = instances.ToList();
        _profiles.DisplayMember = "Name";
        _profiles.SelectedIndex = instances.Count > 0 ? 0 : -1;
        layout.Controls.Add(_profiles, 0, 1);
        layout.Controls.Add(_use, 0, 2);
        layout.Controls.Add(_copy, 0, 3);
        layout.Controls.Add(_builtIn, 0, 4);

        var copyOnly = manifest.InstanceSelectionMode.Equals("copy", StringComparison.OrdinalIgnoreCase);
        var useOnly = manifest.InstanceSelectionMode.Equals("use", StringComparison.OrdinalIgnoreCase);
        _use.Enabled = instances.Count > 0 && !copyOnly;
        _copy.Enabled = instances.Count > 0 && !useOnly;
        _builtIn.Enabled = manifest.AllowBuiltIn;
        if (manifest.InstanceSelectionMode.Equals("copy", StringComparison.OrdinalIgnoreCase)) _copy.Checked = true;
        else if (manifest.AllowBuiltIn && instances.Count == 0) _builtIn.Checked = true;
        else _use.Checked = true;
        _builtIn.Text = string.IsNullOrWhiteSpace(manifest.BuiltInDescription)
            ? "Built-in: create a fresh instance"
            : "Built-in: " + manifest.BuiltInDescription;

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.RightToLeft, AutoSize = true };
        var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, AutoSize = true };
        var proceed = new Button { Text = "Continue", AutoSize = true };
        proceed.Click += (_, _) =>
        {
            if (_builtIn.Checked && manifest.AllowBuiltIn)
                Selection = new InstanceSelectionResult { Mode = "built-in" };
            else if (_profiles.SelectedItem is PrismInstance profile)
                Selection = new InstanceSelectionResult { InstanceId = profile.InstanceId, Mode = _copy.Checked ? "copy" : "use" };
            else
            {
                MessageBox.Show(this, "Select a profile or choose the built-in option.", "Instance required", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            DialogResult = DialogResult.OK;
            Close();
        };
        buttons.Controls.Add(cancel);
        buttons.Controls.Add(proceed);
        layout.Controls.Add(buttons, 0, 5);
        Controls.Add(layout);
        AcceptButton = proceed;
        CancelButton = cancel;
    }
}
