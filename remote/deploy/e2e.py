#!/usr/bin/env python3
"""Run live end-to-end checks against a deployed remote workspace stack."""

import base64
import json
import os
import sys
import time
import urllib.parse
from pathlib import Path

import requests
import websocket

STATE = Path(__file__).resolve().parent / ".state" / "state.json"
state = json.loads(STATE.read_text())
CONTROL_URL = os.environ.get("CONTROL_URL", state.get("function_url") or state["control_url"]).rstrip("/")
CONTROL_TOKEN = os.environ.get("CONTROL_TOKEN", state["control_token"])
WORKSPACE = os.environ.get("REMOTE_WORKSPACE_ID", "e2e-workspace")


def check(condition, message):
    if not condition:
        raise AssertionError(message)
    print("PASS", message)


def control(method, path, body=None):
    response = requests.request(
        method,
        CONTROL_URL + path,
        headers={
            "Authorization": f"Bearer {CONTROL_TOKEN}",
            "Content-Type": "application/json",
        },
        json=body,
        timeout=120,
    )
    print(method, path, response.status_code, response.text[:300])
    check(
        response.ok,
        f"control {method} {path} returns {response.status_code}",
    )
    return response.json()


def stop_session_and_wait():
    deadline = time.time() + 150
    while True:
        result = control("POST", "/session/stop", {"workspace_id": WORKSPACE})
        if result.get("stopped") is True:
            return result
        check(time.time() < deadline, "control stop completes")
        stop_after = result.get("stop_after")
        delay = 5
        if isinstance(stop_after, (int, float)):
            delay = max(1, min(10, stop_after - time.time() + 1))
        time.sleep(delay)


def start_session():
    session = control("POST", "/session", {"workspace_id": WORKSPACE})
    endpoint = session.get("endpoint", "")
    if endpoint and not endpoint.startswith(("http://", "https://")):
        endpoint = "https://" + endpoint
    session["endpoint"] = endpoint
    token = session.get("auth_token")
    header = session.get("header")
    if isinstance(token, dict) and token:
        header = next(iter(token))
        token = token[header]
    session["header"] = header or "X-aws-proxy-auth"
    session["auth_token"] = token
    return session


def data_headers(session):
    return {session["header"]: session["auth_token"]}


def url(session, path):
    return session["endpoint"].rstrip("/") + path


def wait_health(session):
    for attempt in range(90):
        try:
            response = requests.get(
                url(session, "/health"),
                headers=data_headers(session),
                timeout=10,
            )
            if response.ok:
                check(response.json().get("version") == "2.0.0", "agent health")
                return
        except requests.RequestException:
            pass
        time.sleep(2)
    raise AssertionError("agent health did not become ready")


def raw_write(session, path, payload):
    response = requests.post(
        url(session, "/files/write?path=" + urllib.parse.quote(path, safe="/")),
        headers=data_headers(session),
        data=payload,
        timeout=30,
    )
    check(response.ok, f"write {path}")
    return response.json()


def read(session, path):
    response = requests.get(
        url(session, "/files/read?path=" + urllib.parse.quote(path, safe="/")),
        headers=data_headers(session),
        timeout=30,
    )
    check(response.ok, f"read {path}")
    return response.content


def exec_ws(session, start_frame, frames=(), timeout=60):
    ws_url = session["endpoint"].replace("https://", "wss://").replace(
        "http://", "ws://"
    ).rstrip("/") + "/exec"
    ws = websocket.create_connection(
        ws_url,
        header=[f"{session['header']}: {session['auth_token']}"],
        timeout=timeout,
    )
    try:
        ws.send(json.dumps(start_frame))
        for frame in frames:
            ws.send(json.dumps(frame))
        results = []
        while True:
            message = ws.recv()
            frame = json.loads(message)
            results.append(frame)
            if frame.get("type") in ("exit", "error"):
                return results
    finally:
        ws.close()


def pty_check(session):
    ws_url = session["endpoint"].replace("https://", "wss://").replace(
        "http://", "ws://"
    ).rstrip("/") + "/pty?cwd=/workspace&cols=80&rows=24"
    ws = websocket.create_connection(
        ws_url,
        header=[f"{session['header']}: {session['auth_token']}"],
        timeout=30,
    )
    output = b""
    try:
        ws.send_binary(b"echo PTY_READY\n")
        deadline = time.time() + 30
        while time.time() < deadline and b"PTY_READY" not in output:
            try:
                data = ws.recv()
            except Exception:
                break
            if isinstance(data, bytes):
                output += data
            elif isinstance(data, str):
                output += data.encode()
        check(b"PTY_READY" in output, "PTY input and output")
        ws.send(json.dumps({"type": "resize", "cols": 100, "rows": 30}))
    finally:
        ws.close()


def main():
    sessions = []
    try:
        # Start and reuse.
        first = start_session()
        sessions.append(first)
        wait_health(first)
        reused = start_session()
        sessions.append(reused)
        check(
            reused.get("microvm_id") == first.get("microvm_id"),
            "control reuses active session",
        )

        for old_path in (
            "/workspace/e2e",
            "/workspace/e2e.zip",
            "/workspace/persist.txt",
            "/chat/persist.txt",
        ):
            requests.post(
                url(first, "/files/delete"),
                headers=data_headers(first),
                json={"path": old_path},
                timeout=30,
            )

        seed = b"package main\n// NEEDLE_MARKER\n"
        raw_write(first, "/workspace/e2e/main.go", seed)
        raw_write(first, "/workspace/e2e/second.go", b"package e2e\n")
        check(read(first, "/workspace/e2e/main.go") == seed, "raw file round trip")
        ranged = requests.get(
            url(first, "/files/read?path=/workspace/e2e/main.go&offset=8&limit=6"),
            headers=data_headers(first),
            timeout=30,
        )
        check(ranged.content == b"main\n/", "ranged file read")

        listing = requests.get(
            url(first, "/files/list?path=/workspace/e2e"),
            headers=data_headers(first),
            timeout=30,
        )
        listing_items = listing.json().get("items", []) if listing.ok else []
        print("LISTING", listing.status_code, listing.text[:500])
        check(listing.ok and len(listing_items) == 2, "directory listing")
        check(
            requests.post(
                url(first, "/files/mkdir"),
                headers=data_headers(first),
                json={"path": "/workspace/e2e/sub"},
                timeout=30,
            ).ok,
            "create directory",
        )
        check(
            requests.post(
                url(first, "/files/copy"),
                headers=data_headers(first),
                json={
                    "from": "/workspace/e2e/main.go",
                    "to": "/workspace/e2e/sub/copied.go",
                },
                timeout=30,
            ).ok,
            "copy file",
        )
        check(
            requests.post(
                url(first, "/files/rename"),
                headers=data_headers(first),
                json={
                    "from": "/workspace/e2e/second.go",
                    "to": "/workspace/e2e/renamed.go",
                },
                timeout=30,
            ).ok,
            "rename file",
        )
        check(
            requests.post(
                url(first, "/files/glob"),
                headers=data_headers(first),
                json={"pattern": "**/*.go", "path": "/workspace/e2e"},
                timeout=30,
            ).json()["matches"]
            == [
                "/workspace/e2e/main.go",
                "/workspace/e2e/renamed.go",
                "/workspace/e2e/sub/copied.go",
            ],
            "glob result",
        )
        grep = requests.post(
            url(first, "/files/grep"),
            headers=data_headers(first),
            json={"pattern": "NEEDLE_", "path": "/workspace/e2e"},
            timeout=30,
        ).json()
        check(
            grep["matches"][0]["path"] == "/workspace/e2e/main.go"
            and grep["matches"][0]["line_number"] == 2,
            "grep result",
        )
        zip_result = requests.post(
            url(first, "/files/zip"),
            headers=data_headers(first),
            json={
                "path": "/workspace/e2e",
                "dest": "/workspace/e2e.zip",
            },
            timeout=60,
        )
        check(zip_result.ok and zip_result.json()["bytes"] > 0, "zip result")
        check(
            requests.get(
                url(first, "/files/stat?path=" + urllib.parse.quote("/skills")),
                headers=data_headers(first),
                timeout=30,
            ).status_code
            in (400, 403),
            "agent rejects skills root",
        )
        check(
            requests.post(
                url(first, "/files/delete"),
                headers=data_headers(first),
                json={"path": "/workspace/e2e/sub/copied.go"},
                timeout=30,
            ).ok,
            "delete file",
        )
        deleted = requests.get(
            url(first, "/files/stat?path=/workspace/e2e/sub/copied.go"),
            headers=data_headers(first),
            timeout=30,
        )
        check(not deleted.json()["exists"], "deleted file is absent")

        # Exec: normal, stdin, timeout.
        result = exec_ws(
            first,
            {
                "type": "start",
                "command": "printf 'OUT'; printf 'ERR' >&2; exit 7",
                "cwd": "/workspace",
            },
        )
        exit_frame = result[-1]
        check(exit_frame.get("exit_code") == 7, "exec exit code")
        stdout = "".join(
            base64.b64decode(f["data"]).decode()
            for f in result
            if f.get("type") == "output" and f.get("stream") == "stdout"
        )
        stderr = "".join(
            base64.b64decode(f["data"]).decode()
            for f in result
            if f.get("type") == "output" and f.get("stream") == "stderr"
        )
        check(stdout == "OUT" and stderr == "ERR", "exec stdout and stderr")

        stdin_result = exec_ws(
            first,
            {
                "type": "start",
                "command": "cat",
                "cwd": "/workspace",
                "keep_stdin_open": True,
            },
            [
                {
                    "type": "stdin",
                    "data": base64.b64encode(b"STDIN_OK\n").decode(),
                },
                {"type": "stdin_close"},
            ],
        )
        stdin_out = "".join(
            base64.b64decode(f["data"]).decode()
            for f in stdin_result
            if f.get("type") == "output" and f.get("stream") == "stdout"
        )
        check("STDIN_OK" in stdin_out, "exec stdin")

        timeout_result = exec_ws(
            first,
            {
                "type": "start",
                "command": "sleep 5",
                "cwd": "/workspace",
                "timeout_seconds": 1,
            },
        )
        check(
            timeout_result[-1].get("timed_out") is True,
            "exec timeout flag",
        )
        pty_check(first)

        # Persistence across termination/replacement. S3 export is asynchronous.
        marker = b"survives-s3-files"
        raw_write(first, "/workspace/persist.txt", marker)
        time.sleep(75)
        stop = stop_session_and_wait()
        check(stop.get("stopped") is True, "control stop session")
        sessions.clear()
        second = start_session()
        sessions.append(second)
        wait_health(second)
        check(
            read(second, "/workspace/persist.txt") == marker,
            "workspace file survives replacement",
        )
        chat_path = "/chat/persist.txt"
        raw_write(second, chat_path, marker)
        check(read(second, chat_path) == marker, "chat path write and read")
        print("ALL E2E CHECKS PASSED")
    finally:
        for session in sessions:
            try:
                stop_session_and_wait()
            except Exception as error:
                print("cleanup stop failed:", error)
            break


if __name__ == "__main__":
    main()
