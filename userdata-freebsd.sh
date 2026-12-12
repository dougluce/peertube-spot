#!/bin/sh
# Bootstrap for a PeerTube runner benchmark box (FreeBSD 15.2). Runs once via cloud-init.
# Log: /var/log/bench-bootstrap.log   Done marker: /var/log/bench-ready (contains total seconds)
# NOTE: package names and the ctranslate2 source build are unverified on a live host. Check the log on first boot.
set -eu
exec >>/var/log/bench-bootstrap.log 2>&1
set -x
T0=$(date +%s)
export ASSUME_ALWAYS_YES=yes
export HF_HOME=/opt/hf-cache
echo 'export HF_HOME=/opt/hf-cache' >> /etc/profile

# 1. Base packages + pkg ffmpeg (FreeBSD ports build ffmpeg with libx264/libx265 by default)
pkg update -f
pkg install -y ffmpeg node22 npm-node22 python311 py311-pip
ffmpeg -hide_banner -version | head -1
ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265' || { echo "ffmpeg lacks libx264"; exit 1; }
node --version
npm --version

# 2. whisper-ctranslate2 in a venv. ctranslate2 and av have no FreeBSD wheels, so pip builds them from source.
python3.11 -m venv /opt/whisper
/opt/whisper/bin/pip install --upgrade pip
/opt/whisper/bin/pip install whisper-ctranslate2==0.5.9
ln -sf /opt/whisper/bin/whisper-ctranslate2 /usr/local/bin/whisper-ctranslate2

# 3. peertube-runner (pinned to the published release)
npm install -g @peertube/peertube-runner@0.8.0
command -v peertube-runner

# 4. Pre-download the runner's default model ('small') with a 1 s silent clip
mkdir -p /opt/hf-cache /opt/bench-work
ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 1 -y /opt/bench-work/silence.wav
whisper-ctranslate2 /opt/bench-work/silence.wav --model small --device cpu --compute_type int8 \
  --output_dir /opt/bench-work --output_format txt

echo "bootstrap ok in $(( $(date +%s) - T0 ))s" > /var/log/bench-ready
