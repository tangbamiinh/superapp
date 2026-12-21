#!/usr/bin/env python3
"""Build the superapp x86_64 runner AMI from minh and move the SSM pointer."""

import base64
import os
import time

import boto3

REGION = "ap-southeast-5"
AMI_PARAM = "/superapp-ci/runner-ami-id"
SUBNET_PARAM = "/superapp-ci/ami-builder/subnet-id"
SG_PARAM = "/superapp-ci/ami-builder/security-group-id"
INSTANCE_TYPE = "c8i.4xlarge"
KEEP_AUTO_AMIS = 3
BASE_X86_AMI_PARAM = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
FLUTTER_VERSION = "3.47.6"
ANDROID_CMDLINE_TOOLS = "13114758"
ANDROID_PACKAGES = [
    "platform-tools",
    "platforms;android-31",
    "platforms;android-34",
    "platforms;android-35",
    "platforms;android-36",
    "build-tools;35.0.0",
    "ndk;28.2.13676358",
    "cmake;3.22.1",
]
HOTTEST_VERSION = "0.2.0"

USER_DATA = r"""#!/bin/bash
set -euxo pipefail
exec > >(tee /var/log/build.log | logger -t build -s 2>/dev/console) 2>&1

dnf install -y git tar xz unzip zip clang cmake ninja-build make java-17-amazon-corretto-devel

# The APK workflow expects this JDK path. Map it to the installed Corretto JDK.
JAVA_REAL="$(dirname "$(dirname "$(readlink -f /usr/bin/java)")")"
mkdir -p /usr/lib/jvm
ln -sfn "$JAVA_REAL" /usr/lib/jvm/java-17-openjdk-amd64

# Flutter x86_64 release archive.
FLUTTER_DIR=/opt/flutter-3.47.6
if [ ! -x "$FLUTTER_DIR/bin/flutter" ]; then
  rm -rf "$FLUTTER_DIR" /opt/flutter-extract
  curl -fsSL "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_3.47.6-stable.tar.xz" -o /tmp/flutter.tar.xz
  mkdir -p /opt/flutter-extract
  tar -xJf /tmp/flutter.tar.xz -C /opt/flutter-extract
  mv /opt/flutter-extract/flutter "$FLUTTER_DIR"
  rm -rf /opt/flutter-extract /tmp/flutter.tar.xz
fi
chown -R ec2-user:ec2-user "$FLUTTER_DIR"
runuser -u ec2-user -- git config --global --add safe.directory "$FLUTTER_DIR"
ln -sf "$FLUTTER_DIR/bin/flutter" /usr/local/bin/flutter
ln -sf "$FLUTTER_DIR/bin/dart" /usr/local/bin/dart

# Android SDK and build toolchain.
export ANDROID_SDK_ROOT=/opt/android-sdk
export ANDROID_HOME=/opt/android-sdk
mkdir -p "$ANDROID_SDK_ROOT/cmdline-tools"
if [ ! -x "$ANDROID_SDK_ROOT/cmdline-tools/latest/bin/sdkmanager" ]; then
  rm -rf "$ANDROID_SDK_ROOT/cmdline-tools/latest" /tmp/cmdline-tools-unzip /tmp/cmdline-tools.zip
  curl -fsSL "https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip" -o /tmp/cmdline-tools.zip
  mkdir -p /tmp/cmdline-tools-unzip
  unzip -q /tmp/cmdline-tools.zip -d /tmp/cmdline-tools-unzip
  mv /tmp/cmdline-tools-unzip/cmdline-tools "$ANDROID_SDK_ROOT/cmdline-tools/latest"
  rm -rf /tmp/cmdline-tools-unzip /tmp/cmdline-tools.zip
fi
export PATH="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin:$ANDROID_SDK_ROOT/platform-tools:$PATH"
yes | sdkmanager --licenses >/dev/null || true
sdkmanager "platform-tools" "platforms;android-31" "platforms;android-34" "platforms;android-35" "platforms;android-36" "build-tools;35.0.0" "ndk;28.2.13676358" "cmake;3.22.1"
chown -R ec2-user:ec2-user "$ANDROID_SDK_ROOT"

# Install the pinned hottest binary.
if [ ! -x /home/ec2-user/.hottest/bin/hottest ]; then
  runuser -u ec2-user -- env HOME=/home/ec2-user PATH=/usr/local/bin:/usr/bin:/bin \
    HOTTEST_VERSION=0.2.0 HOTTEST_NO_MODIFY_PATH=1 \
    bash -c 'curl -fsSL https://raw.githubusercontent.com/passsy/hottest/main/install.sh | sh'
fi

# Fresh lockfile/pub/kernel/Gradle caches from minh. The APK job reuses the
# same workspace path, Android SDK, Flutter SDK, and Gradle cache.
rm -rf /opt/actions-runner/_work/superapp
install -d -o ec2-user -g ec2-user /opt/actions-runner/_work/superapp
runuser -u ec2-user -- env \
  HOME=/home/ec2-user \
  PATH=/home/ec2-user/.hottest/bin:/opt/flutter-3.47.6/bin:/usr/local/bin:/usr/bin:/bin \
  ANDROID_SDK_ROOT=/opt/android-sdk ANDROID_HOME=/opt/android-sdk \
  JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 \
  FLUTTER_SUPPRESS_ANALYTICS=true \
  bash -c '
set -euxo pipefail
export HOTTEST_NO_UPDATE_CHECK=1
cd /opt/actions-runner/_work/superapp
git clone --depth 1 --branch minh https://github.com/__REPO__.git superapp
cd superapp
flutter precache --android
flutter pub get --enforce-lockfile
(cd dependencies/markstream && flutter pub get --enforce-lockfile)
hottest --allow-network --workers=4 --total-shards=12 --shard-index=0 --name=__bake_only_no_match__ || true
test -s /home/ec2-user/.cache/hottest/kernel/*.dill

# Warm the Android release dependencies and Flutter AOT cache with a throwaway
# signing key. The real APK job replaces the key before its build.
keytool -genkeypair -keystore android/app/key.jks -storepass benchpass -keypass benchpass \
  -alias bench -dname CN=Benchmark -keyalg RSA -keysize 2048 -validity 1
cat > android/key.properties <<EOF
storeFile=key.jks
storePassword=benchpass
keyAlias=bench
keyPassword=benchpass
EOF
flutter build apk --release --target-platform android-arm64
rm -f android/app/key.jks android/key.properties
# Keep the Gradle/Flutter caches and non-signed intermediates. Remove signed
# benchmark outputs so a release job cannot pick them up.
rm -rf build/app/outputs
cd /opt/actions-runner/_work/superapp
'
echo BUILD_READY
""".replace("__REPO__", os.environ.get("REPO", "tangbamiinh/superapp"))


def get_parameter(ssm, name):
    return ssm.get_parameter(Name=name)["Parameter"]["Value"]


def resolve_base_ami(ssm, ec2, current_ami):
    try:
        image = ec2.describe_images(ImageIds=[current_ami])["Images"][0]
        if image["Architecture"] == "x86_64":
            return current_ami
    except Exception as error:  # noqa: BLE001
        print(f"Could not inspect current AMI {current_ami}: {error}", flush=True)
    base = get_parameter(ssm, BASE_X86_AMI_PARAM)
    print(f"Switching builder base from {current_ami} to x86_64 AMI {base}", flush=True)
    return base


def prune_auto_amis(ec2, newest_ami):
    images = ec2.describe_images(
        Owners=["self"],
        Filters=[{"Name": "tag:superapp-ci-auto-ami", "Values": ["true"]}],
    )["Images"]
    images.sort(key=lambda item: item["CreationDate"], reverse=True)
    keep = {newest_ami}
    for image in images:
        if len(keep) >= KEEP_AUTO_AMIS:
            break
        keep.add(image["ImageId"])
    for image in images:
        ami_id = image["ImageId"]
        if ami_id in keep:
            continue
        snapshots = [
            mapping["Ebs"]["SnapshotId"]
            for mapping in image.get("BlockDeviceMappings", [])
            if "Ebs" in mapping and "SnapshotId" in mapping["Ebs"]
        ]
        print(f"Deregistering old auto AMI {ami_id}", flush=True)
        ec2.deregister_image(ImageId=ami_id)
        for snapshot in snapshots:
            try:
                ec2.delete_snapshot(SnapshotId=snapshot)
            except Exception as error:  # noqa: BLE001
                print(f"Could not delete snapshot {snapshot}: {error}", flush=True)


def main():
    ssm = boto3.client("ssm", region_name=REGION)
    ec2 = boto3.client("ec2", region_name=REGION)

    current_ami = get_parameter(ssm, AMI_PARAM)
    base_ami = resolve_base_ami(ssm, ec2, current_ami)
    subnet_id = get_parameter(ssm, SUBNET_PARAM)
    security_group_id = get_parameter(ssm, SG_PARAM)
    print(f"Base AMI: {base_ami}", flush=True)

    response = ec2.run_instances(
        ImageId=base_ami,
        InstanceType=INSTANCE_TYPE,
        MinCount=1,
        MaxCount=1,
        BlockDeviceMappings=[
            {
                "DeviceName": "/dev/xvda",
                "Ebs": {
                    "VolumeSize": 30,
                    "VolumeType": "gp3",
                    "DeleteOnTermination": True,
                },
            }
        ],
        NetworkInterfaces=[
            {
                "DeviceIndex": 0,
                "SubnetId": subnet_id,
                "Groups": [security_group_id],
                "AssociatePublicIpAddress": True,
            }
        ],
        UserData=base64.b64encode(USER_DATA.encode()).decode(),
        InstanceInitiatedShutdownBehavior="stop",
        MetadataOptions={"HttpTokens": "required"},
        TagSpecifications=[
            {
                "ResourceType": "instance",
                "Tags": [{"Key": "Name", "Value": "superapp-ci-ami-builder"}],
            }
        ],
    )
    instance_id = response["Instances"][0]["InstanceId"]
    print(f"Builder instance: {instance_id}", flush=True)

    console = ""
    try:
        deadline = time.time() + 2700
        ready = False
        while time.time() < deadline:
            time.sleep(10)
            state = ec2.describe_instances(InstanceIds=[instance_id])["Reservations"][0][
                "Instances"
            ][0]["State"]["Name"]
            console = ec2.get_console_output(InstanceId=instance_id, Latest=True).get(
                "Output", ""
            )
            if "BUILD_READY" in console:
                ready = True
                break
            if state not in ("running", "pending"):
                break
        if not ready:
            print(console[-4000:], flush=True)
            raise RuntimeError("builder did not reach BUILD_READY")

        ec2.stop_instances(InstanceIds=[instance_id])
        ec2.get_waiter("instance_stopped").wait(InstanceIds=[instance_id])

        stamp = time.strftime("%Y%m%d%H%M%S", time.gmtime())
        image_name = f"superapp-ci-runner-x86_64-{stamp}"
        image = ec2.create_image(
            InstanceId=instance_id,
            Name=image_name,
            Description=(
                "x86_64 runner AMI + Flutter 3.47.6 + Android SDK/NDK 28.2 + "
                "pub cache + hottest kernel cache + Gradle cache"
            ),
        )
        ami_id = image["ImageId"]
        print(f"Created image {ami_id} ({image_name}), waiting for available", flush=True)
        ec2.get_waiter("image_available").wait(
            ImageIds=[ami_id], WaiterConfig={"Delay": 15, "MaxAttempts": 80}
        )
        ec2.create_tags(
            Resources=[ami_id],
            Tags=[
                {"Key": "superapp-ci-auto-ami", "Value": "true"},
                {"Key": "Name", "Value": image_name},
            ],
        )

        ssm.put_parameter(
            Name=AMI_PARAM,
            Value=ami_id,
            Overwrite=True,
            Type="String",
            DataType="aws:ec2:image",
            Description="Warm x86_64 runner AMI with Flutter, Android SDK, pub cache, and hottest cache",
        )
        print(f"Updated {AMI_PARAM} = {ami_id}", flush=True)
        prune_auto_amis(ec2, ami_id)
    finally:
        ec2.terminate_instances(InstanceIds=[instance_id])
        print(f"Terminated builder {instance_id}", flush=True)


if __name__ == "__main__":
    main()
