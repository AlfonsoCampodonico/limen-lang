# live

Live pages: your program draws them, and changes them while people look at them, over a WebSocket. A
search that answers as you type, a list that everyone sees grow, a form that says what is wrong before it is sent,
with no JavaScript to write.

```limen
use html
use live
use shape

@derive(shape)
enum Msg {
    More,
    Less,
}

fn counter() -> live.Page {
    live.page("/counter", shape.of(),
        start: |_, _| Ok(0),
        step: |mut n: Int, m: Msg, _| match m {
            More => { n = n + 1 },
            Less => { n = n - 1 },
        },
        view: |n, on| html"<button{on.click(Less)}>-</button> {n} <button{on.click(More)}>+</button>",
    )
}
```

`example.lmn` is a whole program: a shopping list that everyone who has it open sees change.

Add it to your program, with Limen 0.9.33 or later:

```sh
limen add live
```

It needs `clock`, `rand`, and `listen` or `net`, for the connections it answers. It builds with Limen 0.9.31 too: copy this
folder into your project, and write `live = { path = "live", caps = ["clock", "listen", "rand"] }` under
`[dependencies]` in `limen.toml`.

## Serving pages

```limen
let site = live.site(root.clock, [counter()])
let stop = root.signals.stop_requested()
let server = site.server(http.server(root.clock), stop)
server.serve_until(listener, stop, |r| site.answer(r) ?? http.route(r, routes))?
```

`site.answer` gives the pages and the script they use, and `None` for every other address. `site.server` takes the
WebSockets, and lets a connection last as long as somebody looks at the page.

## A page

A page is a state and three functions.

- **`start`** makes the state when somebody opens the page. `visit.request` is the request with its cookies, and
  `visit.get("id")` a part of the address that the pattern names (`/orders/:id`) or a field after the `?`. In place of a state it may
  give an answer: `Err(http.redirect("/login"))`.
- **`step`** changes the state for a message. The compiler sees to it that it handles each.
- **`view`** says what the page looks like, in HTML. After each step it is drawn again, and only what changed is sent.

A fourth, `frame`, is the document around it, from its title and body: `frame: Some(layout)`.

`start` runs twice: for the plain HTML that the first request is answered with, and again when the browser's WebSocket is there.
`tab.live` is false the first time.

| In `view` | sends its message |
| --- | --- |
| `on.click(m, ask: "Sure?")` | when the element is clicked; with `ask`, if the person says yes |
| `on.submit(m)` | in place of the form |
| `on.change(m, wait: 300ms)` | as a form or a field is changed, once the typing rests for that long |
| `on.key(m, ["Enter", "Escape"])` | when one of the keys is pressed |
| `on.link(to)` | on an `<a>` to another address of the same page: goes there without loading it |

| In `start` and `step` | |
| --- | --- |
| `tab.form`, `tab.key` | the fields and the key that came with the message: `tab.form.get("title")` |
| `tab.send(m)` | hands the page a message, from any task, without waiting |
| `tab.run(\|\| ...)` | a task of the page's own, which ends with it: `tab.run(\|\| tab.send(Found(search(words))))` |
| `tab.every(1s, m)` | a message again and again |
| `tab.title(text)`, `tab.address(to)` | what the tab is called, and the address it shows |
| `tab.on_move(\|visit\| m)` | a message when the address changes, by `on.link` or by going back |
| `tab.go_to(address)` | goes to another page |
| `tab.clear(id)`, `tab.focus(id)` | empties a form, puts the cursor in a field |
| `tab.event(name, detail)` | the event `live:name` on the browser's `window`, for a script of your own |
| `tab.at_end(\|\| ...)` | once the page is closed, however that happens |

**A message can come from anyone.** A browser can send any message your type allows, also one that the page shows no button
for. Ask in `step` whether this visitor may do it, as you would for a form. Nobody asks for the cookie again
while a page is open either: when somebody signs out, tell their pages (below) to `tab.go_to("/login")`.

## Telling pages

```limen
let news: live.Hub[Str] = live.hub()
news.listen(tab, "room-7", |text| Said(text))     // in `start`, before reading what the page shows
news.tell("room-7", "hello")                      // anywhere in the program
```

`tell` waits for nobody. A page that is a thousand messages behind is closed, and starts anew when its browser
comes back.

A hub reaches the pages of one copy of the program. With several, tell through a database they all listen to. With Postgres, call
`db.notify("news", "...")` where something changes, and run this beside each server:

```limen
fn relay(net: Net, rand: Rand, clock: Clock, address: Str, news: live.Hub[Str]) {
    while true {
        if let Ok(l) = postgres.listen(net, rand, address, ["news"]) {
            // something may have changed while nobody listened here
            let _ = news.tell("items", "")
            while let Ok(n) = l.next() {
                let _ = news.tell("items", n.payload)
            }
        }
        clock.sleep(1s)
    }
}
```

## What stays, and what the server decides

The browser changes only what the server changed. What was typed stays, with the cursor where it was, and so do an
opened `<details>` and a class that a script added. A field gets a new `value` when the view gives it another one, but never while the
server has yet to read what was typed since.

- Give the items of a list an `id` (or a `live-key`), so that each keeps its element when others come and go.
- `live-keep` on an element leaves what is in it to a script of your own, such as a chart.
- An element has the attribute `live-busy` from when it sent a message until the server has read it, and the page
  `live-offline` while there is no connection: `[live-busy] { opacity: .5 }`.

When the connection is lost, or the program stops for a deploy, the browser comes back by itself and the page starts
anew. Forms with `on.change` are then told again as they were filled in. The rest of the state is gone, so what should outlive
that belongs in the database or in the address. A click made while there is no connection does nothing, and one that was under way
may or may not have been done.

## Tests

`step` is an ordinary function, and `live.test_tab(clock, form: [("text", "milk")])` a tab to give it.

## Limits

- No file uploads: use an ordinary form, `<form method="post" enctype="multipart/form-data">`.
- A link to another live page loads it, as any link does.
- A page needs its script: without JavaScript it is what it was when it was first drawn.
- Each open page holds its state and its last HTML in the server's memory: 5,000 open pages of 10 KB took 275 MB, and
  telling all of them of a change took 0.6 seconds, with 135 bytes sent to each (on 4 cores, which the 5,000 clients shared).

`check.lmn` and `patch.lmn` hold the tests; `check_browser.js` tests the script in Chromium.
