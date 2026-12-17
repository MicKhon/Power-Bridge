using System.Text.Json;

namespace MacBridge;

internal sealed class WorkspaceEditor : Form
{
    private readonly WorkspaceStore store;
    private readonly CloudSettings cloud;
    private readonly Guid? editedId;
    private readonly string? originalName;
    private readonly LayoutCanvas canvas = new();
    private readonly TextBox name = new() { Width = 240, MaxLength = 80 };
    private readonly TextBox label = new() { Width = 240, AccessibleName = "Название блока" };
    private readonly NumericUpDown columns = Number(2, 12), rows = Number(2, 16), scale = Number(60, 160);
    private readonly NumericUpDown column = Number(1, 12), row = Number(1, 16), width = Number(1, 12), height = Number(1, 16);
    private readonly ComboBox tilePicker = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 240 };
    private readonly ComboBox addPicker = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 155 };
    private readonly Button add = new() { Text = "Добавить", AutoSize = true };
    private readonly Button remove = new() { Text = "Убрать блок", AutoSize = true };
    private readonly Label feedback = new() { AutoSize = true, Margin = new Padding(8, 2, 8, 5) };
    private readonly TextBox brief = new() { Width = 243, Height = 58, Multiline = true, MaxLength = 4000, PlaceholderText = "Большой экран, чат справа…" };
    private readonly Label sketchLabel = new() { AutoSize = true, MaximumSize = new Size(242, 0) };
    private readonly Button attach = new() { Text = "Прикрепить эскиз…", AutoSize = true };
    private readonly Button detach = new() { Text = "Убрать", AutoSize = true, Visible = false };
    private readonly Button generate = new() { Text = "Предложить раскладку", AutoSize = true };
    private readonly Button loadProposal = new() { Text = "Загрузить в редактор", AutoSize = true, Visible = false };
    private readonly CancellationTokenSource lifetime = new();
    private bool syncing;
    private WorkspaceGrid grid;
    private WorkspaceGrid? proposal;
    private WorkspaceBlock? selected;
    private string? sketch;
    private sealed record BlockOption(WorkspaceBlock Block, string Label)
    {
        public override string ToString() => Label;
    }

    public WorkspaceEditor(WorkspaceStore store, CloudSettings cloud)
    {
        this.store = store;
        this.cloud = cloud;
        editedId = store.Selected?.Id;
        originalName = store.Selected?.Name;
        name.Text = originalName ?? "Моя раскладка";
        grid = store.ActiveGrid ?? WorkspaceGrid.SideRail;
        Text = "Power Bridge · Конструктор раскладок";
        StartPosition = FormStartPosition.CenterParent;
        ClientSize = new Size(920, 650);
        MinimumSize = new Size(700, 500);
        Font = new Font("Segoe UI", 10);
        AutoScaleMode = AutoScaleMode.Dpi;
        scale.Increment = 10;

        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 4, Padding = new Padding(9) };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 286));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var header = Line(new Label { Text = "Название раскладки", AutoSize = true }, name,
            new Label { Text = "Перетащите блок или потяните за его нижний правый угол.", AutoSize = true });
        header.WrapContents = true;
        layout.Controls.Add(header, 0, 0);
        layout.SetColumnSpan(header, 2);

        var viewport = new Panel { Dock = DockStyle.Fill, AutoScroll = true, Padding = new Padding(6) };
        viewport.Controls.Add(canvas);
        layout.Controls.Add(viewport, 0, 1);
        var rail = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true };
        layout.Controls.Add(rail, 1, 1);
        rail.Controls.AddRange([
            Heading("Сетка"), Line(new Label { Text = "Колонки", AutoSize = true }, columns),
            Line(new Label { Text = "Строки", AutoSize = true }, rows),
            Line(new Label { Text = "Масштаб, %", AutoSize = true }, scale)
        ]);
        var sizes = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 142 };
        sizes.Items.AddRange(["Размеры сетки", "4 × 4", "6 × 6", "8 × 8", "10 × 10", "12 × 12"]);
        sizes.SelectedIndex = 0;
        sizes.SelectionChangeCommitted += (_, _) =>
        {
            if (sizes.SelectedIndex == 0) return;
            int size = 2 + sizes.SelectedIndex * 2;
            ChangeGrid(grid with { Columns = size, Rows = size });
            sizes.SelectedIndex = 0;
        };
        rail.Controls.Add(sizes);
        rail.Controls.AddRange([
            Heading("Блок"), tilePicker, label, Line(new Label { Text = "Колонка", AutoSize = true }, column, new Label { Text = "Строка", AutoSize = true }, row),
            Line(new Label { Text = "Ширина", AutoSize = true }, width, new Label { Text = "Высота", AutoSize = true }, height),
            remove, Line(addPicker, add), Heading("Раскладка с ИИ"), brief, Line(attach, detach), sketchLabel,
            new Label { Text = "Описание и выбранный эскиз отправляются вашему API-провайдеру.", AutoSize = true, MaximumSize = new Size(242, 0) },
            generate, loadProposal
        ]);
        layout.Controls.Add(feedback, 0, 2);
        layout.SetColumnSpan(feedback, 2);
        var save = new Button { Text = "Сохранить", AutoSize = true };
        var copy = new Button { Text = "Сохранить копию", AutoSize = true, Visible = editedId is not null };
        var cancel = new Button { Text = "Отмена", AutoSize = true, DialogResult = DialogResult.Cancel };
        var delete = new Button { Text = "Удалить раскладку…", AutoSize = true, Visible = editedId is not null };
        var footer = Line(save, cancel, copy, delete);
        layout.Controls.Add(footer, 0, 3);
        layout.SetColumnSpan(footer, 2);
        CancelButton = cancel;
        Controls.Add(layout);

        foreach (var field in new[] { columns, rows, scale })
            field.ValueChanged += (_, _) =>
            {
                if (!syncing) ChangeGrid(grid with { Columns = (int)columns.Value, Rows = (int)rows.Value, Scale = (int)scale.Value });
            };
        foreach (var field in new[] { column, row, width, height })
            field.ValueChanged += (_, _) =>
            {
                if (!syncing && CurrentTile() is { } tile)
                    ChangeTile(tile with { Column = (int)column.Value - 1, Row = (int)row.Value - 1, Width = (int)width.Value, Height = (int)height.Value });
            };
        label.Validated += (_, _) =>
        {
            if (!syncing && CurrentTile() is { } tile && tile.Title != label.Text)
                ChangeTile(tile with { Label = string.IsNullOrWhiteSpace(label.Text) ? null : label.Text });
        };
        tilePicker.SelectionChangeCommitted += (_, _) =>
        {
            selected = (tilePicker.SelectedItem as BlockOption)?.Block;
            RefreshFields();
        };
        add.Click += (_, _) =>
        {
            if (addPicker.SelectedItem is not BlockOption option) return;
            if (grid.Add(option.Block) is not { } revised)
            {
                feedback.Text = "Нет свободных ячеек. Увеличьте сетку или уменьшите блок.";
                return;
            }
            selected = option.Block;
            ChangeGrid(revised);
        };
        remove.Click += (_, _) =>
        {
            if (selected is not { } block) return;
            selected = null;
            ChangeGrid(grid with { Tiles = grid.Tiles.Where(tile => tile.Block != block).ToArray() });
        };
        canvas.SelectTile += block => { selected = block; RefreshFields(); };
        canvas.DropTile += ChangeTile;
        save.Click += (_, _) => Save(false);
        copy.Click += (_, _) => Save(true);
        delete.Click += (_, _) =>
        {
            if (editedId is not { } id || MessageBox.Show(this, "Удалить эту раскладку?", Text, MessageBoxButtons.OKCancel) != DialogResult.OK) return;
            try { store.Remove(id); DialogResult = DialogResult.OK; Close(); }
            catch (Exception error) { feedback.Text = error.Message; }
        };
        attach.Click += (_, _) =>
        {
            using var picker = new OpenFileDialog { Filter = "Изображения|*.png;*.jpg;*.jpeg;*.bmp;*.tiff;*.tif;*.webp" };
            if (picker.ShowDialog(this) != DialogResult.OK) return;
            sketch = picker.FileName;
            sketchLabel.Text = Path.GetFileName(sketch);
            detach.Visible = true;
        };
        detach.Click += (_, _) => { sketch = null; sketchLabel.Text = ""; detach.Visible = false; };
        generate.Click += async (_, _) => await Propose();
        loadProposal.Click += (_, _) =>
        {
            if (proposal is not { } result) return;
            proposal = null;
            loadProposal.Visible = false;
            selected = null;
            ChangeGrid(result);
        };
        RefreshFields();
    }

    private WorkspaceTile? CurrentTile() => grid.Tiles.FirstOrDefault(tile => tile.Block == selected);

    private void ChangeGrid(WorkspaceGrid revised)
    {
        if (revised.Valid) { grid = revised; feedback.Text = ""; }
        else feedback.Text = "Блоки должны оставаться внутри сетки и не пересекаться.";
        RefreshFields();
    }

    private void ChangeTile(WorkspaceTile tile)
    {
        selected = tile.Block;
        if (grid.Place(tile) is { } revised) ChangeGrid(revised);
        else
        {
            feedback.Text = "Блок выходит за сетку или пересекает другой блок.";
            RefreshFields();
        }
    }

    private void RefreshFields()
    {
        syncing = true;
        columns.Value = grid.Columns;
        rows.Value = grid.Rows;
        scale.Value = grid.Scale;
        tilePicker.Items.Clear();
        tilePicker.Items.AddRange(grid.Tiles.Select(tile => (object)new BlockOption(tile.Block, tile.Title)).ToArray());
        for (int index = 0; index < tilePicker.Items.Count; index++)
            if (tilePicker.Items[index] is BlockOption option && option.Block == selected) tilePicker.SelectedIndex = index;
        var tile = CurrentTile();
        foreach (var field in new Control[] { label, column, row, width, height, remove }) field.Enabled = tile is not null;
        label.Text = tile?.Title ?? "";
        column.Value = (tile?.Column ?? 0) + 1;
        row.Value = (tile?.Row ?? 0) + 1;
        width.Value = tile?.Width ?? 1;
        height.Value = tile?.Height ?? 1;
        addPicker.Items.Clear();
        addPicker.Items.AddRange(Enum.GetValues<WorkspaceBlock>().Where(block => grid.Tiles.All(existing => existing.Block != block))
            .Select(block => (object)new BlockOption(block, block.Title())).ToArray());
        if (addPicker.Items.Count > 0) addPicker.SelectedIndex = 0;
        add.Enabled = addPicker.Items.Count > 0;
        canvas.ShowGrid(grid, selected);
        syncing = false;
    }

    private async Task Propose()
    {
        if (string.IsNullOrWhiteSpace(brief.Text) && sketch is null)
        {
            feedback.Text = "Добавьте описание или эскиз.";
            return;
        }
        if (cloud.Chat is not { } configuration)
        {
            feedback.Text = "Укажите API-ключ и модель в настройках «ИИ и речь».";
            return;
        }
        string request = $"Текущая раскладка: {JsonSerializer.Serialize(grid, WorkspaceGrid.Json)}\nПожелания: {brief.Text}";
        var path = sketch;
        var token = lifetime.Token;
        proposal = null;
        loadProposal.Visible = false;
        generate.Enabled = false;
        feedback.Text = "Готовим предложение…";
        try
        {
            byte[]? jpeg = path is null ? null : await Task.Run(() => WorkspaceSketch.Load(path), token);
            token.ThrowIfCancellationRequested();
            var result = await CloudTools.LayoutDraft(configuration, request, jpeg, token);
            token.ThrowIfCancellationRequested();
            proposal = WorkspaceGrid.ParseProposal(result);
            loadProposal.Visible = true;
            feedback.Text = $"Предложение · {proposal.Columns} × {proposal.Rows} · {proposal.Tiles.Length} блоков";
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) { if (!IsDisposed) feedback.Text = error.Message; }
        finally { if (!IsDisposed) generate.Enabled = true; }
    }

    private void Save(bool copy)
    {
        string value = name.Text.Trim();
        if (copy && value == originalName) value += " (копия)";
        try { store.Save(grid, value, copy ? null : editedId); DialogResult = DialogResult.OK; Close(); }
        catch (Exception error) { feedback.Text = error.Message; }
    }

    private static NumericUpDown Number(int minimum, int maximum) => new() { Minimum = minimum, Maximum = maximum, Width = 53 };
    private static Label Heading(string text) => new() { Text = text, AutoSize = true, Margin = new Padding(3, 12, 3, 2) };

    private static FlowLayoutPanel Line(params Control[] children)
    {
        var line = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Margin = new Padding(0) };
        line.Controls.AddRange(children);
        return line;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { lifetime.Cancel(); lifetime.Dispose(); }
        base.Dispose(disposing);
    }
}

internal sealed class LayoutCanvas : Panel
{
    private WorkspaceGrid grid = WorkspaceGrid.SideRail;
    private WorkspaceBlock? selected;
    private WorkspaceTile? grabbed;
    private WorkspaceTile? ghost;
    private Point origin;
    private bool resizing;

    public event Action<WorkspaceBlock?>? SelectTile;
    public event Action<WorkspaceTile>? DropTile;
    private int Cell => Math.Max(1, LogicalToDeviceUnits(60) * grid.Scale / 100);

    public LayoutCanvas()
    {
        DoubleBuffered = true;
        BackColor = SystemColors.Control;
        AccessibleName = "Сетка раскладки";
    }

    public void ShowGrid(WorkspaceGrid layout, WorkspaceBlock? selection)
    {
        grid = layout;
        selected = selection;
        Size = new Size(grid.Columns * Cell + 1, grid.Rows * Cell + 1);
        Invalidate();
    }

    private Rectangle BoundsOf(WorkspaceTile item) => new(item.Column * Cell + 2, item.Row * Cell + 2, item.Width * Cell - 4, item.Height * Cell - 4);
    private static Rectangle Grip(Rectangle rect) => new(rect.Right - 14, rect.Bottom - 14, 14, 14);

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        using var lines = new Pen(SystemColors.ControlDark);
        for (int x = 0; x <= grid.Columns; x++) e.Graphics.DrawLine(lines, x * Cell, 0, x * Cell, Height);
        for (int y = 0; y <= grid.Rows; y++) e.Graphics.DrawLine(lines, 0, y * Cell, Width, y * Cell);
        foreach (var item in grid.Tiles)
        {
            var rect = BoundsOf(ghost?.Block == item.Block ? ghost : item);
            var color = ghost?.Block == item.Block && grid.Place(ghost) is null ? Color.Firebrick
                : selected == item.Block ? SystemColors.Highlight : SystemColors.ControlDark;
            e.Graphics.FillRectangle(SystemBrushes.Window, rect);
            using var border = new Pen(color, selected == item.Block ? 2 : 1);
            e.Graphics.DrawRectangle(border, rect);
            var text = Rectangle.Inflate(rect, -6, -6);
            TextRenderer.DrawText(e.Graphics, item.Title, Font, text, SystemColors.WindowText,
                TextFormatFlags.EndEllipsis | TextFormatFlags.SingleLine);
            using var gripBrush = new SolidBrush(color);
            e.Graphics.FillRectangle(gripBrush, Grip(rect));
        }
    }

    protected override void OnMouseDown(MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left) return;
        grabbed = grid.Tiles.FirstOrDefault(tile => BoundsOf(tile).Contains(e.Location));
        SelectTile?.Invoke(grabbed?.Block);
        if (grabbed is null) return;
        origin = e.Location;
        resizing = Grip(BoundsOf(grabbed)).Contains(e.Location);
        Capture = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (grabbed is null)
        {
            Cursor = grid.Tiles.Any(tile => Grip(BoundsOf(tile)).Contains(e.Location)) ? Cursors.SizeNWSE : Cursors.Default;
            return;
        }
        var x = (int)Math.Round((double)(e.X - origin.X) / Cell);
        var y = (int)Math.Round((double)(e.Y - origin.Y) / Cell);
        ghost = resizing ? grabbed with { Width = Math.Max(1, grabbed.Width + x), Height = Math.Max(1, grabbed.Height + y) }
            : grabbed with { Column = grabbed.Column + x, Row = grabbed.Row + y };
        Invalidate();
    }

    protected override void OnMouseUp(MouseEventArgs e)
    {
        base.OnMouseUp(e);
        var dropped = ghost;
        ghost = grabbed = null;
        Capture = false;
        if (dropped is not null) DropTile?.Invoke(dropped);
        Invalidate();
    }

    protected override void OnMouseCaptureChanged(EventArgs e)
    {
        base.OnMouseCaptureChanged(e);
        if (!Capture)
        {
            ghost = grabbed = null;
            Invalidate();
        }
    }
}

internal static class WorkspaceSketch
{
    public static byte[] Load(string path)
    {
        using var input = File.OpenRead(path);
        if (input.Length is <= 0 or > 24 * 1024 * 1024) throw new InvalidDataException("Выберите изображение до 24 МБ.");
        using var image = Image.FromStream(input);
        if ((long)image.Width * image.Height > 48_000_000) throw new InvalidDataException("Размер эскиза слишком велик.");
        return FrameImage.Encode(image);
    }
}
