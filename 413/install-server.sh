#!/bin/bash
# Installs or upgrades the CinderVPN server on a systemd Linux machine (Ubuntu recommended).
#   sudo ./install-server.sh --city Chicago [--host PUBLIC_IP] [--port 443]
#   sudo ./install-server.sh --rotate    upgrade: new server identity, every old invite code stops working
# If anything goes wrong during an upgrade, the previous version is put back.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "Run this with sudo."; exit 1; }
# One at a time: a dropped connection can leave an earlier run finishing up.
exec 9>/run/cindervpn-install.lock; flock -w 300 9 || { echo "Another installation is still running."; exit 1; }
CITY=""; HOST=""; PORT=443; ROTATE=""; ACCEPT=""
while [ $# -gt 0 ]; do case "$1" in
  --city) CITY="$2"; shift 2;; --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;; --rotate) ROTATE=1; shift;; --accept-changes) ACCEPT=1; shift;;
  *) echo "Unknown option: $1"; exit 1;; esac; done
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "Bad port"; exit 1; }
case "$(uname -m)" in x86_64) A=amd64;; aarch64) A=arm64;; *) echo "Unsupported processor"; exit 1;; esac
[ -c /dev/net/tun ] || { echo "This server has no /dev/net/tun. Ask the provider to enable TUN, or use a KVM server."; exit 1; }
command -v nft >/dev/null && command -v ip >/dev/null || { apt-get update -q && apt-get install -yq nftables iproute2; }
CONF=/etc/cindervpn/server.json; BIN=/usr/local/bin/cinder-server; UNIT=/etc/systemd/system/cindervpn.service
if [ -z "$HOST" ] && [ ! -f "$CONF" ]; then
  HOST=$(ip -4 route get 9.9.9.9 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  case "$HOST" in ""|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
    echo "This machine only sees a private address ($HOST). Run again with --host and the public IP your provider shows."; exit 1;; esac
fi

# Nothing is changed until the new program has proven it can reach encrypted DNS.
chmod 755 "cinder-server-$A"
"./cinder-server-$A" check-dns || { echo "This server can't reach encrypted DNS (Quad9, port 853). Nothing was changed."; exit 1; }

# Settings files are locked against changes on a hardened machine. They are
# unlocked now and locked again at the end, whatever happens.
HARD=""; [ -d /etc/cinder-harden ] && HARD=1
if [ -x /usr/local/sbin/cinder-watch ] && [ -s /var/lib/cinder-harden/baseline ]; then
  # An update makes the machine as it is the new normal, so look first.
  if FOUND=$(/usr/local/sbin/cinder-watch now); then echo "Tamper check: $FOUND"
  else
    echo "$FOUND"
    [ -n "$ACCEPT" ] || { echo "Nothing was updated, because of these changes. If you know what they are, run this again with --accept-changes."; exit 3; }
    cp -a /var/lib/cinder-harden/baseline "/var/lib/cinder-harden/baseline.$(date +%s)"
  fi
fi
BK=$(mktemp -d); chmod 700 "$BK"; UPGRADE=""; DONE=""
finish() {
  code=$?; set +e
  # Finish even if whoever started this is gone.
  trap '' PIPE HUP INT TERM
  if [ -z "$DONE" ] && [ -n "$UPGRADE" ]; then
    echo "The upgrade failed. Putting the previous version back."
    systemctl stop cindervpn 9>&-
    # Copy beside, then swap: a program that is still running can't be overwritten.
    put() { cp -a "$1" "$2.old" && mv -f "$2.old" "$2" || echo "Could not restore $2"; }
    put "$BK/server.json" "$CONF"; put "$BK/bin" "$BIN"; put "$BK/unit" "$UNIT"
    systemctl daemon-reload; ip link del cinder0 2>/dev/null; systemctl restart cindervpn 9>&-
  fi
  [ -f "$BK/server.json" ] && shred -u "$BK/server.json"
  [ -x /usr/local/sbin/cinder-lock ] && /usr/local/sbin/cinder-lock on
  [ -n "$DONE" ] && [ -x /usr/local/sbin/cinder-watch ] && /usr/local/sbin/cinder-watch baseline
  rm -rf "$BK"; exit $code
}
trap finish EXIT
[ -x /usr/local/sbin/cinder-lock ] && /usr/local/sbin/cinder-lock off
if [ -f "$CONF" ] && [ -f "$BIN" ] && [ -f "$UNIT" ]; then
  cp -a "$CONF" "$BK/server.json"; cp -a "$BIN" "$BK/bin"; cp -a "$UNIT" "$BK/unit"; UPGRADE=1
fi

# The service runs as its own user with no shell, no home and no root rights.
id cindervpn >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin cindervpn
systemctl stop cindervpn 2>/dev/null || true
install -m 755 "cinder-server-$A" "$BIN.new"; mv -f "$BIN.new" "$BIN"
CODE=""
if [ ! -f "$CONF" ]; then
  "$BIN" init --host "$HOST" --port "$PORT" --city "$CITY"; CODE=$("$BIN" add-user laptop)
elif [ -n "$ROTATE" ]; then CODE=$("$BIN" rotate laptop); fi
cat > "$UNIT" <<U
[Unit]
Description=CinderVPN server
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0
[Service]
User=cindervpn
Group=cindervpn
ExecStartPre=+$BIN setup-net cindervpn
ExecStart=$BIN run
Restart=always
RestartSec=2
UMask=0077
LimitCORE=0
LimitNOFILE=8192
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
ProtectSystem=strict
ProtectHome=yes
ProtectProc=invisible
ProtectClock=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
PrivateTmp=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=landlock_create_ruleset landlock_add_rule landlock_restrict_self
NotifyAccess=main
SystemCallErrorNumber=EPERM
[Install]
WantedBy=multi-user.target
U
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow "$PORT/tcp" >/dev/null; ufw allow "$PORT/udp" >/dev/null; ufw allow in on cinder0 >/dev/null; ufw route allow in on cinder0 >/dev/null
fi
# Some images (Oracle Cloud's Ubuntu) ship iptables rules that reject everything but SSH.
# CinderVPN's own nftables rules run first and are stricter about what cinder0 may reach.
if command -v iptables >/dev/null && iptables -S 2>/dev/null | grep -Eq '^-A (INPUT|FORWARD) .*-j (REJECT|DROP)|^-P (INPUT|FORWARD) DROP'; then
  allow() { iptables -C "$@" 2>/dev/null || iptables -I "$@"; }
  allow INPUT -p tcp --dport "$PORT" -j ACCEPT
  allow INPUT -p udp --dport "$PORT" -j ACCEPT
  allow INPUT -i cinder0 -j ACCEPT
  allow FORWARD -i cinder0 -j ACCEPT
  allow FORWARD -o cinder0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  if command -v netfilter-persistent >/dev/null; then netfilter-persistent save >/dev/null 2>&1 || true; fi
fi
systemctl daemon-reload; systemctl enable -q cindervpn; systemctl restart cindervpn 9>&-
for _ in 1 2 3 4 5 6 7 8 9 10; do sleep 1; ss -Hltn "sport = :$PORT" | grep -q . && break; done
sleep 3
if ! systemctl is-active -q cindervpn || ! ss -Hltn "sport = :$PORT" | grep -q . || ! ss -Hlun "sport = :$PORT" | grep -q .; then
  journalctl -u cindervpn -n 20 --no-pager; exit 1
fi
[ "$(ps -o user= -C cinder-server | sort -u | tr -d ' ')" = cindervpn ] || { echo "The server is not running as its own user."; exit 1; }
DONE=1

# --- the machine itself ---
# Sign-in with a key only, never a password, never as root. Done only with proof
# that this user has just signed in with a key, so nobody can be locked out.
ME=${SUDO_USER:-root}; KEYS=$(getent passwd "$ME" | cut -d: -f6)/.ssh/authorized_keys
bykey() { journalctl -t sshd -t sshd-session --since "-30min" --no-pager 2>/dev/null | grep -q "Accepted publickey for $ME from"; }
if [ "$ME" = root ] || [ ! -d /etc/ssh/sshd_config.d ] || ! ssh-keygen -lf "$KEYS" >/dev/null 2>&1 || ! bykey; then
  echo "Server sign-in: left as it was, because key sign-in couldn't be confirmed."
else
  S=/etc/ssh/sshd_config.d/00-cindervpn.conf
  cat > $S <<C
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
MaxAuthTries 3
LoginGraceTime 20
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
C
  if sshd -t; then systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true; echo "Server sign-in: key only"; else rm -f $S; echo "Server sign-in settings left as they were."; fi
fi
# System updates install themselves: security fixes and bug fixes, looked for four
# times a day. One that needs a restart gets it at 10:00 UTC, early morning in the US.
if command -v apt-get >/dev/null; then
  command -v unattended-upgrade >/dev/null || { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq unattended-upgrades; } >/dev/null 2>&1 || true
  if command -v unattended-upgrade >/dev/null; then
    printf 'APT::Periodic::Update-Package-Lists "always";\nAPT::Periodic::Unattended-Upgrade "always";\nAPT::Periodic::AutocleanInterval "7";\n' > /etc/apt/apt.conf.d/20auto-upgrades
    printf 'Unattended-Upgrade::Allowed-Origins:: "${distro_id}:${distro_codename}-updates";\nUnattended-Upgrade::Automatic-Reboot "true";\nUnattended-Upgrade::Automatic-Reboot-WithUsers "true";\nUnattended-Upgrade::Automatic-Reboot-Time "10:00";\nUnattended-Upgrade::Remove-Unused-Kernel-Packages "true";\n' > /etc/apt/apt.conf.d/52cindervpn
    mkdir -p /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 2,8,14,20:00\nRandomizedDelaySec=20m\n' > /etc/systemd/system/apt-daily.timer.d/cinder.conf
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 2,8,14,20:40\nRandomizedDelaySec=20m\n' > /etc/systemd/system/apt-daily-upgrade.timer.d/cinder.conf
    systemctl daemon-reload; systemctl restart apt-daily.timer apt-daily-upgrade.timer 9>&- 2>/dev/null || true
    echo "Automatic system updates: on, four times a day"
  fi
fi
# CinderVPN updates itself too, but only to releases signed by its owner.
if "$BIN" version >/dev/null 2>&1; then
  printf '[Unit]\nDescription=CinderVPN update check\nAfter=network-online.target\n[Service]\nType=oneshot\nExecStart=%s update\nTimeoutStartSec=20min\nKillMode=process\nPrivateTmp=yes\nLockPersonality=yes\nRestrictRealtime=yes\n' "$BIN" > /etc/systemd/system/cinder-autoupdate.service
  printf '[Unit]\nDescription=CinderVPN update check\n[Timer]\nOnBootSec=10min\nOnUnitActiveSec=1h\nRandomizedDelaySec=10min\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/cinder-autoupdate.timer
  systemctl daemon-reload; systemctl enable -q cinder-autoupdate.timer 9>&-; systemctl start cinder-autoupdate.timer 9>&- 2>/dev/null || true
  echo "Automatic CinderVPN updates: on"
fi
if [ -n "$HARD" ]; then
  # Files that only an update should ever change can't be altered in between,
  # and every day the machine checks that nothing was changed anyway.
  cat > /usr/local/sbin/cinder-lock <<'END_LOCK'
#!/bin/bash
# cinder-lock on|off: make the files that decide who gets in unchangeable.
f="+i"; [ "${1:-on}" = off ] && f="-i"
for x in /etc/cinder-harden/fw.nft /etc/sysctl.d/99-zz-cinder.conf /etc/ssh/sshd_config.d/*.conf /home/*/.ssh/authorized_keys \
  /etc/systemd/system/cindervpn.service /etc/systemd/system/cindervpn.service.d/*.conf /etc/systemd/system/cinder-*.service /etc/systemd/system/cinder-*.timer \
  /usr/local/bin/cinder-server /usr/local/sbin/cinder-* /etc/audit/rules.d/cinder.rules; do
  [ -f "$x" ] && chattr $f "$x" 2>/dev/null
done; true
END_LOCK
  cat > /usr/local/sbin/cinder-watch <<'END_WATCH'
#!/bin/bash
# cinder-watch baseline   remember the machine as it is now
# cinder-watch now        compare once and say what differs
# cinder-watch daily      the same, for the timer; the app shows the verdict
export LC_ALL=C.UTF-8 PATH=/usr/sbin:/usr/bin:/sbin:/bin
B=/var/lib/cinder-harden/baseline; R=/run/cinder-watch
owned(){ dpkg -S "$1" >/dev/null 2>&1 || dpkg -S "${1#/usr}" >/dev/null 2>&1; }
snapshot(){
  shopt -s nullglob dotglob
  for f in /usr/local/bin/* /usr/local/sbin/* /usr/local/lib/*.so* /etc/cindervpn/* /etc/cinder-harden/* /etc/ssh/sshd_config /etc/ssh/sshd_config.d/* /etc/sysctl.conf /etc/sysctl.d/* \
    /home/*/.ssh/* /root/.ssh/* /etc/sudoers /etc/sudoers.d/* /etc/nsswitch.conf /etc/ld.so.preload /etc/ld.so.conf /etc/ld.so.conf.d/* /etc/hosts /etc/crontab /etc/cron.*/* /var/spool/cron/crontabs/* \
    /etc/rc.local /etc/profile /etc/profile.d/* /etc/bash.bashrc /home/*/.bashrc /home/*/.profile /root/.bashrc /root/.profile /etc/apt/sources.list /etc/apt/sources.list.d/* /etc/apt/apt.conf.d/* \
    /etc/audit/rules.d/* /etc/modules /etc/modules-load.d/* /etc/udev/rules.d/* /etc/default/grub /etc/default/grub.d/*; do
    # Files from system packages change with updates; dpkg checks those below.
    [ -f "$f" ] && ! owned "$f" && echo "file $(sha256sum "$f" | cut -c1-64) $(stat -c '%a %U' "$f") $f"
  done
  find /etc/systemd/system /etc/systemd/network -type f 2>/dev/null | while read -r f; do echo "service $(sha256sum "$f" | cut -c1-64) $f"; done
  find / -xdev -type f -perm /6000 2>/dev/null | while read -r f; do owned "$f" || echo "root-rights program $f"; done
  awk -F: '$3==0||$7!~/(nologin|false|sync)$/{print "account",$1,$3,$7}' /etc/passwd
  getent group sudo adm | cut -d: -f1,4 | sed 's/^/group /'
  ss -Hltunp | sed -n 's/^\([a-z]*\) .*:\([0-9]*\) .*users:(("\([^"]*\)".*/listens \1 \2 \3/p' | sed 's/^listens tcp 22 systemd$/listens tcp 22 sshd/' | grep -v 'systemd-timesyn\|udp [0-9]\{5\} systemd-resolve'
  echo "firewall $(nft list table inet cinderhard 2>/dev/null | sed -n '/chain \(input\|forward\|output\)/,/}/p' | sha256sum | cut -c1-64)"
  echo "kernel $(cat /sys/kernel/security/lockdown 2>/dev/null)"
  dpkg --verify 2>/dev/null | sed 's/^/package /'
}
compare(){ snapshot | sort -u | diff "$B" - | sed -n 's/ [0-9a-f]\{64\}\( \|$\)/ /; s/^</was:/p; s/^>/now:/p'; }
case "${1:-now}" in
baseline) snapshot | sort -u > $B.new && chmod 600 $B.new && mv -f $B.new $B; mkdir -p $R; chmod 755 $R; echo ok > $R/status; chmod 644 $R/status; rm -f $R/changes;;
accept) # one file was changed on purpose
  [ -s $B ] && [ -f "${2:-}" ] && { grep -v " $2\$" $B; echo "file $(sha256sum "$2" | cut -c1-64) $(stat -c '%a %U' "$2") $2"; } | sort -u > $B.new && chmod 600 $B.new && mv -f $B.new $B;;
now|daily)
  [ -s $B ] || { echo "no baseline"; exit 1; }
  d=$(compare)
  # A system update may be halfway. Only what is still different later counts.
  if [ -n "$d" ] && [ "${1:-}" = daily ]; then sleep ${WAIT:-600}; d=$(compare); fi
  mkdir -p $R; chmod 755 $R
  if [ -z "$d" ]; then echo ok > $R/status; rm -f $R/changes; echo "nothing has been tampered with"
  else (umask 077; echo "$d" > $R/changes); echo changed > $R/status; echo "CHANGES FOUND:"; echo "$d" | head -40; fi
  chmod 644 $R/status; [ -z "$d" ];;
esac
END_WATCH
  chmod 700 /usr/local/sbin/cinder-lock /usr/local/sbin/cinder-watch
  printf '[Unit]\nDescription=Daily tamper check\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/cinder-watch daily\nSuccessExitStatus=1\nNice=19\nIOSchedulingClass=idle\n' > /etc/systemd/system/cinder-watch.service
  printf '[Unit]\nDescription=Daily tamper check\n[Timer]\nOnBootSec=5min\nOnUnitActiveSec=1d\nRandomizedDelaySec=30min\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/cinder-watch.timer
  # The hardening script must unlock what it changes. The copy on this machine is older.
  if [ -f /usr/local/sbin/cinder-harden ] && ! grep -q cinder-lock /usr/local/sbin/cinder-harden; then
    sed -i '1a [ -x /usr/local/sbin/cinder-lock ] \&\& /usr/local/sbin/cinder-lock off' /usr/local/sbin/cinder-harden
  fi
  systemctl daemon-reload; systemctl enable -q cinder-watch.timer; systemctl start cinder-watch.timer 9>&-
  echo "Daily tamper check: on. Settings files: locked."
fi
systemd-analyze security cindervpn --no-pager 2>/dev/null | tail -1 || true
echo "Server version $("$BIN" version 2>/dev/null || echo 4) is running."
if [ -n "$CODE" ]; then echo; echo "Copy this whole invite code into CinderVPN > Add server:"; echo; echo "$CODE"; echo
else echo "Existing invite codes still work."; fi
echo "If your provider has its own firewall page, open port $PORT for both TCP and UDP."
