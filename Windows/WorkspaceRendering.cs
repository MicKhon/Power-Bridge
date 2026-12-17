namespace MacBridge;

internal sealed partial class MainWindow
{
    private bool ChatIsEmbedded => HasBlock(layouts.ActiveGrid, WorkspaceBlock.Chat);

    private static bool HasBlock(WorkspaceGrid? grid, WorkspaceBlock kind) => grid is null || grid.Tiles.Any(tile => tile.Block == kind);

    private void ChooseWorkspace(Control anchor)
    {
        var menu = new ContextMenuStrip();
        Add("Стандартная", WorkspaceStore.Standard);
        Add("Панорама", WorkspaceStore.Panorama);
        foreach (var item in layouts.Saved) Add(item.Name, WorkspaceStore.Tag(item.Id));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Конструктор…", null, (_, _) =>
        {
            using var editor = new WorkspaceEditor(layouts, cloud);
            if (editor.ShowDialog(this) == DialogResult.OK) ApplyWorkspace();
        });
        menu.Closed += (_, _) => BeginInvoke(() => menu.Dispose());
        menu.Show(anchor, new Point(0, anchor.Height));

        void Add(string title, string tag)
        {
            var item = new ToolStripMenuItem(title) { Checked = layouts.Selection == tag };
            item.Click += (_, _) =>
            {
                try { layouts.Select(tag); ApplyWorkspace(); }
                catch (Exception error) { status.Text = error.Message; }
            };
            menu.Items.Add(item);
        }
    }

    private void ApplyWorkspace()
    {
        var next = viewerVisible ? layouts.ActiveGrid : null;
        workspaceHost.SuspendLayout();
        try
        {
            renderedGrid = next;
            if (next is null)
            {
                workspace.Controls.Add(display, 0, 0);
                display.Controls.Add(textModule);
                textModule.Dock = DockStyle.Bottom;
                textModule.BringToFront();
                viewerRail.Controls.AddRange([aiModule, speechModule, chatModule]);
                foreach (var block in Enum.GetValues<WorkspaceBlock>())
                    if (Module(block) is { } module) module.SetSlot(block.Title(), null);
                foreach (var module in new[] { aiModule, speechModule, chatModule })
                {
                    module.Dock = DockStyle.None;
                    module.Width = Math.Max(1, viewerRail.ClientSize.Width - 28);
                }
                screenTitle.Visible = false;
                workspace.ColumnStyles[1].Width = viewerVisible ? LogicalToDeviceUnits(314) : 0;
                viewerRail.Visible = textModule.Visible = viewerVisible;
                customWorkspace.Visible = false;
                workspace.Visible = true;
            }
            else
            {
                workspace.Visible = false;
                customWorkspace.Visible = true;
                customWorkspace.BringToFront();
                customWorkspace.AutoScrollPosition = Point.Empty;
                slots[WorkspaceBlock.Screen].Controls.Add(display);
                screenTitle.Visible = true;
                screenTitle.Text = next.Tiles.FirstOrDefault(tile => tile.Block == WorkspaceBlock.Screen)?.Title ?? WorkspaceBlock.Screen.Title();
                foreach (var block in Enum.GetValues<WorkspaceBlock>())
                {
                    if (Module(block) is not { } module) continue;
                    slots[block].Controls.Add(module);
                    module.Dock = DockStyle.Top;
                    module.Visible = true;
                }
                if (!HasBlock(next, WorkspaceBlock.Assistant)) ResetFrameAnalysis();
                PositionCustomWorkspace();
            }
            if (viewerVisible && HasBlock(next, WorkspaceBlock.Chat) && chat.Parent != chatModule.Body)
            {
                chatWindow.Hide();
                chatModule.Body.Controls.Add(chat);
            }
        }
        finally { workspaceHost.ResumeLayout(true); }
    }

    private AnimatedModule? Module(WorkspaceBlock kind) => kind switch
    {
        WorkspaceBlock.Text => textModule,
        WorkspaceBlock.Assistant => aiModule,
        WorkspaceBlock.Captions => speechModule,
        WorkspaceBlock.Chat => chatModule,
        _ => null
    };

    private void PositionCustomWorkspace()
    {
        if (renderedGrid is not { } grid) return;
        double scale = grid.Scale / 100.0;
        int cellWidth = (int)(Math.Max(LogicalToDeviceUnits(63), (double)customWorkspace.ClientSize.Width / grid.Columns) * scale);
        int cellHeight = (int)(Math.Max(LogicalToDeviceUnits(68), (double)customWorkspace.ClientSize.Height / grid.Rows) * scale);
        int gap = LogicalToDeviceUnits(8);
        Point scroll = customWorkspace.AutoScrollPosition;
        customWorkspace.SuspendLayout();
        try
        {
            foreach (var slot in slots.Values) slot.Visible = false;
            foreach (var tile in grid.Tiles)
            {
                var slot = slots[tile.Block];
                slot.SetBounds(scroll.X + tile.Column * cellWidth, scroll.Y + tile.Row * cellHeight,
                    Math.Max(1, tile.Width * cellWidth - gap), Math.Max(1, tile.Height * cellHeight - gap));
                slot.Visible = true;
                Module(tile.Block)?.SetSlot(tile.Title, slot.ClientSize.Height);
            }
            customWorkspace.AutoScrollMinSize = new Size(grid.Columns * cellWidth, grid.Rows * cellHeight);
        }
        finally { customWorkspace.ResumeLayout(true); }
    }
}
