#!/bin/bash
# Publishes build/MyDAW.zip as a GitHub Release of the current commit.
# The manual PDFs are attached too.
# The sample song projects in SAMPLE_SONGS (build/<name>.zip) are attached too; a missing one is skipped with a warning.
# Before upload, Finder leftovers (__MACOSX/, .DS_Store, ._*) are deleted from those zips in place.
# The tag is v<version>, e.g. v4.0.20261107.1530, from the app's Info.plist. Runs check-public.sh first and stops if it finds anything.
# Once the new release is public with all its files, every older release is deleted with its tag, on GitHub
# and here: only the latest stays. Not with --draft or --keep-old, nor when a sample song zip was missing
# (the older release may hold the only published copy).
# Needs the GitHub CLI (gh) signed in. Usage: make-release.sh [--draft] [--keep-old]
set -e

DELETE_OLD=1
GH_ARGS=()
for arg in "$@"; do
    case "$arg" in
        --keep-old) DELETE_OLD=0 ;;
        --draft|-d) DELETE_OLD=0; GH_ARGS+=("--draft") ;;
        *) echo "make-release: unknown option $arg (use --draft or --keep-old)" >&2; exit 1 ;;
    esac
done

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_DIR="$( cd "$SCRIPT_DIR/.." && pwd )"
cd "$PROJECT_DIR"
APP_BUNDLE="build/MyDAW.app"
APP_ZIP="build/MyDAW.zip"
# Sample song projects, in the order of the release notes: "zip base name|description".
# Each zip holds a folder with the .mydaw file and its Recordings folder.
SAMPLE_SONGS=(
    "BlueNightGlass|15 tracks, Contemporary Jazz"
    "MyFirstFunk_FULL|22 tracks, Funk Instrumental"
    "PracticalLife_SHORT|10 tracks, Piano Instrumental"
    "FuwariYurari_SHORT|17 tracks, Vocal Song"
    "BalloonAdventure_SHORT|13 tracks, Guitar Instrumental"
)

# The release notes link to ReleaseNotes_{en,jp}.md, which hold every version's changes,
# newest first (also opened from Check for Updates); the changes are not copied here.
# The first "## Changes in X.Y (Latest)" heading of ReleaseNotes_en.md must match the version.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "make-release: commit your changes first" >&2
    exit 1
fi
scripts/make-zip.sh
scripts/check-public.sh "$APP_ZIP"

PLIST="$APP_BUNDLE/Contents/Info.plist"
# CFBundleShortVersionString holds version and build, e.g. 4.0.20261107.1530.
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
TAG="v$VERSION"

NOTES="MyDAW $VERSION for Apple Silicon Macs (macOS 13 or later):

- MyDAW.zip: The application itself is packaged in a ZIP file.

The app is not notarized: after unzipping, allow it in System Settings > Privacy & Security (Open Anyway).
Manuals: OperationManual_en.pdf (English) / OperationManual_jp.pdf (Japanese), attached below."

LATEST_HEADING=$(grep -m1 '^## Changes in ' ReleaseNotes_en.md | sed 's/^## //; s/ (Latest)$//')
if [ "$LATEST_HEADING" != "Changes in ${VERSION%.*.*}" ]; then
    echo "make-release: ReleaseNotes_en.md says \"$LATEST_HEADING\" but the version is $VERSION" >&2
    exit 1
fi
NOTES="$NOTES

Release notes: [English](https://github.com/ToshiSoftware/MyDAW/blob/main/ReleaseNotes_en.md) / [日本語](https://github.com/ToshiSoftware/MyDAW/blob/main/ReleaseNotes_jp.md)"

# Deletes Finder leftovers (__MACOSX/, .DS_Store, ._*) from a zip in place, only when it has any.
clean_zip() {
    if zipinfo -1 "$1" | grep -qE '^__MACOSX/|(^|/)\.DS_Store$|(^|/)\._'; then
        echo "make-release: removing Finder leftovers from $1"
        zip -q -d "$1" "__MACOSX/*" "*.DS_Store" "*/._*" "._*"
    fi
}

ASSETS=("$APP_ZIP" OperationManual_en.pdf OperationManual_jp.pdf)
SAMPLE_LINES=""
for entry in "${SAMPLE_SONGS[@]}"; do
    name="${entry%%|*}"
    description="${entry#*|}"
    zip="build/$name.zip"
    if [ -f "$zip" ]; then
        clean_zip "$zip"
        ASSETS+=("$zip")
        SAMPLE_LINES="$SAMPLE_LINES
- $name.zip: ($description)"
    else
        echo "make-release: $zip not found, releasing without it (older releases are kept)" >&2
        DELETE_OLD=0
    fi
done
if [ -n "$SAMPLE_LINES" ]; then
    NOTES="$NOTES

Sample song projects:$SAMPLE_LINES

Unzip one anywhere and open the .mydaw file inside with File > Open Project… in MyDAW. Keep the Recordings folder next to the .mydaw file."
fi
NOTES="$NOTES

Link:
- [Windows version](https://github.com/ToshiSoftware/MyDAW-Windows/releases)"

gh release create "$TAG" "${ASSETS[@]}" --target "$(git rev-parse HEAD)" \
    --title "MyDAW $VERSION" --notes "$NOTES" ${GH_ARGS[@]+"${GH_ARGS[@]}"}

[ "$DELETE_OLD" = 1 ] || exit 0

# Only the latest release stays. First make sure the new one is public and complete.
PUBLISHED=$(gh release view "$TAG" --json isDraft,assets --jq 'select(.isDraft | not) | .assets | length')
if [ "$PUBLISHED" != "${#ASSETS[@]}" ]; then
    echo "make-release: $TAG is not public with all ${#ASSETS[@]} files; older releases are kept" >&2
    exit 1
fi
OLD_TAGS=$(gh release list --limit 100 --json tagName --jq '.[].tagName')
for old in $OLD_TAGS; do
    [ "$old" != "$TAG" ] || continue
    echo "make-release: deleting release $old"
    gh release delete "$old" --yes --cleanup-tag
done
# Version tags without a release, on GitHub and here.
REMOTE_TAGS=$(git ls-remote --tags --refs origin 'v[0-9]*' | sed 's|.*refs/tags/||')
for old in $REMOTE_TAGS; do
    [ "$old" != "$TAG" ] || continue
    echo "make-release: deleting tag $old on GitHub"
    git push -q origin --delete "refs/tags/$old"
done
for old in $(git tag --list 'v[0-9]*'); do
    [ "$old" = "$TAG" ] || git tag -d "$old"
done
