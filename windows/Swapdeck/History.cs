namespace Swapdeck;

public sealed record DayUsage(long Input, long Cached, long Output, double Cost, long Written = 0)
{
    public static DayUsage operator +(DayUsage a, DayUsage b) => new(a.Input + b.Input, a.Cached + b.Cached, a.Output + b.Output, a.Cost + b.Cost, a.Written + b.Written);
}
public sealed class History
{
    public Dictionary<(string Client, DateOnly Date, string Model), DayUsage> Rows { get; } = [];
    public Dictionary<string, Dictionary<DateOnly, double>> Accounts { get; } = [];
    static readonly JsonObject prices = Files.Object(Path.Combine(AppContext.BaseDirectory, "prices.json"));
    static long N(JsonNode? obj, string key) => (long?)obj?[key] ?? 0;
    // 每个文件读出来的用量按路径记着：长度和修改时间都没变的，下次刷新直接用，不再重读。
    // Claude 的每条带消息 ID，汇总时跨文件去重（续接的会话会把旧消息抄一遍）；Codex 的按日期和模型先合好。
    sealed record Entry(string? Id, DateOnly Day, string Model, DayUsage Usage);
    sealed record Summary(long Length, DateTime Written, List<Entry> Entries);
    static readonly Dictionary<string, Summary> cache = [];
    static readonly object cacheLock = new();
    public static History Scan(Paths paths)
    {
        lock (cacheLock)
        {
            var history = new History(); var seen = new HashSet<string>(); var owners = ThreadOwners.Read(paths.Codex); var used = new HashSet<string>();
            foreach (var (client, root) in new[] { ("Claude", Path.Combine(paths.Home, ".claude", "projects")), ("Codex", Path.Combine(paths.Codex, "sessions")), ("Codex", Path.Combine(paths.Codex, "archived_sessions")) })
            {
                foreach (var file in Activity.Logs(root, DateTime.MinValue))
                {
                    if (client == "Codex" && !seen.Add(Path.GetFileName(file))) continue;
                    if (Summarize(client, file) is not { } summary) continue;
                    used.Add(file);
                    string? owner = client == "Codex" && owners.TryGetValue(Path.GetFileName(file), out var o) ? o : null;
                    foreach (var e in summary.Entries)
                    {
                        if (e.Id != null && !seen.Add(e.Id)) continue;
                        var k = (client, e.Day, e.Model);
                        history.Rows[k] = history.Rows.GetValueOrDefault(k, new(0, 0, 0, 0)) + e.Usage;
                        if (owner != null) {
                            if (!history.Accounts.TryGetValue(owner, out var days)) history.Accounts[owner] = days = [];
                            days[e.Day] = days.GetValueOrDefault(e.Day) + e.Usage.Cost;
                        }
                    }
                }
            }
            foreach (var gone in cache.Keys.Where(path => !used.Contains(path)).ToList()) cache.Remove(gone);
            return history;
        }
    }
    static Summary? Summarize(string client, string file)
    {
        try
        {
            var stat = new FileInfo(file);
            if (cache.TryGetValue(file, out var known) && known.Length == stat.Length && known.Written == stat.LastWriteTimeUtc) return known;
            var entries = new List<Entry>(); var ids = new HashSet<string>(); var merged = new Dictionary<(DateOnly, string), DayUsage>();
            string model = "gpt-5", tier = ""; long previous = -1; bool replay = false;
            using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(stream);
            while (reader.ReadLine() is { } line)
            {
                if (!line.Contains("\"usage\"") && !line.Contains("token_count") && !line.Contains("turn_context") && !line.Contains("session_meta") && !line.Contains("task_started") && !line.Contains("thread_settings_applied")) continue;
                JsonNode? obj; try { obj = JsonNode.Parse(line); } catch (JsonException) { continue; }
                if (!DateTimeOffset.TryParse(obj?["timestamp"]?.ToString(), out var time)) continue;
                long input, cached, output, write = 0; string? id = null;
                if (client == "Claude")
                {
                    var msg = obj?["message"]; var u = msg?["usage"]; if (u == null || obj?["type"]?.ToString() != "assistant") continue;
                    if (msg?["id"] is { } mid && !ids.Add(id = mid.ToString())) continue;
                    model = msg?["model"]?.ToString() ?? "未知"; input = N(u, "input_tokens"); cached = N(u, "cache_read_input_tokens"); output = N(u, "output_tokens"); write = N(u, "cache_creation_input_tokens");
                }
                else
                {
                    var p = obj?["payload"]; var type = obj?["type"]?.ToString();
                    if (type == "session_meta") { replay = p?["forked_from_id"] != null || p?["parent_thread_id"] != null; continue; }
                    if (type == "turn_context") { model = p?["model"]?.ToString() ?? model; continue; }
                    if (p?["type"]?.ToString() == "thread_settings_applied") { tier = p["thread_settings"]?["service_tier"]?.ToString() ?? ""; continue; }
                    if (p?["type"]?.ToString() == "task_started") { replay = false; continue; }
                    if (p?["type"]?.ToString() != "token_count") continue;
                    var info = p["info"]; var u = info?["last_token_usage"]; if (u == null) continue;
                    long total = N(info?["total_token_usage"], "total_tokens"); if (total != 0 && total == previous) continue; previous = total;
                    if (replay) continue;
                    input = N(u, "input_tokens"); cached = Math.Min(input, N(u, "cached_input_tokens")); input -= cached; output = N(u, "output_tokens");
                }
                var day = DateOnly.FromDateTime(time.LocalDateTime);
                var row = prices[model]; double Rate(string key)
                {
                    var size = input + cached > 272000 && row?[key + "_above_272k_tokens"] != null ? "_above_272k_tokens" : "";
                    var suffix = tier == "ultrafast" ? "_ultrafast" : tier is "fast" or "priority" ? "_priority" : "";
                    var standard = (double?)row?[key + size] ?? 0;
                    return (double?)row?[key + size + suffix] ?? standard * (suffix == "" ? 1 : 2);
                }
                double cost = model == "codex-auto-review" && time >= new DateTimeOffset(2026, 10, 6, 0, 0, 0, TimeSpan.Zero) ? 0 :
                    input * Rate("input_cost_per_token") + cached * Rate("cache_read_input_token_cost") + output * Rate("output_cost_per_token") + write * Rate("cache_creation_input_token_cost");
                var usage = new DayUsage(input, cached, output, cost, write);
                if (id != null) entries.Add(new(id, day, model, usage));
                else merged[(day, model)] = merged.GetValueOrDefault((day, model), new(0, 0, 0, 0)) + usage;
            }
            entries.AddRange(merged.Select(m => new Entry(null, m.Key.Item1, m.Key.Item2, m.Value)));
            return cache[file] = new(stat.Length, stat.LastWriteTimeUtc, entries);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return cache.GetValueOrDefault(file); }
    }
}

