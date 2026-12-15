#!/usr/bin/env bash
# Copied to /etc for boot. It must work independently of the toolkit checkout.
set -euo pipefail
export LC_ALL=C
case "$1" in apply|remove) ;; *) exit 2 ;; esac
if [ "$1" = apply ] && [ "${2:-}" = boot ]; then
  if firewall-cmd --state >/dev/null 2>&1 ||
     LC_ALL=C LANGUAGE=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    echo 'A firewall manager has taken over. Skipping native nftables rules.' >&2
    exit 1
  fi
fi

# Accept in every input filter base chain: a later base chain can still drop
# traffic accepted in an earlier one. Keep NAT, forward and output untouched.
# Reposition only our own rules. The batch commits atomically, including deletes.
batch="$(nft -a -n list ruleset | awk -v action="$1" '
  $1=="table" && $4=="{" {
    family=$2; table=$3; input=0; chain=""
    next
  }
  $1=="chain" && $3=="{" {chain=$2; input=0; next}
  $1=="}" {input=0; chain=""; next}
  $1=="type" && $2=="filter" && $3=="hook" && $4=="input" {
    if (family !~ /^(ip|ip6|inet)$/ || table=="vps_toolkit_family") next
    if (table !~ /^[a-zA-Z_][a-zA-Z0-9_.-]*$/ || chain !~ /^[a-zA-Z_][a-zA-Z0-9_.-]*$/) {
      print "Unsupported nft input chain name" >"/dev/stderr"; exit 1
    }
    input=1
    target=family " " table " " chain
    if (action=="apply") {
      print "insert rule " target " tcp dport 1-65535 accept comment \"vps-toolkit-open-all\""
      print "insert rule " target " udp dport 1-65535 accept comment \"vps-toolkit-open-all\""
    }
    next
  }
  input && /comment "vps-toolkit-open-all"/ {
    if ($(NF-1)!="handle" || $NF !~ /^[0-9]+$/) exit 1
    print "delete rule " target " handle " $NF
  }
')"
if [ -n "$batch" ]; then nft -f - <<<"$batch"; fi
