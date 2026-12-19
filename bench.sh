#!/usr/bin/env bash
# PeerTube runner benchmark boxes on EC2 spot.
#
#   ./bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]  start one spot instance
#   ./bench.sh image <ubuntu|freebsd> <c6g|c7i> [label]    bootstrap a builder, save it as an AMI, terminate it
#   ./bench.sh list                                        list bench instances
#   ./bench.sh ssh [-v] <instance-id>                      shell on a bench box via ProxyJump (-v also prints the ssh command)
#   ./bench.sh terminate <instance-id|all>                 stop billing
#   ./bench.sh config                                      re-pick key pair and security group
#   ./bench.sh bill [--all] [today|<days>]                 spend per day and by usage type (--all: untagged SpotUsage)
#   ./bench.sh history [today|<days>|<start> [<end>]]     bench boxes launched in the range: launch, end, how it ended
#   ./bench.sh queue [days]                               runner queue on PEERTUBE_URL: states, active jobs, recent errors, per runner and type (needs PEERTUBE_ADMIN_TOKEN)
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
SSH_PORT=${SSH_PORT:-10666}   # sshd port on bench boxes (set by the bootstraps)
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

# ---- AMIs ---------------------------------------------------------------------
# `image` boots a builder from the stock image, lets its bootstrap finish, and saves it as an AMI
# tagged purpose=peertube-bench-ami. `launch` offers those AMIs next to the stock image, matched on os and family.
AMI_VAL=peertube-bench-ami

os_login() {
  case "$1" in
    ubuntu) echo ubuntu ;;
    freebsd) echo ec2-user ;;
    *) echo "unknown OS: $1 (use ubuntu or freebsd)" >&2; return 1 ;;
  esac
}

# Sets TYPE and ARCH. ARCH is the name FreeBSD and the Ubuntu SSM path use.
set_family() {
  case "$1" in
    c6g) TYPE=c6g.2xlarge; ARCH=arm64 ;;
    c7i) TYPE=c7i.2xlarge; ARCH=amd64 ;;
    *) echo "unknown family: $1 (use c6g or c7i)" >&2; exit 1 ;;
  esac
}

# Stock image id for OS at ARCH. Empty output if not found.
stock_ami() {
  case "$1" in
    ubuntu)
      aws ssm get-parameter --region "$REGION" \
        --name "/aws/service/canonical/ubuntu/server/24.04/stable/current/$ARCH/hvm/ebs-gp3/ami-id" \
        --query Parameter.Value --output text ;;
    freebsd)
      # Official FreeBSD publisher account. Newest 15.2 cloud-init UFS image for the arch.
      aws ec2 describe-images --region "$REGION" --owners 782442783595 \
        --filters "Name=name,Values=FreeBSD 15.2-RELEASE-$ARCH cloud-init UFS*" "Name=state,Values=available" \
        --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text ;;
    *) echo "unknown OS: $1 (use ubuntu or freebsd)" >&2; return 1 ;;
  esac
}

# Bench AMIs for OS and FAM. Output: "ami-id<TAB>name<TAB>created".
baked_amis() {
  aws ec2 describe-images --region "$REGION" --owners self \
    --filters "Name=tag:$TAG_KEY,Values=$AMI_VAL" "Name=tag:os,Values=$1" "Name=tag:family,Values=$2" \
      "Name=state,Values=available" \
    --query 'sort_by(Images,&CreationDate)[].[ImageId,Name,CreationDate]' --output text
}

# Sets AMI and USERDATA for launch. Stock image with its full bootstrap by default. With a terminal,
# also offers the bench AMIs for this OS and FAM. Without one, uses stock.
choose_ami() {
  local stock=$1 id name created
  local -a ids=() shown=()
  while IFS=$'\t' read -r id name created; do
    [ -n "$id" ] && ids+=("$id") && shown+=("custom: $name ($id, built $created)")
  done < <(baked_amis "$OS" "$FAM")
  AMI=$stock
  USERDATA=$HERE/userdata-$OS.sh
  [ "${#ids[@]}" -gt 0 ] || return 0
  if [ ! -t 0 ]; then
    echo "bench AMIs exist for $OS $FAM but there is no terminal to choose one; using stock image" >&2
    return 0
  fi
  pick_one "AMI" "default public $OS $ARCH AMI ($stock), full bootstrap" "${shown[@]}"
  if [ "$PICK_INDEX" -gt 0 ]; then
    AMI=${ids[$((PICK_INDEX - 1))]}
    USERDATA=$HERE/userdata-baked.sh
  fi
}

# ---- instances ----------------------------------------------------------------

# Start one spot instance and wait until running. Sets IID, IP (public), PRIV (private).
# Renders user-data to a temp file: shebang, per-launch runner values, base bootstrap, runner step.
# args: base-script name token. PEERTUBE_URL and RUNNER_NAME env override the defaults.
# Values go in single quotes, so they may not contain '.
render_userdata() {
  local base=$1 name=${RUNNER_NAME:-$2} token=$3 url=${PEERTUBE_URL:-https://vids-origin.horph.com} out v
  for v in "$url" "$token" "$name"; do
    case "$v" in *\'*) echo "runner values may not contain single quotes" >&2; return 1 ;; esac
  done
  out=$(mktemp)
  {
    head -n 1 "$base"
    printf "BENCH_PEERTUBE_URL='%s'\nBENCH_RUNNER_TOKEN='%s'\nBENCH_RUNNER_NAME='%s'\n" "$url" "$token" "$name"
    tail -n +2 "$base"
    cat "$HERE/userdata-runner.sh"
  } > "$out"
  echo "$out"
}

# args: OS FAM NAME AMI USERDATA_FILE. set_family must have run for FAM.
run_spot() {
  local os=$1 fam=$2 name=$3 ami=$4 userdata=$5 root_dev
  root_dev=$(aws ec2 describe-images --region "$REGION" --image-ids "$ami" --query 'Images[0].RootDeviceName' --output text)

  echo "launching $name: $TYPE spot, AMI $ami ($root_dev), ${VOLUME_GB} GiB gp3" >&2
  echo "key pair $KEY_NAME, security group $SG_ID, subnet $SUBNET_ID" >&2
  IID=$(aws ec2 run-instances --region "$REGION" \
    --image-id "$ami" --instance-type "$TYPE" --count 1 \
    --key-name "$KEY_NAME" \
    --network-interfaces "DeviceIndex=0,SubnetId=$SUBNET_ID,Groups=$SG_ID,AssociatePublicIpAddress=true" \
    --user-data "file://$userdata" \
    --instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}' \
    --instance-initiated-shutdown-behavior terminate \
    --block-device-mappings "DeviceName=$root_dev,Ebs={VolumeSize=$VOLUME_GB,VolumeType=gp3,DeleteOnTermination=true}" \
    --metadata-options 'HttpTokens=required' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=$TAG_KEY,Value=$TAG_VAL},{Key=os,Value=$os},{Key=family,Value=$fam}]" \
    --query 'Instances[0].InstanceId' --output text)

  aws ec2 wait instance-running --region "$REGION" --instance-ids "$IID"
  IP=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
  PRIV=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
}

# ssh to a bench box's private IP through JUMP_HOST, non-interactive. args: OS PRIV command...
bench_ssh() {
  local login
  login=$(os_login "$1")
  ssh -i "$SSH_KEY" -p "$SSH_PORT" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=20 -o ProxyJump="$JUMP_HOST" "$login@$2" "${@:3}"
}

# Wait for the bootstrap done marker on a builder. Polls every minute, gives up after 90 min.
wait_ready() {
  local n
  echo "waiting for bootstrap on $2 (up to 90 min)" >&2
  for n in $(seq 1 90); do
    if bench_ssh "$1" "$2" 'test -f /var/log/bench-ready' </dev/null 2>/dev/null; then return 0; fi
    sleep 60
  done
  return 1
}

# Wait until an AMI is available. Polls every 30 s, gives up after 90 min.
wait_image() {
  local st n
  for n in $(seq 1 180); do
    st=$(aws ec2 describe-images --region "$REGION" --image-ids "$1" --query 'Images[0].State' --output text)
    case "$st" in
      available) return 0 ;;
      failed|invalid|deregistered) return 1 ;;
    esac
    sleep 30
  done
  return 1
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
    # A launch must come up with a runner. Refuse before any prompt or AWS call if the token is missing.
    [ -n "${RUNNER_TOKEN:-}" ] || { echo "RUNNER_TOKEN is required: launch needs it to start the runner. Set it and retry (no instance started)." >&2; exit 1; }
    resolve_settings
    set_family "$FAM"

    STOCK=$(stock_ami "$OS")
    if [ -z "$STOCK" ] || [ "$STOCK" = "None" ]; then echo "could not resolve stock AMI for $OS $ARCH" >&2; exit 1; fi
    choose_ami "$STOCK"

    NAME=bench-$OS-$FAM${SUFFIX:+-$SUFFIX}
    RENDERED=$(render_userdata "$USERDATA" "$NAME" "${RUNNER_TOKEN:-}")
    run_spot "$OS" "$FAM" "$NAME" "$AMI" "$RENDERED"
    rm -f "$RENDERED"
    LOGIN=$(os_login "$OS")

    echo "instance $IID  ($NAME)"
    echo "public IP $IP, private IP $PRIV"
    echo "ssh -p $SSH_PORT $LOGIN@$IP"
    echo "bootstrap log: ssh -p $SSH_PORT $LOGIN@$IP 'sudo tail -f /var/log/bench-bootstrap.log'   done marker: /var/log/bench-ready"
    ;;

  image)
    OS=${2:?usage: bench.sh image <ubuntu|freebsd> <c6g|c7i> [label]}
    FAM=${3:?usage: bench.sh image <ubuntu|freebsd> <c6g|c7i> [label]}
    LABEL=${4:-base}
    resolve_settings
    set_family "$FAM"

    STOCK=$(stock_ami "$OS")
    if [ -z "$STOCK" ] || [ "$STOCK" = "None" ]; then echo "could not resolve stock AMI for $OS $ARCH" >&2; exit 1; fi
    RENDERED=$(render_userdata "$HERE/userdata-$OS.sh" "" "")
    run_spot "$OS" "$FAM" "bench-$OS-$FAM-builder" "$STOCK" "$RENDERED"
    rm -f "$RENDERED"

    if ! wait_ready "$OS" "$PRIV"; then
      echo "bootstrap on builder $IID did not finish in 90 min; left running. Inspect: ./bench.sh ssh $IID" >&2
      exit 1
    fi

    # Pause so you can log in and add things (packages, configs) before the AMI is cut.
    echo "builder $IID is ready. Log in and customize:" >&2
    echo "  ssh -p $SSH_PORT $(os_login "$OS")@$IP   or   ./bench.sh ssh $IID" >&2
    if [ ! -t 0 ]; then
      echo "no terminal to confirm on; builder $IID left running. Create the AMI later with aws ec2 create-image --instance-id $IID" >&2
      exit 1
    fi
    read -r -p "Press Enter to create the AMI (builder keeps running until then): " _ </dev/tty
    # create-image reboots the builder by default, so the snapshot is consistent.
    AMI_NAME="bench-$OS-$FAM-$LABEL-$(date -u +%Y%m%d%H%M)"
    echo "bootstrap done; creating AMI $AMI_NAME from $IID" >&2
    BAKED=$(aws ec2 create-image --region "$REGION" --instance-id "$IID" --name "$AMI_NAME" \
      --description "PeerTube bench $OS $FAM, bootstrapped by bench.sh" \
      --tag-specifications "ResourceType=image,Tags=[{Key=Name,Value=$AMI_NAME},{Key=$TAG_KEY,Value=$AMI_VAL},{Key=os,Value=$OS},{Key=family,Value=$FAM},{Key=builder,Value=$IID},{Key=label,Value=$LABEL},{Key=source-ami,Value=$STOCK}]" \
        "ResourceType=snapshot,Tags=[{Key=Name,Value=$AMI_NAME},{Key=$TAG_KEY,Value=$AMI_VAL}]" \
      --query ImageId --output text)

    if ! wait_image "$BAKED"; then
      echo "AMI $BAKED did not become available; builder $IID left running" >&2
      exit 1
    fi
    aws ec2 terminate-instances --region "$REGION" --instance-ids "$IID" >/dev/null
    echo "AMI $BAKED ($AMI_NAME) ready. builder $IID terminated."
    echo "the next launch of $OS $FAM offers this AMI."
    ;;

  list)
    # every state, including shutting-down, stopped and terminated (EC2 keeps terminated ones about an hour).
    # IMAGE says whether the box runs a custom bench AMI (tagged purpose=peertube-bench-ami) or the default.
    CUSTOM=$(aws ec2 describe-images --region "$REGION" --owners self \
      --filters "Name=tag:$TAG_KEY,Values=$AMI_VAL" --query 'Images[].[ImageId,Name]' --output text)
    {
      printf 'ID\tNAME\tTYPE\tSTATE\tPUBLIC_IP\tPRIVATE_IP\tLAUNCHED\tIMAGE\n'
      aws ec2 describe-instances --region "$REGION" \
        --filters "Name=tag:$TAG_KEY,Values=$TAG_VAL" \
        --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value,InstanceType,State.Name,PublicIpAddress,PrivateIpAddress,LaunchTime,ImageId]' \
        --output text | while IFS=$'\t' read -r iid name type state pub priv launched img; do
          cname=$(awk -F'\t' -v id="$img" '$1==id{print $2}' <<< "$CUSTOM")
          if [ -n "$cname" ]; then kind="custom: $cname"; else kind="default ($img)"; fi
          printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iid" "$name" "$type" "$state" "$pub" "$priv" "$launched" "$kind"
        done
    } | column -t -s $'\t'
    ;;

  ssh)
    VERBOSE=
    Q=
    for a in "${@:2}"; do
      case "$a" in
        -v) VERBOSE=1 ;;
        *) Q=$a ;;
      esac
    done
    [ -n "$Q" ] || { echo "usage: bench.sh ssh [-v] <instance-id or unique substring>" >&2; exit 1; }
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
    SSH_CMD=(ssh -i "$SSH_KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=accept-new -o ProxyJump="$JUMP_HOST" "$LOGIN@$PRIV")
    # -v: print the exact command with shell quoting, so it can be pasted to reach the host.
    if [ -n "$VERBOSE" ]; then printf '%q ' "${SSH_CMD[@]}"; echo; fi
    exec "${SSH_CMD[@]}"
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

  amis)
    aws ec2 describe-images --region "$REGION" --owners self \
      --filters "Name=tag:$TAG_KEY,Values=$AMI_VAL" \
      --query 'sort_by(Images,&CreationDate)[].[ImageId,Name,State,Tags[?Key==`os`]|[0].Value,Tags[?Key==`family`]|[0].Value,CreationDate,Tags[?Key==`label`]|[0].Value,Tags[?Key==`source-ami`]|[0].Value]' \
      --output table
    ;;

  bill)
    # Default: spend on resources tagged purpose=$TAG_VAL (needs the tag activated for cost allocation).
    # --all: no tag filter, only SpotUsage line items.
    SHOW=tag; SPAN=today
    for a in "${@:2}"; do
      case "$a" in
        --all) SHOW=all ;;
        *) SPAN=$a ;;
      esac
    done
    if [ "$SPAN" = today ]; then DAYS=1; else DAYS=$SPAN; fi
    case "$DAYS" in ''|*[!0-9]*|0) echo "usage: bench.sh bill [--all] [today|<days>]" >&2; exit 1 ;; esac
    if date -v-1d +%F >/dev/null 2>&1; then
      START=$(date -u -v-$((DAYS - 1))d +%F); END=$(date -u -v+1d +%F)
    else
      START=$(date -u -d "$((DAYS - 1)) days ago" +%F); END=$(date -u -d "tomorrow" +%F)
    fi
    # Rows of "day<TAB>usage type<TAB>USD". One Cost Explorer call per query.
    ce_rows() {  # $1: tag | none
      local -a f=()
      [ "$1" = tag ] && f=(--filter '{"Tags":{"Key":"purpose","Values":["'"$TAG_VAL"'"]}}')
      aws ce get-cost-and-usage --region us-east-1 --time-period "Start=$START,End=$END" \
        --granularity DAILY --metrics UnblendedCost --group-by Type=DIMENSION,Key=USAGE_TYPE \
        ${f[@]+"${f[@]}"} \
        --query 'ResultsByTime[].[TimePeriod.Start, Groups[].join(`\t`, [Keys[0], Metrics.UnblendedCost.Amount])]' \
        --output text \
        | awk -F'\t' '/^20/ {day=$1; next} { for (i = 1; i < NF; i += 2) printf "%s\t%s\t%s\n", day, $i, $(i+1) }'
    }
    # Print per-day and by-usage-type totals for rows on stdin.
    show_rows() {
      awk -F'\t' '{ d[$1] += $3 } END { for (k in d) printf "%s\t%.6f\n", k, d[k] }' | sort |
        awk -F'\t' '{ printf "  %s  $%.4f\n", $1, $2 }'
    }
    show_types() {
      awk -F'\t' '{ s[$2] += $3 } END { for (k in s) if (s[k] > 0) printf "%s\t%.6f\n", k, s[k] }' | sort -t$'\t' -k2 -rn |
        awk -F'\t' '{ printf "  %-40s $%.4f\n", $1, $2 }'
    }
    sum_rows() { awk -F'\t' '{ s += $3 } END { printf "%.6f", s }'; }
    sum_spot() { awk -F'\t' '$2 ~ /SpotUsage/ { s += $3 } END { printf "%.6f", s }'; }

    if [ "$SHOW" = all ]; then
      ROWS=$(ce_rows none | awk -F'\t' '$2 ~ /SpotUsage/')
      echo "all spot usage (SpotUsage line items, not tag-filtered) $START to $END (end exclusive), UTC."
      echo "Cost Explorer lags about a day; today is partial."
      echo
      if [ -z "$ROWS" ]; then echo "  no spot usage in this period"; exit 0; fi
      printf '%s\n' "$ROWS" | show_rows
      echo
      echo "by usage type:"
      printf '%s\n' "$ROWS" | show_types
      exit 0
    fi

    # Default: tag-filtered report. Also fetch unfiltered rows to compare spot totals.
    TAG_ROWS=$(ce_rows tag)
    ALL_ROWS=$(ce_rows none)
    TAG_TOTAL=$(printf '%s\n' "$TAG_ROWS" | sum_rows)
    if awk -v t="$TAG_TOTAL" 'BEGIN { exit !(t < 0.00005) }'; then
      echo "No usage when filtering by tag, try --all to show all spot usage."
      exit 0
    fi
    echo "bench spend (tag purpose=$TAG_VAL) $START to $END (end exclusive), UTC."
    echo "Cost Explorer lags about a day; today is partial."
    echo
    echo "per day:"
    printf '%s\n' "$TAG_ROWS" | show_rows
    echo "  total  \$$TAG_TOTAL"
    echo
    echo "by usage type:"
    printf '%s\n' "$TAG_ROWS" | show_types
    EXTRA=$(awk -v a="$(printf '%s\n' "$ALL_ROWS" | sum_spot)" -v t="$(printf '%s\n' "$TAG_ROWS" | sum_spot)" \
      'BEGIN { d = a - t; if (d >= 0.00005) printf "%.4f", d }')
    if [ -n "$EXTRA" ]; then
      echo
      echo "there's more usage: \$$EXTRA of spot usage is not tagged purpose=$TAG_VAL. Use --all to show non-filtered output."
    fi
    ;;

  history)
    # Bench boxes launched in a date range, from CloudTrail (keeps 90 days; describe-instances forgets terminated boxes after ~1 h).
    # Needs jq.
    command -v jq >/dev/null || { echo "history needs jq (brew install jq)" >&2; exit 1; }
    hist_usage() { echo "usage: bench.sh history [today|<days>|<start YYYY-MM-DD> [<end YYYY-MM-DD>]]" >&2; exit 1; }
    ud() {  # $1: signed offset in days from today (+0, -6), UTC
      if date -v-1d +%F >/dev/null 2>&1; then date -u -v"$1"d +%F; else date -u -d "$1 days" +%F; fi
    }
    isdate() {  # $1: YYYY-MM-DD that is a real date
      [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
      [ "$(date -u -j -f %F "$1" +%F 2>/dev/null || date -u -d "$1" +%F 2>/dev/null)" = "$1" ]
    }
    ARG=${2:-today}
    if [ "$ARG" = today ]; then
      START=$(ud +0); END=$START
    elif [[ "$ARG" =~ ^[0-9]+$ ]] && [ "$ARG" -ge 1 ]; then
      START=$(ud "-$((ARG - 1))"); END=$(ud +0)
    elif isdate "$ARG"; then
      START=$ARG; END=${3:-$(ud +0)}
      isdate "$END" || hist_usage
    else
      hist_usage
    fi
    [[ "$END" < "$START" ]] && { echo "end date $END is before start date $START" >&2; exit 1; }
    NEXT=$(date -u -j -v+1d -f %F "$END" +%F 2>/dev/null || date -u -d "$END + 1 day" +%F)
    CT_START="${START}T00:00:00Z"; CT_END="${NEXT}T00:00:00Z"

    # All CloudTrail events named $1 in the window, one JSON object per line, following pagination.
    ct_events() {
      local tok="" out
      while :; do
        out=$(aws cloudtrail lookup-events --region "$REGION" --start-time "$CT_START" --end-time "$CT_END" \
              --lookup-attributes AttributeKey=EventName,AttributeValue="$1" --max-results 50 \
              ${tok:+--next-token "$tok"} --output json) || return 1
        printf '%s' "$out" | jq -c '.Events[].CloudTrailEvent | fromjson'
        tok=$(printf '%s' "$out" | jq -r '.NextToken // empty')
        [ -z "$tok" ] && break
      done
    }
    RUNS=$(ct_events RunInstances) || exit 1
    TERMS=$(ct_events TerminateInstances) || exit 1
    EVICTS=$(ct_events BidEvictedEvent) || exit 1

    # L: id, type, launch time (bench-tagged, succeeded).  E: id, terminate time.  T: spot-reclaim time (no instance id).
    LAUNCHES=$(printf '%s\n' "$RUNS" | jq -r --arg tag "$TAG_VAL" '
      select(.errorCode == null and ([.requestParameters.tagSpecificationSet.items[]?.tags[]? | select(.key == "purpose" and .value == $tag)] | length > 0))
      | .eventTime as $t | (.responseElements.instancesSet.items // [])[] | ["L", .instanceId, .instanceType, $t] | @tsv')
    ENDS=$(printf '%s\n' "$TERMS" | jq -r 'select(.errorCode == null) | .eventTime as $t | (.requestParameters.instancesSet.items // [])[] | ["E", .instanceId, $t] | @tsv')
    RECLAIMS=$(printf '%s\n' "$EVICTS" | jq -r '.eventTime')

    # Launches with no terminate record: ask EC2 for their state (describe-instances fails on forgotten IDs, so per ID).
    OPEN_IDS=$(printf '%s\n' "$LAUNCHES" | awk -F'\t' '$1 == "L" {print $2}' | while read -r id; do
      grep -q "^E"$'\t'"$id"$'\t' <<< "$ENDS" || echo "$id"
    done)
    STATES=$(for id in $OPEN_IDS; do
      st=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$id" --query 'Reservations[].Instances[].State.Name' --output text 2>/dev/null)
      printf 'S\t%s\t%s\n' "$id" "${st:-gone}"
    done)

    echo "bench instances launched $START to $END (UTC; CloudTrail, end-of-day inclusive)"
    echo
    if [ -z "$LAUNCHES" ]; then
      echo "  no bench launches in this period"
    else
      { printf '%s\n' "$LAUNCHES"; printf '%s\n' "$ENDS"; printf '%s\n' "$STATES"; } | awk -F'\t' '
        function fmt(t) { sub(/T/, " ", t); sub(/Z$/, "", t); return t }
        $1 == "L" { n++; id[n] = $2; typ[n] = $3; launch[n] = fmt($4) }
        $1 == "E" { endt[$2] = fmt($3) }
        $1 == "S" { state[$2] = $3 }
        END {
          printf "%-19s  %-19s  %-19s  %-12s  %s\n", "LAUNCHED", "ENDED", "INSTANCE", "TYPE", "HOW"
          for (i = 1; i <= n; i++) {
            if (id[i] in endt) { e = endt[id[i]]; how = "terminated (API)" }
            else {
              s = state[id[i]]; e = "-"; how = s
              if (s != "running" && s != "pending" && s != "stopping" && s != "stopped") { e = "?"; how = "ended, no API terminate (spot reclaim?)" }
            }
            printf "%-19s  %-19s  %-19s  %-12s  %s\n", launch[i], e, id[i], typ[i], how
          }
        }' | { read -r hdr; echo "$hdr"; sort; }
    fi
    if [ -n "$RECLAIMS" ]; then
      echo
      echo "spot reclaim events (CloudTrail BidEvictedEvent; does not name the instance):"
      printf '%s\n' "$RECLAIMS" | sort | sed 's/^/  /; s/T/ /; s/Z$//'
    fi
    ;;

  queue)
    command -v jq >/dev/null || { echo "queue needs jq (brew install jq)" >&2; exit 1; }
    QDAYS=${2:-7}
    case "$QDAYS" in ''|*[!0-9]*|0) echo "usage: bench.sh queue [days]   (default 7: error window)" >&2; exit 1 ;; esac
    [ -n "${PEERTUBE_ADMIN_TOKEN:-}" ] || { echo "queue needs PEERTUBE_ADMIN_TOKEN (admin or moderator access token)" >&2; exit 1; }
    QURL=${PEERTUBE_URL:-https://vids-origin.horph.com}
    QDIR=$(mktemp -d); trap 'rm -rf "$QDIR"' EXIT
    export PEERTUBE_ADMIN_TOKEN QURL QDIR
    # Server has no state filter and caps pages at 100, so read every job, 4 pages at a time.
    TOTAL=$(curl -sS -m 60 -H "Authorization: Bearer $PEERTUBE_ADMIN_TOKEN" "$QURL/api/v1/runners/jobs?count=1&sort=createdAt" | jq -r '.total') \
      || { echo "queue: request failed (check PEERTUBE_ADMIN_TOKEN and PEERTUBE_URL)" >&2; exit 1; }
    seq 0 100 $((TOTAL - 1)) | xargs -P 4 -I{} sh -c \
      'curl -sS -m 60 -H "Authorization: Bearer $PEERTUBE_ADMIN_TOKEN" "$QURL/api/v1/runners/jobs?count=100&start=$1&sort=createdAt" -o "$QDIR/p$1.json"' _ {} \
      || { echo "queue: page fetch failed" >&2; exit 1; }
    jq -e -s '[.[].data] | add' "$QDIR"/p*.json >/dev/null 2>&1 || { echo "queue: bad response from $QURL" >&2; exit 1; }
    echo "runner queue on $QURL: $TOTAL jobs in total (read $(jq -s '[.[].data[]]|length' "$QDIR"/p*.json))"
    echo
    echo "by state:"
    jq -s -r '[.[].data[]] | group_by(.state.label) | sort_by(-length)[] | "  \(length)\t\(.[0].state.label)"' "$QDIR"/p*.json
    echo
    echo "active (pending, waiting, processing):"
    jq -s -r '[.[].data[] | select(.state.label=="Pending" or .state.label=="Waiting for parent" or .state.label=="Processing")]
      | if length == 0 then "  none" else .[] | "  \(.state.label)\t\(.type)\trunner=\(.runner.name // "-")\tcreated=\(.createdAt)" end' "$QDIR"/p*.json
    echo
    echo "errors in the last $QDAYS day(s), by type and message (top 8):"
    jq -s -r --arg since "$(date -u -v-"${QDAYS}"d +%FT%T 2>/dev/null || date -u -d "$QDAYS days ago" +%FT%T)" '
      [.[].data[] | select(.state.label=="Errored" and .updatedAt >= $since)]
      | group_by(.type + " | " + ((.error // "-") | tostring | .[0:90]))
      | if length == 0 then "  none" else sort_by(-length)[:8][] | "  \(length)\t\(.[0].type)\t\((.[0].error // "-") | tostring | .[0:90])" end' "$QDIR"/p*.json
    echo
    echo "by runner (completed / errored, all time):"
    jq -s -r '[.[].data[] | select(.state.label=="Completed" or .state.label=="Errored")]
      | group_by(.runner.name // "(removed)")[] | "  \(.[0].runner.name // "(removed)")\tcompleted=\([.[]|select(.state.label=="Completed")]|length)\terrored=\([.[]|select(.state.label=="Errored")]|length)"' "$QDIR"/p*.json
    echo
    echo "by type (all time; median run and queue wait for completed jobs):"
    jq -s -r '
      def t: .[0:19] + "Z" | fromdateiso8601;
      def med: sort | .[(length / 2 | floor)];
      [.[].data[]] | group_by(.type)[] as $g
      | ([$g[] | select(.state.label=="Completed" and .startedAt and .finishedAt)]) as $c
      | "  \($g[0].type)\tjobs=\($g|length)\tcompleted=\($c|length)\tmedian_run=\(if ($c|length)>0 then ($c|map((.finishedAt|t)-(.startedAt|t))|med|tostring) else "-" end)s\tmedian_wait=\(if ($c|length)>0 then ($c|map((.startedAt|t)-(.createdAt|t))|med|tostring) else "-" end)s"' "$QDIR"/p*.json
    ;;

  delete-ami)
    TARGET=${2:?usage: bench.sh delete-ami <ami-id|all> [-y]}
    CONFIRM=${3:-}
    # Only bench AMIs (purpose tag) are candidates. A single ID that is not one is refused.
    if [ "$TARGET" = "all" ]; then
      FILTER=()
    else
      FILTER=(--image-ids "$TARGET")
    fi
    # Rows: AMI id, name, snapshot ids (space-separated). Snapshots are listed per AMI.
    ROWS=$(aws ec2 describe-images --region "$REGION" --owners self "${FILTER[@]}" \
      --filters "Name=tag:$TAG_KEY,Values=$AMI_VAL" \
      --query "Images[].[ImageId,Name,join(' ',BlockDeviceMappings[].Ebs.SnapshotId)]" --output text)
    [ -z "$ROWS" ] && { echo "no matching bench AMI: $TARGET" >&2; exit 1; }
    echo "AMIs to delete (deregistered, then their snapshots deleted):"
    printf '%s\n' "$ROWS" | awk -F'\t' '{printf "  %s  %s  snapshots: %s\n", $1, $2, ($3==""?"none":$3)}'
    if [ "$CONFIRM" != "-y" ]; then
      [ -t 0 ] || { echo "no terminal to confirm; pass -y to delete without asking" >&2; exit 1; }
      read -r -p "Type yes to delete these: " ANS
      [ "$ANS" = "yes" ] || { echo "cancelled"; exit 1; }
    fi
    while IFS=$'\t' read -r AMI NAME SNAPS; do
      if ! aws ec2 deregister-image --region "$REGION" --image-id "$AMI" >/dev/null; then
        echo "failed to deregister $AMI; its snapshots are kept" >&2
        continue
      fi
      echo "deregistered $AMI"
      for S in $SNAPS; do
        if aws ec2 delete-snapshot --region "$REGION" --snapshot-id "$S"; then echo "deleted snapshot $S"; else echo "failed to delete snapshot $S" >&2; fi
      done
    done <<< "$ROWS"
    ;;

  *)
    cat <<'EOF'
usage:
  ./bench.sh launch <ubuntu|freebsd> <c6g|c7i> [suffix]  start one spot instance
  ./bench.sh image <ubuntu|freebsd> <c6g|c7i> [label]    bootstrap a builder, save it as an AMI, terminate it
  ./bench.sh list                                        list bench instances
  ./bench.sh ssh [-v] <instance-id>                      shell on a bench box via ProxyJump (-v also prints the ssh command)
  ./bench.sh terminate <instance-id|all>                 stop billing
  ./bench.sh amis                                        list bench AMIs, all states
  ./bench.sh delete-ami <ami-id|all> [-y]               deregister bench AMIs and delete their snapshots
  ./bench.sh config                                     re-pick key pair and security group
  ./bench.sh bill [--all] [today|<days>]                spend per day and by usage type (--all: untagged SpotUsage)
  ./bench.sh history [today|<days>|<start> [<end>]]     bench boxes launched in the range: launch, end, how it ended
  ./bench.sh queue [days]                               runner queue on PEERTUBE_URL (needs PEERTUBE_ADMIN_TOKEN)
EOF
    exit 1
    ;;
esac
