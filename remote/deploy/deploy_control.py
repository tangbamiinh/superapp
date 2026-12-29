import json
import os
import shutil
import time
import zipfile
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

ROOT = Path(__file__).resolve().parents[1]
STATE_DIR = Path(__file__).resolve().parent / ".state"
s = json.loads((STATE_DIR / "state.json").read_text())
REGION = "ap-southeast-1"
ACCOUNT = os.environ.get("REMOTE_AWS_ACCOUNT", "806169617306")
FUNCTION = "superapp-workspace-control"
VERSION = os.environ.get("VERSION", "2.0")

profile = os.environ.get("AWS_PROFILE", "gxnu-sandbox-admin")
session = boto3.Session(profile_name=profile, region_name=REGION)
lam = session.client("lambda")
events = session.client("events")

pkg = Path("/tmp/controlpkg")
if pkg.exists():
    shutil.rmtree(pkg)
pkg.mkdir(parents=True)
shutil.copy(ROOT / "control" / "lambda_function.py", pkg / "lambda_function.py")
import boto3 as _boto3
site = Path(_boto3.__file__).resolve().parent.parent
for name in ["boto3", "botocore", "s3transfer", "jmespath", "dateutil", "urllib3", "six.py"]:
    src = site / name
    if src.is_dir():
        shutil.copytree(src, pkg / name)
    elif src.exists():
        shutil.copy2(src, pkg / name)
    else:
        print("missing package", name)
zip_path = STATE_DIR / "control.zip"
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as z:
    for p in pkg.rglob("*"):
        if p.is_file():
            z.write(p, p.relative_to(pkg))
print("control zip size", zip_path.stat().st_size)

env = {
    "TABLE": s["table"],
    "IMAGE_IDENTIFIER": s["image_arn"],
    "EXECUTION_ROLE_ARN": s["exec_role_arn"],
    "CONTROL_TOKEN": s["control_token"],
    "MAX_DURATION": os.environ.get("REMOTE_MAX_DURATION", "28800"),
    "MAX_IDLE_SECONDS": os.environ.get("REMOTE_MAX_IDLE_SECONDS", "900"),
    "MAX_SUSPENDED_SECONDS": os.environ.get("REMOTE_MAX_SUSPENDED_SECONDS", "900"),
    "START_WAIT_SECONDS": os.environ.get("REMOTE_START_WAIT_SECONDS", "110"),
    "START_LOCK_SECONDS": os.environ.get("REMOTE_START_LOCK_SECONDS", "210"),
    "EXPORT_GRACE_SECONDS": os.environ.get("REMOTE_EXPORT_GRACE_SECONDS", "75"),
}

exists = False
try:
    lam.get_function(FunctionName=FUNCTION)
    exists = True
except ClientError as e:
    if e.response["Error"]["Code"] != "ResourceNotFoundException":
        raise

if not exists:
    r = lam.create_function(
        FunctionName=FUNCTION,
        Runtime="python3.12",
        Role=s["control_role_arn"],
        Handler="lambda_function.handler",
        Code={"ZipFile": zip_path.read_bytes()},
        Timeout=180,
        MemorySize=256,
        Publish=True,
        Environment={"Variables": env},
        Tags={"Project": "superapp-workspace"},
    )
    print("created function")
else:
    lam.update_function_code(FunctionName=FUNCTION, ZipFile=zip_path.read_bytes(), Publish=True)
    lam.get_waiter("function_updated").wait(FunctionName=FUNCTION)
    lam.update_function_configuration(
        FunctionName=FUNCTION, Timeout=180, MemorySize=256, Environment={"Variables": env}
    )
    print("updated function")
lam.get_waiter("function_active_v2").wait(FunctionName=FUNCTION)

try:
    cfg = lam.get_function_url_config(FunctionName=FUNCTION)
except ClientError as e:
    if e.response["Error"]["Code"] != "ResourceNotFoundException":
        raise
    cfg = lam.create_function_url_config(FunctionName=FUNCTION, AuthType="NONE")
print("function url", cfg["FunctionUrl"])

for sid, action, extra in [
    ("FunctionURLAllowPublicAccess1", "lambda:InvokeFunctionUrl", {"FunctionUrlAuthType": "NONE"}),
    ("FunctionURLAllowPublicAccess2", "lambda:InvokeFunction", {"InvokedViaFunctionUrl": True}),
]:
    try:
        kw = {"FunctionName": FUNCTION, "StatementId": sid, "Action": action, "Principal": "*"}
        kw.update(extra)
        lam.add_permission(**kw)
    except ClientError as e:
        if e.response["Error"]["Code"] != "ResourceConflictException":
            print("permission error", e)

url = cfg["FunctionUrl"]
function_arn = lam.get_function(FunctionName=FUNCTION)["Configuration"]["FunctionArn"]
rule_name = "superapp-workspace-sweep"
rule = events.put_rule(
    Name=rule_name,
    ScheduleExpression="rate(1 minute)",
    State="ENABLED",
    Description="Clean up expired remote workspace sessions",
)
try:
    lam.add_permission(
        FunctionName=FUNCTION,
        StatementId="superapp-workspace-sweep",
        Action="lambda:InvokeFunction",
        Principal="events.amazonaws.com",
        SourceArn=rule["RuleArn"],
    )
except ClientError as e:
    if e.response["Error"]["Code"] != "ResourceConflictException":
        raise
events.put_targets(
    Rule=rule_name,
    Targets=[
        {
            "Id": "superapp-workspace-sweep",
            "Arn": function_arn,
            "Input": json.dumps(
                {"internal_action": "sweep", "source": "kelivo-control-schedule"}
            ),
        }
    ],
)
print("scheduled sweep", rule["RuleArn"])
s["function_name"] = FUNCTION
s["function_url"] = url
s["image_version"] = VERSION
(STATE_DIR / "state.json").write_text(json.dumps(s, indent=2, default=str))
(STATE_DIR / "control.env").write_text(
    f"CONTROL_URL={url}\nCONTROL_TOKEN={s['control_token']}\nFUNCTION_NAME={FUNCTION}\n"
)
os.chmod(STATE_DIR / "control.env", 0o600)
print("saved", url)
