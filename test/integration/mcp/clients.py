"""The official Python client against main.lmn's server, with and without the
handshake, over HTTP and standard input and output: `python clients.py
PROGRAM PORT`, with the package `mcp` installed. run.sh does it."""

import json
import sys

import anyio
import mcp_types as types
from mcp import Client
from mcp.client.stdio import StdioServerParameters, stdio_client


async def answers(context, params):
    field = next(iter(params.requested_schema["properties"]))
    return types.ElicitResult(action="accept", content={field: {"name": "Ada", "color": "red"}[field]})


async def check(what, target, mode, asks):
    async with Client(target, mode=mode, elicitation_callback=answers) as c:
        tools = {t.name: t for t in (await c.list_tools()).tools}
        assert tools["add"].input_schema["required"] == ["a", "b"]
        assert (await c.call_tool("add", {"a": 2, "b": 3})).structured_content == {"total": 5}
        wrong = await c.call_tool("add", {"a": 2})
        assert wrong.is_error and wrong.content[0].text == "`b` is missing"
        steps = []

        async def progress(done, total, message):
            steps.append(done)

        await c.call_tool("test_tool_with_progress", {}, progress_callback=progress)
        assert steps == [0, 50, 100], steps
        twice = await c.call_tool("test_input_required_result_multi_round", {})
        if asks:
            assert twice.content[0].text == "Ada likes red", twice
        else:
            assert twice.is_error
        page = await c.read_resource("test://template/7/data")
        assert json.loads(page.contents[0].text)["id"] == "7"
        letter = await c.get_prompt("letter", {"tone": "Stern", "to": "Bo"})
        assert letter.messages[0].content.text == "A Stern letter to Bo."
    print("ok", what)


async def main():
    program, port = sys.argv[1:]
    for mode in ("auto", "legacy"):
        await check(f"python, {mode}, http", f"http://127.0.0.1:{port}/mcp", mode, mode == "auto")
        await check(f"python, {mode}, stdio", stdio_client(StdioServerParameters(command=program)), mode, True)


anyio.run(main)
