#!/usr/bin/env node
// Team Sync: runs `rojo serve` and keeps the project's scripts in step with a
// shared git repository, so several developers can work at once.
//
//   node team-sync.mjs <git-url> [folder]   first time: download, then sync
//   node team-sync.mjs                      in a project folder: sync
//
// Only paths named in the Rojo project file (and that file) are ever uploaded.

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import readline from "node:readline";
import { linkFolder, placeOf, scan } from "./folder.mjs";

const HELP = `Usage:
  node team-sync.mjs <git-url> [folder]   download a project, then sync it
  node team-sync.mjs                      sync the project in this folder

Options:
  --studio       for use with the Rojo + GitHub plugin: keeps this folder matched,
                 asks before taking in changes, and lets the plugin's Sync
                 button answer. Does not start Rojo.
  --folder <dir> also keep another Rojo folder matched, even if its project file
                 uses different paths
  --no-rojo      sync with git only, do not start Rojo
  --port <n>     port for Rojo
  --settle <s>   seconds without edits before uploading (default 3)
  --poll <s>     seconds between checks for teammates' changes (default 10)
  --yes          do not ask before sharing changes that already exist`;

const opts = { studio: false, listen: 34871, rojo: true, folder: null, port: null, settle: 3, poll: 10, yes: false };
const positional = [];
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
	const arg = argv[i];
	if (arg === "--no-rojo") opts.rojo = false;
	else if (arg === "--studio") {
		opts.studio = true;
		opts.rojo = false;
	}
	else if (arg === "--yes") opts.yes = true;
	else if (arg === "--folder") {
		opts.folder = argv[++i];
		if (!opts.folder) die("--folder needs the path of the other folder.");
		opts.folder = path.resolve(opts.folder);
	}
	else if (["--port", "--settle", "--poll", "--listen"].includes(arg)) {
		const value = Number(argv[++i]);
		if (!(value > 0)) die(`${arg} needs a number above 0.`);
		opts[arg.slice(2)] = value;
	} else if (arg === "--help" || arg === "-h") {
		console.log(HELP);
		process.exit(0);
	} else if (arg.startsWith("-")) die(`Unknown option ${arg}\n\n${HELP}`);
	else positional.push(arg);
}

let root = process.cwd();
let branch;
let conflict = null; // { theirs, files } while the same lines were edited twice
let lastWarning = "";
let rojo;
let own = null; // the --folder link

function log(message) {
	console.log(`[${new Date().toLocaleTimeString()}] ${message}`);
}

function die(message) {
	console.error(`\n${message}`);
	process.exit(1);
}

// A problem that persists would otherwise be printed on every pass.
function warnOnce(message) {
	if (message !== lastWarning) log(message);
	lastWarning = message;
}

/** Runs git without a shell. Never throws: callers look at `ok`. */
function git(args, { input, interactive = false } = {}) {
	const result = spawnSync("git", ["--literal-pathspecs", ...args], {
		cwd: root,
		input,
		encoding: "utf8",
		maxBuffer: 256 * 1024 * 1024,
		timeout: interactive ? undefined : 120_000,
		stdio: interactive ? "inherit" : "pipe",
		env: { ...process.env, GIT_TERMINAL_PROMPT: interactive ? "1" : "0" },
	});
	if (result.error?.code === "ENOENT") die("Git is not installed: https://git-scm.com/downloads");
	return {
		ok: result.status === 0,
		code: result.status,
		out: result.stdout ?? "",
		err: (result.stderr || result.error?.message || "").trim(),
	};
}

function must(args, options) {
	const result = git(args, options);
	if (!result.ok) throw new Error(`git ${args[0]} failed: ${result.err || result.out.trim()}`);
	return result.out;
}

const nulList = (text) => text.split("\0").filter(Boolean);
const remoteRef = () => `refs/remotes/origin/${branch}`;
const hasRef = (ref) => git(["rev-parse", "--verify", "--quiet", `${ref}^{commit}`]).ok;
const count = (range) => Number(must(["rev-list", "--count", range]).trim());

/** Everything the Rojo project file points at, plus the file itself. */
function syncedPaths() {
	const project = JSON.parse(fs.readFileSync(path.join(root, "default.project.json"), "utf8"));
	const found = new Set(["default.project.json"]);
	(function walk(node) {
		if (!node || typeof node !== "object") return;
		const target = typeof node.$path === "object" ? node.$path?.optional : node.$path;
		if (typeof target === "string") {
			const relative = path.relative(root, path.resolve(root, target));
			if (!relative) throw new Error("A $path in default.project.json is the whole folder; point it at src instead.");
			if (!relative.startsWith("..") && !path.isAbsolute(relative)) found.add(relative.split(path.sep).join("/"));
		}
		for (const [key, child] of Object.entries(node)) if (!key.startsWith("$")) walk(child);
	})(project.tree);
	return [...found];
}

function changedFiles() {
	const out = must(["status", "--porcelain", "-z", "-uall", "--no-renames", "--", ...syncedPaths()]);
	return nulList(out).map((entry) => ({ state: entry.slice(0, 2), file: entry.slice(3) }));
}

function signature(files) {
	return files
		.map(({ state, file }) => {
			const stat = fs.statSync(path.join(root, file), { throwIfNoEntry: false });
			return `${state}${file}:${stat?.mtimeMs}:${stat?.size}`;
		})
		.join("\n");
}

function describe(files) {
	const names = files.map((file) => path.posix.basename(file));
	return names.slice(0, 3).join(", ") + (names.length > 3 ? ` and ${names.length - 3} more` : "");
}

function commit(files) {
	const fromStdin = ["--pathspec-from-file=-", "--pathspec-file-nul"];
	const untracked = files.filter((f) => f.state === "??").map((f) => f.file);
	if (untracked.length) must(["add", ...fromStdin], { input: untracked.join("\0") });
	const names = files.map((f) => f.file);
	// --only leaves anything else the developer has staged out of the commit.
	const signed = robloxUser ? ["-m", `Roblox-User: ${robloxUser}`] : [];
	must(["commit", "--quiet", "--only", "-m", `Sync: ${describe(names)}`, ...signed, ...fromStdin], { input: names.join("\0") });
	log(`Saved ${describe(names)}`);
}

function busyWithGit() {
	return ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"].some((name) =>
		fs.existsSync(path.resolve(root, must(["rev-parse", "--git-path", name]).trim())),
	);
}

/**
 * Brings in teammates' commits. The merge is rehearsed in memory first so git
 * conflict markers never reach the files Rojo is sending to Studio.
 */
function pull() {
	if (!hasRef(remoteRef())) return true;
	const theirs = must(["rev-parse", remoteRef()]).trim();
	if (!hasRef("HEAD")) {
		must(["merge", "--quiet", theirs]);
		return true;
	}
	if (count(`HEAD..${theirs}`) === 0) {
		conflict = null;
		return true;
	}
	if (conflict?.theirs === theirs && conflict.head === must(["rev-parse", "HEAD"]).trim()) return false;

	const trial = git(["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", "HEAD", theirs]);
	if (trial.code === 1) {
		const files = [...new Set(nulList(trial.out).slice(1))];
		const isNew = conflict?.files.join() !== files.join();
		conflict = { theirs, files, head: must(["rev-parse", "HEAD"]).trim() };
		if (isNew) {
			log("CONFLICT: you and a teammate changed the same part of:");
			for (const file of files) console.log(`    ${file}`);
			console.log("  Sharing is paused. Your work is saved on this computer.");
			console.log("  Type  mine    + Enter to keep your version of the clashing parts");
			console.log("  Type  theirs  + Enter to keep your teammate's version");
		}
		return false;
	}
	if (!trial.ok) throw new Error(`Could not check the merge (Git 2.38 or newer is needed): ${trial.err}`);

	const before = must(["rev-parse", "HEAD"]).trim();
	must(["merge", "--quiet", "--no-edit", theirs]);
	conflict = null;
	const files = nulList(must(["diff", "--name-only", "-z", before, "HEAD"]));
	const authors = [...new Set(must(["log", "--no-merges", "--format=%an", `${before}..${theirs}`]).trim().split("\n"))];
	const received = `Received ${describe(files)} from ${authors.filter(Boolean).join(", ") || "a teammate"}`;
	log(received);
	remember(received);
	return true;
}

/** Who changed what between here and `theirs`, by Roblox username when known. */
function describeIncoming(theirs) {
	const people = new Map();
	const commits = must(["log", "--no-merges", "--format=%H", `HEAD..${theirs}`]).trim().split("\n").filter(Boolean);
	for (const sha of commits) {
		const who = must(["log", "-1", "--format=%B", sha]).match(/^Roblox-User: (\w+)/m)?.[1] ?? must(["log", "-1", "--format=%an", sha]).trim();
		const files = people.get(who) ?? new Map();
		people.set(who, files);
		const parts = nulList(must(["show", "--format=", "--name-status", "--no-renames", "-z", sha]));
		for (let i = 0; i + 1 < parts.length; i += 2) {
			// Commits come newest first, so the first word on a file is the latest.
			const word = { A: "new", D: "deleted" }[parts[i].trim()] ?? "changed";
			if (!files.has(parts[i + 1])) files.set(parts[i + 1], word);
		}
	}
	return people;
}

/** With --studio, other people's changes wait for a yes. True means go ahead. */
function mayPull() {
	if (!opts.studio || alwaysSync || !hasRef("HEAD") || !hasRef(remoteRef())) return true;
	const theirs = must(["rev-parse", remoteRef()]).trim();
	if (count(`HEAD..${theirs}`) === 0 || approved === theirs) return true;
	const people = describeIncoming(theirs);
	const others = [...people].filter(([who]) => !myNames.has(who));
	if (others.length === 0) return true;
	if (asked !== theirs) {
		asked = theirs;
		log("New changes are waiting:");
		for (const [who, files] of others) {
			console.log(`  ${who} changed ${files.size}:`);
			for (const [file, word] of [...files].slice(0, 15)) console.log(`    ${word.padEnd(8)}${file}`);
			if (files.size > 15) console.log(`    and ${files.size - 15} more`);
		}
		console.log("  Sync them to this folder? Type  yes  + Enter, or press Sync in Studio. (always = stop asking)");
	}
	return false;
}

function approve(always) {
	if (always) alwaysSync = true;
	const fetched = git(["fetch", "--quiet", "origin"]);
	if (!fetched.ok) return warnOnce(`Offline, will keep trying: ${fetched.err}`);
	if (hasRef(remoteRef())) approved = must(["rev-parse", remoteRef()]).trim();
	lastFetch = 0;
}

/** Files with work that GitHub does not have yet, saved in a commit or not. */
function unsentFiles() {
	const files = new Set(changedFiles().map(({ file }) => file));
	if (hasRef("HEAD") && hasRef(remoteRef())) {
		const paths = syncedPaths();
		for (const file of nulList(must(["diff", "--name-only", "--no-renames", "-z", `${remoteRef()}...HEAD`, "--", ...paths]))) files.add(file);
	}
	return [...files];
}

/** The same, named by where each script sits in the game, for the ticks in Studio. */
function unsentPlaces() {
	const files = unsentFiles();
	if (!files.length) return [];
	const { mounts } = scan(root);
	return [...new Set(files.map((file) => placeOf(mounts, path.join(root, file)) ?? file))].sort();
}

const recent = []; // newest first, for the plugin's GitHub page
function remember(text) {
	recent.unshift(`${new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}  ${text}`);
	recent.length = Math.min(recent.length, 12);
}

/** Lets the Studio plugin, and nothing else, see the folder and press Sync. */
function listenForStudio() {
	const link = must(["config", "--get", "remote.origin.url"]).trim().replace(/\/\/[^/@]*@/, "//");
	const server = http.createServer((request, response) => {
		// Web pages cannot send this header here, so they cannot trigger a sync.
		const fromStudio = request.headers["x-team-sync"] === "studio" && /^(localhost|127\.0\.0\.1):\d+$/.test(request.headers.host ?? "");
		const user = String(request.headers["x-roblox-user"] ?? "");
		if (fromStudio && /^\w{3,20}$/.test(user)) myNames.add((robloxUser = user));
		const url = new URL(request.url, "http://localhost");
		let status = 404;
		let body = {};
		if (!fromStudio) status = 403;
		else if (request.method === "GET" && url.pathname === "/status") {
			status = 200;
			// `has` asks whether a commit has really arrived in this folder.
			const sha = url.searchParams.get("has") ?? "";
			const has = /^[0-9a-f]{40}$/.test(sha) && git(["merge-base", "--is-ancestor", sha, "HEAD"]).ok;
			if (sha && !has && nudged !== sha) {
				nudged = sha;
				lastFetch = 0; // the plugin is waiting for it, so look now
			}
			// The plugin asks this before connecting beside a teammate: is their newest
			// work here? Look now instead of trusting a check from seconds ago.
			let ready = false;
			if (url.searchParams.get("fresh") === "1") {
				lastFetch = 0;
				safely(tick);
				safely(() => {
					ready = lastFetch > 0 && !lastWarning.startsWith("Offline") && !conflict && (!hasRef(remoteRef()) || count(`HEAD..${remoteRef()}`) === 0);
				});
			}
			body = { ready, git: git(["config", "user.name"]).out.trim(), link, has, conflict: conflict !== null, rojo: opts.rojo, recent, problem: lastWarning };
			try {
				body.pending = unsentPlaces();
			} catch {
				status = 503; // git was busy for a moment; the plugin asks again
			}
		} else if (request.method === "POST" && url.pathname === "/sync") {
			status = 200;
			safely(() => approve(url.searchParams.get("always") === "1"));
		}
		request.resume();
		response.writeHead(status, { "content-type": "application/json" });
		response.end(JSON.stringify(body));
	});
	server.on("error", (error) =>
		log(error.code === "EADDRINUSE" ? "Another Team Sync is already linked to Studio. Answer questions for this folder here." : `Studio link failed: ${error.message}`),
	);
	server.listen(opts.listen, "127.0.0.1");
}

function push() {
	if (!hasRef("HEAD")) return;
	if (hasRef(remoteRef()) && count(`${remoteRef()}..HEAD`) === 0) return;
	const sent = hasRef(remoteRef()) ? nulList(must(["diff", "--name-only", "-z", `${remoteRef()}...HEAD`])) : [];
	const result = git(["push", "--quiet", "-u", "origin", `HEAD:refs/heads/${branch}`]);
	if (result.ok) {
		lastWarning = "";
		log("Uploaded to the team");
		remember(sent.length ? `Uploaded ${describe(sent)}` : "Uploaded");
	} else if (/fetch first|non-fast-forward|cannot lock ref/.test(result.err)) {
		lastFetch = 0; // a teammate got there first; merge theirs and retry
	} else warnOnce(`Could not upload, will keep trying: ${result.err}`);
}

function resolve(side) {
	if (!conflict) return log("There is no conflict to resolve.");
	own?.run();
	const waiting = changedFiles();
	if (waiting.length) commit(waiting);
	const { theirs } = conflict;
	const backup = `team-sync-backup/${new Date().toISOString().replace(/[:.]/g, "-")}`;
	must(["branch", backup, "HEAD"]);

	const strategy = side === "mine" ? "ours" : "theirs";
	const merged = git(["merge", "--quiet", "--no-edit", "-X", strategy, theirs]);
	if (!merged.ok) {
		// Left over: one side deleted or renamed a file the other side edited.
		const unmerged = nulList(must(["diff", "--name-only", "--diff-filter=U", "-z"]));
		if (!unmerged.length) throw new Error(`Merge failed: ${merged.err || merged.out}`);
		for (const file of unmerged) {
			const kept = git(["checkout", `--${strategy}`, "--", file]).ok;
			must(kept ? ["add", "--", file] : ["rm", "--quiet", "--force", "--", file]);
		}
		must(["commit", "--quiet", "--no-edit"]);
	}
	conflict = null;
	log(`Kept ${side === "mine" ? "your" : "your teammate's"} version. Your work from before is on the local branch ${backup}`);
	push();
}

let alwaysSync = false;
let approved = "";
let asked = "";
const myNames = new Set();
let nudged = "";
let robloxUser = ""; // told to us by the plugin; signs commits made from this folder
let lastFetch = 0;
let seen = "";
let seenAt = 0;

function tick() {
	if (busyWithGit()) return warnOnce("Paused: a merge or rebase is open in this folder. Finish it to continue.");
	if (git(["symbolic-ref", "--short", "HEAD"]).out.trim() !== branch) {
		return warnOnce(`Paused: this folder is no longer on the ${branch} branch.`);
	}

	own?.run();
	const files = changedFiles();
	if (files.length) {
		const now = signature(files);
		if (now !== seen) {
			seen = now;
			seenAt = Date.now();
		}
		if (Date.now() - seenAt < opts.settle * 1000) return;
		commit(files);
		seen = "";
		lastFetch = 0;
	}

	if (Date.now() - lastFetch < opts.poll * 1000) return;
	lastFetch = Date.now();
	const fetched = git(["fetch", "--quiet", "origin"]);
	if (!fetched.ok) return warnOnce(`Offline, will keep trying: ${fetched.err}`);
	if (lastWarning.startsWith("Offline")) {
		log("Back online");
		lastWarning = "";
	}
	if (mayPull() && pull()) {
		own?.run();
		push();
	}
}

function safely(action) {
	try {
		action();
	} catch (error) {
		warnOnce(`Problem: ${error.message}`);
	}
}

/** Connects the --folder layout, showing what the first sync would do. */
async function linkOwnFolder(input) {
	const inside = path.relative(root, opts.folder);
	const around = path.relative(opts.folder, root);
	if (!inside || !around || !inside.startsWith("..") || !around.startsWith("..")) {
		if (!path.isAbsolute(inside)) die("--folder must be a separate folder, not this one or one inside it.");
	}
	if (!fs.existsSync(path.join(opts.folder, "default.project.json"))) die(`There is no default.project.json in ${opts.folder}.`);
	const inGit = (name) => path.resolve(root, must(["rev-parse", "--git-path", name]).trim());
	const link = linkFolder({
		root,
		folder: opts.folder,
		stateFile: inGit("team-sync-folder.json"),
		keptFolder: path.join(path.dirname(opts.folder), `${path.basename(opts.folder)} - replaced by Team Sync`),
		log,
		warn: warnOnce,
		store: (text) => must(["hash-object", "-w", "--stdin"], { input: text }).trim(),
		load: (blob) => must(["cat-file", "blob", blob]),
		merge(mine, base, theirs) {
			const files = [mine, base, theirs].map((text, i) => {
				const file = inGit(`team-sync-merge-${i}`);
				fs.writeFileSync(file, text.replace(/\r\n/g, "\n"));
				return file;
			});
			const result = git(["merge-file", "-p", ...files]);
			for (const file of files) fs.rmSync(file);
			return result.ok ? result.out : null;
		},
	});
	const first = link.firstTime();
	if (first) {
		const list = (title, names) => {
			if (!names.length) return;
			console.log(`\n${title}: ${names.length}`);
			for (const name of names.slice(0, 20)) console.log(`    ${name}`);
			if (names.length > 20) console.log(`    and ${names.length - 20} more`);
		};
		console.log(`\nFirst sync with ${opts.folder}. Nothing has changed yet.`);
		console.log(`Already the same: ${first.same.length}`);
		list("Only in your folder, will upload to everyone", first.toShared);
		list("Only on GitHub, will be added to your folder", first.toOwn);
		list("Different in each", first.both);
		list("Left alone, no place for them in the other project file", first.noPlace);
		list("Left alone, two files make the same script", first.doubles);
		console.log("\nType  github  + Enter to use GitHub's version of the different ones (yours are saved in a separate folder first)");
		console.log("Type  folder  + Enter to use your folder's version for everyone");
		console.log("Anything else stops.");
		const answer = await new Promise((done) => {
			input.once("line", done);
			input.once("close", () => done(""));
		});
		const winner = answer.trim().toLowerCase();
		if (winner !== "github" && winner !== "folder") die("Stopped. Nothing was changed.");
		link.begin(winner);
	}
	own = link;
}

function shutdown(code = 0) {
	safely(() => {
		if (busyWithGit() || git(["symbolic-ref", "--short", "HEAD"]).out.trim() !== branch) return;
		own?.run();
		const files = changedFiles();
		if (files.length) commit(files);
		if (!conflict && mayPull()) push();
		const unsent = hasRef("HEAD") && (!hasRef(remoteRef()) || count(`${remoteRef()}..HEAD`) > 0);
		if (unsent) log("Some of your work is saved here but not uploaded yet. It will upload next time you start Team Sync.");
	});
	rojo?.kill();
	process.exit(code);
}

async function main() {
	const [url, folder] = positional;
	if (url) {
		const name = folder ?? url.replace(/[\\/]+$/, "").split(/[\\/:]/).pop().replace(/\.git$/, "");
		const target = path.resolve(name);
		if (fs.existsSync(target) && fs.readdirSync(target).length) {
			die(`${target} already exists. To sync it, open that folder and run this without the link.`);
		}
		if (!git(["clone", "--", url, target], { interactive: true }).ok) {
			die("Could not download the project. Check the link, and that your git account has access.");
		}
		root = target;
	}

	const top = git(["rev-parse", "--show-toplevel"]);
	if (!top.ok) die(`This folder is not a git project.\n\n${HELP}`);
	root = path.resolve(top.out.trim());
	if (!git(["remote", "get-url", "origin"]).ok) {
		die("This project has no shared repository yet. Make one on GitHub, then run:\n  git remote add origin <git-url>");
	}
	branch = git(["symbolic-ref", "--short", "HEAD"]).out.trim();
	if (!branch) die("No branch is checked out. Run: git switch main");
	if (busyWithGit()) die("A merge or rebase is unfinished in this folder. Finish it first.");
	if (!git(["config", "user.name"]).out.trim() || !git(["config", "user.email"]).out.trim()) {
		die('Tell git who you are first:\n  git config --global user.name "Your name"\n  git config --global user.email "you@example.com"');
	}
	if (!git(["fetch", "origin"], { interactive: true }).ok) {
		die("Could not reach the shared repository. Check your internet and that your git account has access.");
	}
	if (!hasRef("HEAD")) pull();
	if (!fs.existsSync(path.join(root, "default.project.json"))) {
		die(`There is no default.project.json in ${root}, so Rojo has nothing to sync.`);
	}

	const input = readline.createInterface({ input: process.stdin });
	const files = changedFiles();
	const ahead = hasRef("HEAD") ? (hasRef(remoteRef()) ? count(`${remoteRef()}..HEAD`) : count("HEAD")) : 0;
	if ((files.length || ahead) && !opts.yes) {
		console.log(`\nNot shared with the team yet: ${files.length} changed file(s), ${ahead} commit(s).`);
		for (const { file } of files) console.log(`    ${file}`);
		process.stdout.write(`Upload to ${branch} on the shared repository? [y/N] `);
		const answer = await new Promise((done) => {
			input.once("line", done);
			input.once("close", () => done(""));
		});
		if (!/^y(es)?$/i.test(answer.trim())) die("Stopped. Nothing was uploaded.");
	}

	myNames.add(git(["config", "user.name"]).out.trim());
	// Catch up before Rojo starts, so an old copy is never sent to Studio.
	if (files.length) commit(files);
	if (mayPull() && pull()) push();
	if (opts.folder) await linkOwnFolder(input);
	lastFetch = Date.now();

	process.on("SIGINT", () => shutdown());
	process.on("SIGTERM", () => shutdown());
	input.on("line", (line) => {
		const word = line.trim().toLowerCase();
		if (word === "mine" || word === "theirs") safely(() => resolve(word));
		else if (opts.studio && ["yes", "y", "always"].includes(word)) safely(() => approve(word === "always"));
		else if (own && word === "delete") own.allowDeletes();
		else if (word) console.log("Commands: yes, always (new changes); mine, theirs (during a conflict). Ctrl+C stops.");
	});

	if (opts.rojo) {
		rojo = spawn("rojo", ["serve", ...(opts.port ? ["--port", String(opts.port)] : [])], {
			cwd: root,
			stdio: ["ignore", "inherit", "inherit"],
		});
		rojo.on("error", () => {
			log("Rojo could not start. Install it from https://rojo.space/docs, or use --no-rojo.");
			shutdown(1);
		});
		rojo.on("exit", () => {
			log("Rojo stopped, so Team Sync is stopping too.");
			shutdown(1);
		});
	}
	if (opts.studio || opts.rojo) listenForStudio();
	log(`Team Sync is running on ${branch}. Ctrl+C stops.`);
	setInterval(() => safely(tick), 1000);
}

main().catch((error) => die(`Problem: ${error.message}`));
