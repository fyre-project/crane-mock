#!/usr/bin/env bash
# Publishes dist/ as a release on GitHub, with every file that a client downloads. Run scripts/build-dist.sh and
# commit dist/ before.
#
#   scripts/release.sh notes.md
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

notes="${1:?Usage: scripts/release.sh notes.md}"
version="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

[[ -z "$(git status --porcelain)" ]] || fail "commit your changes first"
[[ "$(git rev-parse HEAD)" == "$(git ls-remote origin refs/heads/main | cut -f 1)" ]] || fail "push this commit to main first"
built="$(git log -1 --format=%H -- dist)"
[[ -z "$(git log --oneline "$built..HEAD" -- src include build.zig)" ]] ||
  fail "the source has changed since dist/ was built. Run scripts/build-dist.sh"
(cd dist && shasum -a 256 --check --quiet SHA256SUMS)

files="$(mktemp -d)"
trap 'rm -rf "$files"' EXIT
tar -czf "$files/crane-mock-dist-v$version.tar.gz" -C dist .
(cd dist/apple && zip -qry "$files/CraneMock.xcframework.zip" CraneMock.xcframework)
for folder in dist/native/*; do
  tar -czf "$files/crane-mock-native-$(basename "$folder").tar.gz" -C dist "native/$(basename "$folder")"
done
cp dist/include/crane_mock.h dist/SHA256SUMS "$files"

gh release create "v$version" "$files"/* --title "crane-mock v$version" --notes-file "$notes" --target "$(git rev-parse HEAD)"
