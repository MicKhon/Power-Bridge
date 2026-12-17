using System.Diagnostics;

namespace MacBridge;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        using var singleInstance = new Mutex(true, "Local\\MacBridge.Windows", out bool first);
        if (!first)
        {
            MessageBox.Show("Power Bridge уже открыт. Используйте значок в области уведомлений.", "Power Bridge");
            return;
        }
        Application.EnableVisualStyles();
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new MainWindow());
    }
}

internal sealed partial class MainWindow : Form
{
    private readonly CloudSettings cloud = new();
    private readonly ComboBox computers = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 270 };
    private readonly TextBox code = new() { Width = 310, PlaceholderText = "Код сеанса с Mac или Windows" };
    private readonly ComboBox direction = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 235, Visible = false };
    private readonly Button connect = new() { Text = "Подключиться", AutoSize = true };
    private readonly Button invite = new() { Text = "Создать код", AutoSize = true };
    private readonly Button copyCode = new() { Text = "Скопировать код", AutoSize = true, Visible = false, Enabled = false };
    private readonly Button refresh = new() { Text = "Обновить", AutoSize = true };
    private readonly Button share = new() { Text = "Показать экран", AutoSize = true, Enabled = false };
    private readonly Button ocr = new() { Text = "Распознать кадр", AutoSize = true, Enabled = false };
    private readonly Label status = new() { Text = "Выберите сопряжённый компьютер или создайте код", AutoSize = true };
    private readonly Label frameStatus = new() { AutoSize = true };
    private readonly PictureBox screen = new() { Dock = DockStyle.Fill, SizeMode = PictureBoxSizeMode.Zoom, BackColor = Color.FromArgb(24, 25, 28) };
    private readonly FlowLayoutPanel actions = new() { Dock = DockStyle.Fill, AutoSize = true };
    private readonly Button speech = new() { Text = "Включить расшифровку", AutoSize = true, Visible = false };
    private readonly CheckBox showCaptions = new() { Text = "Субтитры", Checked = true, AutoSize = true, Visible = false };
    private readonly TextBox transcript = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Height = 112, Dock = DockStyle.Top, Visible = false };
    private readonly Queue<string> captions = new();
    private readonly NotifyIcon tray = new() { Icon = SystemIcons.Application, Text = "Power Bridge · чат", Visible = true };
    private readonly ChatPane chat;
    private readonly Form chatWindow;
    private CancellationTokenSource? connection;
    private ClientSession? session;
    private bool connected;
    private bool sender;
    private CaptureTarget? sharing;
    private bool recognizing;
    private bool exiting;
    private bool captionsReady;
    private CancellationTokenSource? speechLifetime;
    private Image? ocrFrame;
    private string? ocrResult;

    public MainWindow()
    {
        chat = new ChatPane(cloud) { Dock = DockStyle.Fill };
        chatWindow = new Form
        {
            Text = "Power Bridge · чат", StartPosition = FormStartPosition.CenterScreen,
            ClientSize = new Size(460, 420), Font = new Font("Segoe UI", 10)
        };
        chatWindow.Controls.Add(chat);
        chatWindow.FormClosing += (_, e) =>
        {
            if (e.CloseReason != CloseReason.UserClosing) return;
            e.Cancel = true;
            chatWindow.Hide();
        };
        Text = "Power Bridge";
        Icon = SystemIcons.Application;
        MinimumSize = new Size(680, 460);
        ClientSize = new Size(1040, 690);
        Font = new Font("Segoe UI", 10);
        StartPosition = FormStartPosition.CenterScreen;

        if (!SystemInformation.HighContrast) BackColor = Color.FromArgb(245, 247, 251);
        var root = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 4, Padding = new Padding(16) };
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var header = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, AutoSize = true, Margin = new Padding(3, 0, 3, 12) };
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        header.Controls.Add(new Label { Text = "Power Bridge", AutoSize = true, Font = new Font(Font.FontFamily, 21, FontStyle.Bold) }, 0, 0);
        header.Controls.Add(status, 0, 1);
        var cloudSettings = new Button { Text = "Настройки", AutoSize = true, Anchor = AnchorStyles.Right };
        cloudSettings.Click += (_, _) => { cloud.Show(this); RefreshActions(); };
        var windowTools = new FlowLayoutPanel { AutoSize = true, Anchor = AnchorStyles.Right };
        var layoutPicker = new Button { Text = "Раскладка", AutoSize = true };
        layoutPicker.Click += (_, _) => ChooseWorkspace(layoutPicker);
        windowTools.Controls.AddRange([layoutPicker, cloudSettings]);
        header.Controls.Add(windowTools, 1, 0);
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var pairing = new TableLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, ColumnCount = 1, Padding = new Padding(7) };
        var deviceRow = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, Margin = new Padding(0) };
        var invitationRow = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, Margin = new Padding(0) };
        if (!SystemInformation.HighContrast)
        {
            pairing.BackColor = Color.White;
            connect.UseVisualStyleBackColor = false;
            connect.FlatStyle = FlatStyle.Flat;
            connect.FlatAppearance.BorderSize = 0;
            connect.BackColor = Color.FromArgb(34, 87, 183);
            connect.ForeColor = Color.White;
        }
        computers.AccessibleName = "Сопряжённый компьютер";
        code.AccessibleName = "Код сеанса";
        direction.AccessibleName = "Направление показа";
        direction.Items.AddRange(["Смотреть экран второго ПК", "Показывать свой экран"]);
        direction.SelectedIndex = 0;
        var settings = new Button { Text = "Настройки Bluetooth", AutoSize = true };
        settings.Click += (_, _) => Process.Start(new ProcessStartInfo("ms-settings:bluetooth") { UseShellExecute = true });
        deviceRow.Controls.AddRange([computers, refresh, settings]);
        invitationRow.Controls.AddRange([code, direction, connect, invite, copyCode]);
        pairing.Controls.Add(deviceRow, 0, 0);
        pairing.Controls.Add(invitationRow, 0, 1);
        status.Margin = new Padding(4, 1, 4, 4);
        frameStatus.Margin = new Padding(8, 8, 3, 3);
        var openChat = new Button { Text = "Чат", AutoSize = true };
        openChat.Click += (_, _) => ShowChat();
        actions.Controls.AddRange([share, openChat, speech, showCaptions, frameStatus]);
        root.Controls.Add(header, 0, 0);
        root.Controls.Add(pairing, 0, 1);
        root.Controls.Add(BuildViewer(), 0, 2);
        root.Controls.Add(actions, 0, 3);
        Controls.Add(root);

        var menu = new ContextMenuStrip();
        menu.Items.Add("Открыть Power Bridge", null, (_, _) => ShowMain());
        menu.Items.Add("Чат", null, (_, _) => ShowChat());
        menu.Items.Add("Выйти", null, (_, _) =>
        {
            exiting = true;
            Close();
        });
        tray.ContextMenuStrip = menu;
        tray.DoubleClick += (_, _) => ShowChat();
        chat.Submit += SubmitChat;
        refresh.Click += async (_, _) => await RefreshComputers();
        connect.Click += async (_, _) => await ToggleConnection();
        invite.Click += async (_, _) => await CreateInvitation();
        code.TextChanged += (_, _) => RefreshInvitationControls();
        copyCode.Click += (_, _) =>
        {
            try { Clipboard.SetText(code.Text); }
            catch (System.Runtime.InteropServices.ExternalException) { status.Text = "Не удалось скопировать код"; }
        };
        share.Click += (_, _) => ToggleShare();
        ocr.Click += async (_, _) => await ReadScreenText();
        speech.Click += async (_, _) => await ToggleSpeech();
        showCaptions.CheckedChanged += (_, _) => RefreshActions();
        Shown += async (_, _) => await RefreshComputers();
    }

    private async Task RefreshComputers()
    {
        if (session is not null) return;
        refresh.Enabled = false;
        try
        {
            ulong? selected = (computers.SelectedItem as BluetoothPeer)?.Address;
            var devices = await Task.Run(Bluetooth.Paired);
            if (session is not null || IsDisposed) return;
            computers.Items.Clear();
            computers.Items.AddRange(devices.Cast<object>().ToArray());
            if (devices.Count > 0)
            {
                var existing = devices.FirstOrDefault(device => device.Address == selected);
                computers.SelectedItem = existing ?? devices[0];
                status.Text = "Введите код сеанса или создайте приглашение";
            }
            else status.Text = "Сначала выполните сопряжение в настройках Bluetooth";
            RefreshInvitationControls();
        }
        catch (Exception error) { if (session is null && !IsDisposed) status.Text = error.Message; }
        finally { if (session is null && !IsDisposed) refresh.Enabled = true; }
    }

    private void RefreshInvitationControls()
    {
        if (session is null && BluetoothInvitation.TryParse(code.Text, out var invitation) &&
            invitation.Address is ulong address)
        {
            direction.Visible = true;
            var peer = computers.Items.OfType<BluetoothPeer>().FirstOrDefault(device => device.Address == address);
            if (peer is not null) computers.SelectedItem = peer;
        }
        else direction.Visible = false;
    }

    private async Task ToggleConnection()
    {
        if (session is not null)
        {
            connection?.Cancel();
            connect.Enabled = false;
            return;
        }
        if (!BluetoothInvitation.TryParse(code.Text, out var invitation))
        {
            status.Text = "Введите полный код сеанса";
            return;
        }
        var device = invitation.Address is ulong address
            ? computers.Items.OfType<BluetoothPeer>().FirstOrDefault(peer => peer.Address == address)
            : computers.SelectedItem as BluetoothPeer;
        if (device is null)
        {
            status.Text = "Сопрягите компьютеры в настройках Bluetooth и обновите список";
            return;
        }
        ClientSession current;
        try { current = new ClientSession(device, invitation, new ChatStore(invitation.Code), direction.SelectedIndex == 1); }
        catch (Exception error) { status.Text = error.Message; return; }
        await RunSession(current, incoming: false);
    }

    private async Task CreateInvitation()
    {
        if (session is not null) return;
        var invitation = Guid.NewGuid();
        ChatStore store;
        try { store = new ChatStore(invitation); }
        catch (Exception error) { status.Text = error.Message; return; }
        ClientSession? current = null;
        using var listener = new Bluetooth.Listener(invitation, value =>
        {
            if (current is { } active) Dispatch(active, () =>
            {
                code.Text = value;
                copyCode.Enabled = true;
            });
        });
        current = new ClientSession(invitation, store, listener.Accept, incoming: true);
        await RunSession(current, incoming: true);
    }

    private async Task RunSession(ClientSession current, bool incoming)
    {
        using var lifetime = new CancellationTokenSource();
        string previousCode = code.Text;
        connection = lifetime;
        session = current;
        direction.Visible = false;
        connect.Text = "Завершить сеанс";
        computers.Enabled = refresh.Enabled = invite.Enabled = false;
        code.Enabled = incoming;
        code.ReadOnly = incoming;
        copyCode.Visible = incoming;
        if (incoming)
        {
            code.Clear();
            code.PlaceholderText = "Ожидание кода Bluetooth…";
        }
        current.Status += (text, ready) => Dispatch(current, () =>
        {
            status.Text = text;
            connected = ready;
            RefreshActions();
        });
        current.Role += show => Dispatch(current, () =>
        {
            sender = show;
            if (!show) sharing = null;
            RefreshActions();
        });
        current.CaptionsReady += enabled => Dispatch(current, () =>
        {
            captionsReady = enabled;
            if (!enabled) speechLifetime?.Cancel();
            RefreshActions();
        });
        current.Caption += text => Dispatch(current, () =>
        {
            captions.Enqueue(text);
            while (captions.Count > 40) captions.Dequeue();
            transcript.Text = string.Join("\r\n\r\n", captions);
            transcript.SelectionStart = transcript.TextLength;
            transcript.ScrollToCaret();
            RefreshActions();
        });
        current.CaptureFailed += (source, error) => Dispatch(current, () =>
        {
            if (!ReferenceEquals(sharing, source)) return;
            sharing = null;
            captionsReady = false;
            speechLifetime?.Cancel();
            captions.Clear();
            status.Text = error;
            RefreshActions();
        });
        current.Frame += frame => Dispatch(current, () => ReplaceFrame(frame), () => frame?.Dispose());
        current.History += () => Dispatch(current, () => chat.UpdateHistory(current.HistoryItems));
        chat.UpdateHistory(current.HistoryItems);
        chat.CanSend(true);
        try { await Task.Run(() => current.Run(lifetime.Token)); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { status.Text = error.Message; }
        finally
        {
            session = null;
            connection = null;
            connected = sender = false;
            sharing = null;
            captionsReady = false;
            captions.Clear();
            speechLifetime?.Cancel();
            if (!IsDisposed)
            {
                if (lifetime.IsCancellationRequested) status.Text = "Сеанс завершён";
                connect.Text = "Подключиться";
                connect.Enabled = computers.Enabled = refresh.Enabled = code.Enabled = invite.Enabled = true;
                code.ReadOnly = false;
                code.PlaceholderText = "Код сеанса с Mac или Windows";
                code.Text = previousCode;
                RefreshInvitationControls();
                copyCode.Visible = copyCode.Enabled = false;
                transcript.Clear();
                chat.CanSend(false);
                ReplaceFrame(null);
            }
        }
    }

    private void Dispatch(ClientSession current, Action action, Action? discard = null)
    {
        if (IsDisposed || !IsHandleCreated) { discard?.Invoke(); return; }
        try
        {
            BeginInvoke(() =>
            {
                if (session == current && !IsDisposed) action();
                else discard?.Invoke();
            });
        }
        catch (InvalidOperationException) { discard?.Invoke(); }
    }

    private void ReplaceFrame(Bitmap? frame)
    {
        var old = screen.Image;
        screen.Image = frame;
        frameVersion++;
        old?.Dispose();
        ocrFrame = null;
        ocrResult = null;
        frameStatus.Text = frame is null ? "" : $"{frame.Width} × {frame.Height}";
        RefreshActions();
    }

    private void RefreshActions()
    {
        share.Enabled = sender && (connected || sharing is not null);
        share.Text = sharing is not null ? "Остановить показ" : "Показать экран";
        ocr.Enabled = !sender && connected && screen.Image is not null && !recognizing;
        bool canViewCaptions = !sender && (captionsReady || captions.Count != 0);
        showCaptions.Visible = canViewCaptions;
        speech.Visible = sender && (captionsReady || speechLifetime is not null);
        speech.Enabled = speechLifetime is not null || (connected && cloud.Speech is not null);
        speech.ForeColor = speechLifetime is null || SystemInformation.HighContrast ? SystemColors.ControlText : Color.DarkRed;
        speech.Text = speechLifetime is null ? "Включить расшифровку" : "Микрофон включён · остановить";
        chat.CanSuggest(session is not null && !sender && connected);
        RefreshViewer();
    }

    private async Task ToggleSpeech()
    {
        if (speechLifetime is not null) { speechLifetime.Cancel(); return; }
        if (!connected || !sender || !captionsReady || session is not { } current || cloud.Speech is not { } config) return;
        var consent = MessageBox.Show(this,
            $"Звук отправляется на {cloud.Endpoint}. Собеседник увидит текст в окне демонстрации. Получите согласие участников записи.",
            "Включить микрофон?", MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
        if (consent != DialogResult.OK || session != current || !connected || !captionsReady) return;
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(connection!.Token);
        speechLifetime = lifetime;
        RefreshActions();
        try { await CloudTools.RecordCaptions(config, cloud.Speakers, current.QueueCaption, lifetime.Token); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { if (!IsDisposed && session == current) frameStatus.Text = error.Message; }
        finally
        {
            speechLifetime = null;
            if (!IsDisposed) RefreshActions();
        }
    }

    private void ToggleShare()
    {
        if (session is not { } current) return;
        if (sharing is not null)
        {
            current.Share(null);
            sharing = null;
            RefreshActions();
            return;
        }
        using var picker = new Form
        {
            Text = "Выберите монитор или окно", StartPosition = FormStartPosition.CenterParent,
            FormBorderStyle = FormBorderStyle.FixedDialog, MinimizeBox = false, MaximizeBox = false,
            ClientSize = new Size(520, 370)
        };
        var list = new ListBox { Dock = DockStyle.Fill };
        list.Items.AddRange(CaptureTarget.List().Cast<object>().ToArray());
        if (list.Items.Count > 0) list.SelectedIndex = 0;
        var button = new Button { Text = "Начать показ", Dock = DockStyle.Bottom, DialogResult = DialogResult.OK, Height = 40 };
        picker.Controls.Add(list);
        picker.Controls.Add(button);
        picker.AcceptButton = button;
        if (picker.ShowDialog(this) == DialogResult.OK && list.SelectedItem is CaptureTarget source && connected)
        {
            current.Share(source);
            sharing = source;
            RefreshActions();
        }
    }

    private async Task ReadScreenText()
    {
        if (screen.Image is not { } image || recognizing) return;
        var current = session;
        recognizing = true;
        RefreshActions();
        frameStatus.Text = "Распознаём текст…";
        try
        {
            string text;
            if (ReferenceEquals(ocrFrame, image)) text = ocrResult ?? "";
            else
            {
                using var snapshot = new Bitmap(image);
                text = await Task.Run(() => Frames.ReadText(snapshot));
                if (ReferenceEquals(screen.Image, image)) (ocrFrame, ocrResult) = (image, text);
            }
            if (IsDisposed || current != session) return;
            recognizedText.Text = text;
            frameStatus.Text = text.Length > 0 ? "Текст распознан" : "Текст не найден";
        }
        catch (Exception error) { if (!IsDisposed) frameStatus.Text = "Ошибка OCR · " + error.Message; }
        finally
        {
            recognizing = false;
            if (!IsDisposed) RefreshActions();
        }
    }

    private bool SubmitChat(string text)
    {
        if (session is not { } current || !ChatStore.Valid(text)) return false;
        try { current.Queue(text); return true; }
        catch (Exception error) { status.Text = error.Message; return false; }
    }

    private void ShowMain()
    {
        Show();
        WindowState = FormWindowState.Normal;
        Activate();
    }

    private void ShowChat()
    {
        if (viewerVisible && ChatIsEmbedded)
        {
            ShowMain();
            chatModule.Expanded = true;
            if (renderedGrid is null) viewerRail.ScrollControlIntoView(chatModule);
            else customWorkspace.ScrollControlIntoView(slots[WorkspaceBlock.Chat]);
            chat.FocusDraft();
        }
        else
        {
            if (chat.Parent != chatWindow) chatWindow.Controls.Add(chat);
            chatWindow.Show();
            chatWindow.Activate();
        }
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (!exiting && e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            Hide();
        }
        base.OnFormClosing(e);
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        connection?.Cancel();
        tray.Visible = false;
        tray.Dispose();
        StopFrameAnalysis();
        frameTimer.Dispose();
        chat.Dispose();
        chatWindow.Dispose();
        screen.Image?.Dispose();
        base.OnFormClosed(e);
    }
}

internal sealed class ChatPane : UserControl
{
    private readonly RichTextBox history = new() { Dock = DockStyle.Fill, ReadOnly = true, DetectUrls = false };
    private readonly TextBox draft = new() { Dock = DockStyle.Fill, PlaceholderText = "Сообщение" };
    private readonly Button send = new() { Text = "Отправить", AutoSize = true };
    private readonly Button suggest = new() { Text = "ИИ-черновик", AutoSize = true, Visible = false };
    private readonly Label aiStatus = new() { Dock = DockStyle.Bottom, AutoSize = true, Visible = false };
    private readonly CloudSettings cloud;
    private CancellationTokenSource? draftLifetime;
    private bool canSuggest;
    public event Func<string, bool>? Submit;

    public ChatPane(CloudSettings cloud)
    {
        this.cloud = cloud;
        Font = new Font("Segoe UI", 10);
        if (!SystemInformation.HighContrast) BackColor = Color.FromArgb(245, 247, 251);
        Padding = new Padding(10);
        var hints = new ToolTip();
        hints.SetToolTip(suggest, "Отправить текущий черновик выбранному ИИ-провайдеру");
        Disposed += (_, _) => hints.Dispose();
        var bar = new TableLayoutPanel { Dock = DockStyle.Bottom, Height = 38, ColumnCount = 3 };
        bar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        bar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bar.Controls.Add(draft, 0, 0);
        bar.Controls.Add(suggest, 1, 0);
        bar.Controls.Add(send, 2, 0);
        Controls.Add(history);
        Controls.Add(aiStatus);
        Controls.Add(bar);
        send.Click += (_, _) => { if (Submit?.Invoke(draft.Text) == true) draft.Clear(); };
        suggest.Click += async (_, _) => await Suggest();
        draft.TextChanged += (_, _) => RefreshSuggestion();
        draft.KeyDown += (_, e) =>
        {
            if (e.KeyCode != Keys.Enter) return;
            e.SuppressKeyPress = true;
            send.PerformClick();
        };
        CanSend(false);
    }

    public void UseDraft(string text)
    {
        if (draft.TextLength != 0) draft.AppendText(" ");
        draft.AppendText(text.Replace("\r", "").Replace("\n", " "));
    }

    public void FocusDraft() => draft.Focus();

    public void CanSend(bool allowed) => draft.Enabled = send.Enabled = allowed;

    public void CanSuggest(bool allowed)
    {
        canSuggest = allowed;
        if (!allowed)
        {
            draftLifetime?.Cancel();
            aiStatus.Visible = false;
        }
        RefreshSuggestion();
    }

    private void RefreshSuggestion()
    {
        suggest.Visible = canSuggest;
        suggest.Enabled = canSuggest && draftLifetime is null && !string.IsNullOrWhiteSpace(draft.Text);
    }

    private async Task Suggest()
    {
        if (!suggest.Enabled) return;
        if (cloud.Chat is not { } config)
        {
            cloud.Show(this);
            return;
        }
        using var lifetime = new CancellationTokenSource();
        draftLifetime = lifetime;
        RefreshSuggestion();
        aiStatus.Text = "Подготовка черновика…";
        aiStatus.Visible = true;
        try
        {
            string text = await CloudTools.Draft(config, cloud.Pattern, draft.Text, lifetime.Token);
            if (IsDisposed || lifetime.IsCancellationRequested || !Visible || !canSuggest) return;
            aiStatus.Visible = false;
            using var preview = new Form { Text = "Черновик ИИ", StartPosition = FormStartPosition.CenterParent, ClientSize = new Size(460, 300), Font = Font };
            var answer = new TextBox { Dock = DockStyle.Fill, Multiline = true, ScrollBars = ScrollBars.Vertical, Text = text };
            var use = new Button { Text = "Вставить в поле", Dock = DockStyle.Bottom, DialogResult = DialogResult.OK, Height = 38 };
            preview.Controls.Add(answer);
            preview.Controls.Add(use);
            if (preview.ShowDialog(this) == DialogResult.OK && !lifetime.IsCancellationRequested) draft.Text = answer.Text;
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { if (!IsDisposed && canSuggest) aiStatus.Text = error.Message; }
        finally
        {
            draftLifetime = null;
            if (!IsDisposed) RefreshSuggestion();
        }
    }

    public void UpdateHistory(ChatEntry[] entries)
    {
        history.Text = string.Join("\r\n\r\n", entries.Select(entry =>
            (entry.Outgoing ? (entry.Delivered ? "Вы · доставлено" : "Вы · в очереди") : "Mac") + "\r\n" + entry.Text));
        history.SelectionStart = history.TextLength;
        history.ScrollToCaret();
    }

}
