using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Path = Microsoft.UI.Xaml.Shapes.Path;

namespace BeeBridge.App;

internal static class UsageHatch
{
    // Keep the pattern independent of the rounded background when WinUI redraws a resized card.
    internal static Canvas Create(Style stroke)
    {
        var canvas = new Canvas { IsHitTestVisible = false };
        var path = new Path { Style = stroke, StrokeThickness = 1 };
        canvas.Children.Add(path);
        canvas.SizeChanged += (_, args) =>
        {
            var size = args.NewSize;
            var lines = new GeometryGroup();
            for (double offset = 4; offset < size.Width + size.Height; offset += 6)
            {
                lines.Children.Add(new LineGeometry
                {
                    StartPoint = new Point(Math.Max(0, offset - size.Height), Math.Min(offset, size.Height)),
                    EndPoint = new Point(Math.Min(offset, size.Width), Math.Max(0, offset - size.Width))
                });
            }
            path.Data = lines;
        };
        return canvas;
    }
}
