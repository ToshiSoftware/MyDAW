#!/bin/bash
# Publishes build/MyDAW.zip as a GitHub Release of the current commit.
# The manual PDFs are attached too.
# The sample song projects in SAMPLE_SONGS (build/<name>.zip) are attached too; a missing one is skipped with a warning.
# Before upload, Finder leftovers (__MACOSX/, .DS_Store, ._*) are deleted from those zips in place.
# The tag is v<version>, e.g. v4.0.20261107.1530, from the app's Info.plist. Runs check-public.sh first and stops if it finds anything.
# Needs the GitHub CLI (gh) signed in. Usage: make-release.sh [--draft]
set -e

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

# The "Changes in X.Y:" section of the release notes comes from ReleaseNotes_en.md:
# its first "## Changes in X.Y (Latest)" list. ReleaseNotes_{en,jp}.md hold every
# version's changes, newest first, and are linked from the notes and from Check for Updates.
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

CHANGES_HEADING=$(grep -m1 '^## Changes in ' ReleaseNotes_en.md | sed 's/^## //; s/ (Latest)$//')
CHANGES_LIST=$(awk '/^## / {if (on) exit; if (/^## Changes in /) on=1; next} on && /^- /' ReleaseNotes_en.md)
if [ -z "$CHANGES_LIST" ]; then
    echo "make-release: no \"## Changes in\" list in ReleaseNotes_en.md" >&2
    exit 1
fi
if [ "$CHANGES_HEADING" != "Changes in ${VERSION%.*.*}" ]; then
    echo "make-release: ReleaseNotes_en.md says \"$CHANGES_HEADING\" but the version is $VERSION" >&2
    exit 1
fi
NOTES="$NOTES

$CHANGES_HEADING:

$CHANGES_LIST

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
        echo "make-release: $zip not found, releasing without it" >&2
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
    --title "MyDAW $VERSION" --notes "$NOTES" "$@"
