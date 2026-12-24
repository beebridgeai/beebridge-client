using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using BeeBridge.Platform;
using Xunit;

namespace BeeBridge.Tests;

public sealed class WorkBuddyTests
{
    private const string Key = "sk-synthetic-fixture-workbuddy-test";

    [Fact]
    public void OnlyReplacesOwnedItemAndKeepsOtherBytes()
    {
        const string source = """{"other":{"models":[1]},"models":[ {"id":"用户","value":2.7000e+30} ], "x":1}""";
        byte[] baseline = Encoding.UTF8.GetBytes(source);
        var original = new WorkBuddyModels(baseline);
        Assert.Throws<RouteConflictException>(() => original.Apply([], [new("用户")], Key));
        var first = new WorkBuddyModels(original.Apply([], [new("chat")], Key));
        Assert.Equal(new WorkBuddyModel("chat"), Assert.Single(first.AddedTo(baseline)));
        Assert.Throws<RouteConflictException>(() => first.Apply([new("chat")], [new("用户", true)], Key));
        byte[] updated = first.Apply([new("chat")], [new("other", true)], Key + "2");
        var applied = new WorkBuddyModels(updated);
        Assert.Equal(new WorkBuddyModel("other", true), Assert.Single(applied.AddedTo(baseline)));
        using var result = JsonDocument.Parse(updated);
        var models = result.RootElement.GetProperty("models");
        Assert.Equal(2, models.GetArrayLength());
        Assert.Equal(WorkBuddyService.Endpoint, models[1].GetProperty("url").GetString());
        Assert.Equal("Custom", models[1].GetProperty("vendor").GetString());
        Assert.Equal(Key + "2", models[1].GetProperty("apiKey").GetString());
        Assert.True(models[1].GetProperty("supportsToolCall").GetBoolean());
        string saved = Encoding.UTF8.GetString(updated);
        var current = new WorkBuddyModels(Encoding.UTF8.GetBytes(saved.Replace("\"x\":1", "\"x\":2")));
        Assert.Equal(source.Replace("\"x\":1", "\"x\":2"), Encoding.UTF8.GetString(current.RemoveMatching(applied, applied.AddedTo(baseline))));
        var changed = new WorkBuddyModels(Encoding.UTF8.GetBytes(saved.Replace(Key, Key + "-changed")));
        Assert.Throws<RouteConflictException>(() => changed.RemoveMatching(applied, applied.AddedTo(baseline)));
    }

    [Fact]
    public void KeepsTopLevelArrayWhenAddingASecondModel()
    {
        byte[] source = """ [ {"id":"user","nested":[0,1]} ] """u8.ToArray();
        byte[] applied = new WorkBuddyModels(source).Apply([], [new("chat")], Key);
        using var result = JsonDocument.Parse(applied);
        Assert.Equal(2, result.RootElement.GetArrayLength());
        var current = new WorkBuddyModels(applied);
        Assert.Equal(source, current.RemoveMatching(current, current.AddedTo(source)));
    }

    [Fact]
    public void BatchAcceptsBuild24EntryAndKeepsChangesToOtherModels()
    {
        byte[] baseline = """{"models":[{"id":"own","size":1.250e-7}]}"""u8.ToArray();
        byte[] old = Encoding.UTF8.GetBytes($$"""{"models":[{"id":"own","size":1.250e-7},{"id":"legacy","name":"蜂桥 · legacy","url":"{{WorkBuddyService.Endpoint}}","apiKey":"{{Key}}"}]}""");
        var previous = new WorkBuddyModels(old);
        var managed = previous.AddedTo(baseline);
        Assert.Equal("legacy", Assert.Single(managed).Id);
        Assert.Throws<RouteConflictException>(() => previous.Apply(managed, [new("a"), new("own")], Key));
        Assert.Throws<RouteConflictException>(() => previous.Apply(managed, [new("a"), new("a")], Key));
        Assert.Throws<RouteConflictException>(() => previous.Apply(managed, [], Key));
        WorkBuddyModel[] choices = [new("legacy"), new("chat", true), new("last")];
        var saved = previous.Apply(managed, choices, Key + "2");
        var applied = new WorkBuddyModels(saved);
        Assert.Equal(choices, applied.AddedTo(baseline));
        using var data = JsonDocument.Parse(saved);
        foreach (var entry in data.RootElement.GetProperty("models").EnumerateArray().Skip(1))
        {
            Assert.Equal("蜂桥", entry.GetProperty("name").GetString());
            Assert.Equal(Key + "2", entry.GetProperty("apiKey").GetString());
        }
        var current = new WorkBuddyModels(Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(saved).Replace("1.250e-7", "4.000")));
        var restored = current.RemoveMatching(applied, choices);
        Assert.Equal(Encoding.UTF8.GetString(baseline).Replace("1.250e-7", "4.000"), Encoding.UTF8.GetString(restored));
        var changed = new WorkBuddyModels(applied.Apply(choices, [new("legacy"), new("chat"), new("last")], Key + "2"));
        Assert.Throws<RouteConflictException>(() => changed.RemoveMatching(applied, choices));
    }

    [Theory]
    [InlineData("""{"models":{} }""")]
    [InlineData("""{"models":[],"models":[]}""")]
    [InlineData("""{"models":[{"id":"a"},{"id":"a"}]}""")]
    [InlineData("""{"models":[{"id":"a","id":"b"}]}""")]
    [InlineData("""{"models":[{}]}""")]
    public void RejectsAmbiguousModelFile(string source) =>
        Assert.ThrowsAny<JsonException>(() => new WorkBuddyModels(Encoding.UTF8.GetBytes(source)));

    [Fact]
    public void RejectsUnverifiedExeAndUnknownDesktopVersions()
    {
        var root = StorageTestDirectory.Create("BeeBridge-WorkBuddy-");
        try
        {
            var path = Path.Combine(root, "WorkBuddy.exe");
            File.WriteAllBytes(path, "synthetic"u8.ToArray());
            Assert.Throws<InvalidDataException>(() => DesktopApplications.ValidateInstaller(
                DesktopTool.WorkBuddy, path, Architecture.X64, _ => true));
            Assert.False(WorkBuddyService.SupportsDirectEdit(new(true, "WorkBuddy", "9.0", "win32", Architecture.X64)));
        }
        finally { Directory.Delete(root, true); }
    }

    [WindowsFact]
    public void JournalSurvivesRestartAndGuardsStaleRestore()
    {
        StorageTestDirectory.WithUserAsFileOwner(() =>
        {
            var root = StorageTestDirectory.Create("BeeBridge-WorkBuddy-");
            try
            {
                var file = Path.Combine(root, ".workbuddy", "models.json");
                WorkBuddyService Service() => new(new RouteTransaction(Path.Combine(root, "Routes")), root);
                var service = Service();
                Assert.Empty(service.Inspect().Managed);
                service.Preview([new("chat")], out _)(Key);
                Assert.Equal("chat", Assert.Single(Service().Inspect().Managed).Id);
                service.Preview([new("second", true), new("third")], out var removed)(Key + "2");
                Assert.Equal(["chat"], removed);
                Assert.Equal([new WorkBuddyModel("second", true), new WorkBuddyModel("third")], Service().Inspect().Managed);
                var stale = service.PreviewRestore();
                File.AppendAllText(file, "\n");
                Assert.Throws<RouteConflictException>(() => stale());
                Service().PreviewRestore()();
                Assert.Empty(service.Inspect().Managed);
                Assert.Equal("{\"models\":[]}\n", File.ReadAllText(file));
            }
            finally { Directory.Delete(root, true); }
        });
    }
}
