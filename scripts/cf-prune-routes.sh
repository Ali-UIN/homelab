#!/usr/bin/env bash
# Remove cloudflared ingress rules that point at local ports with no service.
#
#   sudo bash cf-prune-routes.sh 18789 8000 9119
#
# What it does:
#   1. drops every ingress entry whose `service:` is localhost/127.0.0.1:<port>
#   2. shows the diff and runs `cloudflared tunnel ingress validate`
#   3. asks, then backs up the old file (config.yml.bak-<timestamp>),
#      writes the new one and restarts cloudflared
# Run without root (or with DRY_RUN=1) to only print the diff.
set -euo pipefail

CFG="${CFG:-/etc/cloudflared/config.yml}"
[ $# -gt 0 ] || { echo "usage: sudo bash $0 PORT [PORT...]" >&2; exit 1; }
for p in "$@"; do
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || { echo "not a port: $p" >&2; exit 1; }
done

PORTS="$(IFS='|'; echo "$*")"
export DROP_RE="^[[:space:]]*-?[[:space:]]*service:[[:space:]]*[a-z]+://(localhost|127\\.0\\.0\\.1):(${PORTS})/?[[:space:]]*$"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

# An entry starts at "- " and owns every following line indented deeper
# than its dash. Entries with a matching service line are dropped.
awk '
  function flush() {
    if (buf != "") { if (!drop) printf "%s", buf; else dropped++ }
    buf = ""; drop = 0; inentry = 0
  }
  {
    match($0, /^[ \t]*/); lead = RLENGTH
    if ($0 ~ /^[ \t]*- /) {
      flush(); inentry = 1; ind = lead; buf = $0 "\n"
    } else if (inentry && lead > ind && $0 !~ /^[ \t]*$/) {
      buf = buf $0 "\n"
    } else {
      flush(); print; next
    }
    if ($0 ~ ENVIRON["DROP_RE"]) drop = 1
  }
  END { flush(); print dropped + 0 " entries removed" > "/dev/stderr" }
' "$CFG" > "$tmp"

echo "---- diff ($CFG) ----"
diff -u "$CFG" "$tmp" || true

if [ "${DRY_RUN:-0}" = "1" ] || [ "$(id -u)" -ne 0 ]; then
  echo "dry run: nothing written"
  exit 0
fi

cloudflared tunnel --config "$tmp" ingress validate

read -r -p "Write this config and restart cloudflared? [y/N] " ok
[ "$ok" = "y" ] || { echo "aborted, nothing changed"; exit 0; }

cp -p "$CFG" "$CFG.bak-$(date +%Y%m%d-%H%M%S)"
install -m 600 -o root -g root "$tmp" "$CFG"
systemctl restart cloudflared
sleep 3
systemctl is-active cloudflared
