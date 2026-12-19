# PeerTube runner runner

A script for building, launching, accessing, and terminating EC2 spot
instances for doing Peertube runner tasks: transcription, transcoding,
etc.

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
- An EC2 key pair in the target region. You need the matching private key for SSH.
- A security group that allows TCP 22 from your IP.
- A subnet in the security group's VPC, with a route to an internet gateway. Bench boxes need outbound internet at bootstrap (pkg, apt, pip, npm).

## Key pair, security group and subnet

`launch` needs a key pair name (`KEY_NAME`), a security group ID (`SG_ID`) and a subnet ID (`SUBNET_ID`). It finds them in this order:

1. The env var, if set.
2. The saved choice for the region in `~/.config/bench-ec2/<region>.env`.
3. If neither exists, it lists what exists in the region and asks you to pick. The choice is saved for next time.

The subnet must be in the security group's VPC. The script lists only that VPC's subnets. A saved subnet is reused only with the saved security group.

Why the subnet matters: without a default VPC, `RunInstances` fails with `VPCIdNotSpecified` unless a subnet is given.

```sh
./bench.sh config    # re-pick and save, e.g. after changing key pairs, groups or subnets
```

The picker needs a terminal. In a script with no terminal, set the env vars instead.

## SSH port

Bench boxes run sshd on **TCP 10666**, not 22. Both bootstraps set it: FreeBSD in `sshd_config`, Ubuntu on the `ssh.socket` listener. `bench.sh` uses `SSH_PORT` (default 10666) everywhere it connects or prints an SSH command. Override with `SSH_PORT=<port>`.

- The security group allows 10666 from `0.0.0.0/0`, so sshd is reachable from the internet on any box with a public IP. Auth is key-only (the FreeBSD and Ubuntu images default to that), but it is still an exposed sshd.
- Boxes that were built or launched before this change still listen on 22 and do not match `SSH_PORT`. Rebuild the builder and AMI to get 10666.

## Usage

```sh
# optional overrides; otherwise saved choices or the picker are used
export KEY_NAME=<your-key-pair-name>
export SG_ID=<sg-id>
# optional
export SUBNET_ID=<subnet-id>
export REGION=us-east-1
export VOLUME_GB=60

./bench.sh launch ubuntu c7i [suffix]    # suffix is optional, added to the Name tag
./bench.sh config                        # re-pick key pair and security group
./bench.sh image <ubuntu|freebsd> <c6g|c7i> [label]   # bootstrap a builder, save it as an AMI, terminate the builder (30+ min)
./bench.sh amis                            # every bench AMI: id, name, state, os, family, created, label, source
./bench.sh delete-ami <ami-id|all> [-y]   # deregister bench AMIs, then delete their snapshots. Asks first unless -y. Does not touch instances.
./bench.sh list                          # status, IPs, launch times, every state, and IMAGE (custom: <name> or default (<ami-id>))
./bench.sh ssh [-v] <id-or-unique-substring>  # shell via ProxyJump orla to the private IP (SSH_KEY, JUMP_HOST override). -v also prints the exact ssh command, quoted to paste
./bench.sh terminate <instance-id>       # stop one box
./bench.sh terminate all                 # stop every bench box
./bench.sh bill [--all] [today|<days>]   # spend per day and by usage type (see Spend)
./bench.sh history [today|<days>|<start> [<end>]]  # bench boxes launched in the range: launch, end, how it ended (see History)
./bench.sh queue [days]                         # runner queue on PEERTUBE_URL (default 7-day error window). Needs PEERTUBE_ADMIN_TOKEN (see Queue)
```

Each launch:
- Makes a one-time spot request. A spot interruption terminates the instance.
- Attaches a gp3 root volume of `VOLUME_GB` GiB, deleted on termination.
- Requires IMDSv2.
- Gets a public IP (`AssociatePublicIpAddress=true`). Bootstrap needs outbound internet, and with no NAT gateway a box without a public IP can't reach the package mirrors. The security group limits SSH to your IP.
- Tags the instance `purpose=peertube-bench`, plus `os` and `family`. `list` and `terminate all` use that tag, so they only touch bench boxes.
- Resolves the AMI at launch time. Ubuntu uses the Canonical SSM parameter for 24.04. FreeBSD uses the newest `FreeBSD 15.2-RELEASE-<arch> cloud-init UFS` image from account `782442783595`.
- Waits for the instance to reach `running`, then prints the instance ID, its public and private IPs, the SSH command, and the bootstrap log command.

## Queue

`./bench.sh queue [days]` summarizes the PeerTube runner job queue on `PEERTUBE_URL` (default `https://vids-origin.horph.com`). It is read-only: it never claims or changes a job.

- Needs an admin or moderator access token in `PEERTUBE_ADMIN_TOKEN`. The runner registration token (`RUNNER_TOKEN`) does not work for this.
- The API has no state filter and caps pages at 100 jobs, so the command reads every job (about 400 requests, 4 at a time). Expect about 90 seconds on the current queue.
- Output: counts by state, pending or processing jobs, errors in the last N days grouped by type and message, completed and errored counts per runner, and median run and queue-wait time per job type.
- Needs `jq`.

## History

`./bench.sh history` lists bench boxes launched in a date range (UTC, inclusive; default `today`). Each row has launch time, end time, instance, type, and how it ended. Source is CloudTrail, which keeps 90 days. `describe-instances` forgets terminated boxes after about an hour, so it is not used for history.

- `terminated (API)`: a `TerminateInstances` call was recorded, and the end time is that call.
- `running`, `pending`, `stopping`, `stopped`: no terminate record, and EC2 reports that state now.
- `ended, no API terminate (spot reclaim?)`: no terminate record and EC2 no longer reports the box. The end time is unknown (`?`).
- Spot reclaims (`BidEvictedEvent`) are listed at the bottom with times only. CloudTrail does not name the instance for them.
- Only instances launched in the range are listed. A box launched before the range and ended inside it is missed.
- Needs `jq`.

## Spend

`./bench.sh bill` queries Cost Explorer (`us-east-1`, regardless of `REGION`) and prints spend per day and by usage type. It defaults to `today`. `bill <days>` covers that many days, ending today.

- **Default: filter by tag.** Counts only resources tagged `purpose=peertube-bench`. This needs the `purpose` tag activated as a cost allocation tag in the Billing console. Activation takes up to 24 hours and applies only to usage after that. Until then the tag filter returns nothing.
- **`--all`: no tag filter.** Shows every `SpotUsage` line item in the account, including non-bench spot usage.
- If the tagged total is $0, `bill` prints "No usage when filtering by tag, try --all to show all spot usage." If untagged spot usage is higher than tagged spot usage, it prints how much is untagged and suggests `--all`.
- Cost Explorer lags about a day, so today's figure is partial.
- Each run makes two Cost Explorer calls (tagged and untagged), about $0.02 total. `--all` makes one.

## What gets installed

Both bootstraps run once as root on first boot. Each writes a log to `/var/log/bench-bootstrap.log` and writes `/var/log/bench-ready` when it finishes. That file records the bootstrap time.

Installed on both:
- **ffmpeg:** the distro build. Ubuntu 24.04 has ffmpeg 6.1 from apt. FreeBSD uses `pkg install ffmpeg`. The bootstrap checks that libx264 and libx265 are present and exits if not. This is the platform's standard build, not a custom-tuned one.
- **Node.js 22 LTS:** from NodeSource on Ubuntu, from pkg (`node22`, `npm-node22`) on FreeBSD.
- **tmux:** from apt on Ubuntu, from pkg on FreeBSD, for running long jobs in a detachable session.
- **zsh:** from apt on Ubuntu, from pkg on FreeBSD.
- **ripgrep:** from apt on Ubuntu, from pkg on FreeBSD (`rg`).
- **whisper-ctranslate2 0.5.9:** the runner's default CPU transcription engine, in a venv at `/opt/whisper`. Symlinked to `/usr/local/bin/whisper-ctranslate2`.
- **@peertube/peertube-runner 0.8.0:** installed globally with npm. This is the latest published version. The PeerTube repo's `packages/peertube-runner` is 0.7.0, so check which one you want.
- **Default model:** `small`, pre-downloaded with a 1-second silent clip, using int8 on CPU. The Hugging Face cache is at `/opt/hf-cache` (`HF_HOME` is set in `/etc/profile.d/bench.sh` on Ubuntu and appended to `/etc/profile` on FreeBSD).

## Bench AMIs

`./bench.sh image` launches a builder from the stock image with the full bootstrap, waits for `bench-ready`, creates an AMI from it (create-image reboots the builder, so the snapshot is consistent), waits until the AMI is `available`, then terminates the builder. The AMI is tagged `purpose=peertube-bench-ami`, `os`, `family`, and `builder=<instance-id>`, with the name `bench-<os>-<family>-<label>-<UTC timestamp>`.

On the next `launch` of the same OS and family, if a terminal is attached, the script lists the matching bench AMIs next to the stock image and asks which to boot. Choosing a bench AMI boots it with `userdata-baked.sh` instead of the full bootstrap. That script only re-applies the FreeBSD DNS fix and writes `bench-ready`. Without a terminal, launch uses stock.

`launch` checks for custom bench AMIs for the same OS and family. If there are any, it asks you to pick one or the default public AMI. Each AMI is tagged `purpose=peertube-bench-ami`, `os`, `family`, `builder`, `label` and `source-ami` (the public image it was built from).

`image` pauses after the bootstrap finishes and prints the SSH command. Log in to add packages or config, then press Enter to create the AMI. Without a terminal it leaves the builder running and exits.

Things Doug likes to add to his hosts:

- Default zsh for the user:
    freebsd: sudo chsh ec2-user

- Build custom emacs on Ubuntu: https://gist.github.com/shanbhardwaj/866f20e98303379ca8bfbe2f0c5b7a87

- https://github.com/sorin-ionescu/prezto ::

    git clone --recursive https://github.com/sorin-ionescu/prezto.git "${ZDOTDIR:-$HOME}/.zprezto"

    setopt EXTENDED_GLOB
    for rcfile in "${ZDOTDIR:-$HOME}"/.zprezto/runcoms/^README.md(.N); do
      ln -s "$rcfile" "${ZDOTDIR:-$HOME}/.${rcfile:t}"
    done

- Powerlevel10K:

    Replace 'sorin' with 'powerlevel10k' in `zstyle :prezto:module:prompt theme` in ~/.zpreztorc.

 Then run zsh and answer the prompts.

- https://github.com/bbatsov/prelude ::

    curl -L https://github.com/bbatsov/prelude/raw/master/utils/installer.sh | sh

(Then do `command emacs` to pre-compile everything)

Runner settings are per launch, not in the AMI. Set them as environment variables:

```sh
export RUNNER_TOKEN=<registration-token>        # required for launch; launch refuses without it. The image builder does not need it.
export PEERTUBE_URL=https://vids-origin.horph.com   # default
export RUNNER_NAME=<name>                          # default: the Name tag, e.g. bench-freebsd-c6g-demo
./bench.sh launch freebsd c6g demo
```

They go into the instance's user-data, so they are readable from the instance metadata service and by anyone with `ec2:DescribeInstanceAttribute` on the box. Revoke the token in PeerTube when the bench is done. `RUNNER_TOKEN` may not contain `'`.

Notes:
- A bench AMI keeps whatever the bootstrap and your customization did, so rebuild it after changing a bootstrap.
- The builder is a normal spot box and is billed until it terminates. The AMI snapshot bills storage until you deregister the AMI.
- Host SSH keys are copied from the builder into the AMI. Every box booted from one AMI shares those keys.

## After launch

1. Wait for the bootstrap to finish:
   ```sh
   ssh -p 10666 ubuntu@<public-ip> 'sudo tail -f /var/log/bench-bootstrap.log'     # Ubuntu
   ssh -p 10666 ec2-user@<public-ip> 'sudo tail -f /var/log/bench-bootstrap.log'   # FreeBSD
   ssh -p 10666 <user>@<public-ip> 'cat /var/log/bench-ready'
   ```
   Start timing benchmark jobs only after `bench-ready` exists. Bootstrap time is not part of the benchmark.
2. Check the tools:
   ```sh
   ffmpeg -hide_banner -encoders | grep -E 'libx264|libx265'
   whisper-ctranslate2 --help | head -3
   peertube-runner --help
   ```
3. The runner registers and runs on its own when launched with a token. Service: `peertube-runner` (systemd on Ubuntu, rc.d `peertube_runner` on FreeBSD), running `peertube-runner server` as the login user. Logs: `journalctl -u peertube-runner` on Ubuntu, `/var/log/peertube_runner.log` on FreeBSD. `launch` refuses to start without `RUNNER_TOKEN`.
4. Benchmark. Keep the box and its config identical across runs.
5. Terminate when done: `./bench.sh terminate <instance-id>` or `./bench.sh terminate all`.

## Known risks

- **FreeBSD is partly verified.** On a live 15.2 box, DHCP leaves `/etc/resolv.conf` empty, so the bootstrap sets `nameserver 169.254.169.253` first. With that, `pkg update` and the packages `ffmpeg`, `node22`, `npm-node22` and `python311` resolve. `py311-pip` is not a package here, so the venv's bundled pip is used. `ctranslate2` and `av` have no FreeBSD wheels, so pip builds them from source. That may be slow or fail. Check `/var/log/bench-bootstrap.log` first.
- **ffmpeg versions differ.** Ubuntu 24.04 has 6.1. FreeBSD's version comes from the ports tree. Note that when comparing results across OSes.
- **Spot interruption** terminates the instance and skews results. Check for interruptions before trusting a run.
- **Costs** accrue while instances run. Terminate boxes you aren't using.
- **Nothing has been launched or tested end to end** from these scripts. Start with one box, `ubuntu c7i`, before launching all four.
- **Future option:** bake an AMI with everything preinstalled to skip the bootstrap on every launch.
