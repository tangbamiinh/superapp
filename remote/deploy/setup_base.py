import json
import os
import secrets
import time
import subprocess
import sys
import zipfile
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

ROOT = Path(__file__).resolve().parents[1]
STATE_DIR = Path(__file__).resolve().parent / ".state"
STATE_DIR.mkdir(parents=True, exist_ok=True)
STATE_PATH = STATE_DIR / "state.json"
ENV_PATH = STATE_DIR / "control.env"
REGION = "ap-southeast-1"
ACCOUNT = os.environ.get("REMOTE_AWS_ACCOUNT", "806169617306")
PREFIX = "superapp-workspace"
BUCKET = f"{PREFIX}-{ACCOUNT}-apsoutheast1"
FS_ROLE = f"{PREFIX}-s3files-fs-role"
BUILD_ROLE = f"{PREFIX}-microvm-build-role"
EXEC_ROLE = f"{PREFIX}-microvm-exec-role"
CONTROL_ROLE = f"{PREFIX}-control-role"
TABLE = f"{PREFIX}-session"
IMAGE_NAME = "superapp-workspace"

session = boto3.Session(profile_name=os.environ.get("AWS_PROFILE", "gxnu-sandbox-admin"), region_name=REGION)
iam = session.client("iam")
s3 = session.client("s3")
s3f = session.client("s3files")
ddb = session.client("dynamodb")
sts = session.client("sts")
budgets = session.client("budgets")


def state():
    if STATE_PATH.exists():
        return json.loads(STATE_PATH.read_text())
    return {}


def save_state(s):
    STATE_PATH.write_text(json.dumps(s, indent=2, default=str))


def ensure_role(name, trust):
    try:
        arn = iam.create_role(RoleName=name, AssumeRolePolicyDocument=json.dumps(trust))["Role"]["Arn"]
        print("created role", name)
        return arn
    except ClientError as e:
        if e.response["Error"]["Code"] != "EntityAlreadyExists":
            raise
        print("role exists", name)
        return iam.get_role(RoleName=name)["Role"]["Arn"]


def put_inline(name, policy_name, policy):
    iam.put_role_policy(RoleName=name, PolicyName=policy_name, PolicyDocument=json.dumps(policy))


def attach(name, arn):
    try:
        iam.attach_role_policy(RoleName=name, PolicyArn=arn)
    except ClientError:
        pass


def trust_lambda(extra_condition=None):
    stmt = {
        "Effect": "Allow",
        "Principal": {"Service": "lambda.amazonaws.com"},
        "Action": "sts:AssumeRole",
    }
    if extra_condition:
        stmt["Condition"] = extra_condition
    return {"Version": "2012-10-17", "Statement": [stmt]}


def zip_dir(src, dest, extras=()):
    with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
        for p in Path(src).rglob("*"):
            if p.is_file():
                z.write(p, p.relative_to(src))
        for path, arc in extras:
            z.write(path, arc)


s = state()
print("account", sts.get_caller_identity()["Account"])

# Bucket
try:
    if REGION == "us-east-1":
        s3.create_bucket(Bucket=BUCKET)
    else:
        s3.create_bucket(Bucket=BUCKET, CreateBucketConfiguration={"LocationConstraint": REGION})
    print("created bucket", BUCKET)
except ClientError as e:
    if e.response["Error"]["Code"] not in ("BucketAlreadyOwnedByYou", "BucketAlreadyExists"):
        raise
    print("bucket exists", BUCKET)
s["bucket"] = BUCKET
s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
s3.put_bucket_encryption(
    Bucket=BUCKET,
    ServerSideEncryptionConfiguration={
        "Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]
    },
)
s3.put_public_access_block(
    Bucket=BUCKET,
    PublicAccessBlockConfiguration={
        "BlockPublicAcls": True,
        "IgnorePublicAcls": True,
        "BlockPublicPolicy": True,
        "RestrictPublicBuckets": True,
    },
)
s3.put_bucket_lifecycle_configuration(
    Bucket=BUCKET,
    LifecycleConfiguration={
        "Rules": [
            {
                "ID": "pilot-expire-noncurrent",
                "Filter": {"Prefix": ""},
                "Status": "Enabled",
                "NoncurrentVersionExpiration": {"NoncurrentDays": 7},
                "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1},
            }
        ]
    },
)
s3.put_bucket_tagging(
    Bucket=BUCKET,
    Tagging={"TagSet": [{"Key": "Project", "Value": PREFIX}, {"Key": "Purpose", "Value": "pilot"}]},
)

# S3 Files service role
fs_trust = {
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": {"Service": "elasticfilesystem.amazonaws.com"},
            "Action": "sts:AssumeRole",
            "Condition": {
                "StringEquals": {"aws:SourceAccount": ACCOUNT},
                "ArnLike": {"aws:SourceArn": f"arn:aws:s3files:{REGION}:{ACCOUNT}:file-system/*"},
            },
        }
    ],
}
s["fs_role_arn"] = ensure_role(FS_ROLE, fs_trust)
fs_policy = {
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:AbortMultipartUpload",
                "s3:ListBucket",
                "s3:ListBucketMultipartUploads",
                "s3:ListMultipartUploadParts",
            ],
            "Resource": f"arn:aws:s3:::{BUCKET}",
        },
        {
            "Effect": "Allow",
            "Action": [
                "s3:PutObject",
                "s3:DeleteObject",
                "s3:GetObject",
                "s3:GetObjectVersion",
                "s3:GetObjectAttributes",
                "s3:GetObjectVersionAttributes",
            ],
            "Resource": f"arn:aws:s3:::{BUCKET}/*",
        },
        {
            "Effect": "Allow",
            "Action": [
                "events:DeleteRule",
                "events:DescribeRule",
                "events:ListRuleNamesByTarget",
                "events:ListTargetsByRule",
                "events:PutRule",
                "events:PutTargets",
                "events:RemoveTargets",
                "events:EnableRule",
                "events:DisableRule",
                "events:ListRules",
            ],
            "Resource": [
                f"arn:aws:events:{REGION}:{ACCOUNT}:rule/DO-NOT-DELETE-S3-Files*"
            ],
        },
        {
            "Effect": "Allow",
            "Action": ["events:ListTargetsByRule", "events:ListRuleNamesByTarget"],
            "Resource": "*",
        },
    ],
}
put_inline(FS_ROLE, "s3files-service-policy", fs_policy)
time.sleep(8)

# S3 Files file system
if not s.get("fs_id"):
    for attempt in range(8):
        try:
            r = s3f.create_file_system(
                bucket=f"arn:aws:s3:::{BUCKET}",
                roleArn=s["fs_role_arn"],
            )
            s["fs_id"] = r.get("fileSystemId") or r.get("FileSystemId")
            s["fs_arn"] = r.get("fileSystemArn") or r.get("FileSystemArn")
            print("create_file_system response", json.dumps(r, default=str))
            break
        except ClientError as e:
            print("create fs retry", attempt, e.response["Error"]["Code"], e.response["Error"]["Message"])
            time.sleep(10)
    else:
        raise RuntimeError("S3 Files creation failed")
save_state(s)
for i in range(60):
    r = s3f.get_file_system(fileSystemId=s["fs_id"])
    st = str(r.get("fileSystem", r).get("status", "")).upper()
    print("fs status", st)
    if st == "AVAILABLE":
        break
    if st in ("FAILED", "DELETING", "DELETED"):
        raise RuntimeError(f"S3 Files status {st}: {r}")
    time.sleep(5)
else:
    raise RuntimeError("S3 Files did not become available")
s["fs_status"] = st
save_state(s)

# Build role
image_arn = f"arn:aws:lambda:{REGION}:{ACCOUNT}:microvm-image:{IMAGE_NAME}"
base_image_arn = f"arn:aws:lambda:{REGION}:aws:microvm-image:al2023-1"
s["image_arn"] = image_arn
s["base_image_arn"] = base_image_arn
source_arns = [base_image_arn, image_arn]
build_trust = trust_lambda(
    {
        "StringEquals": {"aws:SourceAccount": ACCOUNT},
        "ArnEquals": {"aws:SourceArn": source_arns},
    }
)
s["build_role_arn"] = ensure_role(BUILD_ROLE, build_trust)
put_inline(
    BUILD_ROLE,
    "microvm-build-policy",
    {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Effect": "Allow",
                "Action": ["s3:GetObject", "s3:GetObjectVersion"],
                "Resource": f"arn:aws:s3:::{BUCKET}/code/*",
            },
            {
                "Effect": "Allow",
                "Action": [
                    "logs:CreateLogGroup",
                    "logs:CreateLogStream",
                    "logs:PutLogEvents",
                ],
                "Resource": f"arn:aws:logs:{REGION}:{ACCOUNT}:log-group:/aws/lambda-microvms/*:*",
            },
        ],
    },
)

# MicroVM execution role
s["exec_role_arn"] = ensure_role(EXEC_ROLE, trust_lambda())
for arn in [
    "arn:aws:iam::aws:policy/AmazonS3FilesClientFullAccess",
    "arn:aws:iam::aws:policy/AmazonS3FilesEndpointClientFullAccess",
    "arn:aws:iam::aws:policy/CloudWatchLogsFullAccess",
]:
    attach(EXEC_ROLE, arn)
put_inline(
    EXEC_ROLE,
    "pilot-s3-read",
    {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Effect": "Allow",
                "Action": ["s3:GetObject", "s3:GetObjectVersion", "s3:ListBucket"],
                "Resource": [f"arn:aws:s3:::{BUCKET}", f"arn:aws:s3:::{BUCKET}/*"],
            }
        ],
    },
)

# Control role
s["control_role_arn"] = ensure_role(CONTROL_ROLE, trust_lambda())
attach(CONTROL_ROLE, "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole")
put_inline(
    CONTROL_ROLE,
    "workspace-control-policy",
    {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Effect": "Allow",
                "Action": "iam:PassRole",
                "Resource": EXEC_ROLE,
            },
            {
                "Effect": "Allow",
                "Action": [
                    "lambda:RunMicrovm",
                    "lambda:GetMicrovm",
                    "lambda:ListMicrovms",
                    "lambda:TerminateMicrovm",
                    "lambda:SuspendMicrovm",
                    "lambda:ResumeMicrovm",
                    "lambda:CreateMicrovmAuthToken",
                    "lambda:PassNetworkConnector",
                ],
                "Resource": "*",
            },
            {
                "Effect": "Allow",
                "Action": [
                    "dynamodb:GetItem",
                    "dynamodb:Scan",
                    "dynamodb:PutItem",
                    "dynamodb:DeleteItem",
                    "dynamodb:UpdateItem",
                ],
                "Resource": f"arn:aws:dynamodb:{REGION}:{ACCOUNT}:table/{TABLE}",
            },
        ],
    },
)

# DynamoDB table
try:
    ddb.create_table(
        TableName=TABLE,
        KeySchema=[{"AttributeName": "pk", "KeyType": "HASH"}],
        AttributeDefinitions=[{"AttributeName": "pk", "AttributeType": "S"}],
        BillingMode="PAY_PER_REQUEST",
    )
    print("created table")
except ClientError as e:
    if e.response["Error"]["Code"] != "ResourceInUseException":
        raise
    print("table exists")
s["table"] = TABLE
ddb.get_waiter("table_exists").wait(TableName=TABLE)

# Image artifact zip
subprocess.run([sys.executable, str(Path(__file__).resolve().parent / "build_agent.py")], check=True)
zip_dir(ROOT / "image", STATE_DIR / "microvm-artifact.zip")
s3.upload_file(str(STATE_DIR / "microvm-artifact.zip"), BUCKET, "code/microvm.zip")
s["artifact_uri"] = f"s3://{BUCKET}/code/microvm.zip"
print("artifact size", (STATE_DIR / "microvm-artifact.zip").stat().st_size)

# Local control token
if not s.get("control_token"):
    s["control_token"] = secrets.token_urlsafe(32)
ENV_PATH.write_text(
    f"CONTROL_URL=\nCONTROL_TOKEN={s['control_token']}\nFUNCTION_NAME={PREFIX}-control\n"
)
os.chmod(ENV_PATH, 0o600)

# Budget: the filter relies on the Project tag, and running MicroVMs may not
# carry tags. This is a guardrail, not spend attribution. Set BUDGET_EMAIL to
# enable it.
budget_email = os.environ.get("BUDGET_EMAIL", "").strip()
if budget_email and not s.get("budget_name"):
    try:
        budgets.create_budget(
            AccountId=ACCOUNT,
            Budget={
                "BudgetName": f"{PREFIX}-budget",
                "BudgetLimit": {"Amount": os.environ.get("BUDGET_LIMIT", "15"), "Unit": "USD"},
                "TimeUnit": "MONTHLY",
                "BudgetType": "COST",
                "CostFilters": {"TagKeyValue": [f"user:Project${PREFIX}"]},
            },
            NotificationsWithSubscribers=[
                {
                    "Notification": {
                        "NotificationType": "ACTUAL",
                        "ComparisonOperator": "GREATER_THAN",
                        "Threshold": float(os.environ.get("BUDGET_SOFT", "10")),
                        "ThresholdType": "ABSOLUTE",
                        "NotificationState": "ALARM",
                    },
                    "Subscribers": [
                        {"SubscriptionType": "EMAIL", "Address": budget_email}
                    ],
                },
                {
                    "Notification": {
                        "NotificationType": "ACTUAL",
                        "ComparisonOperator": "GREATER_THAN",
                        "Threshold": float(os.environ.get("BUDGET_LIMIT", "15")),
                        "ThresholdType": "ABSOLUTE",
                        "NotificationState": "ALARM",
                    },
                    "Subscribers": [
                        {"SubscriptionType": "EMAIL", "Address": budget_email}
                    ],
                },
            ],
        )
        s["budget_name"] = f"{PREFIX}-budget"
        print("created budget")
    except ClientError as e:
        print("budget create failed", e)
        s["budget_error"] = str(e)

save_state(s)
print("DONE")
print(json.dumps({k: v for k, v in s.items() if k != "control_token"}, indent=2, default=str))
