# PeerTube runner benchmark boxes (EC2 spot)

Four spot instances for benchmarking PeerTube runner jobs:

| Launch command                  | OS               | Architecture      | Instance type | Login user |
|---------------------------------|------------------|-------------------|---------------|------------|
| `./bench.sh launch ubuntu c6g`  | Ubuntu 24.04 LTS | arm64 (Graviton2) | c6g.2xlarge   | `ubuntu`   |
| `./bench.sh launch ubuntu c7i`  | Ubuntu 24.04 LTS | x86_64 (Intel)    | c7i.2xlarge   | `ubuntu`   |
| `./bench.sh launch freebsd c6g` | FreeBSD 15.2     | arm64 (Graviton2) | c6g.2xlarge   | `ec2-user` |
| `./bench.sh launch freebsd c7i` | FreeBSD 15.2     | x86_64 (Intel)    | c7i.2xlarge   | `ec2-user` |

Both instance types have 8 vCPU and 16 GiB RAM.

## Files

- `bench.sh`: launches, lists and terminates the boxes.
- `userdata-ubuntu.sh`: first-boot bootstrap for Ubuntu.
- `userdata-freebsd.sh`: first-boot bootstrap for FreeBSD.

## Prerequisites

- AWS CLI v2 on your Mac, with credentials for the target account and region (default `us-east-1`).
- An EC2 key pair. Its name goes in `KEY_NAME`. You need the matching private key for SSH.
- A security group that allows TCP 22 from your IP. Its ID goes in `SG_ID`.
- Optional: a subnet ID in `SUBNET_ID`. Otherwise the default VPC is used.

## Usage

```sh
export KEY_NAME=<your-key-pair-name>
export SG_ID=<sg-id>
# optional
export SUBNET_ID=<subnet-id>
export REGION=us-east-1
export VOLUME_GB=60

./bench.sh launch ubuntu c7i [suffix]    # suffix is optional, added to the Name tag
./bench.sh list                          # status, IPs, launch times
./bench.sh terminate <instance-id>       # stop one box
./bench.sh terminate all                 # stop every bench box
```

Each launch:
- Makes a one-time spot request. A spot interruption terminates the instance.
- Attaches a gp3 root volume of `VOLUME_GB` GiB, deleted on termination.
- Requires IMDSv2.
- Tags the instance `purpose=peertube-bench`, plus `os` and `family`. `list` and `terminate all` use that tag, so they only touch bench boxes.
- Resolves the AMI at launch time. Ubuntu uses the Canonical SSM parameter for 24.04. FreeBSD uses the newest `FreeBSD 15.2-RELEASE-<arch> cloud-init UFS` image from account `782442783595`.
- Waits for the instance to reach `running`, then prints the instance ID, the SSH command, and the bootstrap log command.

## What gets installed

Both bootstraps run once as root on first boot. Each writes a log to `/var/log/bench-bootstrap.log` and writes `/var/log/bench-ready` when it finishes. That file records the bootstrap time.

Installed on both:
- **ffmpeg:** the distro build. Ubuntu 24.04 has ffmpeg 6.1 from apt. FreeBSD uses `pkg install ffmpeg`. The bootstrap checks that libx264 and libx265 are present and exits if not. This is the platform's standard build, not a custom-tuned one.
- **Node.js 22 LTS:** from NodeSource on Ubuntu, from pkg (`node22`, `npm-node22`) on FreeBSD.
- **whisper-ctranslate2 0.5.9:** the runner's default CPU transcription engine, in a venv at `/opt/whisper`. Symlinked to `/usr/local/bin/whisper-ctranslate2`.
- **@peertube/peertube-runner 0.8.0:** installed globally with npm. This is the latest published version. The PeerTube repo's `packages/peertube-runner` is 0.7.0, so check which one you want.
- **Default model:** `small`, pre-downloaded with a 1-second silent clip, using int8 on CPU. The Hugging Face cache is at `/opt/hf-cache` (`HF_HOME` is set in `/etc/profile.d/bench.sh` on Ubuntu and appended to `/etc/profile` on FreeBSD).

## After launch

1. Wait for the bootstrap to finish:
   ```sh
   ssh ubuntu@<ip> 'sudo tail -f /var/log/bench-bootstrap.log'     # Ubuntu
   ssh ec2-user@<ip> 'sudo tail -f /var/log/bench-bootstrap.log'   # FreeBSD
   ssh <user>@<ip> 'cat /var/log/bench-ready'
   ```
   Start timing benchmark jobs only after `bench-ready` exists. Bootstrap time is not part of the benchmark.
2. Check the tools:
   ```sh
   ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265'
   whisper-ctranslate2 --help | head -3
   peertube-runner --help
   ```
3. Register the runner against your PeerTube instance. The bootstrap does not do this. Run `peertube-runner --help` for the exact subcommand and flags for version 0.8.0.
4. Benchmark. Keep the box and its config identical across runs.
5. Terminate when done: `./bench.sh terminate <instance-id>` or `./bench.sh terminate all`.

## Known risks

- **FreeBSD is not verified.** Package names are unconfirmed on a live host. `ctranslate2` and `av` have no FreeBSD wheels, so pip builds them from source. That may be slow or fail. Check `/var/log/bench-bootstrap.log` first.
- **ffmpeg versions differ.** Ubuntu 24.04 has 6.1. FreeBSD's version comes from the ports tree. Note that when comparing results across OSes.
- **Spot interruption** terminates the instance and skews results. Check for interruptions before trusting a run.
- **Costs** accrue while instances run. Terminate boxes you aren't using.
- **Nothing has been launched or tested end to end** from these scripts. Start with one box, `ubuntu c7i`, before launching all four.
- **Future option:** bake an AMI with everything preinstalled to skip the bootstrap on every launch.
