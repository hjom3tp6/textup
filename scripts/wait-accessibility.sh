#!/bin/sh
# Opens the Accessibility settings and waits until TextUp is allowed. Exit 1 after SECONDS (default 90).
cli="$HOME/.local/bin/textup"
granted() { "$cli" status --json 2>/dev/null | grep -q '"accessibility" : true'; }
granted && { echo granted; exit 0; }
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
end=$(($(date +%s) + ${1:-90}))
while [ "$(date +%s)" -lt "$end" ]; do
  granted && { echo granted; exit 0; }
  sleep 1
done
echo "not granted yet"
exit 1
