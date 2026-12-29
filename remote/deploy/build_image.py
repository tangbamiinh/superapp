import json
import subprocess
import sys
import time
import zipfile
from pathlib import Path

import os
import boto3

ROOT = Path(__file__).resolve().parents[1]
STATE_DIR = Path(__file__).resolve().parent / ".state"
REGION = "ap-southeast-1"
s = json.loads((STATE_DIR / "state.json").read_text())

subprocess.run(
    [sys.executable, str(Path(__file__).resolve().parent / "build_agent.py")],
    check=True,
)
artifact = STATE_DIR / "microvm-artifact.zip"
with zipfile.ZipFile(artifact, "w", zipfile.ZIP_DEFLATED) as z:
    for p in (ROOT / "image").rglob("*"):
        if p.is_file():
            z.write(p, p.relative_to(ROOT / "image"))
session = boto3.Session(
    profile_name=os.environ.get("AWS_PROFILE", "gxnu-sandbox-admin"),
    region_name=REGION,
)
s3 = session.client("s3")
s3.upload_file(str(artifact), s["bucket"], "code/microvm.zip")
print("uploaded artifact", artifact.stat().st_size, "bytes")
session = boto3.Session(profile_name=os.environ.get("AWS_PROFILE", "gxnu-sandbox-admin"), region_name=REGION)
lm = session.client("lambda-microvms")
logs = session.client("logs")

image_arn = s["image_arn"]
name = "superapp-workspace"
hooks = {
    "port": 9000,
    "microvmHooks": {
        "run": "ENABLED",
        "runTimeoutInSeconds": 60,
        "resume": "ENABLED",
        "resumeTimeoutInSeconds": 60,
        "suspend": "ENABLED",
        "suspendTimeoutInSeconds": 30,
        "terminate": "ENABLED",
        "terminateTimeoutInSeconds": 30,
    },
    "microvmImageHooks": {
        "ready": "ENABLED",
        "readyTimeoutInSeconds": 60,
        "validate": "ENABLED",
        "validateTimeoutInSeconds": 30,
    },
}
params = dict(
    description="Superapp MicroVM workspace image with Go, Git, and Android SDK",
    baseImageArn=s["base_image_arn"],
    baseImageVersion="4",
    buildRoleArn=s["build_role_arn"],
    codeArtifact={"uri": s["artifact_uri"]},
    cpuConfigurations=[{"architecture": "X86_64"}],
    resources=[{"minimumMemoryInMiB": int(os.environ.get("REMOTE_IMAGE_MIN_MEMORY_MIB", "4096"))}],
    egressNetworkConnectors=[
        "arn:aws:lambda:ap-southeast-1:aws:network-connector:aws-network-connector:INTERNET_EGRESS"
    ],
    additionalOsCapabilities=["ALL"],
    environmentVariables={"S3FILES_FS_ID": s["fs_id"]},
    hooks=hooks,
)

force = "--rebuild" in sys.argv
wait_for_build = "--wait" in sys.argv
try:
    existing = lm.get_microvm_image(imageIdentifier=image_arn)
    old_active = existing.get("latestActiveImageVersion")
    old_failed = existing.get("latestFailedImageVersion")
    print("existing image state", existing.get("state"), "active", old_active)
except Exception as e:
    existing = None
    old_active = None
    old_failed = None
    print("no existing image:", type(e).__name__)

if existing is None:
    r = lm.create_microvm_image(name=name, tags={"Project": "superapp-workspace"}, **params)
    print("create image", json.dumps(r, default=str)[:2000])
    old_active = None
    old_failed = None
elif force:
    r = lm.update_microvm_image(imageIdentifier=image_arn, **params)
    print("update image", json.dumps(r, default=str)[:2000])
else:
    old_active = existing.get("latestActiveImageVersion", old_active)
    print("image already ready; use --rebuild to create a new version")

if wait_for_build:
    print("waiting for image")
    last = None
    completed = False
    for i in range(360):
        r = lm.get_microvm_image(imageIdentifier=image_arn)
        active = r.get("latestActiveImageVersion")
        failed = r.get("latestFailedImageVersion")
        state = r.get("state")
        if state != last:
            print(time.strftime("%H:%M:%S"), "state", state, "active", active, "failed", failed)
            last = state
        if active and active != old_active:
            s["image_version"] = active
            (STATE_DIR / "state.json").write_text(json.dumps(s, indent=2, sort_keys=True))
            print("IMAGE READY", active)
            completed = True
            break
        if failed and failed != old_failed:
            print("IMAGE FAILED", failed)
            for prefix in ["/aws/lambda-microvms", "/aws/lambda/microvms", "/aws/lambda/"]:
                try:
                    for g in logs.describe_log_groups(logGroupNamePrefix=prefix).get("logGroups", []):
                        gn = g["logGroupName"]
                        if "superapp" in gn or "microvm" in gn:
                            streams = logs.describe_log_streams(logGroupName=gn, orderBy="LastEventTime", descending=True, limit=2).get("logStreams", [])
                            for st in streams:
                                ev = logs.get_log_events(logGroupName=gn, logStreamName=st["logStreamName"], limit=200, startFromHead=False)
                                for e in ev.get("events", []):
                                    print(e.get("message", ""))
                except Exception as le:
                    print("log read error", prefix, le)
            raise SystemExit(1)
        time.sleep(10)
    if not completed:
        raise SystemExit("timed out waiting for image build")
