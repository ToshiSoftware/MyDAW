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

# "Changes in X.Y:" section of the release notes: only the changes of this version
# (X.Y = the first two parts of the version). Replace the lines when the version goes up.
CHANGES=(
    "MIDI clips can be made without recording: double-click an empty part of an instrument track to make an empty one-bar clip at that bar and open it in the piano roll. In the piano roll, double-clicking outside the clip (the shaded part) opens the clip there, or makes a new one."
    "The operation manual has a new \"Installing\" section in chapter 2. It explains step by step how to allow the app on first launch (System Settings > Privacy & Security > Open Anyway)."
)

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

if [ ${#CHANGES[@]} -gt 0 ]; then
    NOTES="$NOTES

Changes in ${VERSION%.*.*}:
"
    for change in "${CHANGES[@]}"; do
        NOTES="$NOTES
- $change"
    done
fi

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
