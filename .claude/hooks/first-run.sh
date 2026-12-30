#!/bin/sh
# Offers the guided setup until textup is installed or the user says no. Must never fail or print anything else.
root=${CLAUDE_PROJECT_DIR:-.}
[ -d "$HOME/Applications/TextUp.app" ] && exit 0
[ -e "$root/.claude/.setup-skipped" ] && exit 0
cat <<'J'
{"systemMessage":"textup 還沒安裝，輸入 /setup 帶你裝好 · textup isn't installed yet, type /setup for a guided install","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"textup is not installed on this Mac yet. Unless the user's first message already runs /setup or asks for something specific, start your first reply by asking with AskUserQuestion, in the user's language, whether they want a guided install. Yes: use the setup skill. No: run `touch .claude/.setup-skipped` so they are not asked again, then help with what they asked."}}
J
exit 0
