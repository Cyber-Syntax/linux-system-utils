#!/usr/bin/env bash
#
# FILE: release.sh
# DESCRIPTION: Automate the process of creating a new GitHub release
# USAGE: Run this script to create a new release with the specified tag
# LICENSE: GPLv3
# DATE: 2026-07-01
# VERSION: 1.0.0
set -Eeuo pipefail

# Automated GitHub release workflow
# Usage: ./release.sh

# TODO: test this script before commit

REMOTE="origin"

die() {
  echo "Error: $*" >&2
  exit 1
}

# Check required commands
for cmd in git gh; do
  command -v "$cmd" >/dev/null 2>&1 ||
    die "Required command not found: $cmd"
done

gh auth status >/dev/null 2>&1 ||
  die "Please authenticate first using: gh auth login"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
  die "Run this script inside a Git repository."

git remote get-url "$REMOTE" >/dev/null 2>&1 ||
  die "Git remote '$REMOTE' does not exist."

# Detect the repository's default branch, with a fallback.
DEFAULT_BRANCH="$(
  git symbolic-ref --quiet --short "refs/remotes/$REMOTE/HEAD" 2>/dev/null |
    sed "s|^${REMOTE}/||" || true
)"

if [[ -z "$DEFAULT_BRANCH" ]]; then
  DEFAULT_BRANCH="$(
    gh repo view --json defaultBranchRef \
      --jq '.defaultBranchRef.name' 2>/dev/null || true
  )"
fi

if [[ -z "$DEFAULT_BRANCH" ]]; then
  for branch in main master; do
    if git show-ref --verify --quiet "refs/heads/$branch"; then
      DEFAULT_BRANCH="$branch"
      break
    fi
  done
fi

[[ -n "$DEFAULT_BRANCH" ]] ||
  die "Could not detect the default branch (main/master)."

echo "Default branch: $DEFAULT_BRANCH"

# Require the correct branch and a clean working tree.
CURRENT_BRANCH="$(git branch --show-current)"

[[ "$CURRENT_BRANCH" == "$DEFAULT_BRANCH" ]] ||
  die "Switch to '$DEFAULT_BRANCH' before releasing. Current: '$CURRENT_BRANCH'."

[[ -z "$(git status --porcelain)" ]] ||
  die "Working tree is not clean. Commit, stash, or discard changes first."

# Make sure local history includes the latest remote changes.
git fetch "$REMOTE" "$DEFAULT_BRANCH"

git show-ref --verify --quiet "refs/remotes/$REMOTE/$DEFAULT_BRANCH" ||
  die "Remote branch '$REMOTE/$DEFAULT_BRANCH' was not found."

git merge-base --is-ancestor "$REMOTE/$DEFAULT_BRANCH" HEAD ||
  die "Local branch is behind or diverged from origin. Sync it before releasing."

# Ask for a tag.
echo
read -r -p "Enter release tag (e.g. v1.2.0): " TAG

[[ -n "$TAG" ]] || die "Tag cannot be empty."

# Validate tag syntax.
git check-ref-format "refs/tags/$TAG" ||
  die "Invalid Git tag: $TAG"

# Refuse to overwrite an existing local or remote tag.
if git show-ref --verify --quiet "refs/tags/$TAG"; then
  die "Tag '$TAG' already exists locally."
fi

if git ls-remote --exit-code --tags "$REMOTE" "refs/tags/$TAG" |
  grep -q .; then
  die "Tag '$TAG' already exists on $REMOTE."
fi

echo
echo "Release summary"
echo "  Branch: $DEFAULT_BRANCH"
echo "  Tag:    $TAG"
echo "  Commit: $(git rev-parse --short HEAD)"
echo

read -r -p "Create and publish this release? [y/N] " CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "Cancelled."

# Create an annotated tag.
git tag -a "$TAG" -m "Release $TAG"

# Push branch and tag.
git push "$REMOTE" "$DEFAULT_BRANCH"
git push "$REMOTE" "refs/tags/$TAG"

# Publish the GitHub release with automatically generated notes.
gh release create "$TAG" \
  --verify-tag \
  --generate-notes \
  --title "$TAG"

echo
echo "Release published successfully!"
gh release view "$TAG" --web


# TODO: another version, need to remove appimage builds etc.
# need to get the prerelease flag from below version to above version etc.
# also need to get the changelog parsing from below version to above version etc.
# maybe we can also use parsechangelog.sh instead of below version?

#!/usr/bin/env bash
set -euo pipefail

APP_NAME="PyKanban"
CHANGELOG_SCRIPT="./scripts/extract_changelog.sh"
BUILD_DIR="${BUILD_DIR:-./build}"
DEFAULT_APPIMAGE="${BUILD_DIR}/PyKanban-x86_64.AppImage"

trap 'printf "❌ Interrupted release pipeline\n" >&2' INT TERM

extract_release_data() {
  local raw version notes

  if ! raw=$("$CHANGELOG_SCRIPT"); then
    printf "ERROR: failed to execute changelog script\n" >&2
    return 1
  fi

  version=$(printf "%s\n" "$raw" | grep '^VERSION=' | cut -d'=' -f2- | tr -d '[:space:]')
  notes=$(printf "%s\n" "$raw" | awk '/^NOTES<<EOF/{flag=1;next}/^EOF/{flag=0}flag')

  if [[ -z "${version// /}" ]]; then
    printf "ERROR: VERSION is empty\n" >&2
    return 1
  fi

  VERSION="$version"
  NOTES="$notes"
  return 0
}

git_tag_release() {
  local tag="v${VERSION}"

  if git rev-parse "$tag" >/dev/null 2>&1; then
    printf "⚠️ Tag already exists: %s\n" "$tag" >&2
    return 1
  fi

  git tag -a "$tag" -m "$tag"
  git push origin HEAD --tags
  return 0
}

rename_and_checksum_appimage() {
  local version="$1"
  local appimage_file="${2:-$DEFAULT_APPIMAGE}"

  if [[ ! -f "$appimage_file" ]]; then
    printf "ERROR: AppImage not found: %s\n" "$appimage_file" >&2
    return 1
  fi

  local new_name="PyKanban-${version}-x86_64.AppImage"
  local dest="${BUILD_DIR}/${new_name}"

  cp "$appimage_file" "$dest"
  printf "📦 Copied AppImage to %s\n" "$dest" >&2

  sha256sum "$dest" >"${dest}.sha256"
  printf "🔒 Checksum saved to %s\n" "${dest}.sha256" >&2

  echo "$dest"
}

create_github_release() {
  local version="$1"
  local notes="$2"
  shift 2
  local assets=("$@")

  local release_tag="v${version}"
  printf "🚀 Creating GitHub release %s...\n" "$release_tag" >&2

  local notes_file
  notes_file=$(mktemp)
  printf "%s\n" "$notes" >"$notes_file"

  local prerelease_flag=""
  if [[ "$version" =~ (alpha|beta|rc|pre) ]]; then
    prerelease_flag="--prerelease"
  fi

  local rc=0
  gh release create "$release_tag" \
    --title "$APP_NAME-$release_tag" \
    --notes-file "$notes_file" \
    $prerelease_flag \
    "${assets[@]}" || rc=$?

  rm -f "$notes_file"
  return $rc
}

main() {
  printf "🚀 Starting release pipeline...\n" >&2

  extract_release_data || return 1

  printf "📦 Version: %s\n" "$VERSION" >&2
  printf "📝 Notes extracted\n" >&2

  local appimage_path
  appimage_path=$(rename_and_checksum_appimage "$VERSION") || return 1

  git_tag_release || return 1

  create_github_release "$VERSION" "$NOTES" "$appimage_path" "${appimage_path}.sha256"

  printf "✅ Release completed successfully!\n" >&2
  return 0
}

main "$@"
