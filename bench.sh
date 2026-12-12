#!/usr/bin/env bash
# PeerTube runner benchmark boxes on EC2 spot.
#
#   ./bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]  start one spot instance
#   ./bench.sh list                                        list bench instances
#   ./bench.sh terminate <instance-id|all>                 stop billing
#
# Required env for launch:  KEY_NAME  (EC2 key pair name)   SG_ID  (security group allowing TCP 22 from you)
# Optional env:             SUBNET_ID, REGION (default us-east-1), VOLUME_GB (default 60)
#
# c6g = Graviton2 arm64 (c6g.2xlarge), c7i = Intel x86_64 (c7i.2xlarge). Both 8 vCPU / 16 GiB.
# ubuntu = Ubuntu 24.04 LTS (login: ubuntu). freebsd = FreeBSD 15.2 (login: ec2-user).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REGION=${REGION:-us-east-1}
VOLUME_GB=${VOLUME_GB:-60}
TAG_KEY=purpose
TAG_VAL=peertube-bench

cmd=${1:-}
case "$cmd" in
  launch)
    OS=${2:?usage: bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]}
    FAM=${3:?usage: bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]}
    SUFFIX=${4:-}
    : "${KEY_NAME:?set KEY_NAME to your EC2 key pair name}"
    : "${SG_ID:?set SG_ID to a security group that allows TCP 22 from your IP}"

    case "$FAM" in
      c6g) TYPE=c6g.2xlarge; ARCH=arm64 ;;
      c7i) TYPE=c7i.2xlarge; ARCH=amd64 ;;
      *) echo "unknown family: $FAM (use c6g or c7i)" >&2; exit 1 ;;
    esac

    case "$OS" in
      ubuntu)
        SSM=/aws/service/canonical/ubuntu/server/24.04/stable/current/$ARCH/hvm/ebs-gp3/ami-id
        AMI=$(aws ssm get-parameter --region "$REGION" --name "$SSM" --query Parameter.Value --output text)
        USERDATA=$HERE/userdata-ubuntu.sh
        LOGIN=ubuntu
        ;;
      freebsd)
        # Official FreeBSD publisher account. Newest 15.2 cloud-init UFS image for the arch.
        AMI=$(aws ec2 describe-images --region "$REGION" --owners 782442783595 \
          --filters "Name=name,Values=FreeBSD 15.2-RELEASE-$ARCH cloud-init UFS*" "Name=state,Values=available" \
          --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
        USERDATA=$HERE/userdata-freebsd.sh
        LOGIN=ec2-user
        ;;
      *) echo "unknown OS: $OS (use ubuntu or freebsd)" >&2; exit 1 ;;
    esac

    if [ -z "$AMI" ] || [ "$AMI" = "None" ]; then echo "could not resolve AMI for $OS $ARCH" >&2; exit 1; fi
    ROOT_DEV=$(aws ec2 describe-images --region "$REGION" --image-ids "$AMI" --query 'Images[0].RootDeviceName' --output text)
    NAME=bench-$OS-$FAM${SUFFIX:+-$SUFFIX}

    SUBNET_ARG=()
    [ -n "${SUBNET_ID:-}" ] && SUBNET_ARG=(--subnet-id "$SUBNET_ID")

    echo "launching $NAME: $TYPE spot, AMI $AMI ($ROOT_DEV), ${VOLUME_GB} GiB gp3" >&2
    IID=$(aws ec2 run-instances --region "$REGION" \
      --image-id "$AMI" --instance-type "$TYPE" --count 1 \
      --key-name "$KEY_NAME" --security-group-ids "$SG_ID" "${SUBNET_ARG[@]}" \
      --user-data "file://$USERDATA" \
      --instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}' \
      --instance-initiated-shutdown-behavior terminate \
      --block-device-mappings "DeviceName=$ROOT_DEV,Ebs={VolumeSize=$VOLUME_GB,VolumeType=gp3,DeleteOnTermination=true}" \
      --metadata-options 'HttpTokens=required' \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{Key=$TAG_KEY,Value=$TAG_VAL},{Key=os,Value=$OS},{Key=family,Value=$FAM}]" \
      --query 'Instances[0].InstanceId' --output text)

    aws ec2 wait instance-running --region "$REGION" --instance-ids "$IID"
    IP=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
      --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

    echo "instance $IID  ($NAME)"
    echo "ssh $LOGIN@$IP"
    echo "bootstrap log: ssh $LOGIN@$IP 'sudo tail -f /var/log/bench-bootstrap.log'   done marker: /var/log/bench-ready"
    ;;

  list)
    aws ec2 describe-instances --region "$REGION" \
      --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value,InstanceType,State.Name,PublicIpAddress,LaunchTime]' \
      --output table
    ;;

  terminate)
    TARGET=${2:?usage: bench.sh terminate <instance-id|all>}
    if [ "$TARGET" = "all" ]; then
      IDS=$(aws ec2 describe-instances --region "$REGION" \
        --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text)
      [ -z "$IDS" ] && { echo "no bench instances"; exit 0; }
      aws ec2 terminate-instances --region "$REGION" --instance-ids $IDS --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output table
    else
      aws ec2 terminate-instances --region "$REGION" --instance-ids "$TARGET" --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output table
    fi
    ;;

  *)
    sed -n '2,11p' "$0"
    exit 1
    ;;
esac
