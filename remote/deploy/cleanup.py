import json
import os
import time
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

ROOT = Path(__file__).resolve().parents[1]
STATE_DIR = Path(__file__).resolve().parent / ".state"
REGION = "ap-southeast-1"
ACCOUNT = os.environ.get("REMOTE_AWS_ACCOUNT", "806169617306")
s = json.loads((STATE_DIR / "state.json").read_text())
aws = boto3.Session(profile_name=os.environ.get("AWS_PROFILE", "gxnu-sandbox-admin"), region_name=REGION)
lm = aws.client("lambda-microvms")
lam = aws.client("lambda")
s3 = aws.client("s3")
s3f = aws.client("s3files")
ddb = aws.client("dynamodb")
iam = aws.client("iam")
logs = aws.client("logs")
budgets = aws.client("budgets")


def section(x):
    print("\n==", x)


def ignore_not_found(fn, *args, **kw):
    try:
        return fn(*args, **kw)
    except ClientError as e:
        code = e.response["Error"]["Code"]
        if code in ("ResourceNotFoundException", "NoSuchBucket", "404", "NotFoundException", "IndexNotFoundException"):
            print("already gone")
            return None
        raise


section("terminate microvms")
try:
    vms = lm.list_microvms().get("items", [])
except Exception as e:
    print("list microvms error", e)
    vms = []
for vm in vms:
    if vm.get("state") not in ("TERMINATED",):
        print("terminating", vm["microvmId"], vm.get("state"))
        try:
            lm.terminate_microvm(microvmIdentifier=vm["microvmId"])
        except Exception as e:
            print("terminate error", e)
for i in range(30):
    vms = lm.list_microvms().get("items", [])
    active = [v for v in vms if v.get("state") not in ("TERMINATED",)]
    print("active microvms", [(v["microvmId"], v.get("state")) for v in active])
    if not active:
        break
    time.sleep(3)

section("delete control lambda and function URL")
fn = s.get("function_name", "superapp-workspace-control")
try:
    ignore_not_found(lam.delete_function_url_config, FunctionName=fn)
    print("url config deleted")
except Exception as e:
    print("url config error", e)
try:
    ignore_not_found(lam.delete_function, FunctionName=fn)
    print("function deleted")
except Exception as e:
    print("function delete error", e)
time.sleep(3)

section("delete microvm image")
image_arn = s.get("image_arn")
if image_arn:
    for attempt in range(3):
        try:
            r = lm.delete_microvm_image(imageIdentifier=image_arn)
            print("delete image", json.dumps(r, default=str)[:500])
            break
        except ClientError as e:
            print("delete image error", e)
            break
        except Exception as e:
            print("delete image error", e)
            break
    for i in range(60):
        try:
            r = lm.get_microvm_image(imageIdentifier=image_arn)
            st = r.get("state")
            print("image state", st)
            if st in ("DELETED",):
                break
        except ClientError as e:
            if e.response["Error"]["Code"] == "ResourceNotFoundException":
                print("image gone")
                break
            print("get image error", e)
        time.sleep(5)
    print("remaining versions", end=" ")
    try:
        print([(x.get("imageVersion"), x.get("state")) for x in lm.list_microvm_image_versions(imageIdentifier=image_arn).get("items", [])])
    except Exception as e:
        print("list error (likely gone)", e)

section("delete s3 files file system")
fs_id = s.get("fs_id")
if fs_id:
    try:
        r = s3f.delete_file_system(fileSystemId=fs_id)
        print("delete fs", json.dumps(r, default=str)[:500])
    except ClientError as e:
        print("delete fs error", e)
    for i in range(60):
        try:
            r = s3f.get_file_system(fileSystemId=fs_id)
            st = r.get("fileSystem", r).get("status")
            print("fs state", st)
            if str(st).upper() in ("DELETED",):
                break
        except ClientError as e:
            print("fs gone", e.response["Error"]["Code"])
            break
        time.sleep(5)
    try:
        left = s3f.list_file_systems().get("fileSystems", [])
        print("remaining fs", [x.get("fileSystemId") for x in left])
    except Exception as e:
        print("list fs error", e)

section("empty and delete bucket")
bucket = s.get("bucket")
if bucket:
    for attempt in range(10):
        total = 0
        paginator = s3.get_paginator("list_object_versions")
        for page in paginator.paginate(Bucket=bucket):
            objs = []
            for v in page.get("Versions", []):
                objs.append({"Key": v["Key"], "VersionId": v["VersionId"]})
            for m in page.get("DeleteMarkers", []):
                objs.append({"Key": m["Key"], "VersionId": m["VersionId"]})
            for i in range(0, len(objs), 1000):
                batch = objs[i:i+1000]
                if batch:
                    s3.delete_objects(Bucket=bucket, Delete={"Objects": batch, "Quiet": True})
                    total += len(batch)
        print("deleted object versions batch", total)
        remaining = s3.list_object_versions(Bucket=bucket, MaxKeys=5)
        if not remaining.get("Versions") and not remaining.get("DeleteMarkers"):
            break
        time.sleep(3)
    try:
        s3.delete_bucket(Bucket=bucket)
        print("bucket deleted")
    except ClientError as e:
        print("delete bucket error", e)

section("delete DynamoDB table")
table = s.get("table")
if table:
    try:
        ddb.delete_table(TableName=table)
        print("delete table requested")
    except ClientError as e:
        print("delete table error", e)
    for i in range(40):
        try:
            ddb.describe_table(TableName=table)
            time.sleep(3)
        except ClientError as e:
            if e.response["Error"]["Code"] == "ResourceNotFoundException":
                print("table gone")
                break
            raise

section("delete budget")
budget = s.get("budget_name", "superapp-workspace-budget")
try:
    budgets.delete_budget(AccountId=ACCOUNT, BudgetName=budget)
    print("budget deleted")
except Exception as e:
    print("budget delete error", e)

section("delete log groups")
for prefix in ["/aws/lambda-microvms/", "/aws/lambda/"]:
    try:
        for g in logs.describe_log_groups(logGroupNamePrefix=prefix).get("logGroups", []):
            name = g["logGroupName"]
            if "superapp" in name or "superapp-workspace" in name:
                logs.delete_log_group(logGroupName=name)
                print("deleted log group", name)
    except Exception as e:
        print("log group error", prefix, e)

section("delete IAM roles")
roles = [s.get("fs_role_name"), s.get("build_role_name"), s.get("exec_role_name"), s.get("control_role_name")]
roles = [r for r in roles if r]
# names known from setup
roles = ["superapp-workspace-s3files-fs-role", "superapp-workspace-microvm-build-role", "superapp-workspace-microvm-exec-role", "superapp-workspace-control-role"]
for role in roles:
    try:
        for p in iam.get_paginator("list_attached_role_policies").paginate(RoleName=role):
            for pol in p.get("AttachedPolicies", []):
                iam.detach_role_policy(RoleName=role, PolicyArn=pol["PolicyArn"])
                print("detached", role, pol["PolicyName"])
        for pn in iam.list_role_policies(RoleName=role).get("PolicyNames", []):
            iam.delete_role_policy(RoleName=role, PolicyName=pn)
            print("deleted inline", role, pn)
        iam.delete_role(RoleName=role)
        print("deleted role", role)
    except ClientError as e:
        if e.response["Error"]["Code"] == "NoSuchEntity":
            print("role already gone", role)
        else:
            print("role delete error", role, e)

section("verify")
checks = {}
try:
    checks["active_microvms"] = [v["microvmId"] for v in lm.list_microvms().get("items", []) if v.get("state") != "TERMINATED"]
except Exception as e:
    checks["active_microvms"] = f"error {e}"
try:
    lm.get_microvm_image(imageIdentifier=image_arn)
    checks["image"] = "still exists"
except Exception as e:
    checks["image"] = e.response.get("Error", {}).get("Code") if hasattr(e, "response") else str(e)
try:
    checks["file_systems"] = [x.get("fileSystemId") for x in s3f.list_file_systems().get("fileSystems", [])]
except Exception as e:
    checks["file_systems"] = f"error {e}"
try:
    s3.head_bucket(Bucket=bucket)
    checks["bucket"] = "still exists"
except Exception as e:
    checks["bucket"] = "gone"
try:
    ddb.describe_table(TableName=table)
    checks["table"] = "still exists"
except Exception:
    checks["table"] = "gone"
try:
    lam.get_function(FunctionName=fn)
    checks["lambda"] = "still exists"
except Exception:
    checks["lambda"] = "gone"
try:
    names = [b["BudgetName"] for b in budgets.describe_budgets(AccountId=ACCOUNT).get("Budgets", [])]
    checks["budget"] = "gone" if budget not in names else "still exists"
except Exception as e:
    checks["budget"] = f"error {e}"
checks["roles"] = []
for role in roles:
    try:
        iam.get_role(RoleName=role)
        checks["roles"].append(role + ": exists")
    except Exception:
        checks["roles"].append(role + ": gone")
checks["logs"] = []
for prefix in ["/aws/lambda-microvms/", "/aws/lambda/"]:
    try:
        for g in logs.describe_log_groups(logGroupNamePrefix=prefix).get("logGroups", []):
            if "superapp" in g["logGroupName"]:
                checks["logs"].append(g["logGroupName"])
    except Exception:
        pass
print(json.dumps(checks, indent=2))

# remove local secrets and build artifacts
for f in ["control.env", "state.json", "session.json", "control.zip", "microvm-artifact.zip"]:
    p = STATE_DIR / f
    if p.exists():
        p.unlink()
        print("removed local", f)
(STATE_DIR / "cleanup_checks.json").write_text(json.dumps(checks, indent=2))
print("CLEANUP DONE")
