"""Text from the work iPhone to the PC's clipboard, over the LAN.

GET /  serves a page with a text box (bookmark it in Safari).
POST / takes the text, as a form field `text` (urlencoded or multipart, which
is what the Shortcuts action "Get Contents of URL" sends), as JSON
{"text": ...}, or as the raw body. The text goes to the Wayland clipboard,
a desktop notification and ~/.local/state/phone-text/inbox.log.

No authentication: the firewall opens the port on the wired LAN only.
"""

import email.parser
import email.policy
import json
import os
import subprocess
import sys
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

PORT = int(os.environ.get("PHONE_TEXT_PORT", "8765"))
MAX_BODY = 1 << 20
LOG = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "phone-text/inbox.log"

PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>To PC</title>
<style>
body{font:17px -apple-system,sans-serif;margin:16px;background:#111;color:#eee}
textarea{width:100%;box-sizing:border-box;height:50vh;font:inherit;padding:10px;
background:#222;color:#eee;border:1px solid #444;border-radius:10px}
button{width:100%;margin-top:12px;padding:14px;font:inherit;font-weight:600;
border:0;border-radius:10px;background:#0a84ff;color:#fff}
#s{margin-top:10px;text-align:center;min-height:1.2em}
</style></head><body>
<textarea id="t" placeholder="Text for the PC" autofocus></textarea>
<button id="b">Send to PC</button>
<div id="s"></div>
<script>
const t = document.getElementById("t"), s = document.getElementById("s");
document.getElementById("b").onclick = async () => {
  if (!t.value) return;
  s.textContent = "Sending...";
  try {
    const r = await fetch("/", {method: "POST", body: new URLSearchParams({text: t.value})});
    if (!r.ok) throw new Error(r.status + " " + await r.text());
    t.value = ""; s.textContent = "Sent \\u2713 (in the PC clipboard)";
  } catch (e) { s.textContent = "Failed: " + e.message; }
};
</script></body></html>
"""


def extract_text(ctype: str, body: bytes) -> str:
    mime = ctype.split(";")[0].strip().lower()
    if mime == "application/x-www-form-urlencoded":
        return parse_qs(body.decode("utf-8", "replace")).get("text", [""])[0]
    if mime == "multipart/form-data":
        msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
            b"Content-Type: " + ctype.encode() + b"\r\n\r\n" + body
        )
        parts = [p for p in msg.iter_parts()]
        named = [p for p in parts if p.get_param("name", header="content-disposition") == "text"]
        part = (named or parts or [None])[0]
        if part is None:
            return ""
        return part.get_payload(decode=True).decode(part.get_content_charset() or "utf-8", "replace")
    if mime == "application/json":
        data = json.loads(body)
        return data.get("text", "") if isinstance(data, dict) else str(data)
    return body.decode("utf-8", "replace")


def deliver(text: str, client: str) -> None:
    subprocess.run(["wl-copy", "--", text], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    preview = text if len(text) <= 300 else text[:300] + "…"
    subprocess.run(["notify-send", "--app-name=Phone", "From the iPhone (in clipboard)", preview], check=False)
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as f:
        f.write(f"--- {datetime.now().isoformat(timespec='seconds')} {client}\n{text}\n")


class Handler(BaseHTTPRequestHandler):
    def _reply(self, code: int, body: str, ctype: str = "text/plain; charset=utf-8") -> None:
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path in ("/", "/index.html"):
            self._reply(200, PAGE, "text/html; charset=utf-8")
        else:
            self._reply(404, "not found\n")

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            self._reply(413, "too large\n")
            return
        try:
            text = extract_text(self.headers.get("Content-Type", ""), self.rfile.read(length))
        except ValueError as e:
            self._reply(400, f"bad body: {e}\n")
            return
        if not text.strip():
            self._reply(400, "empty text\n")
            return
        try:
            deliver(text, self.client_address[0])
        except (OSError, subprocess.CalledProcessError) as e:
            self._reply(500, f"delivery failed: {e}\n")
            return
        self._reply(200, "ok\n")

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write(f"{self.client_address[0]} {fmt % args}\n")


def main() -> None:
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
