#!/usr/bin/env bash
# Build, smoke-test and package one target.
#
# Usage: scripts/build.sh <target-name>      (names: see targets.json)
#
# Environment:
#   SRC              upstream tailscale checkout       (default: ./upstream)
#   PROFILE          profile name under profiles/      (default: router)
#   OUT              output directory                  (default: ./dist)
#   RELEASE_TAG      tag used in asset names           (default: v<upstream version>)
#   UPSTREAM_TAG     if set, the checkout must be this version
#   UPSTREAM_COMMIT  if set, the checkout HEAD must be this commit
#   UPX_BIN          upx binary                        (default: upx; not $UPX,
#                    which upx itself reads as extra options)
#   QEMU_DIR         directory with qemu-<arch>-static (default: $PATH)
#   SKIP_UPX=1       build only the plain variant
set -euo pipefail

die() { echo "build.sh: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

[ $# -eq 1 ] || die "usage: $0 <target-name>"
target=$1
root=$(cd "$(dirname "$0")/.." && pwd)
src=$(cd "${SRC:-$root/upstream}" && pwd)
profile=${PROFILE:-router}
out=${OUT:-$root/dist}
upx=${UPX_BIN:-upx}
unset UPX
mkdir -p "$out" "$out/meta"
out=$(cd "$out" && pwd)

# ---- target spec -----------------------------------------------------------
spec=$(jq -ce --arg n "$target" '.[] | select(.name == $n)' "$root/targets.json") \
	|| die "unknown target: $target"
goarch=$(jq -r .goarch <<<"$spec")
qemu_arch=$(jq -r .qemu <<<"$spec")
qemu_cpu=$(jq -r .qemu_cpu <<<"$spec")
want_upx=$(jq -r .upx <<<"$spec")
max_kib=$(jq -r .max_kib <<<"$spec")
mapfile -t target_env < <(jq -r '.env | to_entries[] | "\(.key)=\(.value)"' <<<"$spec")

# Host-side go invocations must not inherit target settings.
host_go() { (cd "$src" && env -u GOARM -u GOMIPS -u GOMIPS64 GOOS= GOARCH= CGO_ENABLED=0 go "$@"); }

# ---- profile -> build tags --------------------------------------------------
profile_file=$root/profiles/$profile.txt
[ -f "$profile_file" ] || die "no such profile: $profile_file"
mapfile -t features < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$profile_file" | grep -v '^$')
[ ${#features[@]} -gt 0 ] || die "profile $profile is empty"

# featuretags silently ignores unknown names, so check them here.
known=$(host_go run ./cmd/featuretags --list | sed -n 's/^[[:space:]]*\([a-z0-9_]*\):.*/\1/p')
for f in "${features[@]}"; do
	grep -qxF "$f" <<<"$known" || die "profile $profile: unknown feature '$f' in upstream $(basename "$src")"
done
feature_csv=$(IFS=,; echo "${features[*]}")
tags=$(host_go run ./cmd/featuretags --min --add="$feature_csv")
for f in "${features[@]}"; do
	case ",$tags," in *",ts_omit_$f,"*) die "feature $f was omitted by featuretags";; esac
done

# ---- version stamp (same as upstream build_dist.sh) ------------------------
eval "$(host_go run ./cmd/mkversion)"
commit=$(git -C "$src" rev-parse HEAD)
[ "$commit" = "$VERSION_GIT_HASH" ] || die "mkversion hash $VERSION_GIT_HASH != HEAD $commit"
[ -z "${UPSTREAM_TAG:-}" ] || [ "v$VERSION_SHORT" = "$UPSTREAM_TAG" ] \
	|| die "checkout is v$VERSION_SHORT, expected $UPSTREAM_TAG"
[ -z "${UPSTREAM_COMMIT:-}" ] || [ "$commit" = "$UPSTREAM_COMMIT" ] \
	|| die "checkout is $commit, expected $UPSTREAM_COMMIT"
release_tag=${RELEASE_TAG:-v$VERSION_SHORT}
export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH=$(git -C "$src" log -1 --format=%ct)

ldflags="-X tailscale.com/version.longStamp=$VERSION_LONG -X tailscale.com/version.shortStamp=$VERSION_SHORT -s -w -buildid="
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ---- build -----------------------------------------------------------------
log "build $target ($goarch ${target_env[*]:-}) profile=$profile upstream=v$VERSION_SHORT"
(cd "$src" && env -u GOARM -u GOMIPS -u GOMIPS64 \
	CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" "${target_env[@]}" \
	go build -tags="$tags" -trimpath -ldflags="$ldflags" -o "$work/plain/tailscaled" ./cmd/tailscaled)
go_version=$(host_go env GOVERSION)

size_plain=$(stat -c %s "$work/plain/tailscaled")
size_upx=0
log "size plain: $size_plain bytes"
if [ "$max_kib" -gt 0 ] && [ "$size_plain" -gt $((max_kib * 1024)) ]; then
	die "$target: plain binary $size_plain bytes exceeds max_kib=$max_kib"
fi

variants=(plain)
upx_version=
if [ "$want_upx" = true ] && [ "${SKIP_UPX:-}" != 1 ]; then
	upx_version=$("$upx" --version | head -1)
	mkdir -p "$work/upx"
	cp "$work/plain/tailscaled" "$work/upx/tailscaled"
	"$upx" -q --lzma --best "$work/upx/tailscaled" >&2
	"$upx" -q -t "$work/upx/tailscaled" >&2
	size_upx=$(stat -c %s "$work/upx/tailscaled")
	log "size upx:   $size_upx bytes"
	variants+=(upx)
fi

# ---- static check ----------------------------------------------------------
# A PT_INTERP header names a dynamic loader (e.g. /lib/ld-linux-aarch64.so.1)
# that the kernel must open before running the binary; when the target has a
# different libc (musl routers), exec fails with ENOENT ("not found"). Go emits
# it for -buildmode=pie or cgo builds, e.g. via an inherited GOFLAGS. qemu-user
# on a glibc build host could still run such a binary, so check the headers.
check_static() {
	local hdr
	hdr=$(readelf -lW "$1") || die "$target/$2: readelf failed"
	if grep -qE '^[[:space:]]*(INTERP|DYNAMIC)[[:space:]]' <<<"$hdr"; then
		die "$target/$2: not a static binary: $(grep -o 'interpreter: [^]]*' <<<"$hdr" || echo 'has DYNAMIC segment')"
	fi
}

# ---- smoke test ------------------------------------------------------------
run_target() {
	if [ -z "$qemu_arch" ]; then
		timeout 60 "$@"
	else
		local q=qemu-$qemu_arch-static
		[ -z "${QEMU_DIR:-}" ] || q=$QEMU_DIR/$q
		timeout 120 env ${qemu_cpu:+QEMU_CPU=$qemu_cpu} "$q" "$@"
	fi
}
smoke() {
	local d=$1 v
	ln -sf tailscaled "$d/tailscale"
	v=$(cd "$d" && run_target ./tailscale version) || die "$target/$2: 'tailscale version' failed"
	printf '%s\n' "$v" | sed 's/^/    /' >&2
	[ "$(head -1 <<<"$v")" = "$VERSION_SHORT" ] || die "$target/$2: version mismatch"
	grep -q "commit: $commit" <<<"$v" || die "$target/$2: commit hash missing from version output"
	(cd "$d" && run_target ./tailscaled --help) >"$work/help.txt" 2>&1 \
		|| die "$target/$2: 'tailscaled --help' failed: $(head -5 "$work/help.txt")"
	grep -q -- '-tun' "$work/help.txt" || die "$target/$2: unexpected --help output"
	rm "$d/tailscale"
}
for v in "${variants[@]}"; do
	check_static "$work/$v/tailscaled" "$v"
	log "smoke $target/$v (qemu=${qemu_arch:-native}${qemu_cpu:+ cpu=$qemu_cpu})"
	smoke "$work/$v" "$v"
done

# ---- package ---------------------------------------------------------------
for v in "${variants[@]}"; do
	suffix=; [ "$v" = plain ] || suffix=_$v
	name=small-tailscale_${release_tag}_${profile}_${target}${suffix}
	stage=$work/stage/$name
	mkdir -p "$stage"
	install -m 0755 "$work/$v/tailscaled" "$stage/tailscaled"
	ln -s tailscaled "$stage/tailscale"
	install -m 0644 "$src/LICENSE" "$stage/LICENSE"
	{
		echo "# Unofficial build of Tailscale. Not supported by Tailscale Inc."
		echo "release_tag=$release_tag"
		echo "target=$target"
		echo "variant=$v"
		echo "goos=linux"
		echo "goarch=$goarch"
		for e in "${target_env[@]}"; do echo "${e,,}"; done
		echo "profile=$profile"
		echo "profile_features=$feature_csv"
		echo "upstream_repo=https://github.com/tailscale/tailscale"
		echo "upstream_tag=v$VERSION_SHORT"
		echo "upstream_commit=$commit"
		echo "version_long=$VERSION_LONG"
		echo "go_version=$go_version"
		echo "cgo_enabled=0"
		echo "build_flags=-trimpath"
		echo "ldflags=$ldflags"
		echo "build_tags=$tags"
		[ "$v" = upx ] && echo "upx=$upx_version --lzma --best"
		echo "builder_repo=${GITHUB_REPOSITORY:-local}"
		echo "builder_commit=${GITHUB_SHA:-local}"
		[ -n "${GITHUB_RUN_ID:-}" ] && echo "builder_run=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
		true
	} >"$stage/build-info.txt"
	chmod 0644 "$stage/build-info.txt"
	tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
		--format=gnu -C "$work/stage" -cf - "$name" | gzip -9n >"$out/$name.tar.gz"
	log "wrote $out/$name.tar.gz"
done

jq -n --arg target "$target" --arg tag "v$VERSION_SHORT" --arg commit "$commit" \
	--arg go "$go_version" --arg tags "$tags" --argjson plain "$size_plain" \
	--argjson upx "$size_upx" --argjson max_kib "$max_kib" \
	'{target: $target, upstream_tag: $tag, upstream_commit: $commit, go_version: $go,
	  build_tags: $tags, size_plain: $plain, size_upx: $upx, max_kib: $max_kib}' \
	>"$out/meta/$target.json"
