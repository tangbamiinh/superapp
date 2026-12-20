#!/usr/bin/env python3
"""Build the superapp ARM64 runner AMI from minh and move the SSM pointer."""

import base64
import os
import time

import boto3

REGION = "ap-southeast-5"
AMI_PARAM = "/superapp-ci/runner-ami-id"
SUBNET_PARAM = "/superapp-ci/ami-builder/subnet-id"
SG_PARAM = "/superapp-ci/ami-builder/security-group-id"
INSTANCE_TYPE = "c9g.4xlarge"
KEEP_AUTO_AMIS = 3

USER_DATA = """#!/bin/bash
set -euxo pipefail
exec > >(tee /var/log/build.log | logger -t build -s 2>/dev/console) 2>&1
rm -rf /home/ec2-user/.cache/hottest
rm -rf /opt/actions-runner/_work/superapp
install -d /opt/actions-runner/_work
mount -t tmpfs -o size=8G,mode=755 tmpfs /opt/actions-runner/_work
install -d -o ec2-user -g ec2-user /opt/actions-runner/_work/superapp
runuser -u ec2-user -- env HOME=/home/ec2-user PATH=/home/ec2-user/.hottest/bin:/opt/flutter-3.47.6/bin:/usr/local/bin:/usr/bin:/bin bash -c '
set -euxo pipefail
export HOTTEST_NO_UPDATE_CHECK=1
cd /opt/actions-runner/_work/superapp
git clone --depth 1 --branch minh https://github.com/{repo}.git superapp
cd superapp
flutter pub get --enforce-lockfile
hottest --allow-network --workers=4 --total-shards=12 --shard-index=0 --name=__bake_only_no_match__ || true
test -s /home/ec2-user/.cache/hottest/kernel/*.dill
cd /opt/actions-runner/_work/superapp
rm -rf superapp
'
echo BUILD_READY
"""


def get_parameter(ssm, name):
    return ssm.get_parameter(Name=name)["Parameter"]["Value"]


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
    repo = os.environ.get("REPO", "tangbamiinh/superapp")
    ssm = boto3.client("ssm", region_name=REGION)
    ec2 = boto3.client("ec2", region_name=REGION)

    base_ami = get_parameter(ssm, AMI_PARAM)
    subnet_id = get_parameter(ssm, SUBNET_PARAM)
    security_group_id = get_parameter(ssm, SG_PARAM)
    print(f"Base AMI: {base_ami}", flush=True)

    user_data = USER_DATA.format(repo=repo)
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
        UserData=base64.b64encode(user_data.encode()).decode(),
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
        deadline = time.time() + 900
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
        image_name = f"superapp-ci-runner-arm64-{stamp}"
        image = ec2.create_image(
            InstanceId=instance_id,
            Name=image_name,
            Description="ARM64 runner AMI + Flutter 3.47.6 + pub cache + hottest kernel cache",
            NoReboot=True,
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
            Description="Warm ARM64 runner AMI with pub cache and hottest kernel cache",
        )
        print(f"Updated {AMI_PARAM} = {ami_id}", flush=True)
        prune_auto_amis(ec2, ami_id)
    finally:
        ec2.terminate_instances(InstanceIds=[instance_id])
        print(f"Terminated builder {instance_id}", flush=True)


if __name__ == "__main__":
    main()
