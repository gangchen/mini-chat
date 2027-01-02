import json
import os
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from time import monotonic, sleep

codex = os.environ.get("MINI_CHAT_CODEX_BINARY") or shutil.which("codex")
if not codex:
    raise SystemExit("Install Codex CLI or set MINI_CHAT_CODEX_BINARY to its executable path.")
model = "gpt-5.4-mini"


def fixture_png():
    def chunk(kind, payload):
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\x00\x20\x80\xff")) + chunk(b"IEND", b""))


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"object": "list", "data": [{"id": model, "object": "model", "owned_by": "fixture"}]}).encode())

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        if self.path == "/v1/responses/compact":
            body = {
                "id": "resp_fixture_compact",
                "object": "response.compaction",
                "created_at": 1,
                "output": [{"type": "compaction", "encrypted_content": "fixture-compact-result"}],
                "usage": {"input_tokens": 5, "output_tokens": 2, "total_tokens": 7},
            }
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(body).encode())
            return
        assert self.path == "/v1/responses", self.path
        inputs = payload.get("input", [])
        user_text = [
            " ".join(part.get("text", "") for part in item.get("content", []))
            for item in inputs if item.get("role") == "user" and isinstance(item.get("content"), list)
        ]
        image_parts = [
            part for item in inputs if item.get("role") == "user" and isinstance(item.get("content"), list)
            for part in item["content"] if part.get("type") == "input_image"
        ]
        mixed_attachment = any("Fixture attachments test" in text for text in user_text)
        steering = any("Fixture steering test" in text for text in user_text)
        follow_up = any("Fixture immediate follow-up" in text for text in user_text)
        tool_name = {
            "Fixture approval test": "approve",
            "Fixture structured question": "question",
            "Fixture request permission test": "permission",
            "Fixture reuse permission test": "reuse",
            "Fixture full access test": "full",
        }.get(user_text[-1] if user_text else "")
        if mixed_attachment:
            tool_name = "attachment"
        if mixed_attachment or image_parts:
            if not any(str(part.get("image_url", "")).startswith("data:image/") for part in image_parts):
                self.send_error(422, "Expected an image payload")
                return
        second_thread = user_text and "Second live thread" in user_text[-1]
        burst = user_text and user_text[-1] == "Fixture streaming burst"
        parallel = user_text and user_text[-1] == "Fixture reply during burst"
        call_id = f"call_mini_chat_{tool_name}"
        tool_output = any(item.get("call_id") == call_id
                              and item.get("type") == "function_call_output" for item in inputs)
        if not tool_name and not burst and not parallel:
            started = "started-steer" if steering else "started-second" if second_thread else "started"
            release = "release-steer" if steering else "release"
            (self.server.state / started).touch()
            deadline = monotonic() + 10
            while not (self.server.state / release).exists():
                if monotonic() > deadline:
                    self.send_error(504)
                    return
                sleep(0.025)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        text = "Second response after client disconnect" if second_thread else "Response after client disconnect"
        if burst:
            text = "a" * 5000
        elif parallel:
            text = "Reply while the other turn is streaming"
        if follow_up:
            text = "Immediate follow-up seen"
        if tool_name == "question" and tool_output:
            answer = next(item for item in inputs if item.get("call_id") == call_id
                          and item.get("type") == "function_call_output")
            assert "Confirmed" in str(answer), "Structured answer did not reach the model"
            text = "Structured answer received"

        if mixed_attachment and tool_output:
            results = [item for item in inputs if item.get("call_id") == call_id and item.get("type") == "function_call_output"]
            assert "mini-chat file payload" in str(results) and "changed after attaching" not in str(results)
            text = "Attachment image and file reached Codex"
        elif image_parts and not mixed_attachment:
            text = "Image-only attachment reached Codex"
        message = {
            "id": "msg_fixture", "type": "message", "role": "assistant", "status": "completed",
            "content": [{"type": "output_text", "text": text, "annotations": []}]
        }
        response = {
            "id": "resp_fixture", "object": "response", "model": model, "status": "completed",
            "output": [message], "usage": {"input_tokens": 5, "output_tokens": 4, "total_tokens": 9}
        }
        events = [
            ("response.created", {"response": {**response, "status": "in_progress", "output": []}}),
            ("response.output_item.added", {"output_index": 0, "item": {**message, "status": "in_progress", "content": []}}),
            ("response.output_text.delta", {"item_id": "msg_fixture", "output_index": 0, "content_index": 0, "delta": text}),
            ("response.output_item.done", {"output_index": 0, "item": message}),
            ("response.completed", {"response": response}),
        ]
        if burst:
            delta = ("response.output_text.delta", {"item_id": "msg_fixture", "output_index": 0,
                                                   "content_index": 0, "delta": "a"})
            events[2:3] = [delta] * len(text)
        if tool_name and not tool_output:
            function = "exec_command"
            if tool_name == "approve":
                arguments = {
                    "cmd": "printf 'approved\\n' > approved-once.txt",
                    "sandbox_permissions": "require_escalated",
                    "justification": "Exercise one-time approval with a harmless fixture command."
                }
            elif tool_name == "question":
                function = "request_user_input"
                arguments = {"questions": [{
                    "id": "choice", "header": "Choice", "question": "Which option should I use?",
                    "options": [{"label": "Confirmed", "description": "Use option A"},
                                {"label": "Later", "description": "Use option B"}]
                }]}
            elif tool_name == "permission":
                function = "request_permissions"
                arguments = {
                    "permissions": {"file_system": {"write": [str(self.server.state / "session-granted.txt")]}},
                    "reason": "Exercise session permission on a single fixture file."
                }
            elif tool_name == "reuse":
                arguments = {"cmd": "printf 'session access\\n' > ../session-granted.txt"}
            elif tool_name == "attachment":
                reference = next(line for text in user_text for line in text.splitlines()
                                 if line.startswith('- "notes with spaces %.txt": '))
                path = Path(json.loads(reference.split(": ", 1)[1]))
                assert path.is_relative_to(self.server.state / "Library/Application Support/Mini Chat Attachments")
                arguments = {"cmd": "/bin/cat " + shlex.quote(str(path))}
            else:
                arguments = {"cmd": "printf 'full access\\n' > ../full-access-grant.txt"}
            command = {
                "id": f"fc_mini_chat_{tool_name}", "type": "function_call", "status": "completed",
                "call_id": call_id, "name": function,
                "arguments": json.dumps(arguments),
            }
            response["id"] = f"resp_mini_chat_{tool_name}"
            response["output"] = [command]
            events = [
                ("response.created", {"response": {**response, "status": "in_progress", "output": []}}),
                ("response.output_item.added", {"output_index": 0, "item": command}),
                ("response.output_item.done", {"output_index": 0, "item": command}),
                ("response.completed", {"response": response}),
            ]
        for n, (kind, fields) in enumerate(events):
            if burst and kind == "response.output_item.done":
                self.wfile.flush()
                (self.server.state / "burst-written").touch()
                deadline = monotonic() + 10
                while not (self.server.state / "release-burst").exists():
                    if monotonic() > deadline:
                        return
                    sleep(0.025)
            event = json.dumps({"type": kind, "sequence_number": n, **fields})
            self.wfile.write(f"event: {kind}\ndata: {event}\n\n".encode())
        self.wfile.flush()


with tempfile.TemporaryDirectory(prefix="mc-", dir=os.environ.get("MINI_CHAT_FIXTURE_TMP", "/tmp")) as directory:
    (Path(directory) / "fixture-image.png").write_bytes(fixture_png())
    socket = str(Path(directory) / "codex.sock")
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "CODEX_HOME": directory, "NO_PROXY": "127.0.0.1,localhost"}
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as fake_api:
        fake_api.state = Path(directory)
        threading.Thread(target=fake_api.serve_forever, daemon=True).start()
        provider = f'model_providers.fixture={{ name="fixture", base_url="http://127.0.0.1:{fake_api.server_port}/v1", wire_api="responses" }}'
        with open(Path(directory) / "server.log", "w+") as log:
            server = subprocess.Popen(
                [codex, "app-server", "--listen", f"unix://{socket}", "-c", 'model_provider="fixture"',
                 "-c", provider, "-c", f'model="{model}"', "-c", "analytics.enabled=false",
                 "-c", "features.request_permissions_tool=true",
                 "-c", "features.default_mode_request_user_input=true"],
                stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=env,
            )
            try:
                deadline = monotonic() + 5
                while not Path(socket).exists() and monotonic() < deadline and server.poll() is None:
                    sleep(0.025)
                if not Path(socket).exists():
                    log.seek(0)
                    raise RuntimeError(log.read()[-800:])
                result = subprocess.run([sys.argv[1], socket, directory], capture_output=True, text=True, timeout=25)
                print(result.stdout, end="")
                if result.returncode:
                    print(result.stderr[:2500] if result.stderr else "ProtocolProbe failed")
                    raise SystemExit(result.returncode)
            finally:
                server.terminate()
                try:
                    server.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait(timeout=2)
