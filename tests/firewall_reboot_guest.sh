#!/usr/bin/env bash
set -Eeuo pipefail

# This test replaces firewall configuration and reboots its disposable QEMU guest.
[[ "$(< /sys/class/dmi/id/product_serial)" == vmt-firewall-reboot ]] || { echo "Missing guest marker"; exit 2; }
cd /opt/vmt-ci
exec >/dev/console 2>&1
backend="${1:?}"
case "$backend" in nftables|ufw|firewalld) ;; *) exit 2;; esac
export VMT_ASSUME_YES=1 DEBIAN_FRONTEND=noninteractive
trap 'echo "VMT FAILED $backend line $LINENO"; nft list ruleset || true; systemctl --no-block poweroff' ERR

setup() {
  apt-get -qq -o Acquire::Retries=2 -o Acquire::ForceIPv4=true update
  apt-get -qq -o Dpkg::Use-Pty=0 -o Acquire::Retries=2 -o Acquire::ForceIPv4=true install -y --no-install-recommends "$backend" iproute2
  case "$backend" in
    nftables)
      cat >/etc/nftables.conf <<'EOF'
flush ruleset
table inet fixture {
  chain guest_input {
    type filter hook input priority filter; policy drop;
    iifname "lo" accept
    ct state established,related accept
    udp dport 68 accept
    counter drop comment "fixture-drop"
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    counter comment "fixture-forward"
  }
  chain other { ip saddr 192.0.2.12 drop comment "fixture-other"; }
}
table ip fixture_nat {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr 198.51.100.0/24 masquerade comment "fixture-nat"
  }
}
EOF
      systemctl enable nftables
      systemctl restart nftables
      ;;
    ufw)
      ufw default deny incoming
      ufw deny 47031/tcp
      ufw deny 47031/udp
      ufw --force enable
      ;;
    firewalld)
      systemctl enable --now firewalld
      firewall-cmd --get-default-zone
      ;;
  esac
  cat >/etc/systemd/system/vmt-verify.service <<EOF
[Unit]
After=network-online.target nftables.service ufw.service firewalld.service vps-toolkit-open-all.service
[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vmt-ci/tests/firewall_reboot_guest.sh $backend verify
[Install]
WantedBy=multi-user.target
EOF
  systemctl enable vmt-verify.service
}

probe() {
  # Each client is in a different network namespace. Loopback would bypass UFW.
  python3 - "$1" <<'PY'
import select, socket, subprocess, sys

client = """
import socket, sys
with socket.socket(socket.AF_INET, int(sys.argv[1])) as s:
    s.settimeout(1)
    try:
        s.connect(('192.0.2.1', 47031))
        s.sendall(b'hello')
    except OSError:
        pass
"""
for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
    with socket.socket(socket.AF_INET, kind) as server:
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(('192.0.2.1', 47031))
        if kind == socket.SOCK_STREAM:
            server.listen()
        subprocess.run(['ip', 'netns', 'exec', 'peer', 'python3', '-c', client, str(int(kind))],
                       check=True, timeout=10)
        received = bool(select.select([server], [], [], 1)[0])
        print(kind.name, 'received' if received else 'blocked', flush=True)
        if received != (sys.argv[1] == 'open'):
            sys.exit(1)
PY
}

check_rules() {
  local rules marker
  if [[ "$backend" == firewalld ]]; then
    # The D-Bus name can appear before firewalld has finished loading zones.
    # Check both views before the first packet, including after each reboot.
    for _ in {1..30}; do
      if firewall-cmd --state 2>/dev/null; then break; fi
      sleep 1
    done
    firewall-cmd --state
    local layer proto expected
    local -a cmd
    for layer in runtime permanent; do
      cmd=(firewall-cmd)
      if [[ "$layer" == permanent ]]; then cmd+=(--permanent); fi
      rules="$("${cmd[@]}" --list-rich-rules)"
      printf '%s rules: %s\n' "$layer" "$rules"
      for proto in tcp udp; do
        expected="port port=\"1-65535\" protocol=\"$proto\" accept"
        if [[ "$1" == open ]]; then
          [[ "$rules" == *"$expected"* ]]
        else
          [[ "$rules" != *"$expected"* ]]
        fi
      done
    done
  fi
  if [[ "$backend" == nftables ]]; then
    rules="$(nft list ruleset)"
    for marker in fixture-drop fixture-forward fixture-other fixture-nat; do
      grep -Fq "$marker" <<<"$rules"
    done
    if [[ "$1" == open ]]; then
      [[ "$(grep -Fc 'comment "vps-toolkit-open-all"' <<<"$rules")" == 2 ]]
    elif grep -Fq vps-toolkit-open-all <<<"$rules"; then
      return 1
    fi
    echo "Original input, forward, other and NAT markers preserved"
  fi
  probe "$1"
}

boot="$(< /proc/sys/kernel/random/boot_id)"
echo "VMT $backend boot $boot"
if [[ "$2" == setup ]]; then
  setup
  phase=initial
else
  read -r phase previous <./boot-phase
  [[ "$boot" != "$previous" ]]
fi
ip netns add peer
ip link add vmt0 type veth peer name vmt1 netns peer
ip address add 192.0.2.1/30 dev vmt0
ip link set vmt0 up
ip -n peer address add 192.0.2.2/30 dev vmt1
ip -n peer link set vmt1 up
case "$phase" in
  initial)
    check_rules closed
    bash vps-tool.sh firewall open-all
    bash vps-tool.sh firewall open-all
    check_rules open
    echo "opened $boot" >./boot-phase
    ;;
  opened)
    check_rules open
    bash vps-tool.sh firewall restore-all
    check_rules closed
    echo "restored $boot" >./boot-phase
    ;;
  restored)
    check_rules closed
    echo "VMT REBOOT PASS $backend"
    systemctl --no-block poweroff
    exit 0
    ;;
  *) exit 2;;
esac
systemctl --no-block reboot
