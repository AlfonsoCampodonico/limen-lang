# mcp

Model Context Protocol servers: what your program can do, as tools that AI agents find
and call. The types of your functions describe the tools, and check what an agent sends.

```limen
use mcp
use shape

@derive(shape)
struct Find {
    customer: Str @tag("about=The customer's email"),
    limit: Option[Int],
}

fn server(db: Db, report: fn(Str)) -> mcp.Server {
    mcp.server("orders", "1.0.0", report, tools: [
        mcp.tool("find_orders", "Finds a customer's orders, newest first.", shape.of(), shape.of(),
            |_, q: Find| find(db, q)).reads(),
    ])
}
```

`example.lmn` is a whole program: one API of todos for people, over HTTP, and for agents.

Add it to your program, with Limen 0.9.31 or later:

```sh
limen add mcp
```

That lets it have `net`, for the connections it answers over HTTP, and `stdin` and `stdout`. The package needs
all three whichever you use, and gets only what you then hand it. `listen` does as well as `net` in its `caps`,
and then no later version can make connections of its own. It builds with Limen 0.9.29 too: copy this folder into your project, and
write `mcp = { path = "mcp", caps = ["listen", "stdin", "stdout"] }` under `[dependencies]` in `limen.toml`.

## An API you have already

Routes of the standard library's `api` become tools by naming them. Agents get only those you name, and each
needs a line on what it is for:

```limen
mcp.from_api(routes(db), app, [
    ("todos", "Lists the todos."),
    ("add", "Adds a todo and gives it back, with its number."),
])
```

`app` is the handler that serves your API. A call goes through it as a request, with the caller's
`Authorization` header, so your sign-in, limits and logs hold for agents too. A `get` is marked as one that only
reads, and a `delete` as one that destroys.

## Serving

**Over HTTP**, it is a route. The second line is for calls that report progress, and may be left out:

```limen
let all = api.routes(routes(db), report) + [http.on("/mcp", |r, _| s.handle(r))]
let web = { http.server(root.clock) with streams: |r| s.streams("/mcp", r) }
web.serve_until(listener, root.signals.stop_requested(), |r| http.route(r, all))
```

There are no sessions: any copy of the program can answer any request, so it runs behind a plain load balancer
with as many replicas as you like.

**Over standard input and output**, for a program that the agent starts itself: `s.serve_stdio(root.stdin,
root.stdout)`. Write logs to standard error, since standard output belongs to the protocol. Build the program, and
give the agent its command, which most take in a file of this form:

```json
{
  "mcpServers": {
    "orders": { "command": "/usr/local/bin/orders", "args": ["--grant", "net=db.internal:5432"] }
  }
}
```

## Tools

| | |
| --- | --- |
| `tool(name, about, takes, gives, \|c, a\| ...)` | takes a struct and gives any type with a shape: a `Str` as text, all else as JSON with its schema |
| `content_tool(name, about, takes, \|c, a\| ...)` | gives a list of `Text`, `Image`, `Audio`, `Link`, `Page` and `File` |
| `schema_tool(name, about, schema, \|c, json\| ...)` | takes what a JSON Schema from elsewhere describes, unchecked |
| `.reads()`, `.adds()`, `.destroys()`, `.repeats()` | hints: a client may ask the person before a tool that does more than read |
| `.needs(["orders:write"])` | only for callers with these scopes (below) |

`mcp.Nothing` is for a tool without arguments. `@tag("about=...")` on a field tells the model what it is.

**What goes wrong.** `Err("no order 7: find_orders lists them")` is told to the model, so say what it could do
instead. An `IoError` and a panic are not: the model learns of an internal error, and `report` gets the reason. An
argument that does not fit is refused before your function runs, with its place: `` `limit`: expected a whole number ``.

**A long call** says how far it is with `c.progress(3, total: 10, message: "third file")`. When the agent gives up,
over a stream or standard input and output, the call stops at its next wait.

## Asking the person

A tool can ask the person at the agent before it goes on:

```limen
let to: Address = c.ask("address", "Where should it go?", shape.of())?
if !c.confirm("sure", "Send {order.id} to {to.street}?")? {
    return Err("the person wants to keep it")
}
send(order, to)
```

The first `?` ends the call. The client asks, and calls again with the answer, and then `ask` gives it. So a
handler runs from the top each time: ask first, change things after. `c.can("elicitation")` says whether the client
can ask at all. Give the server a key, `{ s with key: Some(secret) }`, the same in every replica, so that nobody can
change what was answered on the way.

This makes a call wait for the person's yes; it does not prove one. The answer comes from the agent's program, so
a tool that must not run without permission needs `needs` and a guard as well.

## Resources and prompts

```limen
mcp.server("shop", "1.0.0", report, tools: tools(db), resources: [
    mcp.resource("shop://terms", "Terms", "What we promise.", "text/markdown", |_| Ok(embed("terms.md"))),
    mcp.resources("shop://orders/\{id}", "Order", "An order.", "text/plain", |_, at| order_text(db, at["id"])),
], prompts: [
    mcp.prompt("review", "Reviews an order.", shape.of(), |_, r: Review| Ok([mcp.user(mcp.Text("Review order {r.id}."))])),
], instructions: "Order numbers start with a letter.")
```

`file` and `files` are the same for bytes. A template's function gives `None` where there is nothing. A prompt's
fields are texts, and an enum among them is completed as the person types; `.completing("id", |typed| ...)` does it for
others.

## Who may call

Without a `guard`, anyone who can reach the server can call it, except web pages of other sites: those are refused
unless they are in `origins`. With one, a call needs an access token of your authorization server:

```limen
let s = { s with guard: Some(mcp.Guard {
    resource: "https://api.example.com/mcp",
    issuers: ["https://login.example.com"],
    scopes: ["orders:read", "orders:write"],
    check: |token| person_of(token),
}) }
let all = routes + s.sign_in_routes() + [http.on("/mcp", |r, _| s.handle(r))]
```

`check` says who a token is for, or why it is no good. It must refuse a token that was not made for `resource`. A client
without a token is told where to sign in, and `c.who` is the caller in every tool.

## Which version

It speaks 2026-07-28, and answers clients of 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05. Over HTTP those cannot be
asked anything, since that took a session. It does not have the protocol's logs, which are on their way out, news of
changed lists and resources (`subscriptions/listen`), or the extension for tasks.

## Tests

`s.handle(http.new_request("POST", "/mcp", headers, body))` answers without a network: `check.lmn` is full of it.
`test/integration/mcp/run.sh` runs the protocol's own conformance suite against the package, and the official clients
for TypeScript and Python.
