#!/usr/bin/env python3
"""Normalize Claude Code Anthropic requests before forwarding them to vLLM."""

from __future__ import annotations

import argparse
import functools
import http.client
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP_HEADERS = {
    "connection",
    "content-length",
    "host",
    "keep-alive",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
}

TOO_LARGE_RE = re.compile(
    r"maximum context length is (?P<max>\d+) tokens and your request has "
    r"(?P<input>\d+) input tokens",
    re.I,
)

DEFAULT_MAX_MODEL_LEN = 65536
DEFAULT_MAX_COMPLETION_TOKENS_CAP = 8192
MAX_COMPLETION_TOKENS_FLOOR = 2048


def positive_env(name: str) -> int | None:
    raw = os.environ.get(name)
    if not raw:
        return None
    value = int(raw)
    if value < 1:
        raise ValueError(f"{name} must be a positive integer")
    return value


def probe_max_model_len(upstream_port: int) -> int:
    with urllib.request.urlopen(
        f"http://127.0.0.1:{upstream_port}/v1/models", timeout=3
    ) as response:
        payload = json.load(response)
    value = int(payload["data"][0]["max_model_len"])
    if value < 1:
        raise ValueError("live max_model_len must be a positive integer")
    return value


@functools.lru_cache(maxsize=1)
def max_model_len() -> int:
    explicit = positive_env("VLLM_MAX_MODEL_LEN")
    if explicit is not None:
        print(
            f"max_model_len={explicit} source=VLLM_MAX_MODEL_LEN",
            file=sys.stderr,
        )
        return explicit
    try:
        live = probe_max_model_len(Handler.upstream_port)
    except (
        OSError,
        json.JSONDecodeError,
        KeyError,
        IndexError,
        TypeError,
        ValueError,
    ) as error:
        print(
            f"max_model_len={DEFAULT_MAX_MODEL_LEN} source=fallback "
            f"(live probe failed: {error})",
            file=sys.stderr,
        )
        return DEFAULT_MAX_MODEL_LEN
    print(f"max_model_len={live} source=live-probe", file=sys.stderr)
    return live


def min_completion_tokens() -> int:
    return max(1, int(os.environ.get("VLLM_MIN_COMPLETION_TOKENS") or "256"))


@functools.lru_cache(maxsize=1)
def max_completion_tokens() -> int:
    cap = (
        positive_env("VLLM_MAX_COMPLETION_TOKENS_CAP")
        or DEFAULT_MAX_COMPLETION_TOKENS_CAP
    )
    if cap < MAX_COMPLETION_TOKENS_FLOOR:
        raise ValueError(
            "VLLM_MAX_COMPLETION_TOKENS_CAP must be at least "
            f"{MAX_COMPLETION_TOKENS_FLOOR}"
        )
    explicit = positive_env("VLLM_MAX_COMPLETION_TOKENS")
    if explicit is None:
        requested = max_model_len() // 32
        source = "scaled-window"
    else:
        requested = explicit
        source = "VLLM_MAX_COMPLETION_TOKENS"
    resolved = min(cap, max(MAX_COMPLETION_TOKENS_FLOOR, requested))
    print(
        f"max_completion_tokens={resolved} source={source} cap={cap}",
        file=sys.stderr,
    )
    return resolved


def text_content(content: object) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            str(block.get("text", ""))
            for block in content
            if isinstance(block, dict) and block.get("type") == "text"
        )
    return str(content)


def estimate_input_tokens(payload: dict) -> int:
    """Overestimate prompt size so we clamp before vLLM rejects the request."""
    blob = json.dumps(
        {
            key: value
            for key, value in payload.items()
            if key not in {"max_tokens", "max_completion_tokens"}
        },
        separators=(",", ":"),
        ensure_ascii=False,
    )
    return max(1, (len(blob) + 2) // 3)


def requested_max_tokens(payload: dict) -> int:
    raw = payload.get("max_tokens", payload.get("max_completion_tokens"))
    try:
        return int(raw)
    except (TypeError, ValueError):
        return max_completion_tokens()


def clamp_max_tokens(payload: dict, input_tokens: int | None = None) -> dict:
    if input_tokens is None:
        input_tokens = estimate_input_tokens(payload)
    remaining = max_model_len() - input_tokens - 32
    budget = min(requested_max_tokens(payload), max_completion_tokens(), remaining)
    if remaining >= min_completion_tokens():
        budget = max(min_completion_tokens(), budget)
    else:
        budget = max(1, remaining)
    payload["max_tokens"] = budget
    if "max_completion_tokens" in payload:
        payload["max_completion_tokens"] = budget
    return payload


def normalize(raw: bytes) -> bytes:
    payload = json.loads(raw)
    messages = payload.get("messages")
    if isinstance(messages, list):
        system = [text_content(payload.get("system", ""))]
        retained = []
        for message in messages:
            if isinstance(message, dict) and message.get("role") == "system":
                system.append(text_content(message.get("content", "")))
            else:
                retained.append(message)
        if len(retained) != len(messages):
            payload["messages"] = retained
            payload["system"] = "\n\n".join(part for part in system if part)
    if isinstance(payload, dict):
        payload = clamp_max_tokens(payload)
    return json.dumps(payload, separators=(",", ":")).encode()


def parse_too_large(body: bytes) -> tuple[int, int] | None:
    match = TOO_LARGE_RE.search(body.decode("utf-8", "replace"))
    if not match:
        return None
    return int(match["max"]), int(match["input"])


def retry_body(original: bytes, input_tokens: int) -> bytes | None:
    try:
        payload = json.loads(original)
    except (json.JSONDecodeError, TypeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    return json.dumps(
        clamp_max_tokens(payload, input_tokens=input_tokens),
        separators=(",", ":"),
    ).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    upstream_port = 8000

    def log_message(self, fmt: str, *args: object) -> None:
        if os.environ.get("VLLM_PROXY_LOG"):
            super().log_message(fmt, *args)

    def do_GET(self) -> None:
        self.forward()

    def do_POST(self) -> None:
        self.forward()

    def _upstream(self, body: bytes, headers: dict[str, str]) -> http.client.HTTPResponse:
        upstream = http.client.HTTPConnection(
            "127.0.0.1", self.upstream_port, timeout=3600
        )
        self._upstream_conn = upstream
        upstream.request(self.command, self.path, body=body, headers=headers)
        return upstream.getresponse()

    def _relay_headers(self, response: http.client.HTTPResponse) -> None:
        self.send_response(response.status, response.reason)
        for key, value in response.getheaders():
            if key.lower() not in HOP_HEADERS:
                self.send_header(key, value)
        self.send_header("Connection", "close")
        self.end_headers()

    def _relay_body(self, response: http.client.HTTPResponse, prefix: bytes = b"") -> None:
        if prefix:
            self.wfile.write(prefix)
            self.wfile.flush()
        while chunk := response.read(65536):
            self.wfile.write(chunk)
            self.wfile.flush()

    def forward(self) -> None:
        length = int(self.headers.get("content-length", "0"))
        body = self.rfile.read(length) if length else b""
        original = body
        if self.command == "POST" and body:
            try:
                body = normalize(body)
                original = body
            except (json.JSONDecodeError, TypeError, ValueError):
                pass
        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in HOP_HEADERS
        }
        headers["Host"] = f"127.0.0.1:{self.upstream_port}"
        headers["Content-Length"] = str(len(body))
        self._upstream_conn = None
        try:
            response = self._upstream(body, headers)
            prefix = b""
            if (
                self.command == "POST"
                and response.status == 400
                and "messages" in self.path
            ):
                err = response.read()
                parsed = parse_too_large(err)
                self._upstream_conn.close()
                self._upstream_conn = None
                retried = retry_body(original, parsed[1]) if parsed else None
                if retried and retried != original:
                    headers["Content-Length"] = str(len(retried))
                    response = self._upstream(retried, headers)
                else:
                    self.send_response(400, "Bad Request")
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(err)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(err)
                    return
            self._relay_headers(response)
            self._relay_body(response, prefix)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            if self._upstream_conn is not None:
                self._upstream_conn.close()
            self.close_connection = True


def healthy(port: int) -> bool:
    try:
        with urllib.request.urlopen(
            f"http://127.0.0.1:{port}/health", timeout=1
        ) as response:
            return response.status == 200
    except (urllib.error.URLError, TimeoutError):
        return False


def listener_pids(port: int) -> list[int]:
    try:
        output = subprocess.check_output(
            ["ss", "-ltnp", f"sport = :{port}"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except (subprocess.CalledProcessError, FileNotFoundError):
        return []
    pids: list[int] = []
    for match in re.finditer(r"pid=(\d+)", output):
        pid = int(match.group(1))
        if pid not in pids:
            pids.append(pid)
    return pids


def stop_listener(port: int) -> None:
    for pid in listener_pids(port):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            continue
    for _ in range(30):
        if not listener_pids(port):
            return
        time.sleep(0.1)
    for pid in listener_pids(port):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            continue


def spawn_proxy(port: int, upstream_port: int) -> None:
    subprocess.Popen(
        [
            sys.executable,
            os.path.abspath(__file__),
            "--port",
            str(port),
            "--upstream-port",
            str(upstream_port),
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    for _ in range(30):
        if healthy(port):
            return
        time.sleep(0.1)
    print(f"ERROR: compatibility proxy did not start on :{port}", file=sys.stderr)
    raise SystemExit(1)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8002)
    parser.add_argument("--upstream-port", type=int, default=8000)
    parser.add_argument(
        "--print-config",
        action="store_true",
        help="Print resolved max-model and max-completion token counts.",
    )
    parser.add_argument("--ensure", action="store_true")
    parser.add_argument(
        "--restart",
        action="store_true",
        help="Replace a running proxy so clamp changes take effect.",
    )
    args = parser.parse_args()
    Handler.upstream_port = args.upstream_port
    if args.print_config:
        print(max_model_len(), max_completion_tokens())
        return 0
    if args.ensure:
        if args.restart or not healthy(args.port):
            if args.restart:
                stop_listener(args.port)
            spawn_proxy(args.port, args.upstream_port)
        return 0
    max_model_len()
    max_completion_tokens()
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
