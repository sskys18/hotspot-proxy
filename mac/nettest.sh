#!/bin/bash
# Live check of the hotspot proxy on whatever network the Mac is on now.
# Usage: bash mac/nettest.sh [label]   (writes evidence/nettest/<time>-<label>.txt)
# On our hotspot, expects: watcher proxied, public traffic in utun199, egress IP = phone's, Tailscale up,
# no direct packet on Wi-Fi except to the phone. Elsewhere, expects: TUN off, direct internet.
set -uo pipefail
cd "$(dirname "$0")/.."
LABEL=${1:-net}
OUT=evidence/nettest/$(date +%Y%m%d-%H%M%S)-$LABEL.txt
mkdir -p evidence/nettest
WIFI=$(networksetup -listallhardwareports | awk '/Hardware Port: Wi-Fi/{getline; print $2}')
fails=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
{
  echo "time: $(date)  label: $LABEL"
  echo "wifi ip: $(ipconfig getifaddr "$WIFI")  router: $(ipconfig getoption "$WIFI" router)"
  for i in $(seq 1 12); do
    S=$(cat /var/run/hotspot-tun.json 2>/dev/null)
    case "$S" in *proxied*|*failed*) break;; esac
    sleep 5
  done
  echo "watcher: $S"
  STATE=$(echo "$S" | sed -E 's/.*"state":"([^"]*)".*/\1/')
  echo "route 1.1.1.1 via: $(route -n get 1.1.1.1 2>/dev/null | awk '/interface:/{print $2}')"
  echo "egress ip: $(curl -s -m10 https://ifconfig.me)"
  echo "dns servers: $(scutil --dns | awk '/nameserver\[0\]/{print $3; exit}')"
  if [ "$STATE" = proxied ]; then
    check "public route in TUN" '[ "$(route -n get 1.1.1.1 | awk "/interface:/{print \$2}")" = utun199 ]'
    check "https apple.com" 'curl -fs -o /dev/null -m15 https://www.apple.com'
    check "https google.com" 'curl -fs -o /dev/null -m15 https://www.google.com'
    check "no tailscale exit node" '! /opt/homebrew/bin/tailscale debug prefs | grep -q "\"ExitNodeID\": \"[^\"]"'
    check "dns resolves" '[ -n "$(dscacheutil -q host -a name example.com | grep address)" ]'
    check "tcp non-443 (port 80)" 'curl -fs -o /dev/null -m15 --retry 2 http://example.com'
    check "telegram reachable" 'curl -s -o /dev/null -m15 https://api.telegram.org'
    check "udp dns via 8.8.8.8" 'dig +time=4 +tries=1 +short example.com @8.8.8.8 | grep -q .'
    check "tailscale oci blog" 'curl -fs -o /dev/null -m15 https://free-tier-arm-instance.tailb51c65.ts.net/'
    check "dashboard block off (not office)" '[ "$(cat /var/run/dashboard-office-block.state)" = off ]'
    # Leak check: 10s of outbound Wi-Fi packets not to/from the phone proxy, DHCP or link-local.
    PHONE=$(echo "$S" | sed -E 's/.*"phone":"([^"%]*).*/\1/')
    CAP=$(mktemp "$PWD/evidence/nettest/leak.XXXXXX")
    sudo -n tcpdump -i "$WIFI" -Q out -n -l \
      "not (host $PHONE and port 8080) and not port 67 and not port 68 and not icmp6 and not arp" > "$CAP" 2>/dev/null &
    TD=$!
    curl -fs -o /dev/null -m10 https://www.apple.com; sleep 10
    sudo -n kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null
    LEAK=$(grep -cE '^[0-9]{2}:' "$CAP")
    grep -E '^[0-9]{2}:' "$CAP" | head -12 | cut -c1-150; rm -f "$CAP"
    echo "leaked packets in 10s (while loading a page): $LEAK"
    [ "$LEAK" = 0 ] || { echo "FAIL leak check"; fails=$((fails + 1)); }
  else
    check "TUN off" '[ "$(route -n get 1.1.1.1 | awk "/interface:/{print \$2}")" != utun199 ]'
    check "https apple.com direct" 'curl -fs -o /dev/null -m15 https://www.apple.com'
    check "https google.com direct" 'curl -fs -o /dev/null -m15 https://www.google.com'
    check "no tailscale exit node" '! /opt/homebrew/bin/tailscale debug prefs | grep -q "\"ExitNodeID\": \"[^\"]"'
    check "tailscale oci blog" 'curl -fs -o /dev/null -m15 https://free-tier-arm-instance.tailb51c65.ts.net/'
  fi
  echo "result: $fails failure(s)"
} 2>&1 | tee "$OUT"
echo "saved $OUT"
