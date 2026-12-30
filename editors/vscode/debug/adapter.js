// lldb-dap, the debugger, with what it says put in Limen's words: names
// without the prefix they have in the program, values without their address,
// and Limen's names for the number types. No vscode here, so that the tests
// can run it alone.
const { spawn } = require("child_process");

const TYPES = {
  long: "Int", "long long": "Int", double: "Float", float: "Float32", bool: "Bool", _Bool: "Bool",
  "signed char": "Int8", short: "Int16", int: "Int32",
  "unsigned char": "UInt8", "unsigned short": "UInt16", "unsigned int": "UInt32", "unsigned long": "UInt64", "unsigned long long": "UInt64",
};

// `Str *` is a Str: which values are pointers is the compiler's business
const type = (t) => TYPES[t] ?? t.replace(/ \*$/, "");

// `0x00005555 "box"` is "box", and `'\xc8' 200` is 200
const value = (v) => v.replace(/^(0x[0-9a-fA-F]+|'(\\.[0-9a-fA-F]*|[^\\])') (?=\S)/, "");

// lldb writes 0.1 as 0.10000000000000001, and 4.0 as 4
const float = (v) => (/^-?[\d.]+$/.test(v) ? String(Number(v)).replace(/^-?\d+$/, "$&.0") : v);

const name = (n) => n.replace(/^(.*`)?wf_/, "");

// The program's functions are the ones with a Limen file; the runtime's are
// below them, and above them after a panic.
const ours = (f) => Boolean(f.source?.path?.endsWith(".lmn"));

// `(Point) p = Point { x: 3 } {` and lines with the fields: the value alone.
// What a command of the debugger prints stays as it is.
const result = (r) => {
  const of = /^\(.*?\) [^=\n]* = /.exec(r);
  if (!of) return value(r);
  const [first, ...more] = r.slice(of[0].length).split("\n");
  return value(more.length ? first.replace(/ \{$/, "") : first);
};

const PANIC = "w_panic_c";

// The commands lldb starts with, and those once it has the program.
const init = (formatters) => [`command script import ${JSON.stringify(formatters)}`];
const beforeRun = [`breakpoint set --name ${PANIC}`];

// Rewords what the debugger says, in place, or leaves it out (null). It knows a stop at a panic by
// the number lldb gave that breakpoint, which it prints.
function wording() {
  let panics;
  const reword = (m) => {
    const b = m.body;
    if (!b) return m;
    if (m.event === "output") {
      panics ??= Number(new RegExp(`Breakpoint (\\d+): .*${PANIC}`).exec(b.output)?.[1]) || undefined;
      // the commands above, which nobody typed
      if (/^Running (init|preRun)Commands:/.test(b.output) && !/^error:/m.test(b.output)) return null;
    } else if (m.event === "stopped") {
      if (panics && b.hitBreakpointIds?.includes(panics)) Object.assign(b, { reason: "exception", description: "Paused on panic" });
    } else if (m.command === "initialize") {
      // in place of C++'s and Swift's exceptions
      b.exceptionBreakpointFilters = [{ filter: "panic", label: "Panics", description: "Stop where the program panics, also when something in it recovers", default: true }];
    } else if (m.command === "scopes") {
      b.scopes = b.scopes?.filter((s) => s.name !== "Globals"); // Limen has none
    } else if (m.command === "variables") {
      for (const v of b.variables ?? []) {
        v.value = v.type === "double" ? float(v.value) : value(v.value ?? "");
        if (v.type) v.type = type(v.type);
      }
    } else if (m.command === "evaluate" || m.command === "setVariable") {
      if (typeof b.result === "string") b.result = result(b.result);
      if (typeof b.value === "string") b.value = value(b.value);
      if (b.type) b.type = type(b.type);
    } else if (m.command === "stackTrace") {
      for (const f of b.stackFrames ?? []) {
        f.name = name(f.name);
        f.column ||= 1; // the program says lines only, and VS Code needs both
        if (!ours(f)) f.presentationHint = "subtle";
      }
    }
    return m;
  };
  return { reword, panics: () => panics };
}

// Messages from a stream of bytes: a header with the length, then JSON.
function reader(got) {
  let have = Buffer.alloc(0);
  return (chunk) => {
    have = Buffer.concat([have, chunk]);
    for (;;) {
      const end = have.indexOf("\r\n\r\n");
      if (end < 0) return;
      const length = Number(/content-length: *(\d+)/i.exec(have.toString("latin1", 0, end))?.[1]);
      if (have.length < end + 4 + length) return;
      const text = have.toString("utf8", end + 4, end + 4 + length);
      have = have.subarray(end + 4 + length);
      got(JSON.parse(text));
    }
  };
}

// lldb-dap as a process: `got` gets each of its messages, `gone` is called
// once with why it ended.
function start(command, got, gone) {
  const { reword, panics } = wording();
  // Ubuntu names a server here that lldb would fetch the symbols of each
  // system library from, before the program starts
  const { DEBUGINFOD_URLS, ...env } = process.env;
  const child = spawn(command, [], { stdio: ["pipe", "pipe", "pipe"], env });
  let ended = false;
  let said = "";
  const end = (why) => {
    if (!ended) gone(why);
    ended = true;
  };
  const asked = new Map();
  child.stdout.on("data", reader((m) => {
    const command = m.type === "response" && asked.get(m.request_seq);
    if (command) {
      asked.delete(m.request_seq);
      const description = (m.body?.result ?? "").replace(/^\(lldb\).*\n/, "").trim();
      const body = command === "exceptionInfo" ? { exceptionId: "panic", description, breakMode: "always" } : {};
      got({ seq: m.seq, type: "response", request_seq: m.request_seq, command, success: true, body });
    } else if (reword(m)) got(m);
  }));
  child.stderr.on("data", (d) => { said = (said + d).slice(-2000); });
  child.stdin.on("error", () => {});
  child.on("error", (e) => end(e.message));
  child.on("exit", (code, signal) => end(code ? `${command} ended with ${code}\n${said}` : signal ? `${command} ended by ${signal}\n${said}` : ""));
  const write = (m) => {
    const text = Buffer.from(JSON.stringify(m));
    child.stdin.write(`Content-Length: ${text.length}\r\n\r\n`);
    child.stdin.write(text);
  };
  return {
    send(m) {
      // What only this side knows of is asked of lldb as a command: the
      // panic's message (limen_lldb.py has it), and whether to stop at one.
      const command = {
        exceptionInfo: () => "limen-panic",
        setExceptionBreakpoints: () => `breakpoint ${m.arguments.filters.includes("panic") ? "enable" : "disable"} ${panics()}`,
      }[m.command];
      if (command) {
        asked.set(m.seq, m.command);
        write({ seq: m.seq, type: "request", command: "evaluate", arguments: { expression: "`" + command(), context: "repl" } });
      } else write(m);
    },
    stop() {
      ended = true;
      child.kill();
    },
  };
}

module.exports = { beforeRun, init, start };
