using System.Text.Json;

namespace MacBridge;

internal sealed class CloudSettings
{
    private static readonly string Pathname = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MacBridge", "cloud.json");
    private sealed record Preferences(string Endpoint, string Model, string Pattern, string SpeechModel, bool Speakers);
    private Preferences options = new("https://api.openai.com/v1", "gpt-4.1-mini",
        "Объясняй ход решения, задавай уточняющие вопросы и предлагай подсказки.", "", false);
    private string key = "";
    public string Endpoint => options.Endpoint;
    public string Pattern => options.Pattern;
    public bool Speakers => options.Speakers;

    public CloudSettings()
    {
        try
        {
            if (File.Exists(Pathname)) options = JsonSerializer.Deserialize<Preferences>(File.ReadAllText(Pathname)) ?? options;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { }
    }

    public CloudConfiguration? Chat => CloudConfiguration.Create(options.Endpoint, key, options.Model);
    public CloudConfiguration? Speech => CloudConfiguration.Create(options.Endpoint, key,
        string.IsNullOrWhiteSpace(options.SpeechModel)
            ? (options.Speakers ? "gpt-4o-transcribe-diarize" : "gpt-4o-transcribe") : options.SpeechModel.Trim());

    public void Show(IWin32Window parent)
    {
        using var dialog = new Form
        {
            Text = "Power Bridge · ИИ и речь", ClientSize = new Size(540, 415), MinimumSize = new Size(480, 430),
            StartPosition = FormStartPosition.CenterParent, MinimizeBox = false, MaximizeBox = false,
            Font = new Font("Segoe UI", 10)
        };
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, Padding = new Padding(14) };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 40));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 60));
        var endpoint = Field("Адрес API (HTTPS)", options.Endpoint);
        var secret = Field("Ключ API", key);
        secret.UseSystemPasswordChar = true;
        var model = Field("Модель для текста и кадров", options.Model);
        var pattern = Field("Шаблон ответа", options.Pattern);
        pattern.Multiline = true;
        pattern.Height = 74;
        var speech = Field("Модель речи", options.SpeechModel);
        speech.PlaceholderText = "Автовыбор";
        var speakers = new CheckBox { Text = "Пометки говорящих", AutoSize = true, Checked = options.Speakers };
        Span(speakers);
        Span(new Label { Text = "Ключ хранится до закрытия приложения. Для Full Auto выберите модель с поддержкой изображений.", AutoSize = true, MaximumSize = new Size(480, 0), Padding = new Padding(0, 5, 0, 8) });
        var save = new Button { Text = "Сохранить", DialogResult = DialogResult.OK, AutoSize = true };
        Span(save);
        dialog.AcceptButton = save;
        dialog.Controls.Add(layout);
        if (dialog.ShowDialog(parent) != DialogResult.OK) return;
        options = new(endpoint.Text.Trim(), model.Text.Trim(), pattern.Text, speech.Text.Trim(), speakers.Checked);
        key = secret.Text.Trim();
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(Pathname)!);
            File.WriteAllText(Pathname + ".tmp", JsonSerializer.Serialize(options));
            File.Move(Pathname + ".tmp", Pathname, overwrite: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            MessageBox.Show(parent, "Настройки действуют до закрытия приложения. Не удалось сохранить их на диск.", "Power Bridge");
        }

        TextBox Field(string name, string value)
        {
            var text = new TextBox { Text = value, Dock = DockStyle.Fill };
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            layout.Controls.Add(new Label { Text = name, AutoSize = true, Anchor = AnchorStyles.Left });
            layout.Controls.Add(text);
            return text;
        }

        void Span(Control control)
        {
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            layout.Controls.Add(control);
            layout.SetColumnSpan(control, 2);
        }
    }
}
