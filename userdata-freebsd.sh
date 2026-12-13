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

# 0. DNS. On this image DHCP runs but leaves /etc/resolv.conf empty, so every lookup fails.
#    169.254.169.253 is Amazon's resolver for any VPC.
printf 'nameserver 169.254.169.253\n' > /etc/resolv.conf
host pkg.freebsd.org >/dev/null || { echo "DNS check failed"; exit 1; }

# retry: first boot can hold the pkg database lock (another pkg run), which fails the call. Retry instead.
retry() {
  n=0
  until "$@"; do
    n=$((n + 1))
    [ "$n" -ge 20 ] && { echo "gave up after $n tries: $*"; return 1; }
    sleep 30
  done
}

# 1. Base packages + pkg ffmpeg (FreeBSD ports build ffmpeg with libx264/libx265 by default)
retry pkg update -f
retry pkg install -y ffmpeg node22 npm-node22 tmux whisper.cpp curl
ffmpeg -hide_banner -version | head -1
ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265' || { echo "ffmpeg lacks libx264"; exit 1; }
node --version
npm --version

# 2. whisper.cpp from pkg. Replaces whisper-ctranslate2: ctranslate2 has no FreeBSD build (pip "from versions: none").
#    The binary name differs by release (whisper-cli or whisper-cpp), so find whichever exists.
WHISPER_BIN=$(command -v whisper-cli || command -v whisper-cpp || true)
[ -n "$WHISPER_BIN" ] || { echo "whisper.cpp binary not found after pkg install"; exit 1; }
echo "whisper.cpp binary: $WHISPER_BIN"

# 3. peertube-runner (pinned to the published release)
npm install -g @peertube/peertube-runner@0.8.0
command -v peertube-runner

# 4. Fetch the 'small' ggml model and smoke-test with a 1 s silent clip
mkdir -p /opt/whisper-cpp/models /opt/bench-work
MODEL=/opt/whisper-cpp/models/ggml-small.bin
[ -s "$MODEL" ] || curl -fL --retry 5 -o "$MODEL" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 1 -y /opt/bench-work/silence.wav
ffmpeg -hide_banner -loglevel error -y -i /opt/bench-work/silence.wav -ar 16000 -ac 1 -c:a pcm_s16le /opt/bench-work/silence16.wav
"$WHISPER_BIN" -m "$MODEL" -f /opt/bench-work/silence16.wav -otxt -of /opt/bench-work/silence

echo "bootstrap ok in $(( $(date +%s) - T0 ))s" > /var/log/bench-ready
