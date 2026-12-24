import { load, LimenPanic } from "./shop.js";

const lines = [];
const app = await load(undefined, { stdout: (l) => lines.push(l) });
const { root } = app;
const show = (v) => JSON.stringify(v, (_, x) => (typeof x === "bigint" ? `${x}n` : x instanceof Map ? [...x] : x instanceof Uint8Array ? [...x] : x));
const say = (f) => {
  try {
    console.log(show(f()));
  } catch (e) {
    console.log(`${e.name}: ${e.message}${e instanceof LimenPanic ? ` (${e.where})` : ""}`);
  }
};
const items = [{ name: "tea", "unit-price": 4.5, tags: [] }, { name: "pot", "unit-price": 20, tags: ["é\0"] }];
say(() => [app.total(items), app.total(items, "half"), app.total(items, "x")]);
say(() => app.shapes({ tag: "Rect", value: [1, 2] }, "Green", { value: 1, kids: [{ value: 2, kids: [] }] }));
say(() => [app.shapes({ tag: "Circle", value: 1 }, "Red", { value: 1, kids: [] })[0], app.shapes({ tag: "Empty" }, "Red", { value: 1, kids: [] })[0]]);
say(() => app.pages({ items, next: null }, { items: [app.part(3)], next: 7 }));
say(() => app.numbers(-128, 2n ** 64n - 1n, 0.5, new Uint8Array([0, 255]), [-1, 2, 3], new Map([[1, [true, false]], [-2, []]]), "g"));
say(() => [app.add(2 ** 53 - 1, -1), app.add(-(2 ** 53) + 1, 0)]);
say(() => [app.port(80), app.port(0), app.port(-1)]);
say(() => app.system());
say(() => app.built());
// short and long strings, ASCII or not, wherever the first other letter is
const long = (n) => "x".repeat(n);
const texts = ["", "a", "\0\x7f", "\x80", "é", "abcé", "éabc", "日本", "a😀", long(63), long(64), long(62) + "é", long(300), "\ud800"];
const [same, sizes] = app.texts(texts);
say(() => [same.every((x, i) => x === texts[i].toWellFormed()), sizes, texts.every((x, i) => sizes[i] === Buffer.byteLength(x))]);
say(() => app.texts(Array.from({ length: 200 }, (_, i) => (i % 2 ? "é" : "e").repeat(i)))[1].reduce((a, b) => a + b));
// what does not fit says where
say(() => app.total([items[0], { name: "x", "unit-price": "4", tags: [] }]));
say(() => app.shapes({ tag: "Hex" }, "Red", { value: 1, kids: [] }));
say(() => app.shapes({ tag: "Empty" }, "Blue", { value: 1, kids: [] }));
say(() => app.numbers(200));
say(() => app.numbers(1, 1));
say(() => app.numbers(1, 1n, 1, new Uint8Array(), [1]));
say(() => app.add(1.5, 1));
say(() => app.add(1));
say(() => app.add(2 ** 53 - 1, 1));
// a panic ends the call, not the program
say(() => app.at([1, 2], 5));
say(() => app.at([1, 2], 1));
// calls that wait run side by side
console.log(show(await Promise.all([app.countdown(root.clock, root.stdout, 3), app.first(root.clock, [20, 5, 100000]), app.first(root.clock, [])])));
console.log(show(lines));
await app.first(root.stdout, []).catch((e) => console.log(`${e.name}: ${e.message}`));
// running out of stack ends the program, and another can be loaded
say(() => app.nest(10000000));
say(() => app.add(1, 1));
await app.first(root.clock, []).catch((e) => console.log(e.message));
const { readFile } = await import("node:fs/promises");
console.log((await load(await readFile("shop.wasm"))).add(1, 1));
