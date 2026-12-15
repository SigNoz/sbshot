#!/usr/bin/env bash
# Writes the images of one tag of a diff as the smallest lossless files, ready
# to attach to a GitHub pull request artifact or inline in one HTML file.
#
#   share-images.sh <diff-dir> <tag> <out-dir> [--full]
#
# Per pair: <name>--before, <name>--after and <name>--diff, cropped to the
# changed box with a margin. A pair with no changed pixel gets the after alone. --full keeps the whole shot. A crop that would
# keep more than half the shot keeps the whole shot too. Each image is written
# as lossless WebP and as PNG, and only the smaller stays. Prints one line per
# file and the total.
set -euo pipefail

# shrink <src> <stem> [geometry]: the smaller of lossless WebP and PNG.
shrink() {
	local src=$1 stem=$2 crop=${3:-} tmp=$2.tmp.png
	[ -f "$src" ] || return 0
	if [ -n "$crop" ]; then magick "$src" -crop "$crop" +repage "$tmp"; else cp "$src" "$tmp"; fi
	magick "$tmp" -strip -define png:compression-level=9 -define png:exclude-chunks=all "$stem.png"
	# WebP stops at 16383 px a side; a shot past that stays PNG.
	if magick "$tmp" -strip -define webp:lossless=true -define webp:method=6 -quality 100 "$stem.webp" 2>/dev/null &&
		[ "$(stat -c%s "$stem.webp")" -lt "$(stat -c%s "$stem.png")" ]; then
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

if [ $# -lt 3 ]; then
	echo 'usage: share-images.sh <diff-dir> <tag> <out-dir> [--full]' >&2
	exit 2
fi
diff=$1 tag=$2 out=$3 full=${4:-}
margin=48 minw=480 minh=320

for tool in jq magick; do
	command -v "$tool" >/dev/null || { echo "share-images: $tool not found" >&2; exit 1; }
done
[ -f "$diff/diff.json" ] || { echo "share-images: $diff/diff.json not found" >&2; exit 1; }
[ -f "$diff/tags.json" ] || { echo "share-images: $diff has no tags" >&2; exit 1; }
jq -e --arg t "$tag" 'has($t)' "$diff/tags.json" >/dev/null || {
	echo "share-images: no tag $tag in $diff" >&2
	exit 1
}
mkdir -p "$out"
base=$(jq -r .base "$diff/diff.json")
after=$(jq -r .after "$diff/diff.json")
jobs=$(mktemp -p "$out" .jobs.XXXXXX)
trap 'rm -f "$jobs"' EXIT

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
		# No changed pixel (the captions may still differ): the after alone.
		if [ "$changed" = 0 ] && [ -f "$after/$f" ]; then
			printf '%s\0%s\0%s\0' "$after/$f" "$out/$n--after" '' >>"$jobs"
			continue
		fi
		g1='' g2='' g3=''
		cw=$((w + 2 * margin)) ch=$((h + 2 * margin))
		[ "$cw" -lt "$minw" ] && cw=$minw
		[ "$ch" -lt "$minh" ] && ch=$minh
		# Crop only when it saves most of the shot.
		if [ -z "$full" ] && [ "$x" -ge 0 ] && [ $((cw * ch * 2)) -lt $((sw * sh)) ]; then
			x0=$((x + w / 2 - cw / 2)) y0=$((y + h / 2 - ch / 2))
			[ "$x0" -lt 0 ] && x0=0
			[ "$y0" -lt 0 ] && y0=0
			[ $((x0 + cw)) -gt "$sw" ] && x0=$((sw > cw ? sw - cw : 0))
			[ $((y0 + ch)) -gt "$sh" ] && y0=$((sh > ch ? sh - ch : 0))
			# The caption band sits above the page, and its height differs per image.
			g1="${cw}x${ch}+${x0}+$((y0 + bc))"
			g2="${cw}x${ch}+${x0}+$((y0 + ac))"
			g3="${cw}x${ch}+${x0}+$((y0 + oc))"
		fi
		printf '%s\0%s\0%s\0' "$base/$f" "$out/$n--before" "$g1" >>"$jobs"
		printf '%s\0%s\0%s\0' "$after/$f" "$out/$n--after" "$g2" >>"$jobs"
		if [ "$output" != - ]; then
			printf '%s\0%s\0%s\0' "$diff/$output" "$out/$n--diff" "$g3" >>"$jobs"
		fi
	done

xargs -0 -n 3 -P "$(nproc)" "$0" --shrink <"$jobs"

find "$out" -maxdepth 1 -type f \( -name '*.webp' -o -name '*.png' \) -printf '%s\t%f\n' | sort -k2
find "$out" -maxdepth 1 -type f \( -name '*.webp' -o -name '*.png' \) -printf '%s\n' |
	awk '{ n++; s += $1 } END { printf "%d files, %.1f KB\n", n, s / 1024 }'
