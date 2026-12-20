namespace Swapdeck;

public sealed class Spend
{
    public decimal? Balance { get; set; }
    public Dictionary<DateOnly, decimal> Daily { get; set; } = [];
    public void Observe(decimal balance, DateOnly day)
    {
        decimal spend = Daily.GetValueOrDefault(day);
        if (Balance is decimal previous) spend = Math.Max(0, spend + previous - balance);
        Daily[day] = spend; Balance = balance;
    }
}
public sealed class SpendBook
{
    string FileName { get; }
    public Dictionary<Guid, Spend> Cards { get; }
    public SpendBook(Paths paths)
    {
        FileName = Path.Combine(paths.Data, "spend.json");
        Cards = Files.Load(FileName, bytes => JsonSerializer.Deserialize<Dictionary<Guid, Spend>>(bytes), () => [], "余额记录 spend.json");
    }
    public void Record(Profile profile, Reading reading)
    {
        if (!Cards.TryGetValue(profile.Id, out var spend)) Cards.Add(profile.Id, spend = new());
        if (reading.Balance is decimal balance) spend.Observe(balance, DateOnly.FromDateTime(DateTime.Today));
        if (reading.Daily != null) foreach (var (date, cost) in reading.Daily) spend.Daily[date] = cost;
        Files.Write(FileName, Files.Json(Cards));
    }
}
