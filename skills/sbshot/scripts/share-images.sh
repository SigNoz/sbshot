#!/usr/bin/env bash
# Writes the images of one tag of a diff as the smallest lossless files, ready
# to attach to a GitHub pull request artifact or inline in one HTML file.
#
#   share-images.sh <diff-dir> <tag> <out-dir> [--max-bytes <n>]
#
# Per pair: <name>--before, <name>--after and <name>--diff, whole. A pair with
# no changed pixel gets the after alone. Each image is written as lossless
# WebP and as PNG, and only the smaller stays.
#
# A crop drops the page around the change, so it is a last resort: only a
# pair with an image still over --max-bytes (default 10000000, GitHub's limit
# per attached image) is cropped, all three images alike, to the changed box
# with a margin. Prints one line per file, what was cropped or is still too
# large, and the total. Exits 1 when an image is still over the limit.
#
# Runs on Linux and on macOS, under the bash 3.2 macOS ships: use POSIX tools
# and flags both GNU and BSD take (wc -c, not stat -c; no find -printf, nproc
# or mktemp -p). test/share-images.test.mjs checks it, and CI runs it on both.
set -euo pipefail

# size <file>: bytes. BSD wc pads the count with spaces.
size() {
	local n
	n=$(wc -c <"$1")
	echo $((n))
}

# ImageMagick 7 has `magick`; 6, as on Ubuntu, has `convert`.
im() {
	if command -v magick >/dev/null; then magick "$@"; else convert "$@"; fi
}

# shrink <src> <stem> <geometry or ->: the smaller of lossless WebP and PNG.
# The geometry is `-` for the whole shot: BSD xargs drops an empty argument.
shrink() {
	local src=$1 stem=$2 crop=$3 tmp=$2.tmp.png
	[ -f "$src" ] || return 0
	if [ "$crop" != - ]; then im "$src" -crop "$crop" +repage "$tmp"; else cp "$src" "$tmp"; fi
	im "$tmp" -strip -define png:compression-level=9 -define png:exclude-chunks=all "$stem.png"
	# WebP stops at 16383 px a side; a shot past that stays PNG.
	if im "$tmp" -strip -define webp:lossless=true -define webp:method=6 -quality 100 "$stem.webp" 2>/dev/null &&
		[ "$(size "$stem.webp")" -lt "$(size "$stem.png")" ]; then
		rm "$stem.png"
	else
		rm -f "$stem.webp"
	fi
	rm "$tmp"
}

# One image, run in parallel by the main mode below.
if [ "${1:-}" = --shrink ]; then
	shift
	shrink "$@"
	exit
fi

usage='usage: share-images.sh <diff-dir> <tag> <out-dir> [--max-bytes <n>]'
if [ $# -lt 3 ]; then
	echo "$usage" >&2
	exit 2
fi
diff=$1 tag=$2 out=$3
shift 3
max=10000000
while [ $# -gt 0 ]; do
	case $1 in
	--max-bytes) max=${2:?--max-bytes needs a number}; shift 2 ;;
	*) echo "$usage" >&2; exit 2 ;;
	esac
done
[[ $max =~ ^[0-9]+$ ]] || { echo "share-images: --max-bytes must be a number of bytes" >&2; exit 2; }
margin=48 minw=480 minh=320

command -v jq >/dev/null || { echo "share-images: jq not found" >&2; exit 1; }
command -v magick >/dev/null || command -v convert >/dev/null ||
	{ echo "share-images: ImageMagick not found" >&2; exit 1; }
[ -f "$diff/diff.json" ] || { echo "share-images: $diff/diff.json not found" >&2; exit 1; }
[ -f "$diff/tags.json" ] || { echo "share-images: $diff has no tags" >&2; exit 1; }
jq -e --arg t "$tag" 'has($t)' "$diff/tags.json" >/dev/null || {
	echo "share-images: no tag $tag in $diff" >&2
	exit 1
}
mkdir -p "$out"
base=$(jq -r .base "$diff/diff.json")
after=$(jq -r .after "$diff/diff.json")
work=$(mktemp -d "$out/.work.XXXXXX")
trap 'rm -r "$work"' EXIT
jobs=$work/jobs
: >"$jobs"
cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)

# One row per tagged pair: file, diff image, box, shot size, caption heights.
jq -r --slurpfile tags "$diff/tags.json" --arg t "$tag" '
	($tags[0][$t].files) as $files
	| (.results | map({ key: .file, value: . }) | from_entries) as $by
	| $files[] | . as $f | ($by[$f] // {}) as $r
	# Tab is whitespace to read, so no field may be empty.
	| [$f, ($r.output // "-"), ($r.box.x // -1), ($r.box.y // 0), ($r.box.width // 0),
		($r.box.height // 0), ($r.width // 0), ($r.height // 0), ($r.baseCaption // 0),
		($r.afterCaption // 0), ($r.outputCaption // 0), ($r.changed // -1)] | @tsv' "$diff/diff.json" |
	while IFS=$'\t' read -r f output x y w h sw sh bc ac oc changed; do
		n=${f%.png}
		n=${n//\//--}
		echo "$n" >>"$work/pairs"
		# No changed pixel (the captions may still differ): the after alone.
		if [ "$changed" = 0 ] && [ -f "$after/$f" ]; then
			printf '%s\0%s\0%s\0' "$after/$f" "$out/$n--after" - >>"$jobs"
			continue
		fi
		printf '%s\0%s\0%s\0' "$base/$f" "$out/$n--before" - >>"$jobs"
		printf '%s\0%s\0%s\0' "$after/$f" "$out/$n--after" - >>"$jobs"
		if [ "$output" != - ]; then
			printf '%s\0%s\0%s\0' "$diff/$output" "$out/$n--diff" - >>"$jobs"
		fi
		# The crop this pair gets if one of its images is too large.
		cw=$((w + 2 * margin)) ch=$((h + 2 * margin))
		[ "$cw" -lt "$minw" ] && cw=$minw
		[ "$ch" -lt "$minh" ] && ch=$minh
		[ "$cw" -gt "$sw" ] && cw=$sw
		[ "$ch" -gt "$sh" ] && ch=$sh
		if [ "$x" -ge 0 ] && [ $((cw * ch)) -lt $((sw * sh)) ]; then
			x0=$((x + w / 2 - cw / 2)) y0=$((y + h / 2 - ch / 2))
			[ "$x0" -lt 0 ] && x0=0
			[ "$y0" -lt 0 ] && y0=0
			[ $((x0 + cw)) -gt "$sw" ] && x0=$((sw > cw ? sw - cw : 0))
			[ $((y0 + ch)) -gt "$sh" ] && y0=$((sh > ch ? sh - ch : 0))
			# The caption band sits above the page, and its height differs per image.
			{
				printf '%s\0%s\0%s\0' "$base/$f" "$out/$n--before" "${cw}x${ch}+${x0}+$((y0 + bc))"
				printf '%s\0%s\0%s\0' "$after/$f" "$out/$n--after" "${cw}x${ch}+${x0}+$((y0 + ac))"
				if [ "$output" != - ]; then
					printf '%s\0%s\0%s\0' "$diff/$output" "$out/$n--diff" "${cw}x${ch}+${x0}+$((y0 + oc))"
				fi
			} >"$work/$n.crop"
		fi
	done

xargs -0 -n 3 -P "$cpus" "$0" --shrink <"$jobs"

# over <name>: true when one of the pair's images is over the limit.
over() {
	local file
	for file in "$out/$1"--{before,after,diff}.{webp,png}; do
		if [ -f "$file" ] && [ "$(size "$file")" -gt "$max" ]; then return 0; fi
	done
	return 1
}

# Only the pairs that cannot go whole get cropped.
: >"$work/crops"
if [ -f "$work/pairs" ]; then
	while read -r n; do
		over "$n" || continue
		if [ -f "$work/$n.crop" ]; then
			rm -f "$out/$n"--{before,after,diff}.{webp,png}
			cat "$work/$n.crop" >>"$work/crops"
			echo "cropped to the change, over $max bytes whole: $n" >&2
		fi
	done <"$work/pairs"
fi
if [ -s "$work/crops" ]; then
	xargs -0 -n 3 -P "$cpus" "$0" --shrink <"$work/crops"
fi
too_large=0
if [ -f "$work/pairs" ]; then
	while read -r n; do
		if over "$n"; then
			echo "still over $max bytes: $n" >&2
			too_large=1
		fi
	done <"$work/pairs"
fi

for file in "$out"/*.webp "$out"/*.png; do
	if [ -f "$file" ]; then printf '%s\t%s\n' "$(size "$file")" "${file##*/}"; fi
done | sort -k2 >"$work/sizes"
cat "$work/sizes"
awk '{ n++; s += $1 } END { printf "%d files, %.1f KB\n", n, s / 1024 }' "$work/sizes"
exit "$too_large"
