#!/usr/bin/env bash
# PeerTube runner benchmark boxes on EC2 spot.
#
#   ./bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]  start one spot instance
#   ./bench.sh list                                        list bench instances
#   ./bench.sh ssh <instance-id>                           shell on a bench box via ProxyJump
#   ./bench.sh terminate <instance-id|all>                 stop billing
#   ./bench.sh config                                      re-pick key pair and security group
#
# ssh uses SSH_KEY (default ~/.ssh/aws-freebsd-us-east-1-primary) and JUMP_HOST (default orla),
# and connects to the private IP.
#
# Key pair (KEY_NAME), security group (SG_ID) and subnet (SUBNET_ID) resolve in this order:
#   1. env var, if set
#   2. saved choice for the region in ~/.config/bench-ec2/<region>.env
#   3. interactive pick from what exists in the region (saved for next time)
# The security group must allow TCP 22 from your IP. The subnet must be in its VPC.
#
# Optional env: REGION (default us-east-1), VOLUME_GB (default 60)
#
# c6g = Graviton2 arm64 (c6g.2xlarge), c7i = Intel x86_64 (c7i.2xlarge). Both 8 vCPU / 16 GiB.
# ubuntu = Ubuntu 24.04 LTS (login: ubuntu). freebsd = FreeBSD 15.2 (login: ec2-user).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REGION=${REGION:-us-east-1}
VOLUME_GB=${VOLUME_GB:-60}
TAG_KEY=purpose
TAG_VAL=peertube-bench
SSH_KEY=${SSH_KEY:-$HOME/.ssh/aws-freebsd-us-east-1-primary}
JUMP_HOST=${JUMP_HOST:-orla}
CONF_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/bench-ec2

conf_file() { echo "$CONF_DIR/$REGION.env"; }

# Read saved choices for this region. Sets SAVED_KEY_NAME / SAVED_SG_ID (empty if none).
load_saved() {
  SAVED_KEY_NAME=""
  SAVED_SG_ID=""
  SAVED_SUBNET_ID=""
  local f
  f=$(conf_file)
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
  fi
}

save_saved() {
  mkdir -p "$CONF_DIR"
  printf 'SAVED_KEY_NAME=%q\nSAVED_SG_ID=%q\nSAVED_SUBNET_ID=%q\n' "$KEY_NAME" "$SG_ID" "$SUBNET_ID" > "$(conf_file)"
  echo "saved to $(conf_file)" >&2
}

# pick_one <label> <display lines...>
# Shows a numbered menu on stderr, reads the answer from the terminal.
# Sets PICK_INDEX to the 0-based choice.
pick_one() {
  local label=$1
  shift
  local -a opts=("$@")
  if [ ${#opts[@]} -eq 0 ]; then
    echo "no $label found in $REGION" >&2
    return 1
  fi
  if [ ! -t 0 ]; then
    echo "cannot choose $label without a terminal; set the env var or run ./bench.sh config" >&2
    return 1
  fi
  echo "" >&2
  echo "Choose $label for $REGION:" >&2
  local i n
  for i in "${!opts[@]}"; do
    printf '  %d) %s\n' $((i + 1)) "${opts[$i]}" >&2
  done
  while true; do
    read -r -p "number [1-${#opts[@]}]: " n
    if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#opts[@]} ]; then
      PICK_INDEX=$((n - 1))
      return 0
    fi
    echo "enter a number from 1 to ${#opts[@]}" >&2
  done
}

choose_key() {
  local -a names=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] && names+=("$line")
  done < <(aws ec2 describe-key-pairs --region "$REGION" --query 'KeyPairs[].KeyName' --output text | tr '\t' '\n' | sort)
  pick_one "EC2 key pair" "${names[@]}"
  KEY_NAME=${names[$PICK_INDEX]}
}

choose_sg() {
  local -a ids=() shown=()
  local id name vpc
  while IFS=$'\t' read -r id name vpc; do
    [ -n "$id" ] && ids+=("$id") && shown+=("$id  $name  (vpc $vpc)")
  done < <(aws ec2 describe-security-groups --region "$REGION" \
    --query 'SecurityGroups[].[GroupId,GroupName,VpcId]' --output text | sort -k2)
  pick_one "security group (must allow TCP 22 from your IP)" "${shown[@]}"
  SG_ID=${ids[$PICK_INDEX]}
}

# Subnet must live in the security group's VPC. Without a default VPC, RunInstances
# fails with VPCIdNotSpecified unless a subnet is given.
choose_subnet() {
  local vpc
  vpc=$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$SG_ID" \
    --query 'SecurityGroups[0].VpcId' --output text)
  local -a ids=() shown=()
  local id az cidr
  while IFS=$'\t' read -r id az cidr; do
    [ -n "$id" ] && ids+=("$id") && shown+=("$id  $az  $cidr")
  done < <(aws ec2 describe-subnets --region "$REGION" --filters "Name=vpc-id,Values=$vpc" \
    --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock]' --output text | sort -k2)
  if [ ${#ids[@]} -eq 1 ]; then
    SUBNET_ID=${ids[0]}
    echo "only one subnet in $vpc: $SUBNET_ID" >&2
    return 0
  fi
  pick_one "subnet in $vpc" "${shown[@]}"
  SUBNET_ID=${ids[$PICK_INDEX]}
}

# Fill KEY_NAME, SG_ID and SUBNET_ID: env var, then saved choice, then interactive pick.
# A saved subnet is only reused with the saved security group, since the subnet must match its VPC.
resolve_settings() {
  load_saved
  local changed=0
  if [ -z "${KEY_NAME:-}" ]; then
    if [ -n "$SAVED_KEY_NAME" ]; then
      KEY_NAME=$SAVED_KEY_NAME
    else
      choose_key
      changed=1
    fi
  fi
  if [ -z "${SG_ID:-}" ]; then
    if [ -n "$SAVED_SG_ID" ]; then
      SG_ID=$SAVED_SG_ID
    else
      choose_sg
      changed=1
    fi
  fi
  if [ -z "${SUBNET_ID:-}" ]; then
    if [ -n "$SAVED_SUBNET_ID" ] && [ "$SG_ID" = "$SAVED_SG_ID" ]; then
      SUBNET_ID=$SAVED_SUBNET_ID
    else
      choose_subnet
      changed=1
    fi
  fi
  if [ "$changed" -eq 1 ]; then
    save_saved
  fi
}

cmd=${1:-}
case "$cmd" in
  config)
    choose_key
    choose_sg
    choose_subnet
    save_saved
    echo "KEY_NAME=$KEY_NAME"
    echo "SG_ID=$SG_ID"
    echo "SUBNET_ID=$SUBNET_ID"
    ;;

  launch)
    OS=${2:?usage: bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]}
    FAM=${3:?usage: bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]}
    SUFFIX=${4:-}
    resolve_settings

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
    echo "key pair $KEY_NAME, security group $SG_ID, subnet $SUBNET_ID" >&2
    IID=$(aws ec2 run-instances --region "$REGION" \
      --image-id "$AMI" --instance-type "$TYPE" --count 1 \
      --key-name "$KEY_NAME" \
      --network-interfaces "DeviceIndex=0,SubnetId=$SUBNET_ID,Groups=$SG_ID,AssociatePublicIpAddress=true" \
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
    PRIV=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
      --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)

    echo "instance $IID  ($NAME)"
    echo "public IP $IP, private IP $PRIV"
    echo "ssh $LOGIN@$IP"
    echo "bootstrap log: ssh $LOGIN@$IP 'sudo tail -f /var/log/bench-bootstrap.log'   done marker: /var/log/bench-ready"
    ;;

  list)
    # every state, including shutting-down, stopped and terminated (EC2 keeps terminated ones about an hour)
    aws ec2 describe-instances --region "$REGION" \
      --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" \
      --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value,InstanceType,State.Name,PublicIpAddress,PrivateIpAddress,LaunchTime]' \
      --output table
    ;;

  ssh)
    Q=${2:?usage: bench.sh ssh <instance-id or unique substring>}
    MATCHES=$(aws ec2 describe-instances --region "$REGION" \
      --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text | tr '\t' '\n' | grep -F -- "$Q" || true)
    N=$(printf '%s\n' "$MATCHES" | grep -c . || true)
    if [ "$N" -eq 0 ]; then echo "no bench instance ID contains '$Q'" >&2; exit 1; fi
    if [ "$N" -gt 1 ]; then echo "'$Q' matches $N bench instances:" >&2; echo "$MATCHES" >&2; exit 1; fi
    IID=$MATCHES
    read -r OS PRIV < <(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
      --query 'Reservations[0].Instances[0].[Tags[?Key==`os`]|[0].Value,PrivateIpAddress]' --output text)
    case "$OS" in
      ubuntu) LOGIN=ubuntu ;;
      freebsd) LOGIN=ec2-user ;;
      *) echo "instance $IID has no bench os tag" >&2; exit 1 ;;
    esac
    if [ -z "$PRIV" ] || [ "$PRIV" = "None" ]; then echo "instance $IID has no private IP (not running?)" >&2; exit 1; fi
    exec ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o ProxyJump="$JUMP_HOST" "$LOGIN@$PRIV"
    ;;

  terminate)
    TARGET=${2:?usage: bench.sh terminate <instance-id|all>}
    if [ "$TARGET" = "all" ]; then
      IDS=$(aws ec2 describe-instances --region "$REGION" \
        --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text)
      [ -z "$IDS" ] && { echo "no bench instances"; exit 0; }
      read -r -a ID_LIST <<< "$IDS"
      aws ec2 terminate-instances --region "$REGION" --instance-ids "${ID_LIST[@]}" --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output table
    else
      aws ec2 terminate-instances --region "$REGION" --instance-ids "$TARGET" --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output table
    fi
    ;;

  *)
    cat <<'EOF'
usage:
  ./bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]  start one spot instance
  ./bench.sh list                                        list bench instances
  ./bench.sh ssh <instance-id>                           shell on a bench box via ProxyJump
  ./bench.sh terminate <instance-id|all>                 stop billing
  ./bench.sh config                                     re-pick key pair and security group
EOF
    exit 1
    ;;
esac
