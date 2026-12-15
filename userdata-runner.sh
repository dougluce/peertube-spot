# 5. Runner step, appended to every rendered user-data after the base bootstrap. POSIX sh.
#    Per-launch values come from the header that bench.sh writes above the base script:
#    BENCH_PEERTUBE_URL, BENCH_RUNNER_TOKEN, BENCH_RUNNER_NAME. Empty token (image builder): no registration.
#    The token is not traced; set +x keeps it out of bench-bootstrap.log.
set +x
set +e
if [ -n "${BENCH_RUNNER_TOKEN:-}" ]; then
  case "$(uname -s)" in
    Linux) RUN_USER=ubuntu ;;
    FreeBSD) RUN_USER=ec2-user ;;
  esac
  RUN_HOME=$(eval echo "~$RUN_USER")
  PR=$(command -v peertube-runner)

  # 1. Start the server first. `register` talks to the running server over a local socket
  #    (~/.local/share/peertube-runner-nodejs/default/peertube-runner.sock), so it fails with ENOENT without it.
  #    systemd on Ubuntu, rc.d on FreeBSD.
  if [ "$(uname -s)" = Linux ]; then
    cat > /etc/systemd/system/peertube-runner.service <<UNIT
[Unit]
Description=PeerTube runner
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
Environment=HOME=$RUN_HOME
ExecStart=$PR server
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable --now peertube-runner
  else
    cat > /usr/local/etc/rc.d/peertube_runner <<RC
#!/bin/sh
# PROVIDE: peertube_runner
# REQUIRE: NETWORKING
# KEYWORD: shutdown
. /etc/rc.subr
name=peertube_runner
rcvar=peertube_runner_enable
pidfile=/var/run/peertube_runner.pid
logfile=/var/log/peertube_runner.log
command=/usr/sbin/daemon
command_args="-P \${pidfile} -p \${pidfile}.child -o \${logfile} -u $RUN_USER -- env HOME=$RUN_HOME $PR server"
load_rc_config \$name
: \${peertube_runner_enable:=NO}
run_rc_command "\$1"
RC
    chmod 0555 /usr/local/etc/rc.d/peertube_runner
    sysrc peertube_runner_enable=YES
    service peertube_runner restart || service peertube_runner start
  fi

  # 2. Register once per URL, while the server is up. A rerun or a second boot skips it.
  # Run as the login user, not root: root-run register created ~/.local/share root-owned, so the
  # server (as the login user) could not create its socket and exited.
  export RUN_HOME PR BENCH_PEERTUBE_URL BENCH_RUNNER_TOKEN BENCH_RUNNER_NAME
  if ! su -m "$RUN_USER" -c 'HOME="$RUN_HOME" "$PR" list-registered' 2>/dev/null | grep -qF "$BENCH_PEERTUBE_URL"; then
    n=0
    until su -m "$RUN_USER" -c 'HOME="$RUN_HOME" "$PR" register --url "$BENCH_PEERTUBE_URL" --registration-token "$BENCH_RUNNER_TOKEN" --runner-name "$BENCH_RUNNER_NAME"'; do
      n=$((n + 1))
      [ "$n" -ge 20 ] && { echo "runner register gave up after $n tries"; break; }
      sleep 30
    done
  fi

  # 3. Restart so the server loads the registration.
  if [ "$(uname -s)" = Linux ]; then
    systemctl restart peertube-runner
  else
    service peertube_runner restart
  fi
fi

echo "bootstrap ok in $(( $(date +%s) - T0 ))s" > /var/log/bench-ready
