// What the React and Vue helpers share, on a client whose answers the test gives.
import assert from "node:assert/strict";
import { test } from "node:test";
import { LOADING, store } from "../live.js";

// A client as `api.typescript` writes it: `asked` has each call, to answer.
function client() {
  const asked = [];
  const ask = (name) => (...args) => new Promise((yes, no) => asked.push({ name, args, yes, no }));
  return { asked, api: { list: ask("list"), todo: ask("todo"), add: ask("add"), $reads: { list: 0, todo: 1 } } };
}
const settled = () => new Promise((r) => setTimeout(r, 5));

test("a read is asked for once, for all who watch it", async () => {
  const { asked, api } = client();
  const reads = store(api);
  const key = reads.key("todo", [7]);
  let seen = 0;
  assert.equal(reads.state(key), LOADING);
  const stops = [1, 2].map(() => reads.watch(key, "todo", [7], () => seen++));
  assert.equal(asked.length, 1);
  assert.equal(asked[0].args[0], 7);
  asked[0].yes("tea");
  await settled();
  assert.deepEqual(reads.state(key), { data: "tea", error: undefined, loading: false });
  assert.equal(seen, 2);
  for (const stop of stops) stop();
  await settled();
  assert.equal(reads.state(key), LOADING);
});

test("fetch's own options go along, and are not in the key", async () => {
  const { asked, api } = client();
  const reads = store(api);
  const stop = new AbortController();
  const init = { headers: { a: "b" }, signal: stop.signal };
  assert.equal(reads.key("todo", [7, init]), reads.key("todo", [7]));
  assert.notEqual(reads.key("todo", [8]), reads.key("todo", [7]));
  reads.watch(reads.key("todo", [7, init]), "todo", [7, init], () => {});
  assert.deepEqual(asked[0].args[1].headers, { a: "b" });
  stop.abort();
  assert(asked[0].args[1].signal.aborted);
});

test("the last one to go stops the request, unless one comes back at once", async () => {
  const { asked, api } = client();
  const reads = store(api);
  const key = reads.key("list", []);
  reads.watch(key, "list", [], () => {})();
  const stop = reads.watch(key, "list", [], () => {});
  await settled();
  assert.equal(asked.length, 1);
  assert(!asked[0].args[0].signal.aborted);
  stop();
  await settled();
  assert(asked[0].args[0].signal.aborted);
});

test("a write refreshes what is shown, or the reads it names", async () => {
  const { asked, api } = client();
  const reads = store(api);
  for (const [name, args] of [["list", []], ["todo", [7]]]) reads.watch(reads.key(name, args), name, args, () => {});
  for (const a of asked) a.yes("old");
  await settled();
  const said = [];
  const wrote = reads.write("add", ["milk"], undefined, (s) => said.push(s.pending));
  assert.deepEqual(asked[2].args, ["milk"]);
  asked[2].yes("new");
  assert.deepEqual(await wrote, { ok: true, data: "new" });
  assert.deepEqual(said, [true, false]);
  assert.deepEqual(asked.slice(3).map((a) => a.name), ["list", "todo"]);
  // the old answer stays while the new one is on its way
  assert.deepEqual(reads.state(reads.key("list", [])), { data: "old", error: undefined, loading: true });
  const again = reads.write("add", ["tea"], ["list"], () => {});
  asked[5].yes();
  await again;
  assert.deepEqual(asked.slice(6).map((a) => a.name), ["list"]);
  // the answer that a later request replaced does not show
  asked[6].yes("newest");
  asked[3].yes("late");
  await settled();
  assert.equal(reads.state(reads.key("list", [])).data, "newest");
});

test("what fails is said, and nothing is refreshed", async () => {
  const { asked, api } = client();
  const reads = store(api);
  const key = reads.key("list", []);
  reads.watch(key, "list", [], () => {});
  asked[0].yes("old");
  await settled();
  const why = new Error("no");
  const wrote = reads.write("add", [], undefined, () => {});
  asked[1].no(why);
  assert.deepEqual(await wrote, { ok: false, error: why });
  assert.equal(asked.length, 2);
  const loaded = reads.reload(key);
  asked[2].no(why);
  await loaded;
  assert.deepEqual(reads.state(key), { data: "old", error: why, loading: false });
});

test("a client of an older limen is refused", () => {
  assert.throws(() => store({ list() {} }), /write it again/);
});
