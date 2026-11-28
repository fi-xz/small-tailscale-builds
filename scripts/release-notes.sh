#!/usr/bin/env bash
# Usage: scripts/release-notes.sh <dist-dir>   (reads <dist-dir>/meta/*.json)
# Environment: RELEASE_TAG, PROFILE (default router), GITHUB_* (optional)
set -euo pipefail
dist=$1
root=$(cd "$(dirname "$0")/.." && pwd)
profile=${PROFILE:-router}
meta=("$dist"/meta/*.json)
[ -e "${meta[0]}" ] || { echo "no meta files in $dist/meta" >&2; exit 1; }

first=${meta[0]}
tag=$(jq -r .upstream_tag "$first")
commit=$(jq -r .upstream_commit "$first")
gov=$(jq -r .go_version "$first")
build_tags=$(jq -r .build_tags "$first")
# All targets must agree on what they built.
for f in "${meta[@]}"; do
	for k in upstream_tag upstream_commit go_version build_tags; do
		[ "$(jq -r .$k "$f")" = "$(jq -r .$k "$first")" ] || { echo "$f: $k differs" >&2; exit 1; }
	done
done

mib() { awk -v b="$1" 'BEGIN { if (b == 0) print "-"; else printf "%.2f MiB", b / 1048576 }'; }

cat <<EOF
**Unofficial build.** Not produced, signed or supported by Tailscale Inc.
For official binaries see <https://pkgs.tailscale.com/stable/>.

- Upstream: [tailscale $tag](https://github.com/tailscale/tailscale/releases/tag/$tag) at \`$commit\`
- Go: \`$gov\`, \`CGO_ENABLED=0\`, \`-trimpath\`, \`-ldflags "-s -w -buildid="\`
- Profile \`$profile\`: \`$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$root/profiles/$profile.txt" | grep -v '^$' | paste -sd, | sed 's/,/, /g')\`
- Each archive holds \`tailscaled\` (CLI included; run it as \`tailscale\` via the symlink), \`LICENSE\` and \`build-info.txt\`.
- \`_upx\` archives are compressed with UPX: smaller on flash, but the whole binary is unpacked into RAM at start, so they use more memory.
- Verify: \`sha256sum -c SHA256SUMS --ignore-missing\`$( [ "${ATTESTED:-false}" = true ] && printf ' and `gh attestation verify <file> -R %s`' "${GITHUB_REPOSITORY:-}")

| Target | tailscaled | UPX | Limit |
|---|---:|---:|---:|
EOF
for f in "${meta[@]}"; do
	jq -r '[.target, .size_plain, .size_upx, .max_kib] | @tsv' "$f"
done | sort | while IFS=$'\t' read -r t p u m; do
	echo "| \`$t\` | $(mib "$p") | $(mib "$u") | $(mib $((m * 1024))) |"
done

cat <<EOF

<details><summary>Build tags</summary>

\`\`\`
$(tr ',' '\n' <<<"$build_tags")
\`\`\`
</details>
EOF
[ -z "${GITHUB_RUN_ID:-}" ] || echo -e "\nBuilt by ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID} from \`${GITHUB_SHA}\`."
