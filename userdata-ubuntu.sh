#!/bin/bash
# Bootstrap for a PeerTube runner benchmark box (Ubuntu 24.04). Runs once as root via cloud-init.
# Log: /var/log/bench-bootstrap.log   Done marker: /var/log/bench-ready (contains total seconds)
set -euxo pipefail
exec > >(tee -a /var/log/bench-bootstrap.log) 2>&1
T0=$(date +%s)
export DEBIAN_FRONTEND=noninteractive
export HF_HOME=/opt/hf-cache
echo 'export HF_HOME=/opt/hf-cache' > /etc/profile.d/bench.sh

# 1. Base packages + distro ffmpeg (Ubuntu builds include libx264/libx265 and NEON/AVX2 paths for the host arch)
apt-get update
# sshd on 10666 (bench.sh SSH_PORT). Drop-in config, and run sshd as a plain service: the default
# ssh.socket (socket activation) is disabled, because its ListenStream override left nothing listening.
printf 'Port 10666\n' > /etc/ssh/sshd_config.d/10-bench-port.conf
mkdir -p /run/sshd   # sshd -t needs the privilege separation dir; systemd creates it only when ssh.service starts
sshd -t
systemctl disable --now ssh.socket
systemctl enable ssh.service
systemctl restart ssh.service
# No "cmd | grep -q": under pipefail, grep exiting early can SIGPIPE the writer and fail the check.
sshd -T > /tmp/sshd-effective.txt
grep -qx 'port 10666' /tmp/sshd-effective.txt || { echo "sshd not configured for port 10666"; exit 1; }
ss -ltn > /tmp/ss-listen.txt
grep -q ':10666 ' /tmp/ss-listen.txt || { echo "sshd not listening on 10666"; exit 1; }
apt-get install -y ffmpeg python3-venv python3-pip ca-certificates curl tmux ripgrep zsh
ffmpeg -hide_banner -version | head -1
ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265' || { echo "ffmpeg lacks libx264"; exit 1; }

# 2. Node.js 22 LTS
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs
node --version
npm --version

# 3. whisper-ctranslate2 (the runner's default CPU transcription engine) in an isolated venv
python3 -m venv /opt/whisper
/opt/whisper/bin/pip install --upgrade pip
/opt/whisper/bin/pip install whisper-ctranslate2==0.5.9
ln -sf /opt/whisper/bin/whisper-ctranslate2 /usr/local/bin/whisper-ctranslate2

# 4. peertube-runner (pinned to the published release)
npm install -g @peertube/peertube-runner@0.8.0
command -v peertube-runner

# 5. Pre-download the runner's default model ('small') with a 1 s silent clip
mkdir -p /opt/hf-cache /opt/bench-work
ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 1 -y /opt/bench-work/silence.wav
whisper-ctranslate2 /opt/bench-work/silence.wav --model small --device cpu --compute_type int8 \
  --output_dir /opt/bench-work --output_format txt

# (bench-ready is written by userdata-runner.sh, appended after this script)
