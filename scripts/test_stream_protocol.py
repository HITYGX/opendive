#!/usr/bin/env python3
"""Exercise the Swift client's real HTTP path using only a loopback fixture."""
import json
import os
from pathlib import Path
import subprocess
import threading
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

document = '{"actions":[{"type":"key","value":"tab"}],"result":{"done":true,"summary":"fixture"}}'
fixtures = {
    "stream": document,
    "nested": document.replace('"actions":[{', '"actions":[[{').replace('}],"result"', '}]],"result"'),
    "rejectOptions": document,
    "array": document,
    "messageArray": document,
    "partial": '{"actions":[{"type":"key","value":"tab"}],"result":{"done":"yes"}}',
    "buffered": document,
    "legacy": 'ACTION {"type":"key","value":"tab"}\nEND {"done":true,"summary":"fixture"}\n',
}
requests = Counter()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        scenario = self.path.split("/")[1]
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests[scenario] += 1
        if '"result":' not in request["messages"][0]["content"]:
            self.send_error(400, "Expected the new protocol prompt")
            return
        if scenario == "rejectOptions":
            for option in ("response_format", "reasoning_effort"):
                if option in request:
                    data = json.dumps({"error": {"message": f"Unsupported parameter: {option}"}}).encode()
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
        else:
            assert request["reasoning_effort"] == "low"
            schema = request["response_format"]["json_schema"]
            assert schema["strict"] is True
            assert list(schema["schema"]["properties"]) == ["actions", "result"]
        text = fixtures[scenario]
        if scenario == "buffered":
            content_type = "application/json"
            body = json.dumps({"choices": [{"message": {"content": text}}]})
        else:
            content_type = "text/event-stream"
            chunks = (text[p:p + 3] for p in range(0, len(text), 3))
            def event(chunk):
                content = [{"type": "text", "text": chunk}] if scenario in {"array", "messageArray"} else chunk
                key = "message" if scenario == "messageArray" else "delta"
                return "data: " + json.dumps({"choices": [{key: {"content": content}}]}) + "\n\n"
            body = "".join(event(chunk) for chunk in chunks) + "data: [DONE]\n\n"
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(
                ["bash", "scripts/run_backend_tests.sh"],
                cwd=Path(__file__).resolve().parents[1],
                env={**os.environ, "OPENDIVE_PLAN_FIXTURE_URL": f"http://127.0.0.1:{server.server_port}"},
                check=True,
                timeout=120,
            )
            expected = Counter({case: 1 for case in fixtures})
            expected["rejectOptions"] = 4  # two 400s, successful retry, cached success
            if requests != expected:
                raise SystemExit(f"Expected one request per fixture, got {requests}")
        finally:
            server.shutdown()
