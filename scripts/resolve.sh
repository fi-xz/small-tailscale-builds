#!/usr/bin/env bash
# Decide what (if anything) to build.
#
# Picks the newest stable upstream release (even minor, not draft/prerelease),
# or INPUT_TAG if given, and compares it with this repo's releases:
#   - no release for that upstream version yet  -> build, release tag = vX.Y.Z
#   - already released and INPUT_REBUILD=true    -> build, release tag = vX.Y.Z-rN
#   - already released otherwise                 -> do nothing
#
# Environment: GH_TOKEN, GITHUB_REPOSITORY, INPUT_TAG (optional),
#              INPUT_REBUILD (true/false), GITHUB_OUTPUT (optional).
# Prints key=value lines (also appended to $GITHUB_OUTPUT when set).
set -euo pipefail

die() { echo "resolve.sh: $*" >&2; exit 1; }
upstream_repo=tailscale/tailscale
stable_re='^v[0-9]+\.[0-9]*[02468]\.[0-9]+$'
root=$(cd "$(dirname "$0")/.." && pwd)

stable=$(gh api "repos/$upstream_repo/releases?per_page=100" \
	--jq '.[] | select((.draft or .prerelease) | not) | .tag_name' \
	| grep -E "$stable_re" | sort -V) || die "no stable upstream releases found"
newest=$(tail -1 <<<"$stable")

upstream_tag=${INPUT_TAG:-$newest}
[[ $upstream_tag =~ $stable_re ]] || die "$upstream_tag is not a stable (even-minor) version tag"
grep -qxF "$upstream_tag" <<<"$stable" || die "$upstream_tag is not a published stable upstream release"

# Resolve the tag to a commit now; every build job checks it got this commit.
upstream_commit=$(gh api "repos/$upstream_repo/commits/$upstream_tag" --jq .sha)

ours=$(gh release list -R "$GITHUB_REPOSITORY" --limit 1000 --json tagName --jq '.[].tagName')
esc=${upstream_tag//./\\.}
existing=$(grep -E "^${esc}(-r[0-9]+)?$" <<<"$ours" || true)

build=true
release_tag=$upstream_tag
if [ -n "$existing" ]; then
	if [ "${INPUT_REBUILD:-false}" = true ]; then
		n=$(sed -n 's/.*-r\([0-9]*\)$/\1/p' <<<"$existing" | sort -n | tail -1)
		release_tag=$upstream_tag-r$(( ${n:-1} + 1 ))
	else
		build=false
		echo "already released: $(tr '\n' ' ' <<<"$existing")" >&2
	fi
fi

latest=false
[ "$upstream_tag" = "$newest" ] && latest=true

targets=$(jq -c '[.[].name]' "$root/targets.json")

{
	echo "build=$build"
	echo "upstream_tag=$upstream_tag"
	echo "upstream_commit=$upstream_commit"
	echo "release_tag=$release_tag"
	echo "latest=$latest"
	echo "targets=$targets"
} | tee -a "${GITHUB_OUTPUT:-/dev/null}"
