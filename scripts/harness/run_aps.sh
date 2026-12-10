#!/bin/zsh
# Round 20: exercises check-aps-environment.sh on synthetic entitlement plists and on a really signed (ad-hoc) throwaway .app.
cd "$(dirname "$0")/../.." || exit 1
W=$(mktemp -d /private/tmp/ari-apsh.XXXXXX); trap 'rm -rf "$W"' EXIT INT TERM
S=scripts/check-aps-environment.sh; fails=0
t() { local name="$1" want="$2"; shift 2; "$@" >/dev/null 2>&1; local rc=$?; if { [ "$want" = ok ] && [ $rc = 0 ]; } || { [ "$want" = fail ] && [ $rc != 0 ]; }; then echo "PASS $name"; else echo "FAIL $name (rc=$rc)"; fails=$((fails+1)); fi; }
mk() { printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>%s</key><string>%s</string></dict></plist>' "$2" "$3" > "$W/$1"; }
mk dev.plist aps-environment development; mk prod.plist aps-environment production; mk mdev.plist com.apple.developer.aps-environment development
mk none.plist other x
t "development fails a release check" fail $S "$W/dev.plist"
t "mac key development fails a release check" fail $S "$W/mdev.plist"
t "production passes a release check" ok $S "$W/prod.plist"
t "development passes when development is expected" ok $S --expect development "$W/dev.plist"
t "no push entitlement passes" ok $S "$W/none.plist"
t "checked-in source entitlements are development (so the signed check is the one that matters)" fail $S Ari/Ari.entitlements
# a real signed bundle
mkdir -p "$W/T.app/Contents/MacOS"; cp /bin/echo "$W/T.app/Contents/MacOS/T"
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>com.apple.developer.aps-environment</key><string>development</string></dict></plist>' > "$W/e.plist"
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>T</string><key>CFBundleIdentifier</key><string>x.t</string></dict></plist>' > "$W/T.app/Contents/Info.plist"
if codesign --force -s - --entitlements "$W/e.plist" "$W/T.app" >/dev/null 2>&1; then
  t "signed .app with development fails" fail $S "$W/T.app"
  t "signed .app with development passes under --expect development" ok $S --expect development "$W/T.app"
else echo "SKIP signed bundle (ad-hoc signing refused the restricted entitlement)"; fi
echo "failures: $fails"; exit $fails
