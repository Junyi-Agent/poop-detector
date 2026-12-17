#!/bin/bash
# Installs or removes the root helper. Run by the app through the administrator prompt.
# usage: helper.sh install|uninstall <poopd binary> <home> <uid>
set -euo pipefail
LABEL=local.poopdetector.helper
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
DATA="/Library/Application Support/PoopDetector"

launchctl bootout "system/$LABEL" 2>/dev/null || true

case "${1:-}" in
uninstall)
  rm -f "$BIN" "$PLIST"
  rm -f "$DATA/events.jsonl" "$DATA/status.json" "$DATA/status.json.tmp"
  rmdir "$DATA" 2>/dev/null || true
  ;;
install)
  src=$2 home=$3 uid=$4
  [[ $uid =~ ^[0-9]+$ && $home == /* && -f $src ]] || { echo "bad arguments" >&2; exit 64; }
  install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools "$DATA"
  # Root-owned copy: a program running as the user must not be able to swap it.
  install -o root -g wheel -m 755 "$src" "$BIN"
  rm -f "$PLIST"
  plutil -create xml1 "$PLIST"
  plutil -insert Label -string "$LABEL" "$PLIST"
  plutil -insert ProgramArguments -array "$PLIST"
  for a in "$BIN" --home "$home" --uid "$uid"; do
    plutil -insert ProgramArguments -string "$a" -append "$PLIST"
  done
  plutil -insert RunAtLoad -bool true "$PLIST"
  plutil -insert KeepAlive -bool true "$PLIST"
  chown root:wheel "$PLIST"; chmod 644 "$PLIST"
  # bootout returns before the old job is fully gone
  for _ in 1 2 3 4 5; do launchctl bootstrap system "$PLIST" && exit 0; sleep 1; done
  exit 1
  ;;
*) echo "usage: $0 install|uninstall <binary> <home> <uid>" >&2; exit 64 ;;
esac
