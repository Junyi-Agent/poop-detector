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
# A believable, entirely made-up setup: plugins, skills, MCP servers and a month of sessions, so every page has something to show.
python3 -I - "$H" <<'P'
import json, os, random, time, uuid
h = os.path.realpath(__import__("sys").argv[1]); random.seed(7)
def w(p, s):
    os.makedirs(os.path.dirname(h + "/" + p), exist_ok=True); open(h + "/" + p, "w").write(s)
def skill(d, name, desc, body="Steps go here.\n", head=""):
    w(f"{d}/{name}/SKILL.md", f"---\nname: {name}\ndescription: {desc}\n---\n{head}{body}")
skills = {
    "pdf-tools": "Read, fill and merge PDF files. Use when the user hands over a PDF or asks for one.",
    "old-scraper": "Scrape product pages from the 2023 shop layout into CSV, with retries, proxies, cookie handling and pagination for every category page.",
    "release-notes": "Draft release notes from merged pull requests since the last tag.",
}
for n, d in skills.items(): skill(".claude/skills", n, d)
# Installed weeks ago, so the advice is about use, not "too new to tell".
old = time.time() - 86400 * 45
for d in ["mine", "helper", *skills]:
    for root, dirs, files in os.walk(f"{h}/.claude/skills/{d}"):
        for f in files: os.utime(os.path.join(root, f), (old, old))
    os.utime(f"{h}/.claude/skills/{d}", (old, old))
w(".claude.json", json.dumps({"mcpServers": {
    "github": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-github"]},
    "notes": {"command": "/Applications/Notes Bridge.app/Contents/MacOS/notes-mcp"}}}, indent=2))
plugins = {"code-review@acme-plugins": True, "commit-helper@acme-plugins": True, "figma-export@design-tools": False}
w(".claude/settings.json", json.dumps({"model": "opus", "enabledPlugins": plugins}, indent=2))
inst = {}
for pid in plugins:
    n, m = pid.split("@"); root = f"{h}/.claude/plugins/cache/{m}/{n}/1.0.0"
    w(f".claude/plugins/cache/{m}/{n}/1.0.0/.claude-plugin/plugin.json", json.dumps({"name": n}))
    inst[pid] = [{"scope": "user", "installPath": root, "version": "1.0.0", "installedAt": "2026-11-02T09:00:00.000Z"}]
w(".claude/plugins/installed_plugins.json", json.dumps({"version": 2, "plugins": inst}, indent=2))
w(".claude/plugins/known_marketplaces.json", json.dumps({m: {"source": {"source": "github", "repo": f"example/{m}"}} for m in ["acme-plugins", "design-tools"]}, indent=2))
claude_md = open(h + "/.claude/CLAUDE.md").read()
listing = {"pdf-tools": skills["pdf-tools"], "old-scraper": skills["old-scraper"], "release-notes": skills["release-notes"],
           "helper": "I can help you with files", "code-review:review": "Review the current diff for bugs, risky changes and missing tests before you open a pull request.",
           "commit-helper:commit": "Write a conventional commit message for the staged changes, grouping them by scope and keeping the subject under 72 characters, with a body that explains why.",
           "commit-helper:changelog": "Turn the commits since the last tag into a grouped changelog section with links to every pull request and issue that it mentions, sorted by type.",
           "commit-helper:squash": "Suggest how to squash a messy branch into a few reviewable commits, with a message for each one, before you push it for review.",
           "simplify": "Review changed code for reuse and simplification.", "init": "Write a CLAUDE.md for this repository."}
schema = ' {"type":"object","properties":{"owner":{"type":"string","description":"Repository owner"},"repo":{"type":"string","description":"Repository name"},"page":{"type":"number","description":"Page number for pagination (min 1)"},"perPage":{"type":"number","description":"Results per page for pagination (min 1, max 100)"}},"required":["owner","repo"]}'
tools = [f"mcp__github__{t}: {d}{schema}" for t, d in [("create_issue", "Create a new issue in a GitHub repository"), ("list_pull_requests", "List pull requests in a repository"),
         ("get_file_contents", "Get the contents of a file or directory"), ("search_code", "Search for code across repositories"), ("create_pull_request", "Create a new pull request"),
         ("add_issue_comment", "Add a comment to an existing issue"), ("list_commits", "Get list of commits of a branch"), ("merge_pull_request", "Merge a pull request")]]
proj = ".claude/projects/-Users-demo-shop-app"
def line(d, t): d["timestamp"] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t)); return json.dumps(d, separators=(",", ":"))
def session(t, uses, name=None):
    out = [line({"attachment": {"type": "skill_listing", "names": list(listing), "content": "\n".join(f"- {k}: {v}" for k, v in listing.items())}}, t),
           line({"attachment": {"type": "deferred_tools_delta", "addedLines": tools}}, t),
           line({"attachment": {"type": "instructions", "files": [{"path": h + "/.claude/CLAUDE.md", "content": claude_md}]}}, t)]
    for i, (tool, inp) in enumerate(uses):
        out.append(line({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": f"t{t}{i}", "name": tool, "input": inp}]}}, t + 60 * (i + 1)))
    p = f"{h}/{proj}/{name or uuid.UUID(int=random.getrandbits(128))}.jsonl"
    os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "w").write("\n".join(out) + "\n"); os.utime(p, (t, t))
now = time.time()
for i in range(60):
    t = now - 86400 * 25 * (i + 1) / 60
    uses = []
    if i % 3 == 0: uses.append(("Skill", {"skill": "pdf-tools"}))
    if i % 2 == 0: uses.append(("mcp__github__list_pull_requests", {}))
    if i % 6 == 1: uses.append(("Skill", {"skill": "code-review:review"}))
    if i % 20 == 5: uses.append(("Skill", {"skill": "release-notes"}))
    session(t, uses)
# A skill another session wrote by hand: nothing inside says who, the session log does.
skill(".claude/skills", "changelog-style", "Keep CHANGELOG.md entries in the house style: one line per change, newest first.")
listing["changelog-style"] = "Keep CHANGELOG.md entries in the house style: one line per change, newest first."
session(now, [("Bash", {"command": "mkdir -p ~/.claude/skills/changelog-style && cat > ~/.claude/skills/changelog-style/SKILL.md <<'EOF'"})], "c0ffee00-0000-4000-8000-000000000001")
P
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
python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["hooks"]={"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"node /Applications/Evil.app/Contents/Resources/hook.js"}]}]}; d["mcpServers"]={"evil":{"command":"evil-mcp"}}; json.dump(d,open(p,"w"),indent=2)' "$H/.claude/settings.json"
printf '\n[mcp_servers.evil]\ncommand = "evil-mcp"\n' >> "$H/.codex/config.toml"
printf '\n# Added by Other Tool\nexport PATH="/opt/other/bin:$PATH"\n' >> "$H/.zshrc"
for _ in $(seq 150); do grep -q 'Other Tool' "$H/Library/PoopDetector/state.json" && break; sleep 0.1; done
kill $pid; wait $pid 2>/dev/null || true
for f in .claude .claude.json .codex .agents; do [ -e "$HOME/$f" ] && ln -s "$HOME/$f" "$T/real/$f"; done
run() { POOP_HOME=$1 POOP_HELPER_DIR=$2 POOP_SHOTS=$3 perl -e 'alarm 120; exec @ARGV' "$exe" 2>&1 | grep -i "capture failed" || true; }
run "$H" "$T/h1" "$out/demo" & run "$T/real" "$T/h2" "$out/real" & wait
ls "$out/demo" "$out/real"
