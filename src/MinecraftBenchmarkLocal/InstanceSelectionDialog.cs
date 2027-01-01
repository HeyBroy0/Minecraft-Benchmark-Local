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
        var availableInstances = instances?.ToList() ?? new List<PrismInstance>();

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

        var headingText = $"Choose how '{manifest.Name}' obtains its instance.";
        if (availableInstances.Count == 0)
        {
            headingText += manifest.AllowBuiltIn
                ? Environment.NewLine + "No existing Prism profiles were found. The built-in option can create one."
                : Environment.NewLine + "No existing Prism profiles were found. Create or import a profile before running this extension.";
        }

        var heading = new Label { Text = headingText, AutoSize = true, Font = new Font("Segoe UI Semibold", 12F), ForeColor = Color.White, Margin = new Padding(2, 2, 2, 12) };
        layout.Controls.Add(heading, 0, 0);

        // Populate the ComboBox's item collection directly. A bound ComboBox can report an
        // empty Items collection during startup even when the source list has entries; setting
        // SelectedIndex to zero in that state throws ArgumentOutOfRangeException.
        _profiles.DisplayMember = nameof(PrismInstance.Name);
        _profiles.BeginUpdate();
        _profiles.Items.Clear();
        _profiles.Items.AddRange(availableInstances.Cast<object>().ToArray());
        _profiles.EndUpdate();
        _profiles.Enabled = _profiles.Items.Count > 0;
        if (_profiles.Items.Count > 0)
            _profiles.SelectedIndex = 0;
        else
            _profiles.SelectedIndex = -1;
        layout.Controls.Add(_profiles, 0, 1);
        layout.Controls.Add(_use, 0, 2);
        layout.Controls.Add(_copy, 0, 3);
        layout.Controls.Add(_builtIn, 0, 4);

        var copyOnly = manifest.InstanceSelectionMode.Equals("copy", StringComparison.OrdinalIgnoreCase);
        var useOnly = manifest.InstanceSelectionMode.Equals("use", StringComparison.OrdinalIgnoreCase);
        var hasProfiles = _profiles.Items.Count > 0;
        _use.Enabled = hasProfiles && !copyOnly;
        _copy.Enabled = hasProfiles && !useOnly;
        _builtIn.Enabled = manifest.AllowBuiltIn;

        if (!hasProfiles && manifest.AllowBuiltIn)
            _builtIn.Checked = true;
        else if (copyOnly && _copy.Enabled)
            _copy.Checked = true;
        else if (_use.Enabled)
            _use.Checked = true;
        else if (_copy.Enabled)
            _copy.Checked = true;

        _builtIn.Text = string.IsNullOrWhiteSpace(manifest.BuiltInDescription)
            ? "Built-in: create a fresh instance"
            : "Built-in: " + manifest.BuiltInDescription;

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.RightToLeft, AutoSize = true };
        var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, AutoSize = true };
        var proceed = new Button { Text = "Continue", AutoSize = true, Enabled = hasProfiles || manifest.AllowBuiltIn };
        proceed.Click += (_, _) =>
        {
            if (_builtIn.Checked && manifest.AllowBuiltIn)
                Selection = new InstanceSelectionResult { Mode = "built-in" };
            else if (_profiles.SelectedItem is PrismInstance profile)
                Selection = new InstanceSelectionResult { InstanceId = profile.InstanceId, Mode = _copy.Checked ? "copy" : "use" };
            else
            {
                MessageBox.Show(
                    this,
                    "No usable Minecraft instance is selected. Select an existing Prism profile or choose the built-in option.",
                    "Instance required",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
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
