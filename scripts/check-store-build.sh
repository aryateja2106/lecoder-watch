#!/bin/sh
# check-store-build.sh — the App Store build cannot install other apps and has no accounts: with MESH_OWNER_BUILD blocks removed, no installer code, guide or text is left in the app sources, and project.yml leaves the flag empty (guidelines 2.5.2, 3.2.2, 5.1.1(v)).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
failed=0
fail() { echo "FAIL: check-store-build: $1"; failed=1; }

# What the compiler sees without MESH_OWNER_BUILD. Nested #if blocks are followed; any other
# condition is kept whole, so this can only over-report.
store_source() {
  awk '
    /^[ \t]*#if[ \t]/ { depth++; kind[depth] = ($0 ~ /#if[ \t]+MESH_OWNER_BUILD[ \t]*$/) ? "owner" : "other"; dead[depth] = (kind[depth] == "owner"); next }
    /^[ \t]*#else/  { if (kind[depth] == "owner") dead[depth] = !dead[depth]; next }
    /^[ \t]*#endif/ { depth--; next }
    { hidden = 0; for (i = 1; i <= depth; i++) if (dead[i]) hidden = 1; if (!hidden) print FILENAME ":" FNR ": " $0 }
  ' "$1"
}

for f in $(find "$ROOT/iOS" "$ROOT/Shared" "$ROOT/Watch" "$ROOT/MeshWatchWidgets" "$ROOT/WatchWidgets" -name '*.swift'); do
  code=$(store_source "$f" | grep -vE '^[^ ]+ *(//|\*)' || true)
  for word in installMeshApp itms-services 'installApp"' 'Install to iPhone"' '"Let agents install apps' 'Developer Mode'; do
    hit=$(printf '%s\n' "$code" | grep -F -- "$word" | head -3 || true)
    [ -z "$hit" ] || fail "installer code outside MESH_OWNER_BUILD: $hit"
  done
  # A link from a machine may only reach Safari or Mail: itms-services:// would be an installer.
  hit=$(printf '%s\n' "$code" | grep -F 'UIApplication.shared.open(' || true)
  n=$(printf '%s' "$hit" | grep -c . || true)
  s=$(printf '%s\n' "$code" | grep -c 'URL(string: UIApplication.openSettingsURLString)' || true)
  [ "$n" -eq "$s" ] || fail "opens a link without openWebLink (WebLink.swift): $hit"
  hit=$(printf '%s\n' "$code" | grep -E '/auth/v1/|signUp\(|"Create account"|"Sign in' | head -3 || true)
  [ -z "$hit" ] || fail "account code is back; account creation needs in-app deletion (5.1.1(v)): $hit"
done
grep -q 'SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) DEBUG ' "$ROOT/project.yml" || fail "project.yml's Debug config lost DEBUG"
grep -q '^    MESH_EXTRA_CONDITIONS: ""$' "$ROOT/project.yml" || fail "project.yml must leave MESH_EXTRA_CONDITIONS empty"
! grep -qE 'MESH_EXTRA_CONDITIONS|MESH_OWNER_BUILD' "$ROOT"/scripts/release-*.sh || fail "a release script turns the owner build on"
[ "$failed" -eq 0 ] || exit 1
echo "check-store-build: OK — no installer and no accounts in what the App Store gets"
