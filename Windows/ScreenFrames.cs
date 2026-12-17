using System.Buffers.Binary;
using System.Diagnostics;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

namespace MacBridge;

internal sealed record CaptureTarget(string Name, nint Window, Rectangle Display)
{
    public override string ToString() => Name;

    public static IReadOnlyList<CaptureTarget> List()
    {
        var items = Screen.AllScreens.Select((screen, index) =>
            new CaptureTarget($"Монитор {index + 1}", 0, screen.Bounds)).ToList();
        EnumWindows((window, _) =>
        {
            GetWindowThreadProcessId(window, out uint pid);
            if (pid == Environment.ProcessId || !IsWindowVisible(window) || IsIconic(window)) return true;
            var title = new StringBuilder(512);
            if (GetWindowText(window, title, title.Capacity) > 0)
                items.Add(new CaptureTarget(title.ToString(), window, Rectangle.Empty));
            return true;
        }, 0);
        return items;
    }

    public Bitmap Capture()
    {
        Rectangle bounds = Display;
        if (Window != 0)
        {
            if (!IsWindowVisible(Window) || IsIconic(Window) || !GetWindowRect(Window, out var rect))
                throw new IOException("Выбранное окно закрыто или свёрнуто.");
            bounds = Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
        }
        if (bounds.Width is < 1 or > 16384 || bounds.Height is < 1 or > 16384 ||
            (long)bounds.Width * bounds.Height > 48_000_000) throw new IOException("Размер источника не поддерживается.");
        var bitmap = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        try
        {
            using var graphics = Graphics.FromImage(bitmap);
            if (Window == 0) graphics.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size);
            else
            {
                nint dc = graphics.GetHdc();
                try
                {
                    if (!PrintWindow(Window, dc, 2)) throw new IOException("Windows не смогла получить изображение окна.");
                }
                finally { graphics.ReleaseHdc(dc); }
            }
            return bitmap;
        }
        catch { bitmap.Dispose(); throw; }
    }

    private delegate bool EnumWindow(nint window, nint context);
    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32")]
    private static extern bool EnumWindows(EnumWindow callback, nint context);
    [DllImport("user32")]
    private static extern bool IsWindowVisible(nint window);
    [DllImport("user32")]
    private static extern bool IsIconic(nint window);
    [DllImport("user32", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(nint window, StringBuilder text, int maximum);
    [DllImport("user32")]
    private static extern uint GetWindowThreadProcessId(nint window, out uint pid);
    [DllImport("user32")]
    private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32")]
    private static extern bool PrintWindow(nint window, nint dc, uint flags);
}

internal sealed record Raster(int Width, int Height, byte[] Pixels)
{
    public static Raster From(Bitmap image)
    {
        var bits = image.LockBits(new Rectangle(Point.Empty, image.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try
        {
            var buffer = new byte[image.Width * image.Height * 4];
            for (int row = 0; row < image.Height; row++)
                Marshal.Copy(bits.Scan0 + row * bits.Stride, buffer, row * image.Width * 4, image.Width * 4);
            return new Raster(image.Width, image.Height, buffer);
        }
        finally { image.UnlockBits(bits); }
    }

    public Rectangle Difference(Raster old)
    {
        if (old.Width != Width || old.Height != Height) return new Rectangle(0, 0, Width, Height);
        int left = Width, right = 0, top = Height, bottom = 0;
        for (int y = 0; y < Height; y++)
        {
            int row = y * Width * 4;
            if (Pixels.AsSpan(row, Width * 4).SequenceEqual(old.Pixels.AsSpan(row, Width * 4))) continue;
            top = Math.Min(top, y);
            bottom = y + 1;
            for (int x = 0; x < Width; x += 32)
            {
                int end = Math.Min(x + 32, Width);
                if (x >= left && end <= right) continue;
                int start = row + x * 4;
                if (Pixels.AsSpan(start, (end - x) * 4).SequenceEqual(old.Pixels.AsSpan(start, (end - x) * 4))) continue;
                left = Math.Min(left, x);
                right = Math.Max(right, end);
            }
        }
        return top < bottom && left < right ? Rectangle.FromLTRB(left, top, right, bottom) : Rectangle.Empty;
    }
}

internal static class Frames
{
    public const int Limit = 512 * 1024;
    public const int Dimension = 1920;
    private static readonly ImageCodecInfo Jpeg = ImageCodecInfo.GetImageEncoders().Single(codec => codec.FormatID == ImageFormat.Jpeg.Guid);

    public static (byte[] Data, Raster Raster)? Encode(Bitmap source, (Guid Id, Raster Raster)? previous, int budget)
    {
        foreach (int longest in new[] { Dimension, 1280, 960 })
        {
            double scale = Math.Min(1, (double)longest / Math.Max(source.Width, source.Height));
            using var frame = new Bitmap(Math.Max(1, (int)(source.Width * scale)),
                Math.Max(1, (int)(source.Height * scale)), PixelFormat.Format32bppRgb);
            using (var graphics = Graphics.FromImage(frame))
            {
                graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                graphics.DrawImage(source, new Rectangle(Point.Empty, frame.Size));
            }

            Raster raster = Raster.From(frame);
            Rectangle full = new(Point.Empty, frame.Size);
            Rectangle region = previous is { } baseFrame ? raster.Difference(baseFrame.Raster) : full;
            if (region.IsEmpty) return null;
            bool patch = region.Width * region.Height < full.Width * full.Height * 3 / 4;
            if (!patch) region = full;
            using var segment = frame.Clone(region, PixelFormat.Format32bppRgb);
            int headerSize = patch ? 49 : 13;
            byte[]? content = Compress(segment, budget - headerSize);
            if (content is null) continue;
            var output = new byte[headerSize + content.Length];
            output[0] = patch ? (byte)1 : (byte)0;
            int[] fields = [full.Width, full.Height, region.X, region.Y, region.Width, region.Height];
            for (int index = 0; index < fields.Length; index++)
                BinaryPrimitives.WriteUInt16BigEndian(output.AsSpan(1 + index * 2), (ushort)fields[index]);
            if (patch) Wire.Id(previous!.Value.Id).CopyTo(output, 13);
            content.CopyTo(output, headerSize);
            return (output, raster);
        }
        return null;
    }

    private static byte[]? Compress(Bitmap frame, int budget)
    {
        using var buffer = new MemoryStream();
        frame.Save(buffer, ImageFormat.Png);
        if (buffer.Length <= Math.Min(budget, 32 * 1024)) return buffer.ToArray();
        foreach (long quality in new long[] { 83, 70, 55, 38, 22, 14 })
        {
            buffer.SetLength(0);
            using var settings = new EncoderParameters(1);
            settings.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
            frame.Save(buffer, Jpeg, settings);
            if (buffer.Length <= budget) return buffer.ToArray();
        }
        return null;
    }

    public static Bitmap Decode(byte[] bytes, (Guid Id, Bitmap Bitmap)? previous)
    {
        if (bytes.Length is < 14 or > Limit || bytes[0] > 1) throw new InvalidDataException();
        var values = new int[6];
        for (int index = 0; index < values.Length; index++)
            values[index] = BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(1 + index * 2));
        int width = values[0], height = values[1];
        var area = new Rectangle(values[2], values[3], values[4], values[5]);
        var full = new Rectangle(0, 0, width, height);
        if (width is < 1 or > Dimension || height is < 1 or > Dimension ||
            area.Width < 1 || area.Height < 1 || !full.Contains(area)) throw new InvalidDataException();

        bool patch = bytes[0] == 1;
        if (patch)
        {
            if (bytes.Length <= 49 || previous is not { } baseFrame || Wire.ReadId(bytes.AsSpan(13, 36)) != baseFrame.Id ||
                baseFrame.Bitmap.Size != full.Size) throw new InvalidDataException();
        }
        else if (area != full) throw new InvalidDataException();

        int offset = patch ? 49 : 13;
        using var encoded = new MemoryStream(bytes, offset, bytes.Length - offset);
        using var segment = Image.FromStream(encoded, useEmbeddedColorManagement: false, validateImageData: true);
        if (segment.Size != area.Size) throw new InvalidDataException();
        if (!patch) return new Bitmap(segment);

        var result = new Bitmap(previous!.Value.Bitmap);
        using var graphics = Graphics.FromImage(result);
        graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
        graphics.DrawImageUnscaled(segment, area.Location);
        return result;
    }

    public static async Task<string> ReadText(Bitmap frame)
    {
        if (frame.Width is < 1 or > Dimension || frame.Height is < 1 or > Dimension)
            throw new InvalidDataException("Размер кадра превышает предел распознавания.");

        // Pass only a bounded PNG encoded from the local bitmap to the OCR process.
        const int maximumOcrInput = 16 * 1024 * 1024;
        using var png = new MemoryStream();
        frame.Save(png, ImageFormat.Png);
        if (png.Length > maximumOcrInput)
            throw new InvalidDataException("Кадр слишком велик для распознавания.");
        png.Position = 0;

        string root = AppContext.BaseDirectory;
        using var process = new Process
        {
            StartInfo = new ProcessStartInfo(Path.Combine(root, "ocr", "tesseract.exe"))
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
            }
        };
        foreach (string arg in new[] { "stdin", "stdout", "--tessdata-dir", Path.Combine(root, "tessdata"), "-l", "rus+eng" })
            process.StartInfo.ArgumentList.Add(arg);
        if (!process.Start()) throw new IOException("Не удалось запустить OCR.");
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        try
        {
            var output = process.StandardOutput.ReadToEndAsync(timeout.Token);
            var error = process.StandardError.ReadToEndAsync(timeout.Token);
            await png.CopyToAsync(process.StandardInput.BaseStream, timeout.Token);
            process.StandardInput.Close();
            await process.WaitForExitAsync(timeout.Token);
            if (process.ExitCode != 0)
                throw new IOException(string.IsNullOrWhiteSpace(await error) ? "Ошибка OCR." : (await error).Trim());
            return (await output).Trim();
        }
        finally { if (!process.HasExited) process.Kill(); }
    }
}
