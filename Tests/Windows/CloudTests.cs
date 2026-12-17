using System.Net;
using System.Text.Json;

namespace MacBridge;

internal static class CloudTests
{
    public static async Task Run()
    {
        Require(CloudConfiguration.Create("http://example.invalid", "key", "model") is null, "Unencrypted API URL accepted");
        Require(CloudConfiguration.Create("https://example.invalid/#secret", "key", "model") is null, "Fragment accepted in API URL");
        Require(CloudConfiguration.Create("https://example.invalid/v1", "key\r\nheader", "model") is null, "Invalid secret accepted");
        var config = CloudConfiguration.Create("https://example.invalid/v1", "test-only", "model")!;
        using var handler = new Fixture();
        using var client = new HttpClient(handler);
        Require(await CloudTools.Draft(config, "pattern", "prompt", default, client) == "draft", "Draft text was lost");
        Require(await CloudTools.FrameDraft(config, "pattern", [255, 216, 255, 217], default, client) == "frame draft",
            "Frame draft was lost");
        foreach (byte[]? sketch in new byte[]?[] { null, [255, 216, 255, 217] })
        {
            var proposal = await CloudTools.LayoutDraft(config, "Чат сверху", sketch, default, client);
            Require(WorkspaceGrid.ParseProposal(proposal).Tiles[0].Block == WorkspaceBlock.Chat, "Incorrect layout result");
        }
        var gate = new FrameScanGate();
        long interval = System.Diagnostics.Stopwatch.Frequency * 5;
        Require(gate.Claim(1, 0) && !gate.Claim(2, interval - 1) && !gate.Claim(1, interval) && gate.Claim(2, interval),
            "Frame throttle or deduplication failed");
        var transcript = await CloudTools.Transcribe(config, true, "synthetic WAV"u8.ToArray(), default, client);
        Require(transcript.Segments is [{ Speaker: "A", Text: "Привет" }, { Speaker: "B", Text: "Ответ" }],
            "Speaker labels were lost");
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        try
        {
            await CloudTools.Draft(config, "pattern", "prompt", cancelled.Token, client);
            throw new Exception("Cancelled draft succeeded");
        }
        catch (OperationCanceledException) { }
        byte[] encoded = CaptionWire.Encode(string.Concat(Enumerable.Repeat("👋", 301)));
        Require(encoded.Length == CaptionWire.Limit && CaptionWire.Decode(encoded) is not null, "Caption was cut inside a Unicode scalar");
    }

    private static void Require(bool condition, string reason)
    {
        if (!condition) throw new InvalidOperationException(reason);
    }

    private sealed class Fixture : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellation)
        {
            cancellation.ThrowIfCancellationRequested();
            Require(request.Headers.Authorization?.Parameter == "test-only", "Missing test authorization");
            Require(request.Method == HttpMethod.Post && request.RequestUri?.Host == "example.invalid", "Unexpected request destination");
            string body = await request.Content!.ReadAsStringAsync(cancellation);
            string json;
            if (request.RequestUri!.AbsolutePath == "/v1/chat/completions")
            {
                using var parsed = JsonDocument.Parse(body);
                var messages = parsed.RootElement.GetProperty("messages");
                Require(messages.GetArrayLength() == 2, "Draft sent unexpected context");
                var content = messages[1].GetProperty("content");
                if (messages[0].GetProperty("content").GetString() == WorkspaceGrid.Instructions)
                {
                    string? brief = content.ValueKind == JsonValueKind.Array ? content[0].GetProperty("text").GetString() : content.GetString();
                    Require(brief == "Чат сверху", "Incorrect layout brief");
                    if (content.ValueKind == JsonValueKind.Array)
                        Require(content[1].GetProperty("image_url").GetProperty("url").GetString() == "data:image/jpeg;base64,/9j/2Q==",
                            "Incorrect sketch in layout request");
                    const string layout = """{"columns":6,"rows":6,"scale":110,"tiles":[{"block":"chat","column":0,"row":0,"width":2,"height":2}]}""";
                    json = JsonSerializer.Serialize(new { choices = new[] { new { message = new { content = layout } } } });
                }
                else if (content.ValueKind == JsonValueKind.Array)
                {
                    var image = content[1].GetProperty("image_url").GetProperty("url").GetString();
                    Require(content.GetArrayLength() == 2 && image == "data:image/jpeg;base64,/9j/2Q==", "Incorrect inline JPEG");
                    json = """{"choices":[{"message":{"content":"frame draft"}}]}""";
                }
                else
                {
                    Require(messages[0].GetProperty("content").GetString() == "pattern" && content.GetString() == "prompt", "Wrong text context");
                    json = """{"choices":[{"message":{"content":"draft"}}]}""";
                }
            }
            else
            {
                Require(request.RequestUri.AbsolutePath == "/v1/audio/transcriptions" &&
                    body.Contains("diarized_json") && body.Contains("chunking_strategy") && body.Contains("synthetic WAV"),
                    "Incorrect audio request");
                json = """{"segments":[{"speaker":"A","text":"Привет"},{"speaker":"B","text":"Ответ"}]}""";
            }
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(json, System.Text.Encoding.UTF8, "application/json") };
        }
    }
}
