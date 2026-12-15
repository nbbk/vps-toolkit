#!/usr/bin/env bash
set -euo pipefail
ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
export VMT_BASE_DIR="$ROOT" VMT_STATE_DIR="$work/state" VMT_LOCK_DIR="$work/lock"
export VMT_LOG_FILE="$work/log" VMT_ASSUME_YES=1
source "$ROOT/lib/core.sh"
source "$ROOT/lib/firewall.sh"
mkdir -p "$STATE_DIR" "$BACKUP_DIR"
record="$STATE_DIR/firewall-open-all.state"
detect_init_system() { echo systemd; }
open_all_backend() { echo "$backend"; }
run() { "$@"; }
systemctl() {
  case "$1" in
    is-enabled) echo enabled ;;
    *) return 2 ;;
  esac
}

# An older UFW record must survive reapplication and a partial failure.
backend=ufw
printf 'backend=ufw\nprior_incoming=reject\nprior_active=inactive\n' >"$record"
ufw() {
  printf '%s\n' "$*" >>"$work/ufw.log"
  case "$1" in
    status) printf 'Status: active\nDefault: allow (incoming), allow (outgoing)\n' ;;
    default) [ "$2" != allow ] ;;
  esac
}
if firewall_open_all; then exit 1; fi
grep -Fxq prior_incoming=reject "$record"
firewall_restore_default
grep -Fxq 'default reject incoming' "$work/ufw.log"
grep -Fxq -- '--force disable' "$work/ufw.log"
[ ! -e "$record" ]

(
  printf 'backend=ufw\nprior_incoming=deny\nprior_active=active\nufw_prepend=1\n' >"$record"
  ufw() {
    case "$*" in
      'status numbered')
        echo 'Status: active'
        echo '[ 2] 22/tcp ALLOW IN Anywhere # SSH'
        if [ ! -e "$work/deleted" ]; then
          echo '[ 1] 1:65535/tcp ALLOW IN Anywhere # vps-toolkit-open-all'
          echo '[10] 1:65535/udp (v6) ALLOW IN Anywhere (v6) # vps-toolkit-open-all'
        fi ;;
      '--force delete '*)
        echo "$3" >>"$work/deleted" ;;
    esac
  }
  firewall_restore_default
  [ "$(cat "$work/deleted")" = $'10\n1' ]
)

# Simulate distinct runtime/permanent zones, preexisting rules and undo retries.
backend=firewalld
firewall-cmd() {
  local layer=runtime proto=udp zone="${1#--zone=}" key
  case "$1" in
    --state) return 0 ;;
    --get-default-zone) echo public; return 0 ;;
    --get-active-zones) printf 'external\n  interfaces: eth0\n'; return 0 ;;
  esac
  if [[ "$*" == *--permanent* ]]; then layer=permanent; fi
  if [[ "$*" == *'"tcp"'* ]]; then proto=tcp; fi
  key="$work/$zone-$layer-$proto"
  case "$*" in
    *--query-rich-rule*) [ -e "$key" ] ;;
    *--add-rich-rule*) touch "$key" ;;
    *--remove-rich-rule*) [ ! -e "$work/fail-remove" ] && rm "$key" ;;
    *) return 2 ;;
  esac
}
touch "$work/public-permanent-tcp" "$work/public-runtime-tcp"
firewall_open_all
firewall_open_all
[ "$(grep -c '^rich=' "$record")" = 6 ]
[ -f "$work/external-permanent-udp" ] && [ -f "$work/external-runtime-tcp" ]
backend=nft
if firewall_open_all; then exit 1; fi
backend=firewalld
touch "$work/fail-remove"
if firewall_restore_default; then exit 1; fi
[ -f "$record" ]
rm "$work/fail-remove"
firewall_restore_default
[ -f "$work/public-permanent-tcp" ] && [ -f "$work/public-runtime-tcp" ]
[ ! -f "$work/external-permanent-udp" ] && [ ! -f "$work/external-runtime-tcp" ]
[ ! -f "$record" ]

# Test the actual nft batch generator, including two families and non-input chains.
cat >"$work/nft" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = -f ]; then cat >"$BATCH"; exit 0; fi
cat <<'RULES'
table ip filter { # handle 1
  chain INPUT { # handle 2
    type filter hook input priority filter; policy drop;
    tcp dport 1-65535 accept comment "vps-toolkit-open-all" # handle 3
  }
  chain FORWARD {
    type filter hook forward priority filter; policy drop;
  }
}
table ip6 filter {
  chain input {
    type filter hook input priority 0; policy drop;
  }
}
table inet vps_toolkit_family {
  chain input {
    type filter hook input priority -300; policy accept;
  }
}
RULES
EOF
chmod +x "$work/nft"
export BATCH="$work/batch" PATH="$work:$PATH"
bash "$ROOT/lib/nft_open_all.sh" apply
[ "$(grep -c '^insert rule ' "$BATCH")" = 4 ]
grep -Fxq 'delete rule ip filter INPUT handle 3' "$BATCH"
if grep -Eq 'flush|FORWARD|vps_toolkit_family' "$BATCH"; then exit 1; fi
bash "$ROOT/lib/nft_open_all.sh" remove
[ "$(cat "$BATCH")" = 'delete rule ip filter INPUT handle 3' ]
echo 'firewall-persistence: PASS'
