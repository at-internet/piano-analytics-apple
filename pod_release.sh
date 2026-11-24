#!/bin/bash
# Usage: ./pod_release.sh [pod repo push options, e.g. --allow-warnings]
# Publishes the podspecs to the Piano specs repository in dependency order
# (CocoaPods trunk is read-only since December 2, 2026).
# Versions already published there or to CocoaPods trunk are skipped.

set -eu

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
PODSPECS="PianoAnalytics PianoAnalytics-AppExtension"
SPECS_REPO="piano-legacy-specs"
SPECS_URL="git@gitlab.com:piano-public/sdk/ios/legacy/specs.git"
SPECS_DIR="${CP_REPOS_DIR:-$HOME/.cocoapods/repos}/$SPECS_REPO"
TRUNK_URL="https://cdn.cocoapods.org/"

is_in_specs_repo() {
    [ -d "$SPECS_DIR/Specs/$1/$2" ]
}

is_in_trunk() {
    local hash index
    hash="$(printf '%s' "$1" | md5 -q)"
    if ! index="$(curl -fsS "${TRUNK_URL}all_pods_versions_${hash:0:1}_${hash:1:1}_${hash:2:1}.txt")"; then
        echo "Failed to load the CocoaPods trunk index for $1" >&2
        exit 1
    fi
    printf '%s\n' "$index" | awk -F/ -v pod="$1" '$1 == pod { for (i = 2; i <= NF; i++) print $i }' | grep -qxF "$2"
}

cd "$ROOT_DIR"

if [ -d "$SPECS_DIR" ]; then
    pod repo update "$SPECS_REPO"
else
    pod repo add "$SPECS_REPO" "$SPECS_URL"
fi

for name in $PODSPECS; do
    podspec="$name.podspec"
    version="$(pod ipc spec "$podspec" | ruby -rjson -e 'puts JSON.parse(STDIN.read)["version"]')"

    echo "==> $name $version"

    if is_in_specs_repo "$name" "$version"; then
        echo "  already published, skipping"
        continue
    fi
    if is_in_trunk "$name" "$version"; then
        echo "  already published to CocoaPods trunk, skipping"
        continue
    fi

    # The download cache is keyed by the podspec, so a re-created tag would be validated with stale sources
    pod cache clean "$name" --all >/dev/null 2>&1 || true

    # JSON is required: a podspec may read files of this repository (e.g. VERSION), which are not in the specs repository
    pod repo push "$SPECS_REPO" "$podspec" --use-json --no-overwrite --sources="$SPECS_REPO,$TRUNK_URL" "$@"
done

echo "All podspecs are published"
