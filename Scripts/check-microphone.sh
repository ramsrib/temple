#!/bin/sh
# Programs in a Temple tab (Claude Code's voice mode) can ask for the
# microphone only if the built .app carries both halves (ADR-063):
#
#   Scripts/check-microphone.sh [dist/Temple.app]
#
# 1. NSMicrophoneUsageDescription in Info.plist: the text macOS shows when it
#    asks. Without it macOS never asks.
# 2. The audio-input entitlement in the signature: the hardened runtime
#    refuses the microphone without it. Read from the signature, not
#    App/Temple.entitlements, since build-app.sh signs the bundle again.
set -eu
APP=${1:-dist/Temple.app}
KEY=com.apple.security.device.audio-input

[ -d "$APP" ] || { echo "✗ no app at $APP (make app first)"; exit 1; }
TEXT=$(plutil -extract NSMicrophoneUsageDescription raw -expect string -o - "$APP/Contents/Info.plist" 2>/dev/null) || TEXT=
[ -n "$(printf %s "$TEXT" | tr -d '[:space:]')" ] || {
    echo "✗ $APP has no NSMicrophoneUsageDescription text, so macOS never asks for the microphone: restore it in App/Info.plist"; exit 1; }
SIGNED=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null) || {
    echo "✗ codesign cannot read the signature of $APP: build it again (make app)"; exit 1; }
VALUE=$(printf %s "$SIGNED" \
    | plutil -extract "$(echo "$KEY" | sed 's/\./\\./g')" raw -expect bool -o - - 2>/dev/null) || VALUE=
[ "$VALUE" = true ] || {
    echo "✗ $APP is signed without $KEY, so the hardened runtime refuses the microphone: restore it in App/Temple.entitlements"; exit 1; }
echo "✓ $APP declares microphone use: usage text and entitlement"
