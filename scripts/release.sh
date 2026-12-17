#!/bin/sh
# Distribution release: tests → universal (arm64+x86_64) build → dependency check → Developer ID signing
# (hardened runtime) → zip → notarization (notarytool) → SHA-256. Output goes to dist/.
#
# One-time setup: store notarization credentials in the keychain
#   xcrun notarytool store-credentials "notary" --apple-id "<Apple ID>" --team-id "58D934A2CR"
#
# If every step succeeds, all changes are git-added and committed on the main branch (nothing is pushed).
# If there is no repository, one is created with branch main. Aborts before starting on any branch other than main.
#
# Overridable via environment variables: IDENTITY, NOTARY_PROFILE, ARCHS, SKIP_NOTARIZE=1, SKIP_GIT=1,
#   GIT_REMOTE_URL (default https://github.com/kstost/iphone-media.git; empty = do not attach a remote)
set -eu
cd "$(dirname "$0")/.."

IDENTITY="${IDENTITY:-Developer ID Application: Seungtae Kim (58D934A2CR)}"
PROFILE="${NOTARY_PROFILE:-notary}"
PLIST="Sources/iPhoneMediaCLI/Info.plist"
GIT_REMOTE_URL="${GIT_REMOTE_URL-https://github.com/kstost/iphone-media.git}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$PLIST")
DIST="dist"
ZIP="$DIST/iphone-media-$VERSION-macos.zip"

step() { printf '\n== %s\n' "$1"; }

step "Checking signing certificate"
security find-identity -v -p codesigning | grep -F "$IDENTITY" >/dev/null || {
  echo "Certificate not found: $IDENTITY"; exit 1; }
echo "$IDENTITY"

if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
  step "Checking notarization credentials (keychain profile: $PROFILE)"
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 || {
    echo "Keychain profile '$PROFILE' not found. Run this first:"
    echo "  xcrun notarytool store-credentials \"$PROFILE\" --apple-id \"<Apple ID>\" --team-id \"58D934A2CR\""
    exit 1; }
  echo "OK"
fi

if [ "${SKIP_GIT:-0}" != "1" ]; then
  step "Checking git"
  command -v git >/dev/null || { echo "git not found (set SKIP_GIT=1 to skip)"; exit 1; }
  git config user.name >/dev/null && git config user.email >/dev/null || {
    echo "git user name/e-mail not set. Configure them first:"
    echo "  git config --global user.name \"Your Name\"; git config --global user.email \"you@example.com\""; exit 1; }
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    TOP=$(git rev-parse --show-toplevel)
    [ "$TOP" = "$(pwd -P)" ] || { echo "This folder is inside another repository ($TOP). Aborting."; exit 1; }
    BRANCH=$(git symbolic-ref --short -q HEAD || echo "")
    [ "$BRANCH" = "main" ] || { echo "Current branch is not main (${BRANCH:-detached HEAD}). Switch to main and run again."; exit 1; }
    echo "Repository: $TOP (branch main)"
  else
    echo "Not a git repository. One will be created with branch main after a successful release."
  fi
fi

step "Tests"
swift test 2>&1 | grep -E "Executed [0-9]+ tests" | tail -1
swift test >/dev/null 2>&1 || { echo "Tests failed — release aborted"; exit 1; }

# ARCHS="arm64"로 실행하면 Apple Silicon 전용으로 빌드한다(기본: arm64 + x86_64, Intel Mac 지원).
ARCHS="${ARCHS:-arm64 x86_64}"
ARCH_FLAGS=""
for a in $ARCHS; do ARCH_FLAGS="$ARCH_FLAGS --arch $a"; done
step "Release build (v$VERSION, $BUNDLE_ID, $ARCHS)"
swift build -c release $ARCH_FLAGS
BIN_DIR=$(swift build -c release $ARCH_FLAGS --show-bin-path)
BIN="$BIN_DIR/iphone-media"
lipo -info "$BIN"

step "Checking linked libraries (system libraries only)"
# 유니버설 바이너리는 아키텍처마다 '…(architecture xxx):' 머리줄이 있으므로 ':'로 끝나는 줄은 제외한다.
EXTERNAL=$(otool -L "$BIN" | grep -v ':$' | awk '{print $1}' | grep -v -E '^(/System/Library/|/usr/lib/)' || true)
if [ -n "$EXTERNAL" ]; then echo "External dependencies found:"; echo "$EXTERNAL"; exit 1; fi
echo "Only system libraries are linked"
otool -s __TEXT __info_plist "$BIN" | grep -q "Contents of" || { echo "Info.plist section is missing"; exit 1; }
echo "Info.plist is embedded"

step "Signing (hardened runtime, timestamp)"
rm -rf "$DIST" && mkdir -p "$DIST"
cp "$BIN" "$DIST/iphone-media"
codesign --force --options runtime --timestamp --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$DIST/iphone-media"
codesign --verify --strict --verbose=2 "$DIST/iphone-media"
codesign -dvv "$DIST/iphone-media" 2>&1 | grep -E "Identifier|Authority=Developer ID|TeamIdentifier|Runtime"

step "Creating zip (executable + LICENSE)"
STAGE=$(mktemp -d)
cp "$DIST/iphone-media" LICENSE "$STAGE/"
# Strip extended attributes (quarantine/provenance) so the zip has no AppleDouble "._*" entries.
xattr -cr "$STAGE"
ditto -c -k --norsrc --noextattr --noqtn --noacl "$STAGE" "$ZIP"
if unzip -Z1 "$ZIP" | grep -q '^\._\|/\._'; then echo "The zip contains AppleDouble (._*) entries — aborting"; exit 1; fi
rm -rf "$STAGE"
unzip -l "$ZIP"
echo "$ZIP"

if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
  step "Submitting for notarization (waiting for completion)"
  OUT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait 2>&1) || true
  echo "$OUT"
  echo "$OUT" | grep -q "status: Accepted" || {
    ID=$(echo "$OUT" | awk '/id:/{print $2; exit}')
    echo "Notarization failed. Log: xcrun notarytool log $ID --keychain-profile \"$PROFILE\""; exit 1; }
  echo "Note: a notarization ticket cannot be stapled to a bare executable. Gatekeeper checks it online at first launch."
fi

step "Checksum"
( cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" | tee "$(basename "$ZIP").sha256" )

if [ "${SKIP_GIT:-0}" != "1" ]; then
  step "git commit (main)"
  BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git init -q
    git symbolic-ref HEAD refs/heads/main
    echo "Created a new repository (branch main)."
    if [ -n "$GIT_REMOTE_URL" ]; then
      # If the folder lost its .git, continue the existing remote history instead of starting a new one.
      git remote add origin "$GIT_REMOTE_URL"
      if git fetch -q origin 2>/dev/null && git rev-parse -q --verify origin/main >/dev/null; then
        git reset -q --soft origin/main
        echo "Attached to $GIT_REMOTE_URL and continued from origin/main ($(git rev-parse --short origin/main))."
      else
        echo "Remote $GIT_REMOTE_URL has no main branch yet (or is unreachable); starting a new history."
      fi
    fi
  fi
  git add -A
  if git diff --cached --quiet; then
    echo "Nothing to commit."
  else
    git commit -q -m "Release v$VERSION (build $BUILD)" -m "Notarized artifact: $(basename "$ZIP")
SHA-256: $(cut -d' ' -f1 "$ZIP.sha256")"
    git log --oneline -1
  fi
  git status --short | head -5
  if git remote | grep -q .; then
    echo "Ready to push: git push origin main"
  else
    echo "No remote configured. To push: git remote add origin <URL> && git push -u origin main"
  fi
fi

step "Done"
ls -lh "$DIST"
echo "Install: unzip the zip, then move iphone-media to ~/.local/bin or /usr/local/bin (see README \"Installation\")"
