// Keeps a second folder matched with the shared one when its Rojo project uses
// different paths. A script is recognised by where it sits in the game, such as
// ServerScriptService > Server > Doors, so each folder keeps its own layout.
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const PROJECT = "default.project.json";
const MANY_DELETES = 5;
const SCRIPT = /^(.+?)(?:\.(server|client|plugin))?\.(luau|lua)$/;
const SKIP = new Set([".git", "node_modules"]);

const show = (key) => {
	const [place, kind] = key.split("\n");
	return place.split("\0").join("/") + (kind ? ` (${kind})` : "");
};
const segmentsOf = (key) => key.split("\n")[0].split("\0");
const kindOf = (key) => key.split("\n")[1];
const makeKey = (segments, kind) => `${segments.join("\0")}\n${kind ?? ""}`;
const plain = (text) => text.replace(/\r\n/g, "\n"); // Windows line endings are not an edit
const hash = (text) => createHash("sha1").update(plain(text)).digest("hex");

/** Reads a project's layout and finds every script in it. */
export function scan(root) {
	const project = JSON.parse(fs.readFileSync(path.join(root, PROJECT), "utf8"));
	const mounts = [];
	(function walk(node, segments) {
		if (!node || typeof node !== "object") return;
		const target = typeof node.$path === "object" ? node.$path?.optional : node.$path;
		if (typeof target === "string") {
			const full = path.resolve(root, target);
			const inside = path.relative(root, full);
			if (!inside.startsWith("..") && !path.isAbsolute(inside)) {
				mounts.push({ segments, full, file: SCRIPT.test(path.basename(full)) && !fs.statSync(full, { throwIfNoEntry: false })?.isDirectory() });
			}
		}
		for (const [name, child] of Object.entries(node)) if (!name.startsWith("$")) walk(child, [...segments, name]);
	})(project.tree, []);

	const files = new Map();
	const doubles = new Set();
	const mounted = new Set(mounts.map((mount) => mount.full));
	const add = (segments, kind, full) => {
		const key = makeKey(segments, kind);
		if (files.has(key)) doubles.add(key);
		files.set(key, full);
	};
	const read = (folder, segments) => {
		for (const entry of fs.readdirSync(folder, { withFileTypes: true })) {
			const full = path.join(folder, entry.name);
			if (mounted.has(full) || SKIP.has(entry.name)) continue; // the project file places it itself
			if (entry.isDirectory()) read(full, [...segments, entry.name]);
			else if (entry.isFile()) {
				const [, name, kind] = entry.name.match(SCRIPT) ?? [];
				if (name) add(name === "init" ? segments : [...segments, name], kind, full);
			}
		}
	};
	for (const { segments, full, file } of mounts) {
		if (!fs.existsSync(full)) continue;
		if (file) add(segments, path.basename(full).match(SCRIPT)[2], full);
		else if (fs.statSync(full).isDirectory()) read(full, segments);
	}
	return { root, mounts, files, doubles };
}

/** Where a file sits in the game, such as ServerScriptService/Main. Works for deleted files too. */
export function placeOf(mounts, full) {
	const mount = mounts
		.filter((m) => full === m.full || full.startsWith(m.full + path.sep))
		.sort((a, b) => b.full.length - a.full.length)[0];
	if (!mount) return null;
	const parts = full === mount.full ? [] : path.relative(mount.full, full).split(path.sep);
	const name = parts.pop()?.match(SCRIPT)?.[1];
	if (name && name !== "init") parts.push(name);
	return [...mount.segments, ...parts].join("/");
}

/** Where a script belongs in this layout, or null if its project has no place for it. */
function locate(side, key) {
	const segments = segmentsOf(key);
	const kind = kindOf(key) ? `.${kindOf(key)}` : "";
	const mount = side.mounts
		.filter((m) => m.segments.length <= segments.length && m.segments.every((name, i) => name === segments[i]))
		.sort((a, b) => b.segments.length - a.segments.length)[0];
	if (!mount) return null;
	const rest = segments.slice(mount.segments.length);
	if (mount.file) {
		const same = rest.length === 0 && (path.basename(mount.full).match(SCRIPT)[2] ?? "") === kindOf(key);
		return same ? mount.full : null;
	}
	if (rest.some((name) => /[\\/:*?"<>|]/.test(name) || name === "." || name === "..")) return null;
	const names = [...side.files.values()];
	const ext = names.filter((f) => f.endsWith(".lua")).length > names.length / 2 ? ".lua" : ".luau";
	const base = path.join(mount.full, ...rest);
	const isFolder = rest.length === 0 || fs.statSync(base, { throwIfNoEntry: false })?.isDirectory();
	return isFolder ? path.join(base, `init${kind}${ext}`) : `${base}${kind}${ext}`;
}

/** A script that gains children must become init inside a folder of its name. */
function makeRoomForChildren(side, key) {
	const segments = segmentsOf(key);
	for (let depth = 1; depth < segments.length; depth++) {
		for (const kind of ["", "server", "client", "plugin"]) {
			const parent = makeKey(segments.slice(0, depth), kind);
			const file = side.files.get(parent);
			const [, name, , ext] = (file && path.basename(file).match(SCRIPT)) || [];
			if (!file || name === "init" || side.mounts.some((m) => m.full === file)) continue;
			const folder = path.join(path.dirname(file), name);
			fs.mkdirSync(folder, { recursive: true });
			const moved = path.join(folder, `init${kind ? `.${kind}` : ""}.${ext}`);
			fs.renameSync(file, moved);
			side.files.set(parent, moved);
		}
	}
}

function write(side, key, text) {
	makeRoomForChildren(side, key);
	const file = side.files.get(key) ?? locate(side, key);
	if (!file) return false;
	const old = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : "";
	const body = old.includes("\r\n") ? plain(text).replace(/\n/g, "\r\n") : plain(text);
	fs.mkdirSync(path.dirname(file), { recursive: true });
	fs.writeFileSync(file, body);
	side.files.set(key, file);
	return true;
}

function remove(side, key) {
	const file = side.files.get(key);
	fs.rmSync(file, { force: true });
	side.files.delete(key);
	const tops = new Set(side.mounts.map((m) => m.full));
	for (let folder = path.dirname(file); !tops.has(folder) && folder !== side.root; folder = path.dirname(folder)) {
		if (fs.readdirSync(folder).length) break;
		fs.rmdirSync(folder);
	}
}

/**
 * Links `folder` to the shared folder `root`. `store` and `load` keep blobs, so
 * two edits of one script can be combined; `merge` returns null when they clash.
 */
export function linkFolder({ root, folder, stateFile, keptFolder, log, warn, store, load, merge }) {
	let state = fs.existsSync(stateFile) ? JSON.parse(fs.readFileSync(stateFile, "utf8")) : null;
	if (state && state.folder !== folder) state = null;
	let deletesOk = false;
	const id = (key) => key.replace(/\0/g, "/");

	function compare() {
		const shared = scan(root);
		const own = scan(folder);
		const list = { toShared: [], toOwn: [], both: [], same: [], removeShared: [], removeOwn: [], gone: [], noPlace: [], doubles: [] };
		for (const key of new Set([...shared.files.keys(), ...own.files.keys(), ...Object.values(state?.files ?? {}).map((f) => f.key)])) {
			if (shared.doubles.has(key) || own.doubles.has(key)) {
				list.doubles.push(key);
				continue;
			}
			const base = state?.files[id(key)]?.hash;
			const a = shared.files.has(key) ? hash(fs.readFileSync(shared.files.get(key), "utf8")) : undefined;
			const b = own.files.has(key) ? hash(fs.readFileSync(own.files.get(key), "utf8")) : undefined;
			if (a === b) (a ? list.same : list.gone).push(key);
			else if (a === base) b ? (locate(shared, key) || a ? list.toShared : list.noPlace).push(key) : list.removeShared.push(key);
			else if (b === base) a ? (locate(own, key) || b ? list.toOwn : list.noPlace).push(key) : list.removeOwn.push(key);
			else if (a && b) list.both.push(key);
			else (a ? list.toOwn : list.toShared).push(key); // edited beats deleted
		}
		return { shared, own, list };
	}

	function save() {
		fs.writeFileSync(stateFile, JSON.stringify(state));
	}
	function agree(key, text) {
		state.files[id(key)] = { key, hash: hash(text), blob: store(plain(text)) };
	}
	function keep(own, key) {
		const from = own.files.get(key);
		const to = path.join(keptFolder, new Date().toISOString().replace(/[:.]/g, "-"), path.relative(folder, from));
		fs.mkdirSync(path.dirname(to), { recursive: true });
		fs.copyFileSync(from, to);
	}

	return {
		/** What the very first sync would do, or null once the folders are linked. */
		firstTime() {
			if (state) return null;
			const { list } = compare();
			return Object.fromEntries(Object.entries(list).map(([name, keys]) => [name, keys.map(show).sort()]));
		},
		/** `winner` settles scripts that differ: "github" or "folder". */
		begin(winner) {
			const { shared, own, list } = compare();
			state = { folder, files: {} };
			for (const key of list.same) agree(key, fs.readFileSync(own.files.get(key), "utf8"));
			for (const key of list.both) {
				if (winner === "github") keep(own, key);
				const text = fs.readFileSync((winner === "github" ? shared : own).files.get(key), "utf8");
				write(winner === "github" ? own : shared, key, text);
				agree(key, text);
			}
			save();
			this.run();
		},
		allowDeletes() {
			deletesOk = true;
		},
		run() {
			if (!state) return;
			if (!fs.existsSync(path.join(folder, PROJECT))) return warn(`Cannot find ${path.join(folder, PROJECT)}, so that folder is not being synced.`);
			const { shared, own, list } = compare();
			const read = (side, key) => fs.readFileSync(side.files.get(key), "utf8");
			const deletes = list.removeShared.length + list.removeOwn.length;
			if (deletes > MANY_DELETES && !deletesOk) {
				return warn(`${list.removeShared.length} scripts are gone from your own folder and ${list.removeOwn.length} from GitHub. Type  delete  + Enter to delete them on the other side too. Your own folder waits until then.`);
			}
			deletesOk = false;
			const received = [];
			let changed = false;
			for (const key of list.gone) {
				if (state.files[id(key)]) changed = true;
				delete state.files[id(key)];
			}
			for (const key of list.same) {
				if (state.files[id(key)]?.hash === hash(read(own, key))) continue;
				agree(key, read(own, key));
				changed = true;
			}
			for (const [keys, from, to] of [[list.toShared, own, shared], [list.toOwn, shared, own]]) {
				// Parents first, so their folders exist before what goes inside.
				for (const key of keys.sort((x, y) => segmentsOf(x).length - segmentsOf(y).length)) {
					const text = read(from, key);
					if (!write(to, key, text)) {
						list.noPlace.push(key);
						continue;
					}
					agree(key, text);
					changed = true;
					if (to === own) received.push(show(key));
				}
			}
			for (const key of list.both) {
				const base = state.files[id(key)];
				const merged = base ? merge(read(own, key), load(base.blob), read(shared, key)) : null;
				if (merged === null) {
					keep(own, key);
					log(`${show(key)} changed in both places at the same moment. GitHub's version was used; yours is saved in ${keptFolder}`);
				}
				const text = merged ?? read(shared, key);
				write(own, key, text);
				write(shared, key, text);
				agree(key, text);
				changed = true;
			}
			for (const [keys, side] of [[list.removeShared, shared], [list.removeOwn, own]]) {
				for (const key of keys) {
					remove(side, key);
					delete state.files[id(key)];
					changed = true;
				}
			}
			if (changed) save();
			if (received.length) log(`Updated ${received.length} in your own folder: ${received.slice(0, 3).join(", ")}${received.length > 3 ? " and more" : ""}`);
			if (list.noPlace.length) warn(`Not synced, because the other project file has no place for: ${list.noPlace.map(show).sort().join(", ")}`);
			else if (list.doubles.length) warn(`Not synced, because two files make the same script: ${list.doubles.map(show).sort().join(", ")}`);
		},
	};
}
