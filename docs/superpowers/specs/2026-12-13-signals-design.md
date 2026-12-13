# Signals and clean shutdown: design

Status: Proposed (2026-12-13). Nothing is built yet.

## Intent

A server or an operator written in Limen should stop cleanly when it is
asked to: finish what it is doing, run its `defer`s, write out its output
and exit 0.

## What happens today

Measured with limen 0.9.1 on macOS, and with Docker for the third:

- The runtime handles `SIGSEGV` and `SIGBUS` (stack overflow), ignores
  `SIGPIPE`, and uses `SIGPROF` under `--profile`. `SIGTERM`, `SIGINT` and
  `SIGHUP` have the system's default action.
- `SIGTERM` during a request: the client gets an empty reply, no `defer`
  runs, status 143.
- In a container whose entry point is the program, as in
  `examples/k8s/Dockerfile`, it is the other way round. The program is
  process 1, for which Linux drops a signal that has no handler. So the pod
  does not die at once: it ignores `SIGTERM`, goes on for the whole grace
  period (30 s), and is then killed. A process 1 with no handler took the
  full 5 s of `docker stop -t 5` and ended with 137. Every rollout of the
  site operator waits those 30 s.
- A cancelled `Exec.run` is not cancelled. `sleep 3` in a group with a
  300 ms deadline held the group for 3063 ms: the runtime turns to a
  blocking read and holds a worker thread until the program ends. A
  shutdown deadline would not hold with a program running.

## Goals

- Finish requests in flight on `SIGTERM` and `SIGINT`, up to a deadline.
- The authority to hear a signal is visible, as all authority is.
- A test needs no real signal, and works on virtual time.
- A program that does not ask behaves exactly as now.

Not goals: sending signals, replacing a process without closing its port,
`SIGHUP` and `SIGUSR1` (see "Which signals"), Windows.

## The design in one example

```
fn main(root: Root) -> Result[(), IoError] {
    let stop = root.signals.stop_requested()     // Chan[()]
    let l = root.listen.on("0.0.0.0:8080")?
    http.server(root.clock).serve_until(l, stop, hello)
}
```

On `SIGTERM` the channel closes; the server stops accepting, finishes what
it has and returns `Ok(())`; `main` returns and the status is 0.

## 1. How a program hears: a channel that closes

| Option | For | Against |
| --- | --- | --- |
| **A. `stop_requested()` gives a `Chan[()]` that closes (pick)** | Works in `select` as it is. A closed channel is ready for every reader, for ever, so one channel serves two servers, an operator's loop and each open stream. A test closes a channel of its own. | Does not say which signal it was |
| B. A `Chan[Signal]` that carries each signal | Says which; fits reload on `SIGHUP` | One message reaches one reader, so each server, loop and stream needs its own channel and the runtime a list of them. A missed message means a missed shutdown |
| C. Only a group cancelled by the signal | Shortest for an operator | Cuts requests in flight, the opposite of the goal |
| D. A callback | Familiar from C | Runs beside every task with nothing to wait on it |

A is enough for a server but not for code that waits on a socket, which
`select` cannot do: the operator's watchers sit in a five-minute read. So C
comes too, built on A, as a second way to end a group:

```
group g until stop.recv() { ... }
```

It is `until clock.after(ms)` with another trigger: when the channel closes
or gives a value (which is dropped), the group is cancelled as at a
deadline, and its value is a `List[Option[T]]`. It takes any `Chan[T]`, so
it is also the first way to cancel tasks for a reason other than time. For
both a deadline and a channel, nest two groups. A channel closed already
means the tasks never run, as `ms <= 0` does.

`stop_requested()` gives the same channel each time it is called. The
program may close it itself (from an admin route, say), which stops
everything the same way.

## 2. Authority: a `Signals` capability, always granted

| Option | Verdict |
| --- | --- |
| **`root.signals: Signals`, always granted (pick)** | As `Clock` and `Stdin` are. `limen caps` shows `Signals` for a function that takes it, and a dependency needs `signals` in its `caps` (E0320) |
| `--grant signals` | Protects nothing that `SIGKILL` does not still reach, and forgetting it in a manifest gives an unclean shutdown that nobody notices |
| No capability; the servers listen by themselves | Ambient authority: a library would change what Ctrl-C does with nothing in any signature |

A server takes the channel, not `Signals`: it can be told to stop, but it
cannot take the signal over. `limen caps` lists such a function by its
channel, as today. `Signals` is not revocable, and tests cannot ask for it.

It is a new built-in name, so a program with its own type named `Signals`
gets E0106. Nothing in this repository has one.

## 3. Which signals

`SIGTERM` (Kubernetes, systemd, `docker stop`) and `SIGINT` (Ctrl-C), both
as one request to stop. Handlers are installed at the first
`stop_requested()`, never before, so a program that does not call it is
unchanged. One that was started with the signal ignored (`nohup`, a shell's
background job) leaves it ignored.

All others keep their default action. `SIGHUP` for reloading and `SIGUSR1`
would need option B's channel of values; nothing here needs them yet, and
`signals.on([...])` can be added later without changing this. It goes on
the roadmap.

## 4. How servers stop

`serve_forever` does not change: it holds no authority to hear a signal,
and programs rely on what it does. New methods take the channel, and need a
`Server` because the deadline needs its `Clock`:

- `http`: `s.serve_until(l, stop, handler)` and
  `s.serve_stream_until(l, stop, handler)`
- `http2`: `s.serve_until(l, stop, handler)` and
  `s.serve_calls_until(l, stop, handler)`
- `grpc.serve_until(server, l, stop, methods)`
- `websocket.fold_until(ws, stop, init, f)`

Each server returns `Result[(), IoError]`: `Ok(())` once stopped, `Err` if
accepting fails. `http.Server` and `http2.Server` get one field, `stop_ms`,
25 s by default: under Kubernetes' 30 s, leaving time for what follows.
`docker stop` allows only 10 s, which the spec will say.

When `stop` closes:

1. The listener is closed, so new connections are refused.
2. Each connection finishes by its protocol's rules, below.
3. `serve_until` returns as soon as the last one is done.
4. At `stop_ms` those left are cancelled: their `defer`s run and their
   connections close.

| | What happens |
| --- | --- |
| HTTP, request in flight | Finishes; the response says `Connection: close` |
| HTTP, kept alive and idle | Closed at once |
| HTTP, connected, nothing sent yet | One second to send its first request, then closed |
| HTTP, streamed response | Runs to the deadline. A handler that can end early captures `stop` and selects on it |
| HTTP/2 | GOAWAY in two steps (RFC 9113 6.8): first with the highest stream number and a PING, then, at its answer or after a second, with the real last stream. Later streams are refused, which clients may retry. Closed when no stream is left |
| gRPC | As HTTP/2. A stream still open at the deadline is cut, which its client sees as `UNAVAILABLE` |
| WebSocket | `fold_until` sends close 1001 (going away) and waits for the client's close |

This is all library code. Each connection gets one more task that waits for
`stop` or for the connection to end, so a request costs an atomic step or
two and `serve_forever` nothing. An atomic per connection says idle or busy,
so a request whose bytes have been read is answered, up to the deadline. One that arrives
just as an idle connection is closed is lost, as it is with any HTTP/1.1
server; clients retry it on a new connection.

A pod can still be sent connections for a moment after its `SIGTERM`, while
the cluster updates its routes. A `preStop` sleep is the usual answer. The
spec will say so rather than the library adding a delay.

## 5. The second signal, the exit and child processes

- **Second signal.** It ends the program at once by the default action,
  with no `defer`s and no flush: status 143 or 130, also as process 1, where
  the runtime has to exit by itself. Ctrl-C twice does what people expect,
  and a program stuck in its shutdown can be ended. The same holds when the
  program has closed the channel itself, or no longer holds it.
- **Exit status.** What `main` returns: 0 after a clean stop, which
  Kubernetes shows as `Completed`. No 143, since the program was not killed.
- **Output.** `main` returns normally, so everything printed is written.
- **Programs run by `Exec`.** The runtime does not pass the signal on: a
  request waiting for one can still finish. Ctrl-C reaches them anyway,
  since a terminal signals the whole foreground group. At the deadline the
  task is cancelled, and a cancelled `Exec.run` now stops its program:
  `SIGTERM`, then `SIGKILL` after 5 s, without holding the task or a thread.
  That changes every group deadline around an `Exec.run`, which today waits
  for the program, against what section 10 says of cancellation.
- **`Exec.replace`.** The new program gets default handlers, as `execve`
  gives them.

## 6. Tests

```
test "finishes the pass, then stops" (clock: virtual Clock) {
    let stop: Chan[()] = channel(0)
    group g {
        g.go(|| { clock.sleep(500); stop.close() })
        g.go(|| reconcile(..., stop, clock))
    }
}
```

The channel is an ordinary one, so this needs nothing new and runs on
virtual time. Tests cannot take `Listen`, so the servers are tested from the
compiler's own suite, with real sockets and real signals: a request in
flight, each row of the table in section 4, the deadline, the second signal,
process 1 on Linux, and a program that never asks.

## 7. In the runtime

- `stop_requested()` makes the channel, a pipe, the two handlers and one
  thread that reads the pipe and closes the channel. The handler only sets a
  flag and writes a byte, or ends the program if the flag was set. The
  poller is not touched, so this stays clear of the HTTP/3 work.
- While the channel is open the program is never reported as deadlocked: a
  signal can always come. Channels kept by C callbacks work this way today.
- `group ... until ch.recv()` registers a waiter on the channel that cancels
  the group, beside the timer that does it now.
- The sandbox needs no change for hearing signals. Stopping a child under
  Landlock's signal scope has to be checked on Linux.
- `limen eval` refuses `Signals`, as it does channels.

No new error codes: a bad `until` stays E0003 or E0201.

## 8. Examples

- `examples/todo_api.lmn`, `examples/observed.lmn` and the
  `limen new --web` starter use `serve_until`.
- `examples/site_operator.lmn` runs its watchers in
  `group g until stop.recv()` and selects on `stop` in the reconcile loop,
  so a pass that has begun finishes.
- `test/integration/kind.sh` checks that the operator's pod stops within a
  few seconds with status 0.

## 9. Pull requests

1. **Hearing it.** `Signals`, `stop_requested()` and
   `group ... until ch.recv()`, in both compilers and the runtime. The
   operator uses it, since it needs no server.
2. **HTTP/1.1.** `serve_until`, `serve_stream_until`, `stop_ms`; the todo
   API, the observed example and the starter. After 1.
3. **`Exec`.** A cancelled `Exec.run` stops its program. Independent.
4. **HTTP/2, gRPC and WebSockets.** After 2.

Each updates SPEC.md and ROADMAP.md for its part. Kubernetes shutdown works
for HTTP services after 1 and 2.
