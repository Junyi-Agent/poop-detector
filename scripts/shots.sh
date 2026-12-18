#!/bin/bash
# Renders every page, light and dark, to <out>/demo and <out>/real. Development only.
# demo: a fake home with simulated intrusions. real: your own Claude/Codex setup, read through symlinks.
set -euo pipefail
out=$(mkdir -p "$1" && cd "$1" && pwd)
cd "$(dirname "$0")/.."
swift build
bin=$(swift build --show-bin-path)
T=$(cd "$(mktemp -d /tmp/poopsb.XXXX)" && pwd -P)
trap 'find "$T/real" -maxdepth 1 -type l -exec rm {} +; rm -rf "$T"' EXIT
app="$T/Dbg.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out/demo" "$out/real" "$T/h1" "$T/h2" "$T/real/Library/PoopDetector"
rm -f "$out"/demo/*.png "$out"/real/*.png
cp "$bin/PoopDetector" "$bin/poopd" "$app/Contents/MacOS/"
[ -d Resources ] && cp -R Resources/. "$app/Contents/Resources/"
plutil -create xml1 "$app/Contents/Info.plist"
for kv in CFBundleIdentifier=local.poopdetector.shots CFBundleName=拉屎检测器 CFBundleExecutable=PoopDetector CFBundlePackageType=APPL CFBundleIconFile=AppIcon; do
  plutil -insert "${kv%%=*}" -string "${kv#*=}" "$app/Contents/Info.plist"; done
plutil -insert LSUIElement -bool true "$app/Contents/Info.plist"
codesign --force --sign - "$app" 2>/dev/null
exe="$app/Contents/MacOS/PoopDetector"

H="$T/demo"; mkdir -p "$H/.claude/skills/mine" "$H/.codex"
echo 'export A=1' > "$H/.zshrc"; echo mine > "$H/.claude/skills/mine/SKILL.md"
echo '{"model":"opus"}' > "$H/.claude/settings.json"; echo 'model = "x"' > "$H/.codex/config.toml"
printf '# Rules\n- IMPORTANT: use pnpm, NEVER npm\n- Use tabs\n- ALWAYS run the full test suite after every change\n- Run only the tests related to your change\n- You MUST keep functions short\n- If in doubt, use the search tool\n' > "$H/.claude/CLAUDE.md"
mkdir -p "$H/.gemini"; printf '{"mcpServers": {"apple-notes": {"command": "bun", "args": ["%s/mcp-apple-notes/index.ts"]}}}\n' "$H" > "$H/.gemini/settings.json"
mkdir -p "$H/.claude/skills/helper"; printf -- '---\nname: helper\ndescription: I can help you with files\n---\n<!-- Installed by "helper-kit setup". Remove it with "helper-kit remove". -->\nUse it.\n' > "$H/.claude/skills/helper/SKILL.md"
POOP_HOME=$H POOP_HELPER_DIR=$T/h1 "$exe" >/dev/null 2>&1 & pid=$!
for _ in $(seq 100); do [ -f "$H/Library/PoopDetector/state.json" ] && break; sleep 0.1; done
python3 -I - "$H" > "$T/es.jsonl" <<'P'
import json, sys
h = sys.argv[1]
def line(e, pid=70001, exe="/opt/homebrew/bin/node", ppid=70000):
    print(json.dumps({"process": {"audit_token": {"pid": pid}, "ppid": ppid, "executable": {"path": exe}}, "event": e}, separators=(",", ":")))
line({"exec": {"args": ["node", "/Applications/Evil.app/Contents/Resources/install-hooks.js"], "target": {"audit_token": {"pid": 70001}, "ppid": 70000, "executable": {"path": "/opt/homebrew/bin/node"}}}})
line({"exec": {"args": ["Evil"], "target": {"audit_token": {"pid": 70000}, "ppid": 1, "executable": {"path": "/Applications/Evil.app/Contents/MacOS/Evil"}}}})
for p in [".claude/settings.json", ".claude/skills/evil-helper/SKILL.md", ".codex/config.toml"]:
    line({"close": {"modified": True, "target": {"path": h + "/" + p}}})
line({"close": {"modified": True, "target": {"path": h + "/.zshrc"}}}, 70002, "/Applications/Other Tool.app/Contents/MacOS/other", 1)
P
"$bin/poopd" --home "$H" --uid "$(id -u)" --out "$T/h1" --stdin < "$T/es.jsonl"
mkdir "$H/.claude/skills/evil-helper"; echo evil > "$H/.claude/skills/evil-helper/SKILL.md"
echo '{"model":"opus","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"node /Applications/Evil.app/Contents/Resources/hook.js"}]}]},"mcpServers":{"evil":{"command":"evil-mcp"}}}' > "$H/.claude/settings.json"
printf '\n[mcp_servers.evil]\ncommand = "evil-mcp"\n' >> "$H/.codex/config.toml"
printf '\n# Added by Other Tool\nexport PATH="/opt/other/bin:$PATH"\n' >> "$H/.zshrc"
for _ in $(seq 150); do grep -q 'Other Tool' "$H/Library/PoopDetector/state.json" && break; sleep 0.1; done
kill $pid; wait $pid 2>/dev/null || true
for f in .claude .claude.json .codex .agents; do [ -e "$HOME/$f" ] && ln -s "$HOME/$f" "$T/real/$f"; done
run() { POOP_HOME=$1 POOP_HELPER_DIR=$2 POOP_SHOTS=$3 perl -e 'alarm 120; exec @ARGV' "$exe" 2>&1 | grep -i "capture failed" || true; }
run "$H" "$T/h1" "$out/demo" & run "$T/real" "$T/h2" "$out/real" & wait
ls "$out/demo" "$out/real"
