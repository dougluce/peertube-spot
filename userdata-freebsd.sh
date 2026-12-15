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

# 0b. sshd on 10666 (bench.sh SSH_PORT). Replace the Port line, so the first Port directive is ours.
{ echo 'Port 10666'; grep -v '^Port ' /etc/ssh/sshd_config; } > /etc/ssh/sshd_config.new
mv /etc/ssh/sshd_config.new /etc/ssh/sshd_config
service sshd restart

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
retry pkg install -y ffmpeg node22 npm-node22 tmux whisper.cpp curl jq emacs-nox git ripgrep zsh
ffmpeg -hide_banner -version | head -1
ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265' || { echo "ffmpeg lacks libx264"; exit 1; }
node --version
npm --version

# 2. whisper.cpp from pkg. Replaces whisper-ctranslate2: ctranslate2 has no FreeBSD build (pip "from versions: none").
#    The binary name differs by release (whisper-cli or whisper-cpp), so find whichever exists.
WHISPER_BIN=$(command -v whisper-cli || command -v whisper-cpp || true)
[ -n "$WHISPER_BIN" ] || { echo "whisper.cpp binary not found after pkg install"; exit 1; }
echo "whisper.cpp binary: $WHISPER_BIN"

# peertube-runner only knows the engines openai-whisper and whisper-ctranslate2, and always spawns
# "whisper-ctranslate2" with ctranslate2 arguments. Install a shim under that name that accepts those
# arguments, runs whisper.cpp, and writes the files the runner reads (<name>.{txt,vtt,srt,json}, with top-level "language").
# Not supported by the shim: --word_timestamps and --vad_filter (accepted and ignored).
cat > /usr/local/bin/whisper-ctranslate2 <<'SHIM'
#!/bin/sh
# Stand-in for whisper-ctranslate2 (peertube-runner spawns this name). Runs whisper.cpp.
set -eu
WHISPER_BIN=__WHISPER_BIN__
media=$1; shift
model=small; lang=auto; out=.
while [ $# -gt 0 ]; do
  case "$1" in
    --model) model=$2; shift 2 ;;
    --language) lang=$2; shift 2 ;;
    --output_dir) out=$2; shift 2 ;;
    --output_format) shift 2 ;;                     # always writes all formats
    --word_timestamps|--vad_filter|--vad_min_silence_duration_ms) shift 2 ;;  # ignored
    --model_directory) echo "whisper-ctranslate2 shim: --model_directory not supported" >&2; exit 2 ;;
    *) echo "whisper-ctranslate2 shim: unknown argument $1" >&2; exit 2 ;;
  esac
done
name=$(basename "$media"); name=${name%.*}
model_path=/opt/whisper-cpp/models/ggml-$model.bin
[ -s "$model_path" ] || { echo "whisper-ctranslate2 shim: no model $model_path" >&2; exit 2; }
wav=$(mktemp /tmp/wsp.XXXXXX).wav
trap 'rm -f "$wav"' EXIT
ffmpeg -hide_banner -loglevel error -y -i "$media" -ar 16000 -ac 1 -c:a pcm_s16le "$wav"
"$WHISPER_BIN" -m "$model_path" -f "$wav" -l "$lang" -of "$out/$name" -otxt -ovtt -osrt -oj >/dev/null
jq '. + {language: .result.language}' "$out/$name.json" > "$out/$name.json.tmp"
mv "$out/$name.json.tmp" "$out/$name.json"
SHIM
# No sed -i here: BSD sed needs an explicit suffix argument, so write through a temp file instead.
sed "s|__WHISPER_BIN__|$WHISPER_BIN|" /usr/local/bin/whisper-ctranslate2 > /usr/local/bin/whisper-ctranslate2.tmp
mv /usr/local/bin/whisper-ctranslate2.tmp /usr/local/bin/whisper-ctranslate2
chmod 0755 /usr/local/bin/whisper-ctranslate2

# 3. peertube-runner (pinned to the published release)
npm install -g @peertube/peertube-runner@0.8.0
command -v peertube-runner

# 4. Fetch the 'small' ggml model and smoke-test with a 1 s silent clip
mkdir -p /opt/whisper-cpp/models /opt/bench-work
MODEL=/opt/whisper-cpp/models/ggml-small.bin
[ -s "$MODEL" ] || curl -fL --retry 5 -o "$MODEL" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 1 -y /opt/bench-work/silence.wav
ffmpeg -hide_banner -loglevel error -y -i /opt/bench-work/silence.wav -ar 16000 -ac 1 -c:a pcm_s16le /opt/bench-work/silence16.wav
whisper-ctranslate2 /opt/bench-work/silence.wav --model small --word_timestamps True --vad_filter true --vad_min_silence_duration_ms 5000 --output_format all --output_dir /opt/bench-work
test -s /opt/bench-work/silence.json && jq -e 'has("language")' /opt/bench-work/silence.json >/dev/null

# (bench-ready is written by userdata-runner.sh, appended after this script)
