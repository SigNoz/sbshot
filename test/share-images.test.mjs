import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';

import { hasMagick, magick } from '../src/caption.mjs';

const skills = path.join(import.meta.dirname, '..', 'skills');
const script = path.join(skills, 'sbshot', 'scripts', 'share-images.sh');

/** Every shell script the skills ship, which agents run on Linux and macOS. */
const shellScripts = (dir) =>
	readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
		const file = path.join(dir, entry.name);
		if (entry.isDirectory()) {
			return shellScripts(file);
		}
		return entry.name.endsWith('.sh') ? [file] : [];
	});

/**
 * GNU-only flags and bash 4 features, each with what to use instead. macOS
 * ships BSD tools and bash 3.2, so any of these fails there and not on Linux.
 */
const NOT_PORTABLE = [
	[/\bstat\s+(-\S*\s+)*-c/, 'stat -c is GNU; use $(( $(wc -c <file) )) for a size'],
	[/\bstat\s+--/, 'stat long options are GNU'],
	[/-printf\b/, 'find -printf is GNU; loop over the files instead'],
	[/\bnproc\b/, 'nproc is not on macOS; use getconf _NPROCESSORS_ONLN'],
	[/\bmktemp\b.*\s-p\b/, 'mktemp -p is GNU; pass a template path, mktemp -d "$dir/x.XXXXXX"'],
	[/\bsed\s+(-\S+\s+)*-i(\s|$)/, 'sed -i without a suffix differs on BSD; write to a new file'],
	[/\breadlink\s+-f\b/, 'readlink -f is GNU before macOS 12.3'],
	[/\bdate\s+(-\S+\s+)*-d\b/, 'date -d is GNU'],
	[/\bgrep\s+(-\S+\s+)*-\w*P/, 'grep -P is GNU'],
	[/\bxargs\s+(-\S+\s+)*-\w*r\b/, 'xargs -r is GNU'],
	[/\b(mapfile|readarray|coproc)\b/, 'bash 4; macOS has bash 3.2'],
	[/\bdeclare\s+-\w*A/, 'associative arrays are bash 4; macOS has bash 3.2'],
	[/\$\{\w+(,,|\^\^)\}/, 'case conversion is bash 4; macOS has bash 3.2'],
	[/&>>|\|&/, 'bash 4 redirection; macOS has bash 3.2'],
	[/\\0.*\s''(\s|$)/, 'BSD xargs -0 drops an empty argument; pass a placeholder such as -'],
];

test('skill shell scripts use only what Linux and macOS both have', () => {
	const found = [];
	for (const file of shellScripts(skills)) {
		readFileSync(file, 'utf8')
			.split('\n')
			.forEach((line, i) => {
				const code = line.replace(/^\s*#.*$/, '');
				for (const [pattern, why] of NOT_PORTABLE) {
					if (pattern.test(code)) {
						found.push(`${path.relative(skills, file)}:${i + 1}: ${why}\n  ${line.trim()}`);
					}
				}
			});
	}
	assert.deepEqual(found, []);
});

// CI sets SBSHOT_REQUIRE_SHELL_TOOLS, so a missing tool fails there instead of skipping.
const hasJq = spawnSync('jq', ['--version']).status === 0;
const skip = process.env.SBSHOT_REQUIRE_SHELL_TOOLS
	? false
	: !hasMagick()
		? 'needs ImageMagick'
		: !hasJq
			? 'needs jq'
			: false;

/** A 600x400 shot with a block at (x, y), above a 20 px caption band. */
const shot = (file, x, y) => {
	mkdirSync(path.dirname(file), { recursive: true });
	magick([
		'-size',
		'600x420',
		'xc:white',
		'-fill',
		'black',
		'-draw',
		`rectangle 0,0 599,19`,
		'-fill',
		'red',
		'-draw',
		`rectangle ${x},${y + 20} ${x + 30},${y + 50}`,
		file,
	]);
};

/** Two runs and a diff tagged `t`: x moved its block, y did not change. */
const workspace = () => {
	const root = mkdtempSync(path.join(import.meta.dirname, '.tmp-'));
	const base = path.join(root, 'runs', 'a');
	const after = path.join(root, 'runs', 'b');
	const diff = path.join(root, 'diffs', 'a--b');
	shot(path.join(base, 'dark/x.png'), 100, 100);
	shot(path.join(after, 'dark/x.png'), 140, 100);
	shot(path.join(diff, 'dark/x.png'), 140, 100);
	shot(path.join(base, 'dark/y.png'), 10, 10);
	shot(path.join(after, 'dark/y.png'), 10, 10);
	const pair = { width: 600, height: 400, baseCaption: 20, afterCaption: 20, outputCaption: 20 };
	writeFileSync(
		path.join(diff, 'diff.json'),
		JSON.stringify({
			base,
			after,
			results: [
				{
					...pair,
					file: 'dark/x.png',
					output: 'dark/x.png',
					changed: 1800,
					box: { x: 100, y: 100, width: 71, height: 31 },
				},
				{ ...pair, file: 'dark/y.png', changed: 0 },
			],
		}),
	);
	writeFileSync(
		path.join(diff, 'tags.json'),
		JSON.stringify({ t: { files: ['dark/x.png', 'dark/y.png'] } }),
	);
	return { root, diff, out: path.join(root, 'share') };
};

const run = (...args) => spawnSync(script, args, { encoding: 'utf8' });
const names = (dir) =>
	readdirSync(dir)
		.map((name) => name.replace(/\.(webp|png)$/, ''))
		.sort();
const width = (dir, stem) => {
	const name = readdirSync(dir).find((n) => n.startsWith(`${stem}.`));
	return Number(magick(['identify', '-format', '%w', path.join(dir, name)]).toString());
};

test('share-images sends whole shots, and the after alone for an unchanged pair', { skip }, () => {
	const { root, diff, out } = workspace();
	try {
		const result = run(diff, 't', out);
		assert.equal(result.status, 0, result.stderr);
		assert.deepEqual(names(out), [
			'dark--x--after',
			'dark--x--before',
			'dark--x--diff',
			'dark--y--after',
		]);
		assert.equal(width(out, 'dark--x--before'), 600);
		assert.match(result.stdout, /^4 files, [\d.]+ KB$/m);
		assert.equal(result.stderr, '');
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test('share-images crops a pair over --max-bytes to the change', { skip }, () => {
	const { root, diff, out } = workspace();
	try {
		const result = run(diff, 't', out, '--max-bytes', '1');
		// One byte is below any image, so even the crop stays over it.
		assert.equal(result.status, 1);
		assert.match(result.stderr, /cropped to the change, over 1 bytes whole: dark--x/);
		assert.match(result.stderr, /still over 1 bytes: dark--x/);
		assert.equal(width(out, 'dark--x--before'), 480);
		assert.equal(width(out, 'dark--x--diff'), 480);
		assert.equal(width(out, 'dark--y--after'), 600);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test('share-images refuses an unknown tag', { skip }, () => {
	const { root, diff, out } = workspace();
	try {
		const result = run(diff, 'nope', out);
		assert.equal(result.status, 1);
		assert.match(result.stderr, /no tag nope/);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});
