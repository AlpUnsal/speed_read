#!/bin/zsh
# Build Axilo for the App Store and upload it to App Store Connect.
#
#   scripts/release.sh 2.1          new version 2.1, next build number, upload
#   scripts/release.sh              same version, next build number, upload
#   scripts/release.sh 2.1 --dry-run   archive and export only, nothing uploaded
#
# Every target (app, Share extension, Safari extension) gets the same version
# and build number, and the Safari extension's manifest.json the same version.
# Settings reads the version from the app itself, so nothing else to update.
# Signing uses the Apple account signed in to Xcode. When the working tree was
# clean, the bump is committed and tagged (v2.1-build7) — push it yourself.
# After the upload, finish in App Store Connect: pick the build, write
# "What's New", Submit for Review.
set -euo pipefail
# Xcode's export step breaks ("Copy failed") with Homebrew's rsync ahead of
# Apple's, so run with the system tools only.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

ROOT=${0:A:h:h}
PROJECT="$ROOT/Axilo.xcodeproj"
PBX="$PROJECT/project.pbxproj"
SCHEME=Axilo
TEAM=6UVX9Y7LZY

VERSION=""
DRY_RUN=0
for arg in "$@"; do
    case $arg in
        --dry-run) DRY_RUN=1 ;;
        -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        [0-9]*) VERSION=$arg ;;
        *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
done

cd "$ROOT"

if [[ -n $VERSION && ! $VERSION =~ '^[0-9]+(\.[0-9]+){1,2}$' ]]; then
    echo "Version must look like 2.1 or 2.1.3, got '$VERSION'." >&2; exit 1
fi

# Was the tree clean before we touched it? Only then is the bump safe to commit.
CLEAN=0
git diff --quiet && git diff --cached --quiet && CLEAN=1

CURRENT_VERSION=$(grep -m1 -oE 'MARKETING_VERSION = [^;]+' "$PBX" | cut -d' ' -f3)
CURRENT_BUILD=$(grep -oE 'CURRENT_PROJECT_VERSION = [0-9]+' "$PBX" | cut -d' ' -f3 | sort -n | tail -1)
VERSION=${VERSION:-$CURRENT_VERSION}
BUILD=$((CURRENT_BUILD + 1))

echo "Axilo $CURRENT_VERSION ($CURRENT_BUILD)  →  $VERSION ($BUILD)"
sed -i '' -E "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = $VERSION;/g; s/CURRENT_PROJECT_VERSION = [0-9]+;/CURRENT_PROJECT_VERSION = $BUILD;/g" "$PBX"
# The Safari extension's own version (shown in Safari's extension settings).
MANIFESTS=("$ROOT/AxiloWeb/Resources/manifest.json" "$ROOT/AxiloExtension/manifest.json")
sed -i '' -E "s/(\"version\": *\")[^\"]*\"/\1$VERSION\"/" "${MANIFESTS[@]}"

OUT="$ROOT/build/release/$VERSION-$BUILD"
rm -rf "$OUT"; mkdir -p "$OUT"
ARCHIVE="$OUT/Axilo.xcarchive"

echo "Archiving… (log: $OUT/archive.log)"
if ! xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
        -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
        -allowProvisioningUpdates > "$OUT/archive.log" 2>&1; then
    grep -E "error:" "$OUT/archive.log" | sort -u | head -20 >&2
    echo "Archive failed. Version numbers were changed in the project; revert with: git checkout -- Axilo.xcodeproj/project.pbxproj" >&2
    exit 1
fi

DESTINATION=upload; (( DRY_RUN )) && DESTINATION=export
cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>$DESTINATION</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

if (( DRY_RUN )); then echo "Exporting (dry run, nothing uploaded)…"; else echo "Uploading to App Store Connect…"; fi
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
        -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates > "$OUT/export.log" 2>&1; then
    grep -iE "error" "$OUT/export.log" | sort -u | head -20 >&2
    echo "Export/upload failed (log: $OUT/export.log)." >&2
    exit 1
fi

if (( DRY_RUN )); then
    echo "Dry run done: $OUT/export. The version bump is left uncommitted."
    exit 0
fi

echo "Uploaded $VERSION ($BUILD)."
TAG="v$VERSION-build$BUILD"
if (( CLEAN )); then
    git add "$PBX" "${MANIFESTS[@]}"
    git commit -q -m "Release $VERSION ($BUILD)"
    git tag "$TAG"
    echo "Committed and tagged $TAG. Push with: git push && git push origin $TAG"
else
    echo "The working tree had other changes, so the version bump is not committed. Commit it yourself."
fi
echo "Next: App Store Connect → Axilo → pick build $BUILD for version $VERSION → What's New → Submit for Review."
