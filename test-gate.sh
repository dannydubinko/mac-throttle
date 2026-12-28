#!/bin/bash
# test-gate.sh: tests throttle-gate.sh and `connect-claude.sh --hook`. Usage: ./test-gate.sh   (a few seconds)
# Sample hook input, a fake throttle, a fake list of booted simulators and a home folder of its own.
# It starts no build and boots no simulator, and your settings stay as they are. Exit 0 = all passed.
dir="$(cd "$(dirname "$0")" && pwd)"
t=$(mktemp -d -t throttle-test) || exit 1
trap 'rm -rf "$t"' EXIT
failed=0 passed=0

# A copy of the gate in a folder of its own, so it never finds a throttle beside it.
mkdir "$t/hook" && cp "$dir/throttle-gate.sh" "$t/hook/gate.sh"
mkdir -p "$t/bin" "$t/home/Library/Application Support/MacThrottleDial"
notes="$t/home/Library/Application Support/MacThrottleDial/claude-boots"

cat > "$t/throttle" <<'F'
#!/bin/bash
if [[ $1 == go ]]; then echo "$*" >> "$FAKE/calls"; echo "$ANSWER"; exit "$RC"; fi
echo '{"chip_temp_c":91,"chip_limit_c":90,"simulators_booted":1,"max_simulators":99,"xcodebuild_running":0,"max_builds":99}'
F
# Says which simulators are booted, the way the real pgrep does. PGREP_RC: a pgrep that fails.
cat > "$t/bin/pgrep" <<'F'
#!/bin/bash
[[ -z $PGREP_RC ]] || exit "$PGREP_RC"
[[ -s $FAKE/booted ]] || exit 1
n=100
while read -r d; do n=$((n+1)); [[ "$*" == *-lf* ]] && echo "$n launchd_sim $d/data/var/run/launchd_bootstrap.plist" || echo "$n"; done < "$FAKE/booted"
F
chmod 700 "$t/throttle" "$t/bin/pgrep"

ON=11111111-AAAA-BBBB-CCCC-000000000001    # iPhone 17 Pro
OFF=22222222-AAAA-BBBB-CCCC-000000000002   # a simulator that is off
booted() { # UDID:NAME ...   which simulators are on. None without an argument. NAME empty = no readable name
  local one
  : > "$t/booted"
  for one in "$@"; do
    mkdir -p "$t/dev/${one%%:*}"; rm -f "$t/dev/${one%%:*}/device.plist"
    [[ -z ${one#*:} ]] || plutil -create xml1 "$t/dev/${one%%:*}/device.plist"
    [[ -z ${one#*:} ]] || plutil -insert name -string "${one#*:}" "$t/dev/${one%%:*}/device.plist"
    echo "$t/dev/${one%%:*}" >> "$t/booted"
  done
}

# ---- The gate ----
hook() { # tool name, tool_input as JSON: what Claude Code sends before a tool call
  /usr/bin/jq -e . >/dev/null 2>&1 <<< "$2" || echo "$2" >> "$t/bad-input"   # a mistake here would pass as "it runs"
  printf '{"session_id":"abc","transcript_path":"/x.jsonl","cwd":"/x","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"%s","tool_input":%s,"tool_use_id":"toolu_1"}' "$1" "$2"
}
sim() { hook "mcp__Claude_Code_iOS_Simulator__$1" "$2"; }
# control ACTION [KEY VALUE]. Built here: macOS bash splits JSON that is quoted inside "$( )".
control() { local j="{\"action\":\"$1\""; [[ -z ${2:-} ]] || j+=",\"$2\":\"$3\""; sim control "$j}"; }
bash_hook() { hook Bash "{\"command\":$(/usr/bin/jq -Rsn --arg c "$1" '$c')}"; }
run() { # input: fills $code, $err, $out and $calls. RC and ANSWER say what the fake throttle answers
  : > "$t/calls"; rm -f "$notes"
  out=$(env HOME="$t/home" PATH="$t/bin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE="$t" RC="${RC:-0}" ANSWER="${ANSWER:-ok}" \
    THROTTLE_BIN="${THROTTLE_BIN:-$t/throttle}" PGREP_RC="${PGREP_RC:-}" /bin/bash "$t/hook/gate.sh" 2>"$t/err" <<< "$1")
  code=$?; err=$(cat "$t/err"); calls=$(cat "$t/calls")
}
noted() { [[ -s $notes ]] && sed 's/^[0-9]* //' "$notes" | paste -sd, - || true; }
ok() { # text, then a test
  local text=$1; shift
  if "$@"; then passed=$((passed+1)); else failed=$((failed+1)); echo "FAIL  $text   [exit $code, asked '$calls', noted '$(noted)'] $err $out"; fi
}
held()    { [[ $code == 2 && $calls == "go $1 --start" && $err == "Mac Throttle: hold."* && $err == *"wait $1"* ]]; }
free()    { [[ $code == 0 && -z $calls && -z $err && -z $out && -z $(noted) ]]; }   # not even asked
allowed() { [[ $code == 0 && $calls == "go $1 --start" && -z $err && -z $out ]]; }
has()     { [[ $err == *"$1"* ]]; }
lacks()   { [[ $err != *"$1"* ]]; }

hot="chip 91 of 90°C"
booted "$ON:iPhone 17 Pro"

# The build tool
input=$(sim build '{"action":"build","scheme":"App","project_path":"/x/App.xcodeproj"}')
RC=1 ANSWER=$hot run "$input"
ok "build is held" held build
ok "build: same tool again" has "call the same tool again with the same input (mcp__Claude_Code_iOS_Simulator__build)"
ok "build: not another way" has "do not build or boot another way"
ok "build: queue words" has "Build in queue · $hot"
ok "build: background wait" has "in the background (run_in_background"
RC=0 run "$input";                                        ok "build is allowed" allowed build
RC=0 run "$(sim build '{"action":"build","scheme":"App","device":"iPhone Air"}')"
ok "build boots nothing, so notes nothing" [ -z "$(noted)" ]
RC=1 run "$(sim build '{"action":"build_status","build_id":"1"}')";  ok "build_status is never held" free
RC=1 run "$(sim build '{}')";                             ok "build without an action runs" free

# attach and launch, a simulator that is on
lower=$(tr 'A-F' 'a-f' <<< "$ON")
for action in attach launch; do
  RC=1 run "$(control $action device 'iPhone 17 Pro')"; ok "$action: booted, by name" free
  RC=1 run "$(control $action udid $ON)";               ok "$action: booted, by udid" free
  RC=1 run "$(control $action udid $lower)";            ok "$action: booted, udid in small letters" free
  RC=1 run "$(control $action app_path /x/App.app)";    ok "$action: no name, one is on" free
done

# attach and launch that would boot a new one
for action in attach launch; do
  RC=1 ANSWER=$hot run "$(control $action device 'iPhone Air')"; ok "$action: would boot, by name, held" held simulator
done
ok "launch: same tool again" has "call the same tool again with the same input (mcp__Claude_Code_iOS_Simulator__control)"
ok "launch: queue words" has "Simulator in queue · $hot"
ok "a held boot is not noted" [ -z "$(noted)" ]
RC=1 run "$(control launch udid $OFF)";           ok "would boot, by udid, held" held simulator
RC=1 run "$(control launch device 'iPhone 17')";  ok "a name that only starts like a booted one, held" held simulator
RC=1 ANSWER="simulators 2 of 2" run "$(control launch device 'iPhone Air')"
ok "too many simulators, held" held simulator
ok "too many: says to use a booted one" has "Use a booted simulator (name it in device)"
ok "too many: no talk of commands" lacks "as its own command"
RC=0 run "$(control attach device 'iPhone Air')"; ok "would boot, allowed" allowed simulator
ok "and noted as Claude's, by name" [ "$(noted)" = "iPhone Air" ]
RC=0 run "$(control launch udid $OFF)";           ok "noted by udid" [ "$(noted)" = "$OFF" ]
booted
RC=1 ANSWER=$hot run "$(control attach)";         ok "none on, no name: held" held simulator
RC=0 run "$(control launch app_path /x/App.app)"; ok "none on, no name: allowed" allowed simulator
ok "none on, no name: nothing to note" [ -z "$(noted)" ]

# It cannot tell: it runs
booted "$ON:"
RC=1 run "$(control launch device 'iPhone Air')";            ok "a booted one without a name: runs" free
PGREP_RC=3 RC=1 run "$(control launch device 'iPhone Air')"; ok "pgrep fails: runs" free
booted

# Everything else on the control tool, with nothing booted
for action in screenshot inspect tap swipe touch_path touch2_path text button press_key set_appearance appearance set_keyboard open_url detach set_posture posture rotate; do
  RC=1 run "$(control $action device 'iPhone Air')"; ok "$action is never held" free
done
RC=1 run "$(sim something_new '{"action":"build"}')";                              ok "a tool it does not know: runs" free

# Broken input
RC=1 run "";                                                                       ok "empty input" free
RC=1 run "not json mcp__Claude_Code_iOS_Simulator__build";                         ok "not JSON" free
RC=1 run '{"tool_name":"mcp__Claude_Code_iOS_Simulator__build","tool_input":{"act'; ok "half an input" free
RC=1 run '{"tool_name":"mcp__Claude_Code_iOS_Simulator__control"}';                ok "no tool_input" free
RC=1 run "$(sim control '"attach"')";                                              ok "tool_input is not an object" free
RC=1 run "$(sim control '{"action":"attach","device":"a\nb"}')";                   ok "a name with a line break" free

# No clear answer, or no throttle at all
for input in "$(sim build '{"action":"build"}')" "$(control attach)" "$(bash_hook 'xcodebuild build -scheme App')"; do
  RC=2 run "$input";   ok "throttle answers with an error: runs" [ "$code" = 0 ]
  RC=127 run "$input"; ok "throttle crashes: runs" [ "$code" = 0 ]
  THROTTLE_BIN="$t/not-there" RC=1 run "$input"; ok "throttle missing: runs" free
done

# Commands, as before
booted "$ON:iPhone 17 Pro"
RC=1 ANSWER=$hot run "$(bash_hook 'xcodebuild build -scheme App')";  ok "Bash: a build is held" held build
ok "Bash: run this command again" has "then run this command again"
ok "Bash: no talk of tools" lacks "same tool"
RC=0 run "$(bash_hook 'xcodebuild build -scheme App')";              ok "Bash: a build is allowed" allowed build
RC=1 run "$(bash_hook 'cd App && swift test')";                      ok "Bash: swift test is held" held build
RC=1 run "$(bash_hook 'fastlane beta')";                             ok "Bash: fastlane is held" held build
RC=1 run "$(bash_hook 'ls -la')";                                    ok "Bash: ls runs" free
RC=1 run "$(bash_hook 'xcodebuild -version')";                       ok "Bash: a question is not a build" free
RC=1 run "$(bash_hook 'grep -r mcp__Claude_Code_iOS_Simulator__build .')"; ok "Bash: naming a tool is not a build" free
RC=1 run "$(bash_hook 'xcodebuild build # mcp__Claude_Code_iOS_Simulator__control')"; ok "Bash: a build that names a tool is held" held build
RC=1 run "$(bash_hook "xcrun simctl boot $OFF")";                    ok "Bash: simctl boot is held" held simulator
RC=0 run "$(bash_hook "xcrun simctl boot $OFF")";                    ok "Bash: a boot is noted" [ "$(noted)" = "$OFF" ]
RC=1 run "$(bash_hook "xcodebuild test -destination 'platform=iOS Simulator,name=iPhone Air'")";    ok "Bash: a test that boots is a simulator" held simulator
RC=1 run "$(bash_hook "xcodebuild test -destination 'platform=iOS Simulator,name=iPhone 17 Pro'")"; ok "Bash: a test on a booted one is a build" held build
RC=1 run '{"tool_name":"run_shell_command","tool_input":{"command":"swift build"}}';                ok "Gemini CLI input" held build
RC=1 run '{"toolCall":{"name":"run_command","args":{"CommandLine":"swift build"}}}'
ok "Antigravity input" [ "$code" = 0 -a "$(/usr/bin/jq -r .decision <<< "$out")" = deny ]
RC=1 run '{"command":"swift build"}';                                ok "plain command input" held build

# ---- --hook on and off, on a settings file of its own ----
settings="$t/home/.claude/settings.json"
mkdir -p "$t/home/.claude"
cat > "$settings" <<'F'
{"model":"opus","permissions":{"allow":["Bash(ls:*)"]},
 "hooks":{"PreToolUse":[
   {"matcher":"Bash","hooks":[{"type":"command","command":"/me/mine.sh"}]},
   {"matcher":"Bash","hooks":[{"type":"command","command":"\"/old/throttle-gate.sh\"","timeout":10}]},
   {"matcher":"Write","hooks":[{"type":"command","command":"/me/format.sh"},{"type":"command","command":"/old/warmth-gate.sh"}]},
   {"matcher":"mcp__Claude_Code_iOS_Simulator__build","hooks":[{"type":"command","command":"/me/log.sh"}]}],
  "PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/me/after.sh"}]}]}}
F
# What must be left of it, without any hook of ours.
others=$(/usr/bin/jq -S 'del(.hooks.PreToolUse[1]) | .hooks.PreToolUse[1].hooks |= map(select(.command == "/me/format.sh"))' "$settings")
connect() { env HOME="$t/home" /bin/bash "$dir/connect-claude.sh" "$@" >/dev/null 2>"$t/err"; code=$?; err=$(cat "$t/err"); }
ours() { /usr/bin/jq -r '[.hooks.PreToolUse[]? | select(any(.hooks[]; .command | test("throttle-gate"))) | .matcher] | join(" ")' "$settings"; }
rest() { /usr/bin/jq -S '.hooks.PreToolUse |= map(select(any(.hooks[]; .command | test("throttle-gate")) | not))' "$settings"; }
calls= out=
connect --hook on
ok "--hook on" [ "$code" = 0 ]
ok "on: a Bash entry and one for the Simulator tools" [ "$(ours)" = "Bash mcp__Claude_Code_iOS_Simulator__build|mcp__Claude_Code_iOS_Simulator__control" ]
ok "on: your own hooks stay" [ "$(rest)" = "$others" ]
ok "on: the installed gate is this one" [ "$(sed "s|THROTTLE_PATH|$dir/throttle|" "$dir/throttle-gate.sh")" = "$(cat "$t/home/.claude/hooks/throttle-gate.sh")" ]
once=$(/usr/bin/jq -S . "$settings")
connect --hook on;  ok "on twice adds nothing" [ "$(/usr/bin/jq -S . "$settings")" = "$once" ]
connect --hook off
ok "--hook off" [ "$code" = 0 ]
ok "off: none of ours is left" [ -z "$(ours)" ]
ok "off: your own hooks stay" [ "$(/usr/bin/jq -S . "$settings")" = "$others" ]
ok "off: the installed gate is gone" [ ! -e "$t/home/.claude/hooks/throttle-gate.sh" ]
echo '{"model":"opus"}' > "$settings"
connect --hook on; connect --hook off
ok "on and off leaves a file without hooks as it was" [ "$(/usr/bin/jq -c . "$settings")" = '{"model":"opus"}' ]

code= calls=
ok "every sample input was good JSON: $(cat "$t/bad-input" 2>/dev/null)" [ ! -e "$t/bad-input" ]
echo "$passed passed, $failed failed."
(( failed == 0 ))
