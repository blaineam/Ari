#!/bin/zsh
# Round 20: a release build must not ship with the push-notification entitlement value `development`.
setopt nullglob
# The source entitlements files say `development`; Xcode rewrites the value at signing, so the only honest check is on the SIGNED product.
#   scripts/check-aps-environment.sh [--expect production|development] <Ari.xcarchive | Ari.app | Ari.ipa | entitlements.plist>
# Checks the main app and every nested bundle (extensions, widgets, watch app). Exit 0 only when every aps-environment found equals the expectation
# (default production). An unsigned product, or one with no push entitlement at all, passes with a note (nothing to be wrong).
expect=production
if [ "$1" = "--expect" ]; then expect="$2"; shift 2; fi
target="$1"
[ -n "$target" ] && [ -e "$target" ] || { echo "usage: $0 [--expect production|development] <xcarchive|app|ipa|plist>"; exit 2; }
case "$expect" in production|development) ;; *) echo "bad --expect"; exit 2;; esac
work=$(mktemp -d /private/tmp/ari-aps.XXXXXX); trap 'rm -rf "$work"' EXIT INT TERM
bad=0; seen=0; bundles=0
check_plist() {   # $1 plist file, $2 label
  for key in aps-environment com.apple.developer.aps-environment; do
    v=$(/usr/libexec/PlistBuddy -c "Print :$key" "$1" 2>/dev/null) || continue
    seen=$((seen+1))
    if [ "$v" = "$expect" ]; then echo "ok   $2 $key=$v"; else echo "FAIL $2 $key=$v (expected $expect)"; bad=$((bad+1)); fi
  done
}
check_bundle() {  # $1 bundle path
  bundles=$((bundles+1))
  local ent="$work/ent.$RANDOM.plist"
  /usr/bin/codesign -d --entitlements "$ent" --xml "$1" >/dev/null 2>&1 || /usr/bin/codesign -d --entitlements :- "$1" > "$ent" 2>/dev/null
  if [ -s "$ent" ]; then check_plist "$ent" "$(basename "$1")"; else echo "note $(basename "$1"): unsigned or no entitlements"; fi
}
if [ -d "$target" ] && [[ "$target" != *.xcarchive && "$target" != *.app ]]; then
  found=0
  for item in "$target"/*.ipa "$target"/*.pkg "$target"/*.app "$target"/*.xcarchive; do
    found=1; "$0" --expect "$expect" "$item" || bad=$((bad+1))
  done
  [ $found = 1 ] || { echo "error: no .ipa, .pkg or .app in $target; nothing was checked"; exit 2; }
  [ $bad = 0 ]; exit $?
fi
case "$target" in
  *.plist) check_plist "$target" "$(basename "$target")";;
  *.ipa) /usr/bin/ditto -x -k "$target" "$work/ipa" || exit 2
         for b in "$work"/ipa/Payload/*.app; do check_bundle "$b"; for n in "$b"/PlugIns/*.appex "$b"/Watch/*.app "$b"/Contents/PlugIns/*.appex; do [ -e "$n" ] && check_bundle "$n"; done; done;;
  *.xcarchive) for b in "$target"/Products/Applications/*.app; do [ -e "$b" ] || continue; check_bundle "$b"; for n in "$b"/PlugIns/*.appex "$b"/Watch/*.app "$b"/Contents/PlugIns/*.appex; do [ -e "$n" ] && check_bundle "$n"; done; done;;
  *.pkg) /usr/sbin/pkgutil --expand-full "$target" "$work/pkg" || exit 2
         for b in "$work"/pkg/*/Payload/*.app "$work"/pkg/Payload/*.app; do check_bundle "$b"; for n in "$b"/Contents/PlugIns/*.appex; do [ -e "$n" ] && check_bundle "$n"; done; done;;
  *.app) check_bundle "$target"; for n in "$target"/PlugIns/*.appex "$target"/Watch/*.app "$target"/Contents/PlugIns/*.appex; do [ -e "$n" ] && check_bundle "$n"; done;;
  *) echo "unsupported target"; exit 2;;
esac
case "$target" in *.plist) ;; *) [ $bundles -gt 0 ] || { echo "error: no app bundle found in $target; nothing was checked"; exit 2; };; esac
[ $seen = 0 ] && echo "note: no aps-environment entitlement found"
[ $bad = 0 ]
