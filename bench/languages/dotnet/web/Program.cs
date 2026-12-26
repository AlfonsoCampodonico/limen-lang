// An HTTP/1.1 server for load tests: GET / answers a short text, GET /json a small
// JSON object. A minimal API on Kestrel, listening on its first argument.
var builder = WebApplication.CreateBuilder();
builder.Logging.SetMinimumLevel(LogLevel.Warning);
var app = builder.Build();
app.MapGet("/", () => "hello, world\n");
app.MapGet("/json", () => new Payload("hello, world", 42, ["a", "b"]));
app.Run("http://" + (args.Length > 0 ? args[0] : "127.0.0.1:8080"));

record Payload(string Message, int Id, string[] Tags);
