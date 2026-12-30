#!/usr/bin/env bash
# Live guard for the ask hook (bin/fm-ask-hook.sh, docs/ask-record.md): the
# installed Claude Code runs the documented settings snippet in a fixture
# primary, and the record must hold exactly the captain's messages. Only the
# real harness can prove what it puts in a UserPromptSubmit payload: that a
# message sent while a turn runs fires the hook too, that a turn the harness
# starts itself is recognizable, and that the hook's answer reaches the model.
# Opt-in because it submits prompts:
#
#   FM_ASK_HOOK_LIVE_E2E=1 tests/fm-ask-hook-live-e2e.test.sh
#
# It answers the trust dialog for its own temporary checkout.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_ASK_HOOK_LIVE_E2E claude jq python3

LAB=$(fm_test_tmproot fm-ask-hook-live)
trap fm_test_cleanup EXIT
LAB=$(cd "$LAB" && pwd -P)
HOME_DIR="$LAB/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/.claude"
git init -q "$HOME_DIR"
: > "$HOME_DIR/AGENTS.md"
ln -s "$ROOT/bin" "$HOME_DIR/bin"
# The documented snippet, plus a Stop hook that shows when a turn has ended.
awk '/^```json$/ { on = 1; next } /^```$/ { on = 0 } on' "$ROOT/docs/ask-record.md" \
  | jq -s --arg log "cat >> '$LAB/stops'; echo >> '$LAB/stops'" \
    'map(select(.hooks))[0] | .hooks.Stop = [{hooks: [{type: "command", command: $log}]}]' \
  > "$HOME_DIR/.claude/settings.local.json" || fail "the documented snippet could not be read"

FIRST='Run the bash command "sleep 10" in the background and wait for its notification. Then reply with the ask id you were shown for this message.'
SECOND='Also end that last reply with the word lighthouse.'

python3 - "$HOME_DIR" "$LAB" "$FIRST" "$SECOND" <<'PY' || fail "Claude $(claude --version) did not finish the scripted session: $(tail -c 600 "$LAB/screen" 2>/dev/null | tr -d '\033')"
import fcntl, os, pty, select, signal, struct, sys, termios, time
home, lab, first, second = sys.argv[1:]
env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "FM_"))}
env.update(TERM="xterm-256color", FM_HOME=home)
pid, fd = pty.fork()
if pid == 0:
    os.chdir(home)
    os.execvpe("claude", ["claude", "--model", "haiku", "--allowedTools=Bash"], env)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
screen = b""

def pump(seconds, until=lambda: False):
    global screen
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.2)[0]:
            try:
                screen += os.read(fd, 65536)
            except OSError:
                return until()
        if until():
            return True
    return until()

def say(text):
    os.write(fd, text.encode())
    pump(1)
    os.write(fd, b"\r")

def asks():
    try:
        return open(home + "/data/asks.jsonl").read().count("\n")
    except OSError:
        return 0

def told():
    try:
        return "lighthouse" in open(lab + "/stops").read().lower() and "ask-20" in open(lab + "/stops").read()
    except OSError:
        return False

ok = False
try:
    pump(20, lambda: b"trust" in screen.lower() or b"\xe2\x9d\xaf" in screen)
    pump(2)
    if b"trust this folder" in screen.lower():
        os.write(fd, b"\x1b[B")
        pump(0.5)
        os.write(fd, b"\r")
    pump(8)
    say(first)
    if pump(30, lambda: asks() == 1):
        pump(2)
        say(second)
        ok = pump(20, lambda: asks() == 2) and pump(60, told)
        pump(2)
finally:
    open(lab + "/screen", "wb").write(screen)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.kill(pid, sig)
        except OSError:
            break
        # Drain while waiting: an exiting terminal program blocks on a full pty.
        pump(2, lambda: os.waitpid(pid, os.WNOHANG)[0] != 0) if sig == signal.SIGTERM else None
sys.exit(0 if ok else 1)
PY

# The model may already have closed an ask, as the hook tells it to; such a line
# carries no words.
assert_equals "$FIRST
$SECOND" "$(jq -r '.words // empty' "$HOME_DIR/data/asks.jsonl")" \
  "Claude $(claude --version): the record must hold the captain's two messages and no notification"
pass "Claude $(claude --version): both messages were saved, also the one sent while a turn ran, and the model was shown its ask id"
