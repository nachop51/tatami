#!/bin/sh
# Runs the e2e suite (arguments go to tatami-e2e) as a process of its own, started by launchd: macOS then asks
# Accessibility for tatami-e2e itself, not for whichever terminal or agent ran this. Signed with the "tatami-dev"
# certificate (see install.sh), the grant survives rebuilds; the first run asks for it.
set -eu
cd "$(dirname "$0")"
label=dev.nachop.tatami-e2e
domain="gui/$(id -u)"
dir=$(mktemp -d)
log="$dir/e2e.log"

swift build --product tatami-e2e >/dev/null
swift build --product tatami >/dev/null
codesign --force --sign tatami-dev --identifier "$label" .build/debug/tatami-e2e 2>/dev/null || true

args=""
for a in .build/debug/tatami-e2e "$@"; do args="$args<string>$a</string>"; done
cat > "$dir/e2e.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array>$args</array>
    <key>RunAtLoad</key><true/>
    <key>WorkingDirectory</key><string>$PWD</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardOutPath</key><string>$log</string>
    <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
EOF
: > "$log"
launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$dir/e2e.plist"
tail -f "$log" &
tailer=$!
code=""
while [ -z "$code" ]; do
    sleep 1
    # Killed by a signal (it crashed), launchd reports that instead of an exit code: waiting for one would never end.
    code=$(launchctl print "$domain/$label" | sed -n -e 's/.*last exit code = \([0-9][0-9]*\).*/\1/p' -e 's/.*last terminating signal = .*/1/p' | head -1)
done
kill $tailer 2>/dev/null; wait $tailer 2>/dev/null || true
launchctl bootout "$domain/$label" 2>/dev/null || true
# A crashed run never reached its own cleanup: its tatami would stay, managing nothing but windows that are gone.
pkill -f "$PWD/.build/debug/tatami run" 2>/dev/null || true
pkill -f "$PWD/.build/debug/tatami-e2e --app" 2>/dev/null || true
exit "${code:-1}"
