// The debugger, without VS Code: builds a program and debugs it through
// debug/adapter.js, as VS Code would.
//   LIMEN=... LLDB_DAP=... node test/debug.test.js
const assert = require("assert");
const { execFileSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const adapter = require("../debug/adapter");

const limen = process.env.LIMEN || "limen";
const lldb = process.env.LLDB_DAP || "lldb-dap";
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "limen-debug-"));
process.on("exit", () => fs.rmSync(dir, { recursive: true, force: true }));
setTimeout(() => { console.error("debug: no answer after 60 s"); process.exit(1); }, 60000).unref();

const source = `struct Point { x: Int, name: Str }
enum Shape { Circle(Float), Square(Int, Str), Empty }
enum Tree { Leaf, Node(Tree, Int, Tree) }

fn look(p: Point) -> Int {
    let big = 3000
    let tenth = 0.1
    let four = 4.0
    let label = "caf\\u{e9} \\"{p.name}\\""
    let xs = [1, 2, 3]
    let square = Shape.Square(3, label)
    let empty = Shape.Empty
    let some = Some(p)
    let none: Option[Str] = None
    let tree = Tree.Node(Tree.Leaf, 5, Tree.Leaf)
    let pair = (1, true)
    let small: UInt8 = 200
    let mut ages: Map[Str, Int] = map()
    ages["ann"] = 40
    ages["bob"] = 50
    ages.remove("ann")
    let raw = "hey".to_bytes()
    print_all(xs, tree, ages, raw) + kept(label, square, some) // stop here
}

fn print_all(xs: List[Int], t: Tree, ages: Map[Str, Int], raw: Bytes) -> Int {
    let n = match t { Leaf => 0, Node(_, n, _) => n }
    xs[n - 5 + xs.len()] + ages.len() + raw.len()
}

// what is not used after the breakpoint is freed before it
fn kept(label: Str, square: Shape, some: Option[Point]) -> Int {
    match (square, some) {
        (Square(n, _), Some(p)) => n + p.x + label.len(),
        _ => 0,
    }
}

fn main(root: Root) {
    root.stdout.print("{look(Point { x: 1, name: "box" })} {root.args()}")
}
`;

class Session {
  constructor(program, args) {
    this.seq = 0;
    this.answers = new Map();
    this.events = [];
    this.waiting = [];
    this.child = adapter.start(lldb, (m) => this.got(m), (why) => why && console.error(why));
    this.launch = { program, args, cwd: dir, initCommands: adapter.init(path.join(__dirname, "../debug/limen_lldb.py")), preRunCommands: adapter.beforeRun };
  }
  got(m) {
    if (m.type === "response") return this.answers.get(m.request_seq)(m);
    this.events.push(m);
    this.waiting = this.waiting.filter((w) => !(w.event === m.event && (w.done(m), true)));
  }
  event(event) {
    return new Promise((done) => this.waiting.push({ event, done }));
  }
  async ask(command, args) {
    const seq = ++this.seq;
    const m = await new Promise((done) => { this.answers.set(seq, done); this.child.send({ seq, type: "request", command, arguments: args }); });
    assert(m.success, `${command}: ${JSON.stringify(m)}`);
    return m.body;
  }
}

const file = path.join(dir, "app.lmn");

async function debug(stopAtPanic) {
  const s = new Session(path.join(dir, "app"), ["--", "one"]);
  const can = await s.ask("initialize", { adapterID: "limen", linesStartAt1: true, columnsStartAt1: true, pathFormat: "path" });
  assert.deepEqual(can.exceptionBreakpointFilters.map((f) => f.filter), ["panic"]);
  const ready = s.event("initialized");
  const launched = s.ask("launch", s.launch);
  await ready;
  const line = source.split("\n").findIndex((l) => l.includes("// stop here")) + 1;
  let stop = s.event("stopped");
  const set = await s.ask("setBreakpoints", { source: { path: file }, breakpoints: [{ line }] });
  assert.equal(set.breakpoints[0].line, line);
  await s.ask("setExceptionBreakpoints", { filters: stopAtPanic ? ["panic"] : [] });
  await s.ask("configurationDone");
  await launched;
  const threadId = (await stop).body.threadId;
  await s.ask("threads");

  const { stackFrames } = await s.ask("stackTrace", { threadId });
  assert.deepEqual(stackFrames.slice(0, 2).map((f) => f.name), ["look", "main"]);
  assert.equal(stackFrames[2].presentationHint, "subtle");
  const { scopes } = await s.ask("scopes", { frameId: stackFrames[0].id });
  const vars = async (variablesReference) => Object.fromEntries((await s.ask("variables", { variablesReference })).variables.map((v) => [v.name, v]));
  const locals = await vars(scopes[0].variablesReference);
  const shown = Object.fromEntries(Object.entries(locals).map(([k, v]) => [k, `${v.type} ${v.value}`]));
  // up to 0.9.30, Limen said nothing of what is in a map
  const old = locals.ages.value === "1 entry";
  assert.deepEqual(shown, {
    p: 'Point Point { x: 1, name: "box" }',
    big: "Int 3000",
    tenth: "Float 0.1",
    four: "Float 4.0",
    label: 'Str "café \\"box\\""',
    xs: "List[Int] [1, 2, 3]",
    square: 'Shape Square(3, "café \\"box\\"")',
    empty: "Shape Empty",
    some: 'Option[Point] Some(Point { x: 1, name: "box" })',
    none: "Option[Str] None",
    tree: "Tree Node(Leaf, 5, Leaf)",
    pair: "(Int, Bool) (1, true)",
    small: "UInt8 200",
    ages: `Map[Str, Int] ${old ? "1 entry" : '{"bob": 50}'}`,
    raw: "Bytes 3 bytes",
  });
  assert.equal((await vars(locals.xs.variablesReference))["[1]"].value, "2");
  if (!old) assert.equal((await vars(locals.ages.variablesReference))['["bob"]'].value, "50");
  assert.deepEqual(Object.keys(await vars(locals.tree.variablesReference)), ["_0", "_1", "_2"]);
  for (const [expression, value] of [["p", 'Point { x: 1, name: "box" }'], ["p.name", '"box"'], ["big", "3000"], ["xs", "[1, 2, 3]"]]) {
    assert.equal((await s.ask("evaluate", { expression, frameId: stackFrames[0].id, context: "hover" })).result, value);
  }

  if (!stopAtPanic) {
    const over = s.event("exited");
    await s.ask("continue", { threadId });
    assert.equal((await over).body.exitCode, 1);
    return s.child.stop();
  }
  stop = s.event("stopped");
  await s.ask("continue", { threadId });
  assert.equal((await stop).body.reason, "exception");
  assert.equal((await s.ask("exceptionInfo", { threadId })).description, "index 3 is out of range for a list of length 3");
  const top = (await s.ask("stackTrace", { threadId })).stackFrames.find((f) => f.source?.path === file);
  assert.equal(top.name, "print_all");
  const over = s.event("terminated");
  await s.ask("continue", { threadId });
  await over;
  assert(!s.events.some((e) => /initCommands/.test(e.body?.output)));
  s.child.stop();
}

async function main() {
  fs.writeFileSync(file, source);
  execFileSync(limen, ["build", "--dev", file, "-o", path.join(dir, "app")], { stdio: "inherit" });
  await Promise.all([debug(true), debug(false)]);
}

main().then(() => { console.log("debug: ok"); process.exit(0); }, (e) => { console.error(e); process.exit(1); });
