using System.Diagnostics;
using System.Drawing.Imaging;
using System.ComponentModel;

namespace MacBridge;

internal sealed partial class MainWindow
{
    private readonly WorkspaceStore layouts = new();
    private readonly Panel workspaceHost = new() { Dock = DockStyle.Fill, Margin = new Padding(0) };
    private readonly Panel customWorkspace = new() { Dock = DockStyle.Fill, AutoScroll = true, Visible = false };
    private readonly Panel display = new() { Dock = DockStyle.Fill, Margin = new Padding(0) };
    private readonly Label screenTitle = new() { Dock = DockStyle.Top, Height = 24, Visible = false };
    private readonly Dictionary<WorkspaceBlock, Panel> slots = new();
    private WorkspaceGrid? renderedGrid;
    private readonly TableLayoutPanel workspace = new() { Dock = DockStyle.Fill, ColumnCount = 2, Margin = new Padding(0) };
    private readonly FlowLayoutPanel viewerRail = new()
    {
        Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true,
        Padding = new Padding(8, 0, 0, 0), Margin = new Padding(0)
    };
    private readonly AnimatedModule aiModule = new("ИИ-помощник", 210, expanded: true);
    private readonly AnimatedModule chatModule = new("Чат", 174, expanded: true);
    private readonly AnimatedModule textModule = new("Текст с экрана", 115, rises: true);
    private readonly AnimatedModule speechModule = new("Расшифровка", 92);
    private readonly Button auto = new() { Text = "Включить Full Auto", AutoSize = true };
    private readonly Button useAnswer = new() { Text = "В черновик чата", AutoSize = true, Enabled = false };
    private readonly Label autoStatus = new() { Text = "Анализ новых кадров", AutoSize = false, Dock = DockStyle.Top, Height = 44 };
    private readonly TextBox answer = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill };
    private readonly TextBox recognizedText = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill };
    private readonly Label subtitle = new() { Dock = DockStyle.Bottom, TextAlign = ContentAlignment.MiddleCenter, Height = 35, Visible = false };
    private readonly System.Windows.Forms.Timer frameTimer = new() { Interval = 400 };
    private FrameScanGate scanGate = new();
    private CloudConfiguration? vision;
    private string visionPattern = "";
    private byte[]? previousJPEG;
    private CancellationTokenSource? frameAnalysis;
    private long frameVersion;
    private string frameInfo = "";
    private bool analysisPaused;
    private bool viewerVisible;

    private Control BuildViewer()
    {
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 0));
        textModule.Dock = DockStyle.Bottom;
        display.Controls.Add(screen);
        display.Controls.Add(subtitle);
        display.Controls.Add(textModule);
        display.Controls.Add(screenTitle);

        var ocrActions = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 34 };
        var copyText = new Button { Text = "Скопировать", AutoSize = true };
        copyText.Click += (_, _) => CopySelectedText(recognizedText.Text);
        ocrActions.Controls.AddRange([ocr, copyText]);
        textModule.Body.Controls.Add(recognizedText);
        textModule.Body.Controls.Add(ocrActions);

        var aiActions = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 34 };
        aiActions.Controls.Add(auto);
        var answerActions = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 34 };
        var copyAnswer = new Button { Text = "Скопировать", AutoSize = true };
        copyAnswer.Click += (_, _) => CopySelectedText(answer.Text);
        answerActions.Controls.AddRange([useAnswer, copyAnswer]);
        aiModule.Body.Controls.Add(answer);
        aiModule.Body.Controls.Add(autoStatus);
        aiModule.Body.Controls.Add(aiActions);
        aiModule.Body.Controls.Add(answerActions);
        transcript.Visible = true;
        transcript.Dock = DockStyle.Fill;
        speechModule.Body.Controls.Add(transcript);

        viewerRail.Controls.AddRange([aiModule, speechModule, chatModule]);
        viewerRail.SizeChanged += (_, _) =>
        {
            foreach (Control module in viewerRail.Controls) module.Width = Math.Max(1, viewerRail.ClientSize.Width - 28);
            autoStatus.MaximumSize = new Size(Math.Max(1, viewerRail.ClientSize.Width - 40), 0);
        };

        workspace.Controls.Add(display, 0, 0);
        workspace.Controls.Add(viewerRail, 1, 0);
        viewerRail.Visible = textModule.Visible = false;

        auto.Click += (_, _) => ToggleFrameAnalysis();
        useAnswer.Click += (_, _) =>
        {
            chat.UseDraft(answer.Text);
            ShowChat();
        };
        frameTimer.Tick += async (_, _) => await AnalyzeCurrentFrame();
        workspaceHost.Controls.Add(workspace);
        workspaceHost.Controls.Add(customWorkspace);
        foreach (var block in Enum.GetValues<WorkspaceBlock>())
        {
            var slot = new Panel { AutoScroll = true, Visible = false };
            if (!SystemInformation.HighContrast) slot.BackColor = Color.White;
            slots.Add(block, slot);
            customWorkspace.Controls.Add(slot);
        }
        customWorkspace.SizeChanged += (_, _) => PositionCustomWorkspace();
        return workspaceHost;
    }

    private void RefreshViewer()
    {
        bool show = session is not null && !sender;
        bool modeChanged = show != viewerVisible;
        if (modeChanged)
        {
            viewerVisible = show;

            if (show)
            {
                chatWindow.Hide();
                if (ChatIsEmbedded) chatModule.Body.Controls.Add(chat);
            }
            else
            {
                chatWindow.Controls.Add(chat);
                ResetFrameAnalysis();
                recognizedText.Clear();
            }
        }

        if (modeChanged) ApplyWorkspace();

        if (!show || !connected || screen.Image is null)
        {
            if (!analysisPaused) frameAnalysis?.Cancel();
            analysisPaused = true;
        }
        else analysisPaused = false;
        subtitle.Visible = show && showCaptions.Checked && captions.Count != 0;
        if (captions.TryPeek(out _)) subtitle.Text = captions.Last();
        RefreshFrameAnalysis();
    }

    private void ToggleFrameAnalysis()
    {
        if (vision is not null)
        {
            StopFrameAnalysis();
            frameInfo = "Full Auto остановлен";
        }
        else if (session is not null && !sender && cloud.Chat is { } config)
        {
            string pattern = cloud.Pattern;
            var current = session;
            var consent = MessageBox.Show(this,
                $"Кадры демонстрации будут отправляться в {config.Base} при изменении изображения. Включайте режим с согласия ведущего.",
                "Включить Full Auto?", MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
            if (consent != DialogResult.OK || session != current || sender || IsDisposed) return;
            vision = config;
            visionPattern = pattern;
            scanGate = new FrameScanGate();
            previousJPEG = null;
            frameInfo = "";
            frameTimer.Start();
        }
        else
        {
            cloud.Show(this);
        }
        RefreshFrameAnalysis();
    }

    private async Task AnalyzeCurrentFrame()
    {
        if (vision is not { } config || analysisPaused || frameAnalysis is not null || screen.Image is not { } image
            || !scanGate.Claim(frameVersion, Stopwatch.GetTimestamp())) return;

        var capturedAt = DateTime.Now;
        using var lifetime = new CancellationTokenSource();
        frameAnalysis = lifetime;
        string pattern = visionPattern;
        RefreshFrameAnalysis();
        try
        {
            using var snapshot = new Bitmap(image);
            byte[] jpeg = await Task.Run(() => FrameImage.Encode(snapshot), lifetime.Token);
            lifetime.Token.ThrowIfCancellationRequested();
            if (previousJPEG is not null && jpeg.AsSpan().SequenceEqual(previousJPEG)) return;
            previousJPEG = jpeg;
            string text = await CloudTools.FrameDraft(config, pattern, jpeg, lifetime.Token);
            if (IsDisposed || lifetime.IsCancellationRequested) return;
            answer.Text = text;
            frameInfo = $"Ответ по кадру {capturedAt:HH:mm:ss}";
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!IsDisposed && !lifetime.IsCancellationRequested)
            {
                StopFrameAnalysis();
                frameInfo = error.Message;
            }
        }
        finally
        {
            frameAnalysis = null;
            if (!IsDisposed) RefreshFrameAnalysis();
        }
    }

    private void StopFrameAnalysis()
    {
        vision = null;
        frameTimer.Stop();
        previousJPEG = null;
        frameAnalysis?.Cancel();
    }

    private void ResetFrameAnalysis()
    {
        StopFrameAnalysis();
        answer.Clear();
        frameInfo = "";
    }

    private void RefreshFrameAnalysis()
    {
        auto.Text = vision is not null ? "Остановить Full Auto" : cloud.Chat is null ? "Настроить API" : "Включить Full Auto";
        autoStatus.Text = vision is null
            ? (frameInfo.Length == 0 ? "Анализ новых кадров" : frameInfo)
            : analysisPaused ? "Ожидание свежего кадра" : frameAnalysis is not null ? "Анализируем кадр…"
            : (frameInfo.Length == 0 ? "Анализ новых кадров включён" : frameInfo);
        useAnswer.Enabled = answer.TextLength != 0;
    }

    private void CopySelectedText(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return;
        try { Clipboard.SetText(text); }
        catch (System.Runtime.InteropServices.ExternalException) { status.Text = "Не удалось записать в буфер обмена"; }
    }
}

internal sealed class AnimatedModule : Panel
{
    private readonly Button header;
    private int? slotHeight;
    private readonly bool rises;
    private readonly System.Windows.Forms.Timer motion = new() { Interval = 15 };
    private readonly int bodyHeight;
    private int startHeight;
    private int targetHeight;
    private long started;
    private bool expanded;

    public Panel Body { get; } = new() { Dock = DockStyle.Fill, Padding = new Padding(6) };

    public AnimatedModule(string title, int bodyHeight, bool expanded = false, bool rises = false)
    {
        this.bodyHeight = bodyHeight;
        this.expanded = expanded;
        this.rises = rises;
        Margin = new Padding(0, 0, 0, 7);
        if (!SystemInformation.HighContrast) BackColor = Color.White;
        header = new Button
        {
            Dock = rises ? DockStyle.Bottom : DockStyle.Top, Height = 32, AccessibleName = title, TextAlign = ContentAlignment.MiddleLeft
        };
        header.Click += (_, _) => Expanded = !Expanded;
        Controls.Add(Body);
        Controls.Add(header);
        Height = 32 + (expanded ? bodyHeight : 0);
        Body.Visible = expanded;
        UpdateHeader();
        motion.Tick += (_, _) =>
        {
            double t = Math.Min(1, Stopwatch.GetElapsedTime(started).TotalMilliseconds / 210);
            Height = startHeight + (int)Math.Round((targetHeight - startHeight) * (1 - Math.Pow(1 - t, 3)));
            if (t == 1) { motion.Stop(); Body.Visible = expanded; }
        };
    }

    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public bool Expanded
    {
        get => expanded;
        set
        {
            if (expanded == value) return;
            expanded = value;
            UpdateHeader();
            targetHeight = ExpandedHeight();
            motion.Stop();
            if (!SystemInformation.IsMenuAnimationEnabled)
            {
                Height = targetHeight;
                Body.Visible = expanded;
                return;
            }
            if (expanded) Body.Visible = true;
            startHeight = Height;
            started = Stopwatch.GetTimestamp();
            motion.Start();
        }
    }

    private int ExpandedHeight() => expanded ? Math.Max(slotHeight ?? 0, header.Height + LogicalToDeviceUnits(bodyHeight)) : header.Height;

    public void SetSlot(string title, int? height)
    {
        header.AccessibleName = title;
        header.Dock = rises && height is null ? DockStyle.Bottom : DockStyle.Top;
        slotHeight = height;
        motion.Stop();
        Height = ExpandedHeight();
        Body.Visible = expanded;
        UpdateHeader();
    }

    private void UpdateHeader() => header.Text = header.AccessibleName + (expanded ? "  ▾" : "  ▸");

    protected override void Dispose(bool disposing)
    {
        if (disposing) motion.Dispose();
        base.Dispose(disposing);
    }
}

internal static class FrameImage
{
    public static byte[] Encode(Image source)
    {
        double scale = Math.Min(1, 1600d / Math.Max(source.Width, source.Height));
        using var reduced = new Bitmap(Math.Max(1, (int)(source.Width * scale)), Math.Max(1, (int)(source.Height * scale)));
        using (var graphics = Graphics.FromImage(reduced))
        {
            graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
            graphics.DrawImage(source, new Rectangle(Point.Empty, reduced.Size));
        }
        using var data = new MemoryStream();
        reduced.Save(data, ImageFormat.Jpeg);
        return data.ToArray();
    }

}
