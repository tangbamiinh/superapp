import base64
import json
import os
import re
import time
from decimal import Decimal

import boto3


WORKSPACE_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
ACTIVE_STATES = {"RUNNING", "SUSPENDED", "STARTING", "SUSPENDING", "RESUMING"}
ENDED_STATES = {"TERMINATED", "TERMINATING", "STOPPED", "FAILED"}


def _dec(value):
    if isinstance(value, Decimal):
        return int(value) if value % 1 == 0 else float(value)
    if isinstance(value, dict):
        return {key: _dec(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_dec(item) for item in value]
    return value


ddb = boto3.resource("dynamodb")
table = ddb.Table(os.environ["TABLE"])
lm = boto3.client("lambda-microvms")
TOKEN = os.environ["CONTROL_TOKEN"]
IMAGE = os.environ["IMAGE_IDENTIFIER"]
EXEC_ROLE = os.environ["EXECUTION_ROLE_ARN"]
INGRESS = os.environ.get(
    "INGRESS_CONNECTOR_ARN",
    "arn:aws:lambda:ap-southeast-1:aws:network-connector:aws-network-connector:HTTP_INGRESS",
)
EGRESS = os.environ.get(
    "EGRESS_CONNECTOR_ARN",
    "arn:aws:lambda:ap-southeast-1:aws:network-connector:aws-network-connector:INTERNET_EGRESS",
)
DEFAULT_MAX_DURATION = int(os.environ.get("MAX_DURATION", "28800"))
MAX_IDLE = int(os.environ.get("MAX_IDLE_SECONDS", "900"))
MAX_SUSPENDED = int(os.environ.get("MAX_SUSPENDED_SECONDS", "900"))


def response(code, body):
    return {
        "statusCode": code,
        "headers": {"Content-Type": "application/json", "Cache-Control": "no-store"},
        "body": json.dumps(_dec(body)),
    }


def authorized(event):
    headers = event.get("headers") or {}
    for key, value in headers.items():
        if key.lower() == "authorization":
            return value == "Bearer " + TOKEN
    return False


def body_json(event):
    raw = event.get("body") or "{}"
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    if not raw.strip():
        return {}
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError("request body must be a JSON object")
    return data


def workspace_key(workspace_id):
    return f"workspace#{workspace_id}"


def validate_workspace_id(value):
    if not isinstance(value, str) or not WORKSPACE_PATTERN.match(value):
        raise ValueError("workspace_id must match [A-Za-z0-9][A-Za-z0-9._-]{0,63}")
    return value


def workspace_from_event(event, required=True):
    body = {}
    if (event.get("requestContext", {}).get("http", {}).get("method") or event.get("httpMethod") or "POST").upper() == "POST":
        body = body_json(event)
    workspace_id = body.get("workspace_id")
    if not workspace_id:
        params = event.get("queryStringParameters") or {}
        workspace_id = params.get("workspace_id")
    if not workspace_id:
        if required:
            raise ValueError("workspace_id is required")
        return None
    return validate_workspace_id(workspace_id)


def get_active(workspace_id):
    item = table.get_item(Key={"pk": workspace_key(workspace_id)}).get("Item")
    return _dec(item) if item else None


def delete_active(workspace_id):
    table.delete_item(Key={"pk": workspace_key(workspace_id)})


def terminate_if_present(microvm_id):
    if not microvm_id:
        return
    try:
        lm.terminate_microvm(microvmIdentifier=microvm_id)
    except Exception:
        pass


def wait_running(microvm_id, timeout=120):
    deadline = time.time() + timeout
    last = {}
    while time.time() < deadline:
        last = _dec(lm.get_microvm(microvmIdentifier=microvm_id))
        state = last.get("state", "")
        if state == "RUNNING":
            return last
        if state in ENDED_STATES:
            raise RuntimeError(
                f"MicroVM {microvm_id} ended in {state}: {last.get('stateReason', '')}"
            )
        time.sleep(1.0)
    raise TimeoutError(
        f"MicroVM {microvm_id} not RUNNING after {timeout}s: {last.get('state')}"
    )


def mint_token(microvm_id):
    result = lm.create_microvm_auth_token(
        microvmIdentifier=microvm_id,
        expirationInMinutes=60,
        allowedPorts=[{"port": 8080}],
    )
    return result["authToken"]


def session_response(workspace_id, active, reused=False, state=None, endpoint=None):
    microvm_id = active["microvm_id"]
    token = mint_token(microvm_id)
    return response(
        200,
        {
            "workspace_id": workspace_id,
            "microvm_id": microvm_id,
            "endpoint": endpoint or active.get("endpoint"),
            "auth_token": token,
            "header": "X-aws-proxy-auth",
            "state": state or active.get("state", "RUNNING"),
            "reused": reused,
            "expires_at": active.get("expires_at"),
            "started_at": active.get("started_at"),
        },
    )


def start_session(event, context):
    workspace_id = workspace_from_event(event)
    request = body_json(event)
    force_new = bool(request.get("force_new"))
    max_duration = int(request.get("max_duration_seconds") or DEFAULT_MAX_DURATION)
    max_duration = max(60, min(max_duration, 28800))
    now = int(time.time())
    key = workspace_key(workspace_id)
    active = get_active(workspace_id)

    if active and active.get("status") == "STARTING":
        return response(409, {"error": "session_start_in_progress"})
    if active and not force_new and active.get("status") == "ACTIVE":
        try:
            info = _dec(lm.get_microvm(microvmIdentifier=active["microvm_id"]))
            state = info.get("state", "")
            if state in ACTIVE_STATES:
                return session_response(
                    workspace_id,
                    active,
                    reused=True,
                    state=state,
                    endpoint=info.get("endpoint") or active.get("endpoint"),
                )
        except Exception:
            pass
        terminate_if_present(active.get("microvm_id"))
        delete_active(workspace_id)
    elif active:
        terminate_if_present(active.get("microvm_id"))
        delete_active(workspace_id)

    # Serialize creation per workspace. The conditional claim prevents two
    # devices from starting competing writers against the same S3 Files prefix.
    lock_id = (context.aws_request_id if context else str(now))
    try:
        table.put_item(
            Item={
                "pk": key,
                "status": "STARTING",
                "lock_id": lock_id,
                "started_at": now,
                "expires_at": now + max_duration,
                "max_duration_seconds": max_duration,
                "workspace_id": workspace_id,
            },
            ConditionExpression="attribute_not_exists(pk)",
        )
    except Exception as exc:
        if "ConditionalCheckFailedException" in type(exc).__name__:
            return response(409, {"error": "session_start_in_progress"})
        raise

    try:
        idle_policy = {
            "maxIdleDurationSeconds": MAX_IDLE,
            "suspendedDurationSeconds": MAX_SUSPENDED,
            "autoResumeEnabled": True,
        }
        result = _dec(
            lm.run_microvm(
                ingressNetworkConnectors=[INGRESS],
                egressNetworkConnectors=[EGRESS],
                imageIdentifier=IMAGE,
                executionRoleArn=EXEC_ROLE,
                idlePolicy=idle_policy,
                runHookPayload=json.dumps(
                    {"workspace_id": workspace_id, "purpose": "superapp", "requested_at": now}
                ),
                maximumDurationInSeconds=max_duration,
            )
        )
        microvm_id = result["microvmId"]
        info = wait_running(microvm_id)
        endpoint = info.get("endpoint") or result.get("endpoint")
        item = {
            "pk": key,
            "status": "ACTIVE",
            "workspace_id": workspace_id,
            "microvm_id": microvm_id,
            "endpoint": endpoint,
            "started_at": now,
            "expires_at": now + max_duration,
            "max_duration_seconds": max_duration,
        }
        table.put_item(Item=item)
        return session_response(workspace_id, item, reused=False, state="RUNNING")
    except Exception:
        delete_active(workspace_id)
        raise


def stop_session(event):
    workspace_id = workspace_from_event(event)
    active = get_active(workspace_id)
    if active:
        terminate_if_present(active.get("microvm_id"))
        delete_active(workspace_id)
    return response(200, {"workspace_id": workspace_id, "stopped": True})


def status_session(event):
    workspace_id = workspace_from_event(event)
    active = get_active(workspace_id)
    if not active:
        return response(200, {"workspace_id": workspace_id, "active": False})
    if active.get("status") == "STARTING":
        return response(
            200,
            {
                "workspace_id": workspace_id,
                "active": True,
                "state": "STARTING",
                "started_at": active.get("started_at"),
                "expires_at": active.get("expires_at"),
            },
        )
    try:
        info = _dec(lm.get_microvm(microvmIdentifier=active["microvm_id"]))
        state = info.get("state", "")
        if state in ENDED_STATES:
            delete_active(workspace_id)
            return response(
                200,
                {
                    "workspace_id": workspace_id,
                    "active": False,
                    "state": state,
                    "state_reason": info.get("stateReason", ""),
                },
            )
        return response(
            200,
            {
                "workspace_id": workspace_id,
                "active": True,
                "state": state,
                "microvm_id": active.get("microvm_id"),
                "endpoint": info.get("endpoint") or active.get("endpoint"),
                "started_at": active.get("started_at"),
                "expires_at": active.get("expires_at"),
                "state_reason": info.get("stateReason", ""),
            },
        )
    except Exception as exc:
        return response(
            200,
            {
                "workspace_id": workspace_id,
                "active": True,
                "error": str(exc),
                "started_at": active.get("started_at"),
                "expires_at": active.get("expires_at"),
            },
        )


def handler(event, context):
    method = (
        event.get("requestContext", {}).get("http", {}).get("method")
        or event.get("httpMethod")
        or "POST"
    ).upper()
    path = event.get("rawPath") or event.get("path") or "/"
    if not authorized(event):
        return response(401, {"error": "unauthorized"})
    try:
        if path == "/session" and method == "POST":
            return start_session(event, context)
        if path == "/session/stop" and method == "POST":
            return stop_session(event)
        if path == "/session" and method == "GET":
            return status_session(event)
        return response(404, {"error": "not_found", "path": path, "method": method})
    except ValueError as exc:
        return response(400, {"error": "bad_request", "message": str(exc)})
    except Exception as exc:
        return response(500, {"error": type(exc).__name__, "message": str(exc)})
