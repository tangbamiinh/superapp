import copy
import importlib.util
import json
import os
import pathlib

import pytest


ROOT = pathlib.Path(__file__).resolve().parent
os.environ.setdefault("TABLE", "test-table")
os.environ.setdefault("CONTROL_TOKEN", "test-token")
os.environ.setdefault("IMAGE_IDENTIFIER", "test-image")
os.environ.setdefault("EXECUTION_ROLE_ARN", "test-role")
os.environ.setdefault("AWS_DEFAULT_REGION", "ap-southeast-1")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "test")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "test")

spec = importlib.util.spec_from_file_location(
    "remote_control_lambda", ROOT / "lambda_function.py"
)
lambda_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lambda_module)


class ConditionalFailure(Exception):
    response = {"Error": {"Code": "ConditionalCheckFailedException"}}


def _split_top_level(value):
    parts = []
    depth = 0
    start = 0
    for index, character in enumerate(value):
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
        elif character == "," and depth == 0:
            parts.append(value[start:index])
            start = index + 1
    parts.append(value[start:])
    return [part.strip() for part in parts if part.strip()]


class FakeTable:
    def __init__(self):
        self.items = {}

    def get_item(self, Key):
        item = self.items.get(Key["pk"])
        return {"Item": copy.deepcopy(item)} if item else {}

    def scan(self, **_):
        return {"Items": copy.deepcopy(list(self.items.values()))}

    def put_item(self, Item, ConditionExpression=None, **_):
        key = Item["pk"]
        existing = self.items.get(key)
        if ConditionExpression == "attribute_not_exists(pk)" and existing is not None:
            raise ConditionalFailure()
        self.items[key] = copy.deepcopy(Item)
        return {}

    def delete_item(
        self,
        Key,
        ConditionExpression=None,
        ExpressionAttributeNames=None,
        ExpressionAttributeValues=None,
    ):
        key = Key["pk"]
        existing = self.items.get(key)
        if ConditionExpression and existing and not self._condition(
            existing,
            ConditionExpression,
            ExpressionAttributeNames or {},
            ExpressionAttributeValues or {},
        ):
            raise ConditionalFailure()
        self.items.pop(key, None)
        return {}

    def update_item(
        self,
        Key,
        ConditionExpression=None,
        UpdateExpression="",
        ExpressionAttributeNames=None,
        ExpressionAttributeValues=None,
        ReturnValues=None,
    ):
        key = Key["pk"]
        names = ExpressionAttributeNames or {}
        values = ExpressionAttributeValues or {}
        existing = self.items.get(key)
        current = copy.deepcopy(existing) if existing else {}
        if ConditionExpression and existing and not self._condition(
            existing, ConditionExpression, names, values
        ):
            raise ConditionalFailure()
        if ConditionExpression and not existing:
            if "attribute_not_exists" not in ConditionExpression:
                raise ConditionalFailure()
        set_part, remove_part = (
            UpdateExpression.split(" REMOVE ", 1)
            if " REMOVE " in UpdateExpression
            else (UpdateExpression, "")
        )
        if set_part.startswith("SET "):
            for assignment in _split_top_level(set_part[4:]):
                left, right = assignment.split("=", 1)
                attr = names.get(left.strip(), left.strip())
                rhs = right.strip()
                if rhs.startswith("if_not_exists("):
                    inner = rhs[len("if_not_exists(") : -1]
                    attr_name, fallback = _split_top_level(inner)
                    existing_attr = names.get(attr_name, attr_name)
                    if current.get(existing_attr) is None:
                        current[attr] = values[fallback.strip()]
                    else:
                        current[attr] = current[existing_attr]
                elif rhs.startswith(":"):
                    current[attr] = values[rhs]
                else:
                    current[attr] = rhs
        if remove_part:
            for attr_name in remove_part.split(","):
                attr = names.get(attr_name.strip(), attr_name.strip())
                current.pop(attr, None)
        if current:
            self.items[key] = current
        result = {}
        if ReturnValues == "ALL_NEW":
            result["Attributes"] = copy.deepcopy(current)
        return result

    @staticmethod
    def _condition(item, expression, names, values):
        text = " ".join(expression.split())
        status_name = names.get("#s", "status")
        if text == "attribute_not_exists(pk)":
            return "pk" not in item
        if "attribute_not_exists(cancel_requested)" in text:
            return (
                item.get(status_name) == values[":starting"]
                and item.get("lock_id") == values[":lock"]
                and not item.get("cancel_requested", False)
            )
        if text == "#s = :starting AND lock_id = :lock":
            return (
                item.get(status_name) == values[":starting"]
                and item.get("lock_id") == values[":lock"]
            )
        if text == "#s = :active AND microvm_id = :microvm":
            return (
                item.get(status_name) == values[":active"]
                and item.get("microvm_id") == values[":microvm"]
            )
        if text == "#s = :active":
            return item.get(status_name) == values[":active"]
        if text == "#s = :stopping AND stop_after = :after":
            return (
                item.get(status_name) == values[":stopping"]
                and item.get("stop_after") == values[":after"]
            )
        raise AssertionError(f"unhandled condition: {text}")


class NotFound(Exception):
    response = {"Error": {"Code": "ResourceNotFoundException"}}


class FakeMicrovm:
    def __init__(self):
        self.counter = 0
        self.microvms = {}
        self.calls = []
        self.last_run_kwargs = None
        self.last_token_kwargs = None
        self.run_by_token = {}

    def run_microvm(self, **kwargs):
        self.last_run_kwargs = kwargs
        token = kwargs.get("clientToken")
        if token and token in self.run_by_token:
            return copy.deepcopy(self.run_by_token[token])
        self.counter += 1
        microvm_id = f"microvm-{self.counter}"
        self.microvms[microvm_id] = {
            "microvmId": microvm_id,
            "state": "RUNNING",
            "endpoint": f"{microvm_id}.example",
        }
        result = {
            "microvmId": microvm_id,
            "state": "STARTING",
            "endpoint": f"{microvm_id}.example",
        }
        if token:
            self.run_by_token[token] = copy.deepcopy(result)
        self.calls.append(("run", microvm_id))
        return result

    def get_microvm(self, microvmIdentifier):
        item = self.microvms.get(microvmIdentifier)
        if item is None:
            raise NotFound()
        return copy.deepcopy(item)

    def create_microvm_auth_token(self, microvmIdentifier, **kwargs):
        self.last_token_kwargs = kwargs
        if getattr(self, "token_error", None):
            raise self.token_error
        return {
            "authToken": "token-" + microvmIdentifier,
            "header": "X-aws-proxy-auth",
        }

    def terminate_microvm(self, microvmIdentifier):
        self.calls.append(("terminate", microvmIdentifier))
        item = self.microvms.get(microvmIdentifier)
        if item is None:
            raise NotFound()
        item["state"] = "TERMINATED"


class FakeContext:
    def __init__(self, request_id="request-1"):
        self.aws_request_id = request_id


@pytest.fixture(autouse=True)
def reset_lambda(monkeypatch):
    lambda_module.table = FakeTable()
    lambda_module.lm = FakeMicrovm()
    lambda_module.START_WAIT_SECONDS = 1
    lambda_module.START_LOCK_SECONDS = 210
    lambda_module.EXPORT_GRACE_SECONDS = 75
    lambda_module.WAIT_POLL_SECONDS = 0.01
    lambda_module.CANCEL_POLL_SECONDS = 0.01
    lambda_module.TOKEN = "test-token"


def make_event(method, path, body=None, query=None):
    import json

    return {
        "headers": {"authorization": "Bearer test-token"},
        "rawPath": path,
        "requestContext": {"http": {"method": method}},
        "body": json.dumps(body or {}),
        "queryStringParameters": query or {},
        "isBase64Encoded": False,
    }


def body_of(response):
    import json

    return json.loads(response["body"])


def test_start_success_persists_claim_and_token():
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-1"}),
        FakeContext(),
    )
    assert response["statusCode"] == 200
    body = body_of(response)
    assert body["reused"] is False
    assert body["microvm_id"] == "microvm-1"
    assert body["state"] == "RUNNING"
    assert body["expires_at"] > body["started_at"]
    record = lambda_module.table.items["workspace#ws-1"]
    assert record["status"] == "ACTIVE"
    assert record["microvm_id"] == "microvm-1"
    assert record["expires_at"] > record["started_at"]
    assert lambda_module.lm.last_token_kwargs == {
        "expirationInMinutes": 60,
        "allowedPorts": [{"port": 8080}],
    }
    run_kwargs = lambda_module.lm.last_run_kwargs
    assert run_kwargs["idlePolicy"]["autoResumeEnabled"] is True
    assert run_kwargs["ingressNetworkConnectors"]
    assert run_kwargs["egressNetworkConnectors"]
    assert "runHookPayload" in run_kwargs
    assert run_kwargs["clientToken"] == "request-1"
    payload = json.loads(run_kwargs["runHookPayload"])
    assert payload["workspace_id"] == "ws-1"
    assert payload["requested_at"] == record["started_at"]


def test_start_timeout_terminates_microvm_and_clears_claim():
    lambda_module.START_WAIT_SECONDS = 0
    lambda_module.lm.microvms["unused"] = {}
    original_run = lambda_module.lm.run_microvm

    def run_with_starting(**kwargs):
        result = original_run(**kwargs)
        lambda_module.lm.microvms[result["microvmId"]]["state"] = "STARTING"
        return result

    lambda_module.lm.run_microvm = run_with_starting
    response = lambda_module.handler(
        make_event(
            "POST",
            "/session",
            {"workspace_id": "ws-timeout", "max_duration_seconds": 3600},
        ),
        FakeContext(),
    )
    assert response["statusCode"] == 504
    assert body_of(response)["error"] == "session_start_timeout"
    assert ("terminate", "microvm-1") in lambda_module.lm.calls
    assert "workspace#ws-timeout" not in lambda_module.table.items


def test_missing_microvm_id_keeps_claim_and_sweep_recovers_it():
    original_run = lambda_module.lm.run_microvm

    def run_without_id(**kwargs):
        lambda_module.lm.last_run_kwargs = kwargs
        return {}

    lambda_module.lm.run_microvm = run_without_id
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-orphan"}),
        FakeContext("claim-orphan"),
    )
    assert response["statusCode"] == 500
    record = lambda_module.table.items["workspace#ws-orphan"]
    assert record["status"] == "STARTING"
    assert record["lock_id"] == "claim-orphan"
    assert "microvm_id" not in record

    lambda_module.lm.run_microvm = original_run
    lambda_module.lm.run_by_token["claim-orphan"] = {
        "microvmId": "microvm-orphan",
        "state": "STARTING",
        "endpoint": "orphan.example",
    }
    lambda_module.lm.microvms["microvm-orphan"] = {
        "microvmId": "microvm-orphan",
        "state": "STARTING",
        "endpoint": "orphan.example",
    }
    record["lock_expires_at"] = 1
    result = lambda_module.handler(
        {"internal_action": "sweep", "source": "kelivo-control-schedule"},
        FakeContext(),
    )
    assert result == {"ok": True, "checked": 1, "cleaned": 1}
    assert lambda_module.lm.last_run_kwargs["clientToken"] == "claim-orphan"
    payload = json.loads(lambda_module.lm.last_run_kwargs["runHookPayload"])
    assert payload["requested_at"] == record["started_at"]
    assert ("terminate", "microvm-orphan") in lambda_module.lm.calls
    assert "workspace#ws-orphan" not in lambda_module.table.items


def test_sweep_cleans_expired_stopping_session():
    lambda_module.table.items["workspace#ws-sweep"] = {
        "pk": "workspace#ws-sweep",
        "workspace_id": "ws-sweep",
        "status": "STOPPING",
        "microvm_id": "microvm-sweep",
        "stop_after": 1,
    }
    lambda_module.lm.microvms["microvm-sweep"] = {
        "microvmId": "microvm-sweep",
        "state": "RUNNING",
        "endpoint": "sweep.example",
    }
    checked, cleaned = lambda_module.sweep_sessions()
    assert (checked, cleaned) == (1, 1)
    assert ("terminate", "microvm-sweep") in lambda_module.lm.calls
    assert "workspace#ws-sweep" not in lambda_module.table.items


def test_run_failure_removes_start_claim():
    def fail_run(**_):
        raise RuntimeError("capacity unavailable")

    lambda_module.lm.run_microvm = fail_run
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-run-fail"}),
        FakeContext(),
    )
    assert response["statusCode"] == 500
    assert body_of(response)["error"] == "session_start_failed"
    assert "workspace#ws-run-fail" not in lambda_module.table.items


def test_token_failure_terminates_fresh_microvm():
    lambda_module.lm.token_error = RuntimeError("token service down")
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-token"}),
        FakeContext(),
    )
    assert response["statusCode"] == 500
    assert body_of(response)["error"] == "session_token_failed"
    assert ("terminate", "microvm-1") in lambda_module.lm.calls
    assert "workspace#ws-token" not in lambda_module.table.items


def test_status_transient_error_does_not_delete_active_session():
    lambda_module.table.items["workspace#ws-status"] = {
        "pk": "workspace#ws-status",
        "workspace_id": "ws-status",
        "status": "ACTIVE",
        "microvm_id": "microvm-active",
        "started_at": 1,
        "expires_at": 9999999999,
    }
    lambda_module.lm.microvms["microvm-active"] = {
        "microvmId": "microvm-active",
        "state": "RUNNING",
        "endpoint": "ep.example",
    }

    def fail_get(**_):
        raise RuntimeError("temporary API error")

    lambda_module.lm.get_microvm = fail_get
    response = lambda_module.handler(
        make_event("GET", "/session", query={"workspace_id": "ws-status"}),
        FakeContext(),
    )
    assert response["statusCode"] == 503
    assert body_of(response)["error"] == "session_status_unavailable"
    assert "workspace#ws-status" in lambda_module.table.items
    assert not any(call[0] == "terminate" for call in lambda_module.lm.calls)


def test_start_reuse_transient_error_keeps_active_session():
    lambda_module.table.items["workspace#ws-reuse"] = {
        "pk": "workspace#ws-reuse",
        "workspace_id": "ws-reuse",
        "status": "ACTIVE",
        "microvm_id": "microvm-reuse",
        "started_at": 1,
        "expires_at": 9999999999,
    }
    lambda_module.lm.microvms["microvm-reuse"] = {
        "microvmId": "microvm-reuse",
        "state": "RUNNING",
        "endpoint": "ep.example",
    }

    def fail_get(**_):
        raise RuntimeError("temporary API error")

    lambda_module.lm.get_microvm = fail_get
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-reuse"}),
        FakeContext(),
    )
    assert response["statusCode"] == 503
    assert body_of(response)["error"] == "session_status_unavailable"
    assert lambda_module.table.items["workspace#ws-reuse"]["status"] == "ACTIVE"
    assert not any(call[0] == "terminate" for call in lambda_module.lm.calls)


def test_stop_during_start_cancels_instead_of_resurrecting():
    original_run = lambda_module.lm.run_microvm

    def run_then_stop(**kwargs):
        result = original_run(**kwargs)
        stop_response = lambda_module.stop_session(
            make_event("POST", "/session/stop", {"workspace_id": "ws-cancel"})
        )
        assert stop_response["statusCode"] == 200
        return result

    lambda_module.lm.run_microvm = run_then_stop
    response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-cancel"}),
        FakeContext(),
    )
    assert response["statusCode"] == 409
    assert body_of(response)["error"] == "session_start_cancelled"
    assert ("terminate", "microvm-1") in lambda_module.lm.calls
    assert "workspace#ws-cancel" not in lambda_module.table.items


def test_stop_marks_stopping_and_waits_for_export_grace():
    start_response = lambda_module.handler(
        make_event("POST", "/session", {"workspace_id": "ws-stop"}),
        FakeContext(),
    )
    assert start_response["statusCode"] == 200
    stop_response = lambda_module.stop_session(
        make_event("POST", "/session/stop", {"workspace_id": "ws-stop"})
    )
    stop_body = body_of(stop_response)
    assert stop_body["stopping"] is True
    assert stop_body["stop_after"] > 0
    assert not any(call[0] == "terminate" for call in lambda_module.lm.calls)
    record = lambda_module.table.items["workspace#ws-stop"]
    assert record["status"] == "STOPPING"

    early = lambda_module.status_session(
        make_event("GET", "/session", query={"workspace_id": "ws-stop"})
    )
    assert early["statusCode"] == 200
    assert body_of(early)["active"] is True
    assert body_of(early)["stopping"] is True
    assert not any(call[0] == "terminate" for call in lambda_module.lm.calls)

    lambda_module.table.items["workspace#ws-stop"]["stop_after"] = 1
    final = lambda_module.status_session(
        make_event("GET", "/session", query={"workspace_id": "ws-stop"})
    )
    assert final["statusCode"] == 200
    assert body_of(final)["active"] is False
    assert ("terminate", "microvm-1") in lambda_module.lm.calls
    assert "workspace#ws-stop" not in lambda_module.table.items


def test_stopped_session_cleans_up_on_later_status():
    lambda_module.table.items["workspace#ws-grace"] = {
        "pk": "workspace#ws-grace",
        "workspace_id": "ws-grace",
        "status": "ACTIVE",
        "microvm_id": "microvm-grace",
        "started_at": 1,
        "expires_at": 9999999999,
    }
    lambda_module.lm.microvms["microvm-grace"] = {
        "microvmId": "microvm-grace",
        "state": "RUNNING",
        "endpoint": "ep.example",
    }
    stop_response = lambda_module.stop_session(
        make_event("POST", "/session/stop", {"workspace_id": "ws-grace"})
    )
    assert body_of(stop_response)["stopping"] is True
    lambda_module.table.items["workspace#ws-grace"]["stop_after"] = 1
    status_response = lambda_module.status_session(
        make_event("GET", "/session", query={"workspace_id": "ws-grace"})
    )
    assert body_of(status_response)["active"] is False
    assert ("terminate", "microvm-grace") in lambda_module.lm.calls
