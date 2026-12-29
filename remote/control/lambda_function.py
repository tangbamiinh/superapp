import base64
import json
import logging
import os
import re
import time
import uuid
from decimal import Decimal

import boto3
from botocore.exceptions import (
    ConnectTimeoutError,
    ConnectionClosedError,
    ConnectionError as BotoConnectionError,
    EndpointConnectionError,
    HTTPClientError,
    ReadTimeoutError,
)

LOG = logging.getLogger(__name__)
LOG.setLevel(logging.INFO)

WORKSPACE_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
ACTIVE_STATES = {"RUNNING", "SUSPENDED", "STARTING", "SUSPENDING", "RESUMING"}
ENDED_STATES = {"TERMINATED", "TERMINATING", "STOPPED", "FAILED"}
TERMINAL_STOPPED = "STOPPED"

DEFAULT_MAX_DURATION = int(
    os.environ.get("MAX_DURATION") or os.environ.get("MAX_DURATION_SECONDS") or "28800"
)
IDLE_TIMEOUT_SECONDS = int(
    os.environ.get("MAX_IDLE_SECONDS") or os.environ.get("IDLE_TIMEOUT_SECONDS") or "900"
)
SUSPENDED_TIMEOUT_SECONDS = int(
    os.environ.get("MAX_SUSPENDED_SECONDS")
    or os.environ.get("SUSPENDED_TIMEOUT_SECONDS")
    or "900"
)
START_WAIT_SECONDS = int(os.environ.get("START_WAIT_SECONDS", "110"))
START_LOCK_SECONDS = int(os.environ.get("START_LOCK_SECONDS", "210"))
EXPORT_GRACE_SECONDS = int(os.environ.get("EXPORT_GRACE_SECONDS", "75"))
WAIT_POLL_SECONDS = float(os.environ.get("WAIT_POLL_SECONDS", "1.5"))
CANCEL_POLL_SECONDS = float(os.environ.get("CANCEL_POLL_SECONDS", "3"))


def _dec(value):
    if isinstance(value, Decimal):
        return int(value) if value % 1 == 0 else float(value)
    if isinstance(value, dict):
        return {key: _dec(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_dec(item) for item in value]
    return value


def _as_int(value, default=0):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _now():
    return int(time.time())


def _error_code(error):
    response = getattr(error, "response", None)
    if isinstance(response, dict):
        return str(response.get("Error", {}).get("Code", ""))
    return ""


def _is_conditional_failure(error):
    code = _error_code(error)
    if code == "ConditionalCheckFailedException":
        return True
    return "ConditionalCheckFailed" in type(error).__name__


def _is_not_found(error):
    code = _error_code(error)
    if code in {"NotFoundException", "ResourceNotFoundException", "MicrovmNotFoundException"}:
        return True
    text = f"{code} {error}".lower()
    return "notfound" in text or "not found" in text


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


class StartCancelled(Exception):
    pass


class AmbiguousStartError(RuntimeError):
    pass


def _is_ambiguous_run_error(error):
    if isinstance(error, AmbiguousStartError):
        return True
    if isinstance(error, (TimeoutError, ConnectionError)):
        return True
    if isinstance(
        error,
        (
            BotoConnectionError,
            ConnectTimeoutError,
            ConnectionClosedError,
            EndpointConnectionError,
            HTTPClientError,
            ReadTimeoutError,
        ),
    ):
        return True
    code = _error_code(error)
    if not code:
        return False
    response = getattr(error, "response", {})
    status = response.get("ResponseMetadata", {}).get("HTTPStatusCode", 0) if isinstance(response, dict) else 0
    if status >= 500:
        return True
    return code in {
        "InternalError",
        "InternalFailure",
        "InternalServerError",
        "RequestTimeout",
        "RequestTimeoutException",
        "ServiceUnavailable",
        "ServiceUnavailableException",
        "Throttling",
        "ThrottlingException",
        "TooManyRequestsException",
    }


def workspace_key(workspace_id):
    return f"workspace#{workspace_id}"


def response(status, body):
    return {
        "statusCode": status,
        "headers": {
            "Content-Type": "application/json",
            "Cache-Control": "no-store",
        },
        "body": json.dumps(body),
    }


def validate_workspace_id(value):
    if not isinstance(value, str) or not WORKSPACE_PATTERN.match(value):
        raise ValueError("workspace_id must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
    return value


def body_json(event):
    raw = (event.get("body") or "").strip()
    if not raw:
        return {}
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise ValueError("JSON body must be an object")
    return payload


def workspace_from_event(event, required=True):
    body = {}
    method = (
        event.get("requestContext", {}).get("http", {}).get("method")
        or event.get("httpMethod")
        or "POST"
    ).upper()
    if method == "POST":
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


def _delete_if(workspace_id, condition_expression, names, values):
    try:
        table.delete_item(
            Key={"pk": workspace_key(workspace_id)},
            ConditionExpression=condition_expression,
            ExpressionAttributeNames=names,
            ExpressionAttributeValues=values,
        )
        return True
    except Exception as error:
        if _is_conditional_failure(error):
            return False
        raise


def _record_claim_vm(workspace_id, claim_id, microvm_id):
    try:
        table.update_item(
            Key={"pk": workspace_key(workspace_id)},
            ConditionExpression="#s = :starting AND lock_id = :lock",
            UpdateExpression=(
                "SET microvm_id = if_not_exists(microvm_id, :microvm), updated_at = :now"
            ),
            ExpressionAttributeNames={"#s": "status"},
            ExpressionAttributeValues={
                ":starting": "STARTING",
                ":lock": claim_id,
                ":microvm": microvm_id,
                ":now": _now(),
            },
        )
    except Exception as error:
        if not _is_conditional_failure(error):
            LOG.warning("failed to retain microvm id for %s: %s", workspace_id, error)


def _cleanup_failed_start(workspace_id, claim_id, microvm_id, retain_claim=False):
    if microvm_id:
        if not terminate_if_present(microvm_id):
            _record_claim_vm(workspace_id, claim_id, microvm_id)
            return False
    elif retain_claim:
        return False
    _delete_claim(workspace_id, claim_id)
    return True


def _recover_stale_start(record):
    workspace_id = record.get("workspace_id")
    claim_id = record.get("lock_id") or ""
    microvm_id = record.get("microvm_id")
    if not microvm_id and claim_id:
        max_duration = max(
            60,
            min(_as_int(record.get("max_duration_seconds"), DEFAULT_MAX_DURATION), 28800),
        )
        requested_at = _as_int(record.get("started_at"), _now())
        try:
            run = run_microvm(workspace_id, max_duration, requested_at, claim_id)
            microvm_id = run.get("microvmId")
        except Exception as error:
            LOG.warning("stale start recovery failed for %s: %s", workspace_id, error)
            return False
        if not microvm_id:
            LOG.warning("stale start recovery returned no microvmId for %s", workspace_id)
            return False
    if microvm_id and not terminate_if_present(microvm_id):
        if claim_id:
            _record_claim_vm(workspace_id, claim_id, microvm_id)
        return False
    if claim_id:
        _delete_claim(workspace_id, claim_id)
    return True


def _delete_claim(workspace_id, claim_id):
    try:
        _delete_if(
            workspace_id,
            "#s = :starting AND lock_id = :lock",
            {"#s": "status"},
            {":starting": "STARTING", ":lock": claim_id},
        )
    except Exception as error:
        LOG.warning("claim cleanup failed for %s: %s", workspace_id, error)


def _delete_stopping(workspace_id, stop_after):
    try:
        if stop_after:
            _delete_if(
                workspace_id,
                "#s = :stopping AND stop_after = :after",
                {"#s": "status"},
                {":stopping": "STOPPING", ":after": stop_after},
            )
        else:
            _delete_if(
                workspace_id,
                "#s = :stopping",
                {"#s": "status"},
                {":stopping": "STOPPING"},
            )
    except Exception as error:
        LOG.warning("stopping cleanup failed for %s: %s", workspace_id, error)


def _delete_active_record(workspace_id, microvm_id=None):
    try:
        if microvm_id:
            _delete_if(
                workspace_id,
                "#s = :active AND microvm_id = :microvm",
                {"#s": "status"},
                {":active": "ACTIVE", ":microvm": microvm_id},
            )
        else:
            _delete_if(
                workspace_id,
                "#s = :active",
                {"#s": "status"},
                {":active": "ACTIVE"},
            )
    except Exception as error:
        LOG.warning("active cleanup failed for %s: %s", workspace_id, error)


def terminate_if_present(microvm_id):
    if not microvm_id:
        return True
    try:
        lm.terminate_microvm(microvmIdentifier=microvm_id)
        return True
    except Exception as error:
        if _is_not_found(error):
            return True
        LOG.warning("terminate failed for %s: %s", microvm_id, error)
        return False


def terminate_strict(microvm_id):
    if not microvm_id:
        return
    try:
        lm.terminate_microvm(microvmIdentifier=microvm_id)
    except Exception as error:
        if not _is_not_found(error):
            raise


def run_microvm(workspace_id, max_duration, requested_at, client_token):
    kwargs = {
        "imageIdentifier": IMAGE,
        "executionRoleArn": EXEC_ROLE,
        "idlePolicy": {
            "maxIdleDurationSeconds": IDLE_TIMEOUT_SECONDS,
            "suspendedDurationSeconds": SUSPENDED_TIMEOUT_SECONDS,
            "autoResumeEnabled": True,
        },
        "runHookPayload": json.dumps(
            {
                "workspace_id": workspace_id,
                "purpose": "superapp",
                "requested_at": requested_at,
            }
        ),
        "ingressNetworkConnectors": [INGRESS],
        "egressNetworkConnectors": [EGRESS],
        "maximumDurationInSeconds": max_duration,
    }
    if client_token:
        kwargs["clientToken"] = client_token
    return lm.run_microvm(**kwargs)


def mint_token(microvm_id):
    return lm.create_microvm_auth_token(
        microvmIdentifier=microvm_id,
        expirationInMinutes=60,
        allowedPorts=[{"port": 8080}],
    )


def session_response(
    workspace_id,
    record,
    *,
    endpoint=None,
    state=None,
    reused=False,
):
    microvm_id = record.get("microvm_id")
    token = mint_token(microvm_id)
    return {
        "workspace_id": workspace_id,
        "microvm_id": microvm_id,
        "endpoint": endpoint or record.get("endpoint", ""),
        "auth_token": token.get("authToken", ""),
        "header": token.get("header", "X-aws-proxy-auth"),
        "state": state or record.get("state", "RUNNING"),
        "reused": reused,
        "expires_at": record.get("expires_at"),
        "started_at": record.get("started_at"),
    }


def _claim(workspace_id, claim_id, now, max_duration):
    try:
        table.put_item(
            Item={
                "pk": workspace_key(workspace_id),
                "workspace_id": workspace_id,
                "status": "STARTING",
                "lock_id": claim_id,
                "started_at": now,
                "updated_at": now,
                "expires_at": now + max_duration,
                "max_duration_seconds": max_duration,
                "lock_expires_at": now + START_LOCK_SECONDS,
            },
            ConditionExpression="attribute_not_exists(pk)",
        )
        return True
    except Exception as error:
        if _is_conditional_failure(error):
            return False
        raise


def _claim_microvm(workspace_id, claim_id, microvm_id, endpoint):
    try:
        result = table.update_item(
            Key={"pk": workspace_key(workspace_id)},
            ConditionExpression="#s = :starting AND lock_id = :lock",
            UpdateExpression="SET microvm_id = :microvm, #endpoint = :endpoint, updated_at = :now",
            ExpressionAttributeNames={"#s": "status", "#endpoint": "endpoint"},
            ExpressionAttributeValues={
                ":starting": "STARTING",
                ":lock": claim_id,
                ":microvm": microvm_id,
                ":endpoint": endpoint or "",
                ":now": _now(),
            },
            ReturnValues="ALL_NEW",
        )
        return _dec(result.get("Attributes", {}))
    except Exception as error:
        if _is_conditional_failure(error):
            raise StartCancelled()
        raise


def _finalize_active(workspace_id, claim_id, info, endpoint):
    try:
        result = table.update_item(
            Key={"pk": workspace_key(workspace_id)},
            ConditionExpression=(
                "#s = :starting AND lock_id = :lock "
                "AND (attribute_not_exists(cancel_requested) OR cancel_requested = :false)"
            ),
            UpdateExpression=(
                "SET #s = :active, #state = :state, #endpoint = :endpoint, updated_at = :now "
                "REMOVE lock_id, lock_expires_at, cancel_requested, stop_requested_at"
            ),
            ExpressionAttributeNames={"#s": "status", "#state": "state", "#endpoint": "endpoint"},
            ExpressionAttributeValues={
                ":starting": "STARTING",
                ":active": "ACTIVE",
                ":lock": claim_id,
                ":state": info.get("state", "RUNNING"),
                ":endpoint": endpoint or "",
                ":now": _now(),
                ":false": False,
            },
            ReturnValues="ALL_NEW",
        )
        return _dec(result.get("Attributes", {}))
    except Exception as error:
        if _is_conditional_failure(error):
            raise StartCancelled() from error
        raise


def _start_is_cancelled(workspace_id, claim_id):
    record = get_active(workspace_id)
    if not record:
        return True
    if record.get("status") != "STARTING" or record.get("lock_id") != claim_id:
        return True
    return bool(record.get("cancel_requested"))


def wait_running(workspace_id, claim_id, microvm_id, timeout=None):
    timeout = START_WAIT_SECONDS if timeout is None else timeout
    deadline = time.time() + timeout
    next_cancel_check = 0.0
    last_error = None
    while time.time() < deadline:
        now = time.time()
        if now >= next_cancel_check:
            if _start_is_cancelled(workspace_id, claim_id):
                raise StartCancelled()
            next_cancel_check = now + CANCEL_POLL_SECONDS
        try:
            info = lm.get_microvm(microvmIdentifier=microvm_id)
        except Exception as error:
            if _is_not_found(error):
                raise RuntimeError("microvm disappeared during start") from error
            last_error = error
            time.sleep(WAIT_POLL_SECONDS)
            continue
        state = info.get("state")
        if state == "RUNNING":
            if _start_is_cancelled(workspace_id, claim_id):
                raise StartCancelled()
            return info
        if state in ENDED_STATES:
            raise RuntimeError(f"microvm ended during start: {state}")
        time.sleep(WAIT_POLL_SECONDS)
    suffix = f": {last_error}" if last_error else ""
    raise TimeoutError(f"microvm did not reach RUNNING within {timeout}s{suffix}")


def _status_payload(
    record,
    microvm_state=None,
    endpoint=None,
    state_reason=None,
):
    status = record.get("status")
    payload = {
        "active": True,
        "workspace_id": record.get("workspace_id"),
        "microvm_id": record.get("microvm_id"),
        "state": microvm_state or record.get("state") or status,
    }
    if endpoint or record.get("endpoint"):
        payload["endpoint"] = endpoint or record.get("endpoint")
    if state_reason:
        payload["state_reason"] = state_reason
    if status == "STARTING":
        payload["starting"] = True
        payload["starting_since"] = record.get("started_at")
    if status == "STOPPING":
        payload["stopping"] = True
        payload["stop_after"] = record.get("stop_after")
    if record.get("started_at"):
        payload["started_at"] = record.get("started_at")
    if record.get("expires_at"):
        payload["expires_at"] = record.get("expires_at")
    return payload


def _start_error(status, code, message=None, **extra):
    body = {"error": code}
    if message:
        body["message"] = message
    body.update(extra)
    return response(status, body)


def start_session(event, context):
    body = body_json(event)
    workspace_id = workspace_from_event(event)
    force_new = bool(body.get("force_new"))
    requested_duration = int(body.get("max_duration_seconds") or DEFAULT_MAX_DURATION)
    max_duration = max(60, min(requested_duration, 28800))
    claim_id = getattr(context, "aws_request_id", None) or uuid.uuid4().hex
    claim_started = None

    for _ in range(3):
        now = _now()
        record = get_active(workspace_id)
        if not record:
            if not _claim(workspace_id, claim_id, now, max_duration):
                return _start_error(409, "session_start_in_progress")
            claim_started = now
            break

        status = record.get("status")
        if status == "STARTING":
            lock_expires = _as_int(record.get("lock_expires_at"))
            cancelled = bool(record.get("cancel_requested"))
            if lock_expires > now:
                code = "session_stop_in_progress" if cancelled else "session_start_in_progress"
                return _start_error(409, code)
            # The previous invocation cannot still be running after its lock expires.
            if not _recover_stale_start(record):
                return _start_error(503, "session_cleanup_unavailable")
            continue

        if status == "STOPPING":
            stop_after = _as_int(record.get("stop_after"))
            if stop_after > now:
                return _start_error(409, "session_stop_in_progress", stop_after=stop_after)
            microvm_id = record.get("microvm_id")
            if microvm_id and not terminate_if_present(microvm_id):
                return _start_error(503, "session_stop_unavailable")
            _delete_stopping(workspace_id, stop_after)
            continue

        if status == "ACTIVE":
            microvm_id = record.get("microvm_id")
            state = None
            info = None
            if microvm_id:
                try:
                    info = lm.get_microvm(microvmIdentifier=microvm_id)
                    state = info.get("state")
                except Exception as error:
                    if _is_not_found(error):
                        state = None
                    else:
                        LOG.warning("status check failed for %s: %s", workspace_id, error)
                        return _start_error(503, "session_status_unavailable")
            if microvm_id and state in ACTIVE_STATES:
                expires_at = _as_int(record.get("expires_at"))
                if expires_at and expires_at <= now:
                    if not terminate_if_present(microvm_id):
                        return _start_error(503, "session_cleanup_unavailable")
                    _delete_active_record(workspace_id, microvm_id)
                    continue
                if force_new:
                    stop_after = now + EXPORT_GRACE_SECONDS
                    try:
                        table.update_item(
                            Key={"pk": workspace_key(workspace_id)},
                            ConditionExpression="#s = :active AND microvm_id = :microvm",
                            UpdateExpression=(
                                "SET #s = :stopping, stop_after = :after, updated_at = :now"
                            ),
                            ExpressionAttributeNames={"#s": "status"},
                            ExpressionAttributeValues={
                                ":active": "ACTIVE",
                                ":stopping": "STOPPING",
                                ":microvm": microvm_id,
                                ":after": stop_after,
                                ":now": now,
                            },
                        )
                    except Exception as error:
                        if _is_conditional_failure(error):
                            continue
                        raise
                    return _start_error(409, "session_stop_in_progress", stop_after=stop_after)
                try:
                    return response(
                        200,
                        session_response(
                            workspace_id,
                            record,
                            endpoint=info.get("endpoint") or record.get("endpoint"),
                            state=info.get("state"),
                            reused=True,
                        ),
                    )
                except Exception as error:
                    LOG.error("token mint failed for active %s: %s", workspace_id, error)
                    return _start_error(500, "session_token_failed")
            if microvm_id and state not in ACTIVE_STATES:
                _delete_active_record(workspace_id, microvm_id)
                continue
            # An ACTIVE record without a microvm id is unusable and unsafe.
            if not microvm_id:
                _delete_active_record(workspace_id)
                continue

        # Unknown record state; remove it before claiming a fresh start.
        table.delete_item(Key={"pk": workspace_key(workspace_id)})

    else:
        return _start_error(409, "session_start_in_progress")

    microvm_id = None
    endpoint = None
    try:
        run = run_microvm(workspace_id, max_duration, claim_started, claim_id)
        microvm_id = run.get("microvmId")
        endpoint = run.get("endpoint")
        if not microvm_id:
            raise AmbiguousStartError("run_microvm returned no microvmId")
        claim = _claim_microvm(workspace_id, claim_id, microvm_id, endpoint)
        endpoint = endpoint or claim.get("endpoint")
        info = wait_running(workspace_id, claim_id, microvm_id)
        endpoint = info.get("endpoint") or endpoint
        active = _finalize_active(workspace_id, claim_id, info, endpoint)
    except StartCancelled:
        _cleanup_failed_start(workspace_id, claim_id, microvm_id)
        return _start_error(409, "session_start_cancelled")
    except TimeoutError as error:
        _cleanup_failed_start(
            workspace_id,
            claim_id,
            microvm_id,
            retain_claim=microvm_id is None,
        )
        return _start_error(504, "session_start_timeout", str(error))
    except Exception as error:
        retain = microvm_id is None and _is_ambiguous_run_error(error)
        _cleanup_failed_start(
            workspace_id,
            claim_id,
            microvm_id,
            retain_claim=retain,
        )
        LOG.error("start failed for %s: %s", workspace_id, error)
        return _start_error(500, "session_start_failed", str(error))

    try:
        return response(
            200,
            session_response(
                workspace_id,
                active,
                endpoint=active.get("endpoint") or endpoint,
                state=info.get("state"),
                reused=False,
            ),
        )
    except Exception as error:
        LOG.error("token mint failed for fresh %s: %s", workspace_id, error)
        clean_id = active.get("microvm_id", microvm_id)
        if terminate_if_present(clean_id):
            _delete_active_record(workspace_id, clean_id)
        return _start_error(500, "session_token_failed")


def _finish_stopping(workspace_id, record):
    now = _now()
    stop_after = _as_int(record.get("stop_after"))
    if stop_after and now < stop_after:
        return response(200, {**_status_payload(record), "stopped": False})
    microvm_id = record.get("microvm_id")
    if microvm_id:
        try:
            terminate_strict(microvm_id)
        except Exception as error:
            LOG.warning("stop terminate failed for %s: %s", workspace_id, error)
            return response(503, {"error": "session_stop_unavailable"})
    _delete_stopping(workspace_id, record.get("stop_after"))
    return response(
        200,
        {
            "active": False,
            "workspace_id": workspace_id,
            "state": TERMINAL_STOPPED,
            "stopped": True,
        },
    )


def status_session(event):
    workspace_id = workspace_from_event(event)
    record = get_active(workspace_id)
    if not record:
        return response(
            200,
            {"active": False, "workspace_id": workspace_id, "state": "INACTIVE"},
        )
    now = _now()
    status = record.get("status")
    if status == "STARTING":
        lock_expires = _as_int(record.get("lock_expires_at"))
        if lock_expires <= now:
            if not _recover_stale_start(record):
                return response(503, {"error": "session_cleanup_unavailable"})
            return response(
                200,
                {"active": False, "workspace_id": workspace_id, "state": "INACTIVE"},
            )
        payload = _status_payload(record)
        if record.get("cancel_requested"):
            payload["stopping"] = True
            payload["stop_after"] = now
        return response(200, payload)

    if status == "STOPPING":
        return _finish_stopping(workspace_id, record)

    if status != "ACTIVE":
        table.delete_item(Key={"pk": workspace_key(workspace_id)})
        return response(
            200,
            {"active": False, "workspace_id": workspace_id, "state": "INACTIVE"},
        )

    microvm_id = record.get("microvm_id")
    if not microvm_id:
        _delete_active_record(workspace_id)
        return response(
            200,
            {"active": False, "workspace_id": workspace_id, "state": "INACTIVE"},
        )
    try:
        info = lm.get_microvm(microvmIdentifier=microvm_id)
    except Exception as error:
        if _is_not_found(error):
            _delete_active_record(workspace_id, microvm_id)
            return response(
                200,
                {
                    "active": False,
                    "workspace_id": workspace_id,
                    "state": TERMINAL_STOPPED,
                },
            )
        LOG.warning("status read failed for %s: %s", workspace_id, error)
        return response(
            503,
            {"error": "session_status_unavailable", "message": str(error)},
        )
    state = info.get("state")
    if state in ENDED_STATES or state is None:
        _delete_active_record(workspace_id, microvm_id)
        return response(
            200,
            {
                "active": False,
                "workspace_id": workspace_id,
                "state": state or TERMINAL_STOPPED,
                "state_reason": info.get("stateReason"),
            },
        )
    payload = _status_payload(
        record,
        microvm_state=state,
        endpoint=info.get("endpoint") or record.get("endpoint"),
        state_reason=info.get("stateReason"),
    )
    return response(200, payload)


def stop_session(event):
    workspace_id = workspace_from_event(event)
    for _ in range(3):
        now = _now()
        record = get_active(workspace_id)
        if not record:
            return response(
                200,
                {
                    "active": False,
                    "workspace_id": workspace_id,
                    "state": TERMINAL_STOPPED,
                    "stopped": True,
                },
            )
        status = record.get("status")
        if status == "STOPPING":
            return _finish_stopping(workspace_id, record)
        if status == "STARTING":
            lock_expires = _as_int(record.get("lock_expires_at"))
            if lock_expires <= now:
                if not _recover_stale_start(record):
                    return response(503, {"error": "session_cleanup_unavailable"})
                return response(
                    200,
                    {
                        "active": False,
                        "workspace_id": workspace_id,
                        "state": TERMINAL_STOPPED,
                        "stopped": True,
                    },
                )
            try:
                table.update_item(
                    Key={"pk": workspace_key(workspace_id)},
                    ConditionExpression="#s = :starting AND lock_id = :lock",
                    UpdateExpression=(
                        "SET cancel_requested = :true, stop_requested_at = :now, updated_at = :now"
                    ),
                    ExpressionAttributeNames={"#s": "status"},
                    ExpressionAttributeValues={
                        ":starting": "STARTING",
                        ":lock": record.get("lock_id", ""),
                        ":true": True,
                        ":now": now,
                    },
                )
            except Exception as error:
                if _is_conditional_failure(error):
                    continue
                raise
            return response(
                200,
                {
                    "active": True,
                    "workspace_id": workspace_id,
                    "state": "STOPPING",
                    "stopping": True,
                    "stopped": False,
                    "stop_after": now,
                },
            )
        if status == "ACTIVE":
            microvm_id = record.get("microvm_id")
            if not microvm_id:
                table.delete_item(Key={"pk": workspace_key(workspace_id)})
                return response(
                    200,
                    {
                        "active": False,
                        "workspace_id": workspace_id,
                        "state": TERMINAL_STOPPED,
                        "stopped": True,
                    },
                )
            stop_after = now + max(EXPORT_GRACE_SECONDS, 0)
            try:
                result = table.update_item(
                    Key={"pk": workspace_key(workspace_id)},
                    ConditionExpression="#s = :active AND microvm_id = :microvm",
                    UpdateExpression=(
                        "SET #s = :stopping, stop_after = :after, updated_at = :now, "
                        "stop_requested_at = :now"
                    ),
                    ExpressionAttributeNames={"#s": "status"},
                    ExpressionAttributeValues={
                        ":active": "ACTIVE",
                        ":stopping": "STOPPING",
                        ":microvm": microvm_id,
                        ":after": stop_after,
                        ":now": now,
                    },
                    ReturnValues="ALL_NEW",
                )
                updated = _dec(result.get("Attributes", {}))
            except Exception as error:
                if _is_conditional_failure(error):
                    continue
                raise
            if now >= stop_after:
                return _finish_stopping(workspace_id, updated)
            return response(200, {**_status_payload(updated), "stopped": False})
        table.delete_item(Key={"pk": workspace_key(workspace_id)})
        return response(
            200,
            {
                "active": False,
                "workspace_id": workspace_id,
                "state": TERMINAL_STOPPED,
                "stopped": True,
            },
        )
    return response(409, {"error": "session_state_changing"})


def sweep_sessions():
    now = _now()
    checked = 0
    cleaned = 0
    scan_kwargs = {}
    while True:
        result = table.scan(**scan_kwargs)
        for raw in result.get("Items", []):
            record = _dec(raw)
            checked += 1
            workspace_id = record.get("workspace_id")
            if not workspace_id:
                continue
            status = record.get("status")
            try:
                if status == "STARTING":
                    if _as_int(record.get("lock_expires_at")) > now:
                        continue
                    if _recover_stale_start(record):
                        cleaned += 1
                elif status == "STOPPING":
                    finished = _finish_stopping(workspace_id, record)
                    body = json.loads(finished.get("body", "{}"))
                    if finished.get("statusCode") == 200 and body.get("stopped"):
                        cleaned += 1
                elif status == "ACTIVE":
                    expires_at = _as_int(record.get("expires_at"))
                    if not expires_at or expires_at > now:
                        continue
                    microvm_id = record.get("microvm_id")
                    if microvm_id and not terminate_if_present(microvm_id):
                        continue
                    _delete_active_record(workspace_id, microvm_id)
                    cleaned += 1
            except Exception as error:
                LOG.warning("sweep failed for %s: %s", workspace_id, error)
        next_key = result.get("LastEvaluatedKey")
        if not next_key:
            break
        scan_kwargs["ExclusiveStartKey"] = next_key
    LOG.info("sweep completed: checked=%d cleaned=%d", checked, cleaned)
    return checked, cleaned


def handler(event, context):
    if (
        event.get("internal_action") == "sweep"
        and event.get("source") == "kelivo-control-schedule"
        and not event.get("requestContext")
    ):
        try:
            checked, cleaned = sweep_sessions()
            return {"ok": True, "checked": checked, "cleaned": cleaned}
        except Exception as exc:
            LOG.error("scheduled sweep failed: %s", exc)
            return {"ok": False, "error": type(exc).__name__}
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    auth = headers.get("authorization", "")
    if auth != f"Bearer {TOKEN}":
        return response(401, {"error": "unauthorized"})
    raw_path = event.get("rawPath") or event.get("path") or "/"
    path = raw_path.rstrip("/") or "/"
    method = (
        event.get("requestContext", {}).get("http", {}).get("method")
        or event.get("httpMethod")
        or "GET"
    ).upper()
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
