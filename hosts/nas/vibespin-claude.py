"""OpenAI-style chat endpoint for VibeAmp's described playlists, answered by Claude Code.

spin-api posts /v1/chat/completions with a JSON schema as `response_format`. This runs
`claude -p` with that schema as --json-schema, on the Claude plan kirill is logged into, and
returns the structured output as the message's text. What the user typed is untrusted: the
model gets no tools, no settings and an empty directory. Streaming is not supported.

One `claude` at a time (RAM). A few requests wait their turn, any more are told 429.
"""

import json
import os
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ["PORT"])
CLAUDE_MODEL = os.environ["CLAUDE_MODEL"]
CLAUDE_TIMEOUT = 120
WAITING = 3

running = threading.Lock()
places = threading.BoundedSemaphore(WAITING)


def run_claude(system, prompt, schema):
    command = [
        "claude", "-p",
        "--model", CLAUDE_MODEL,
        "--output-format", "json",
        "--tools", "",
        "--strict-mcp-config",
        "--setting-sources", "",
        "--disable-slash-commands",
        "--no-session-persistence",
        "--system-prompt", system,
        "--json-schema", json.dumps(schema),
    ]
    try:
        done = subprocess.run(
            command,
            input=prompt,
            capture_output=True,
            text=True,
            timeout=CLAUDE_TIMEOUT,
            cwd=os.environ["RUNTIME_DIRECTORY"],
        )
    except subprocess.TimeoutExpired:  # its own text is the whole command
        raise RuntimeError(f"claude took longer than {CLAUDE_TIMEOUT} s") from None
    try:
        result = json.loads(done.stdout)
    except json.JSONDecodeError:
        raise RuntimeError(f"claude exited {done.returncode}: {done.stderr.strip()[-500:]}")
    if result.get("is_error") or done.returncode != 0:
        raise RuntimeError(f"claude failed: {result.get('result') or done.stderr.strip()[-500:]}")
    if result.get("structured_output") is None:
        raise RuntimeError("claude returned no structured output")
    return result["structured_output"]


def completion(body):
    messages = body["messages"]
    system = "\n\n".join(m["content"] for m in messages if m["role"] == "system")
    turns = [m for m in messages if m["role"] != "system"]
    prompt = turns[0]["content"] if len(turns) == 1 else "\n\n".join(f"{m['role'].upper()}:\n{m['content']}" for m in turns)
    schema = body["response_format"]["json_schema"]["schema"]
    with running:
        started = time.monotonic()
        answer = run_claude(system, prompt, schema)
        # never what was asked for: only that something was
        print(f"answered in {time.monotonic() - started:.1f}s", flush=True)
    message = {"role": "assistant", "content": json.dumps(answer, ensure_ascii=False)}
    return {
        "object": "chat.completion",
        "created": int(time.time()),
        "model": CLAUDE_MODEL,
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
            except Exception as exc:
                print(f"error: {exc}", flush=True)
                self.error(502, str(exc))
            finally:
                places.release()

    def log_message(self, format, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
