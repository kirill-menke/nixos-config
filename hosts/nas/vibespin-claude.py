"""OpenAI-style chat endpoint for my own apps, answered by Claude Code: VibeAmp's described
playlists (spin-api), and Tweet's briefing, explaining and translating (tweet-api).

They post /v1/chat/completions with a JSON schema as `response_format`. This runs
`claude -p` with that schema as --json-schema, on the Claude plan kirill is logged into, and
returns the structured output as the message's text. What the user typed or strangers wrote is
untrusted: the model gets no tools (but see below), no settings and an empty directory, and `@some/file` in a
prompt means nothing (the unit in vibespin.nix turns that off and hides the files). Streaming
is not supported.

`model` may be one of MODELS; any other name means CLAUDE_MODEL. `reasoning_effort` is passed
on as --effort. With `web_search_options` (OpenAI's name for it; what is in it is ignored) Claude
may search the web. It still can't open an address, so no prompt can send anything to a server
of its author's choice. A message's content
is a string, or a list of {"type": "text"} and {"type": "image_url"} parts with the picture
as a data: URL.

One `claude` at a time (RAM). A few requests wait their turn, any more are told 429, and so is
one whose turn doesn't come: spin-api gives up after 100 s, but asks again after a 429.
"""

import json
import os
import re
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ["PORT"])
CLAUDE_MODEL = os.environ["CLAUDE_MODEL"]
MODELS = ("haiku", "sonnet", "opus", "claude-opus-5-6")
EFFORTS = ("low", "medium", "high", "xhigh", "max")
CLAUDE_TIMEOUT = 120
LONG_TIMEOUT = 240  # with a web search, or for a prompt of more than
LONG = 20_000  # characters
WAITING = 3
TURN = 45  # seconds a request waits for the others

running = threading.Lock()
places = threading.BoundedSemaphore(WAITING)


class Busy(Exception):
    pass


def text_of(message):
    content = message["content"]
    if isinstance(content, str):
        return content
    return "\n\n".join(part["text"] for part in content if part["type"] == "text")


def pictures_of(message):
    """Its pictures as Claude takes them."""
    if isinstance(message["content"], str):
        return []
    pictures = []
    for part in message["content"]:
        if part["type"] == "image_url":
            data = re.fullmatch(r"data:(image/\w+);base64,(.+)", part["image_url"]["url"])
            if not data:
                raise RuntimeError("a picture has to be a data: URL")
            pictures.append({"type": "image", "source": {"type": "base64", "media_type": data[1], "data": data[2]}})
    return pictures


def run_claude(model, effort, web, system, prompt, pictures, schema):
    timeout = LONG_TIMEOUT if web or len(prompt) > LONG else CLAUDE_TIMEOUT
    tools = "WebSearch" if web else ""
    command = [
        "claude", "-p",
        "--model", model,
        "--output-format", "json",
        "--tools", tools,
        "--allowedTools", tools,
        "--strict-mcp-config",
        "--setting-sources", "",
        "--disable-slash-commands",
        "--no-session-persistence",
        "--system-prompt", system,
        "--json-schema", json.dumps(schema),
    ]
    if effort:
        command += ["--effort", effort]
    if pictures:  # they only go in as a stream of messages, and then the answer comes as one, too
        command[command.index("json")] = "stream-json"
        command += ["--input-format", "stream-json", "--verbose"]
        content = [*pictures, {"type": "text", "text": prompt}]
        prompt = json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n"
    try:
        done = subprocess.run(
            command,
            input=prompt,
            capture_output=True,
            text=True,
            timeout=timeout,
            cwd=os.environ["RUNTIME_DIRECTORY"],
        )
    except subprocess.TimeoutExpired:  # its own text is the whole command
        raise RuntimeError(f"claude took longer than {timeout} s") from None
    try:
        messages = map(json.loads, done.stdout.splitlines() if pictures else [done.stdout])
        result = next(m for m in messages if m["type"] == "result")
    except (json.JSONDecodeError, StopIteration):
        raise RuntimeError(f"claude exited {done.returncode}: {done.stderr.strip()[-500:]}")
    if result.get("is_error") or done.returncode != 0:
        raise RuntimeError(f"claude failed: {result.get('result') or done.stderr.strip()[-500:]}")
    if result.get("structured_output") is None:
        raise RuntimeError("claude returned no structured output")
    return result


def completion(body):
    messages = body["messages"]
    system = "\n\n".join(text_of(m) for m in messages if m["role"] == "system")
    turns = [m for m in messages if m["role"] != "system"]
    prompt = text_of(turns[0]) if len(turns) == 1 else "\n\n".join(f"{m['role'].upper()}:\n{text_of(m)}" for m in turns)
    pictures = [p for m in turns for p in pictures_of(m)]
    schema = body["response_format"]["json_schema"]["schema"]
    model = body.get("model")
    if model not in MODELS:
        model = CLAUDE_MODEL
    effort = body.get("reasoning_effort")
    if effort not in (None, *EFFORTS):
        raise RuntimeError(f"no such effort: {effort}")
    web = "web_search_options" in body
    if not running.acquire(timeout=TURN):
        raise Busy
    try:
        started = time.monotonic()
        result = run_claude(model, effort, web, system, prompt, pictures, schema)
        took, usage = time.monotonic() - started, result.get("usage", {})
        read = sum(usage.get(k, 0) for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
        # never what was asked for: only that something was
        print(f"answered in {took:.1f}s by {model}, {read} tokens in, {usage.get('output_tokens', 0)} out", flush=True)
    finally:
        running.release()
    message = {"role": "assistant", "content": json.dumps(result["structured_output"], ensure_ascii=False)}
    return {
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "choices": [{"index": 0, "message": message, "finish_reason": "stop"}],
    }


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def error(self, status, message):
        self.reply(status, {"error": {"message": message, "type": "server_error"}})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path != "/v1/chat/completions":
            self.error(404, f"no route {self.path}")
        elif not places.acquire(blocking=False):
            self.error(429, "busy")
        else:
            try:
                self.reply(200, completion(body))
            except Busy:
                self.error(429, "busy")
            except Exception as exc:
                print(f"error: {exc}", flush=True)
                self.error(502, str(exc))
            finally:
                places.release()

    def log_message(self, format, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
