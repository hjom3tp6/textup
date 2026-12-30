#!/bin/sh
# Checks what textup needs. One line per check: STATUS<TAB>NAME<TAB>DETAIL
#   ok       fine
#   missing  must be fixed before installing (exit 1)
#   warn     works, but worth telling the user
# --build checks only what `make build` needs, and prints problems only.
build=; [ "${1:-}" = "--build" ] && build=1
fail=0
say() {
  [ "$1" = missing ] && fail=1
  if [ -n "$build" ] && [ "$1" = ok ]; then return; fi
  printf '%s\t%s\t%s\n' "$1" "$2" "$3"
}

os=$(sw_vers -productVersion 2>/dev/null)
if [ -z "$os" ]; then say missing macos "textup only runs on macOS"
elif [ "${os%%.*}" -ge 14 ]; then say ok macos "$os"
else say missing macos "$os, needs 14 or later"; fi

# sysctl, not uname: uname says x86_64 in a Rosetta shell.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then say ok chip "Apple Silicon"
else say missing chip "needs Apple Silicon"; fi

# /usr/bin/swiftc exists even without the tools, so ask xcode-select.
if dev=$(xcode-select -p 2>/dev/null) && [ -d "$dev" ]; then say ok swift "$dev"
else say missing swift "run: xcode-select --install"; fi

if ! command -v node >/dev/null 2>&1; then say missing node "run: brew install node (or https://nodejs.org)"
elif ! node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>18||(a===18&&b>=14)?0:1)' 2>/dev/null
then say missing node "$(node --version 2>/dev/null), needs 18.14 or later"
elif ! command -v npm >/dev/null 2>&1; then say missing node "npm not found"
else
  say ok node "$(node --version)"
  # The app is started by Finder, without the shell's PATH. Same list as Bridge.findNode.
  if [ -z "$build" ]; then
    seen=
    for p in /opt/homebrew/bin/node /usr/local/bin/node "$HOME/.local/share/fnm/aliases/default/bin/node" "$HOME/.volta/bin/node"; do
      [ -x "$p" ] && seen=1
    done
    [ -n "$seen" ] || say warn node-path "the app may not find node; after installing run: textup config set node $(node -p process.execPath)"
  fi
fi
[ -n "$build" ] && exit $fail

if ! command -v claude >/dev/null 2>&1; then say missing claude "Claude Code CLI not found: https://claude.com/claude-code"
else
  # Without API keys, like the app runs it: it uses the subscription login.
  auth=$(env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN claude auth status --json 2>/dev/null)
  field() { printf '%s' "$auth" | sed -n "s/.*\"$1\": *\"\{0,1\}\([^\",}]*\).*/\1/p" | head -1; }
  if [ "$(field loggedIn)" != true ]; then say missing claude "not logged in, run: claude auth login --claudeai"
  elif [ "$(field authMethod)" != claude.ai ]; then say warn claude "logged in with $(field authMethod), not a Claude subscription; usage may be billed separately"
  else say ok claude "subscription: $(field subscriptionType)"; fi
fi

case ":$PATH:" in
  *":$HOME/.local/bin:"*) say ok path "~/.local/bin is in PATH" ;;
  *) say warn path "~/.local/bin is not in PATH, so the textup command needs its full path" ;;
esac

rivals=
for a in Raycast "Alfred 5" "Alfred 4" ChatGPT; do
  if [ -d "/Applications/$a.app" ] || [ -d "$HOME/Applications/$a.app" ]; then rivals="$rivals${rivals:+, }$a"; fi
done
[ -z "$rivals" ] || say warn hotkey "$rivals may already use option+space"

if [ -d "$HOME/Applications/TextUp.app" ]; then say ok installed "yes"; else say ok installed "no"; fi
if [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/textup/config" ]; then say ok config "exists, keep it"; else say ok config "none yet"; fi
exit $fail
