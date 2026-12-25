// Build JSON documents of 2,000 and 2,001 records, then parse it and write it back
// out 100 times. Prints the document's length and a checksum of the scores.
using System.Text;
using System.Text.Json;

static byte[] Document(int n)
{
    var parts = new List<string>();
    for (int i = 0; i < n; i++)
    {
        string tags = $"[\"t{i % 7}\", \"t{i % 11}\", \"t{i % 13}\"]";
        string active = i % 3 == 0 ? "true" : "false";
        parts.Add($"{{\"id\": {i}, \"name\": \"user-{i}\", \"active\": {active}, \"score\": {i * 7 % 1000}.5, \"tags\": {tags}, \"address\": {{\"city\": \"c{i % 50}\", \"zip\": \"{10000 + i}\"}}}}");
    }
    return Encoding.UTF8.GetBytes("[" + string.Join(", ", parts) + "]");
}

byte[][] docs = [Document(2000), Document(2001)];
double total = 0;
int size = 0;
for (int round = 0; round < 100; round++)
{
    using var v = JsonDocument.Parse(docs[round % 2]);
    foreach (var rec in v.RootElement.EnumerateArray()) total += rec.GetProperty("score").GetDouble();
    size = JsonSerializer.SerializeToUtf8Bytes(v).Length;
}
Console.WriteLine($"{size} {total:F1}");
