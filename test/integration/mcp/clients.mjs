// The official TypeScript clients against main.lmn's server: the current one
// (@modelcontextprotocol/client) with and without the handshake, and the one
// before it (@modelcontextprotocol/sdk), each over HTTP and standard input
// and output. `node clients.mjs PROGRAM PORT`, with the packages installed
// beside it or in NODE_PATH's place; run.sh does it.
import assert from "node:assert/strict";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";
import { Client as Client1 } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport as Stdio1 } from "@modelcontextprotocol/sdk/client/stdio.js";
import { StreamableHTTPClientTransport as Http1 } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { ElicitRequestSchema } from "@modelcontextprotocol/sdk/types.js";

const [program, port] = process.argv.slice(2);
const about = { name: "clients", version: "1" };
const can = { capabilities: { elicitation: { form: {} } } };
const command = { command: program, args: [], stderr: "pipe" };
const address = new URL(`http://127.0.0.1:${port}/mcp`);
const answers = (request) => {
  const field = Object.keys(request.params.requestedSchema.properties)[0];
  return { action: "accept", content: { [field]: { name: "Ada", color: "red" }[field] } };
};
const text = (r) => r.content[0].text;

async function check(what, client, { asks, modern }) {
  const { tools } = await client.listTools();
  const add = tools.find((t) => t.name === "add");
  assert.deepEqual(add.inputSchema.required, ["a", "b"]);
  assert.equal(add.inputSchema.properties.a.description, "The first number");
  assert.equal(add.annotations.readOnlyHint, true);
  assert.equal(tools.find((t) => t.name === "split").outputSchema !== undefined, modern);

  assert.deepEqual((await client.callTool({ name: "add", arguments: { a: 2, b: 3 } })).structuredContent, { total: 5 });
  assert.equal(text(await client.callTool({ name: "split", arguments: { name: "a b" } })), '["a","b"]');
  const wrong = await client.callTool({ name: "add", arguments: { a: "2", b: 3 } });
  assert.equal(wrong.isError, true);
  assert.equal(text(wrong), "`a`: expected a whole number, found a string");
  const broken = await client.callTool({ name: "broken", arguments: {} });
  assert.deepEqual([broken.isError, text(broken)], [true, "internal error"]);
  await assert.rejects(client.callTool({ name: "nope", arguments: {} }), /no tool `nope`/);

  const steps = [];
  await client.callTool({ name: "test_tool_with_progress", arguments: {} }, ...onprogress(client, (p) => steps.push(p.progress)));
  assert.deepEqual(steps, [0, 50, 100]);

  const start = Date.now();
  await Promise.all([1, 2, 3, 4].map(() => client.callTool({ name: "slow", arguments: { ms: 300 } })));
  assert.ok(Date.now() - start < 900, "calls run side by side");

  const stop = new AbortController();
  setTimeout(() => stop.abort(), 100);
  await assert.rejects(client.callTool({ name: "slow", arguments: { ms: 60000 } }, ...withSignal(client, stop.signal)));

  const twice = await client.callTool({ name: "test_input_required_result_multi_round", arguments: {} });
  if (asks) assert.equal(text(twice), "Ada likes red");
  else assert.equal(twice.isError, true);

  assert.equal((await client.listResources()).resources.length, 2);
  assert.equal((await client.listResourceTemplates()).resourceTemplates.length, 1);
  const page = await client.readResource({ uri: "test://template/a%20b/data" });
  assert.equal(JSON.parse(page.contents[0].text).id, "a b");
  await assert.rejects(client.readResource({ uri: "test://none" }), /no resource/);

  const { prompts } = await client.listPrompts();
  assert.deepEqual(prompts.find((p) => p.name === "letter").arguments, [{ name: "tone", required: true }, { name: "to", required: false }]);
  const letter = await client.getPrompt({ name: "letter", arguments: { tone: "Kind" } });
  assert.equal(letter.messages[0].content.text, "A Kind letter to anyone.");
  const done = await client.complete({ ref: { type: "ref/prompt", name: "letter" }, argument: { name: "tone", value: "s" } });
  assert.deepEqual(done.completion.values, ["Stern"]);
  await client.close();
  console.log(`ok ${what}`);
}

// the older client takes a schema for the result before the options
const older = (client) => client instanceof Client1;
const onprogress = (client, f) => (older(client) ? [undefined, { onprogress: f }] : [{ onprogress: f }]);
const withSignal = (client, signal) => (older(client) ? [undefined, { signal }] : [{ signal }]);

for (const mode of ["auto", "legacy"]) {
  for (const over of ["http", "stdio"]) {
    const client = new Client(about, { ...can, versionNegotiation: { mode } });
    client.setRequestHandler("elicitation/create", answers);
    await client.connect(over === "http" ? new StreamableHTTPClientTransport(address) : new StdioClientTransport(command));
    const modern = mode === "auto";
    await check(`client 2, ${mode}, ${over}`, client, { modern, asks: modern || over === "stdio" });
  }
}
for (const over of ["http", "stdio"]) {
  const client = new Client1(about, can);
  client.setRequestHandler(ElicitRequestSchema, answers);
  await client.connect(over === "http" ? new Http1(address) : new Stdio1(command));
  await check(`client 1, ${over}`, client, { modern: false, asks: over === "stdio" });
}
