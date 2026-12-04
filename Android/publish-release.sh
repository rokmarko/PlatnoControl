#!/usr/bin/env bash
# Build a signed release APK and publish it as a GitHub release, so Obtainium can update the app.
#
#   ./publish-release.sh 1.2      # sets versionName 1.2, raises versionCode, tags v1.2
#
# Needs: gh (logged in: `gh auth login`), a clean git tree on main.
set -euo pipefail

cd "$(dirname "$0")"
GRADLE_FILE=app/build.gradle.kts

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
    current=$(sed -nE 's/^\s*versionName = "(.*)"/\1/p' "$GRADLE_FILE")
    read -rp "New version (current $current): " VERSION
fi
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Version must look like 1.2 or 1.2.3" >&2; exit 1; }
TAG="v$VERSION"

command -v gh >/dev/null || { echo "gh (GitHub CLI) is not installed" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh is not logged in: run 'gh auth login'" >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Git tree is not clean: commit or stash first" >&2; exit 1; }
[[ "$(git branch --show-current)" == main ]] || { echo "Not on main" >&2; exit 1; }
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && { echo "Tag $TAG already exists" >&2; exit 1; }
[[ -f keystore.properties ]] || echo "Note: no keystore.properties, signing with the debug key."

# Bump version
code=$(sed -nE 's/^\s*versionCode = ([0-9]+)/\1/p' "$GRADLE_FILE")
newcode=$((code + 1))
sed -i -E "s/^(\s*versionCode = )[0-9]+/\1$newcode/; s/^(\s*versionName = )\".*\"/\1\"$VERSION\"/" "$GRADLE_FILE"
echo "versionName $VERSION, versionCode $newcode"

# Build
./gradlew --quiet assembleRelease
APK_SRC=app/build/outputs/apk/release/app-release.apk
APK="app/build/outputs/apk/release/PlatnoControl-$TAG.apk"
cp "$APK_SRC" "$APK"

# Commit, tag, push, release
git commit -q -m "Release $TAG" -- "$GRADLE_FILE"
git tag -a "$TAG" -m "Release $TAG"
git push -q origin main "$TAG"
gh release create "$TAG" "$APK" --title "PlatnoControl $TAG" --generate-notes

echo "Published $TAG"
