# workflow

Durable workflows: code of named steps that goes on where it stopped after a crash or a deploy. What each
step gave is kept in the program's own Postgres or SQLite. There is no other server to run.

```limen
use postgres
use shape
use workflow
use workflow/pg

// What the program lends to steps: its network, its clock, its clients.
struct App {
    cards: Cards,
    mail: Mail,
}

@derive(shape)
struct Ship {
    order: Int,
    cents: Int,
}

fn run(self: Ship, w: workflow.Run[App, postgres.Db]) -> Result[Str, dyn Error] {
    let charge = w.step("charge", shape.str(), |app, t| app.cards.charge(t.key, self.cents))?
    w.commit("take stock", shape.int(), |db| db.exec(postgres"UPDATE stock SET n = n - 1"))?
    w.sleep("three days", 72h.to(ms))?
    w.step("thank", shape.bool(), |app, _| app.mail.thank(self.order))?
    Ok(charge)
}
```

`example.lmn` is a whole program, on SQLite. Kill it at any moment and run it again.

Add it to your program, with Limen 0.9.31 or later:

```sh
limen add workflow
```

That lets it have what it needs, `clock` and `net`. It builds with Limen 0.9.26 too: copy this folder into your
project, and write `workflow = { path = "workflow", caps = ["clock", "net"] }` under `[dependencies]` in
`limen.toml`.

## Starting and working

```limen
let store = pg.store(pool)                      // lite.store(db, clock) for SQLite
(store.setup)()?                                // makes the tables that are missing
let ship: workflow.Def[App, postgres.Db, Ship] = workflow.define("ship", shape.of(), shape.str())

workflow.start(store, ship, "order-17", Ship { order: 17, cents: 500 })?
workflow.work(store, clock, app, [ship.kind], root.signals.stop_requested(), |e| log.info(e.line()))
```

`"order-17"` is the program's own name for the run. Starting it twice does nothing the second time.
`work` goes on until `stop` closes, then lets the steps under way end. Any number of copies of the program may
work at once, as the replicas of a Deployment do. Nothing is held while a run sleeps or waits, and
one can sleep for months.

`workflow.start(store.inside(db), ...)` starts a run as part of a transaction of the program's own: the order
and its workflow are both there, or neither is. `send` and `cancel` take part in one the same way.

## What a run can do

| | |
| --- | --- |
| `w.step(name, shape, \|app, t\| ...)` | does something once and keeps what it gives. An `Err`, a panic or taking longer than `within` is tried again: `tries: 5, pause: 1s, within: 5min` |
| `w.commit(name, shape, \|db\| ...)` | changes the database, exactly once |
| `w.sleep(name, time)`, `w.sleep_until(name, time)` | goes on later |
| `w.wait(event, shape, within)` | what `workflow.send(store, id, event, ...)` gave, before or after; `None` when the time is up |
| `w.each(name, items, shape, \|w, item\| ...)` | the items side by side, `at_once: 8`, each with steps of its own |
| `w.since(change)` | whether the run came here after a change to the code |

A step gives `Err(StepFailed(name, why))` when its tries are used up, and the code decides what follows: a
refund, another way. `workflow.cancel(store, id)` arrives as `Err(Cancelled)` from the next step, once, so what comes
after it can still clean up with steps.

**At least once, exactly once.** A program can die after a step did its work and before the database heard of
it. That step then runs again. `t.key` is the same each time: hand it to the other side as an idempotency key.
`w.commit` has no such gap, because its change and the mark that it is done are one transaction.

**The code runs again from the top** after each pause, and passes over the steps that are done. So what is
outside of steps must do the same each time. Here the compiler helps: `run` is a method, which captures
nothing, and its input has a shape, which holds no capability. The network, the clock and random numbers can be
reached in steps only, where `App` is lent.

**Changing the code of runs under way.** Raise `version:` in `define`, and copies of the older program leave alone the
runs the newer one has touched. Put a new step inside `if w.since("fraud check") { ... }`. A step that was
renamed or moved without it stops the run, with the reason, before it does anything twice.
`workflow.resume(store, id)` lets it go on once the code is mended.

## Looking at them

`workflow.status(store, id)` and `workflow.list(store, name:, state:, limit:, skip:)` say where runs are, and why one is
retrying, stopped or failed. `status.result(shape)` is what a done one gave. They are also plain rows: `SELECT id, state, why FROM limen_workflows`.

`page.handler` is a web page that shows the same, with the steps of each run and what they gave:

```limen
use workflow/page

let runs = page.handler(store, clock, "/admin/workflows", change: true)
// in the program's own handler, behind its own sign-in
if r.path.starts_with("/admin/workflows") {
    return if is_admin(r) { runs(r) } else { http.redirect("/login") }
}
```

It does not ask who is looking, and what it shows may be private, so ask before you call it. Without `change: true` it can only be
read; with it people can cancel runs and let stopped ones go on.

With `registry:`, `work` keeps the gauges `limen_workflows{workflow, state}` and `limen_workflow_overdue_seconds`, how
long the first run that is due has waited: the number to alert on. Runs that ended are forgotten after 30
days (`keep:`). Stopped ones stay until someone looks at them.

When a copy dies, its runs rest for `lease: 15s` before another copy takes them.

## Tests

`sql.memory()`, a `virtual Clock` and `workflow.run_due(store, clock, app, kinds)` run ten days in a millisecond: `check.lmn` is
full of them. `check_page.lmn` tests the page. `check_pg.lmn` holds the tests that need a Postgres. `test/integration/workflow/kill.sh` kills and
freezes copies of a program while they work, and counts what was done.
