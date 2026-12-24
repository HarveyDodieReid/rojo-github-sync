// End-to-end test: two developers sharing a throwaway local repository.
// Run: node tools/team-sync/test.mjs
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const tool = path.join(path.dirname(fileURLToPath(import.meta.url)), "team-sync.mjs");
const base = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "team sync ")));
const hub = path.join(base, "hub.git");
const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8", stdio: "pipe" }).trim();
const children = [];

function start(name, args = [], cwd = base) {
	const child = spawn(process.execPath, [tool, ...args, "--no-rojo", "--settle", "1", "--poll", "1"], {
		cwd,
		env: {
			...process.env,
			GIT_AUTHOR_NAME: name,
			GIT_COMMITTER_NAME: name,
			GIT_CONFIG_COUNT: "2",
			GIT_CONFIG_KEY_0: "user.name",
			GIT_CONFIG_VALUE_0: name,
			GIT_CONFIG_KEY_1: "user.email",
			GIT_CONFIG_VALUE_1: `${name}@example.com`,
		},
	});
	child.log = "";
	for (const stream of [child.stdout, child.stderr]) stream.on("data", (d) => (child.log += d));
	children.push(child);
	return child;
}
async function until(what, check) {
	const end = Date.now() + 20_000;
	while (Date.now() < end) {
		try {
			if (check()) return console.log(`ok  ${what}`);
		} catch {}
		await new Promise((r) => setTimeout(r, 100));
	}
	throw new Error(`Timed out: ${what}\n${children.map((c) => c.log).join("\n---\n")}`);
}
const stop = (child) => new Promise((r) => (child.once("exit", r), child.kill("SIGINT")));

try {
	const seed = path.join(base, "seed");
	fs.mkdirSync(path.join(seed, "src"), { recursive: true });
	git(base, "init", "--bare", "-b", "main", hub);
	git(seed, "init", "-b", "main");
	fs.writeFileSync(path.join(seed, "default.project.json"), JSON.stringify({ name: "t", tree: { $className: "DataModel", ReplicatedStorage: { Shared: { $path: "src" } } } }));
	fs.writeFileSync(path.join(seed, "src/A.luau"), Array.from({ length: 20 }, (_, i) => `local v${i} = ${i}\n`).join(""));
	fs.writeFileSync(path.join(seed, "src/B.luau"), "return 1\n");
	git(seed, "add", "-A");
	git(seed, "-c", "user.name=s", "-c", "user.email=s@example.com", "commit", "-m", "seed");
	git(seed, "push", hub, "main");

	let ann = start("Ann", [hub, "ann"]);
	let bob = start("Bob", [hub, "bob"]);
	await until("both download and start", () => [ann, bob].every((c) => c.log.includes("is running")));
	const file = (who, name) => path.join(base, who, "src", name);
	const read = (who, name) => fs.readFileSync(file(who, name), "utf8");
	const edit = (who, name, from, to) => fs.writeFileSync(file(who, name), read(who, name).replace(from, to));

	fs.writeFileSync(file("ann", "New script.luau"), "return 'new'\n");
	fs.writeFileSync(path.join(base, "ann", "private.txt"), "not in the Rojo project");
	await until("a new file reaches the teammate", () => read("bob", "New script.luau").includes("new"));
	assert(!git(hub, "ls-tree", "-r", "--name-only", "main").includes("private.txt"));
	console.log("ok  files outside the Rojo project stay private");

	edit("ann", "A.luau", "v0 = 0", "v0 = 100");
	edit("bob", "A.luau", "v19 = 19", "v19 = 200");
	await until("edits to different parts of one file combine", () =>
		["ann", "bob"].every((w) => read(w, "A.luau").includes("100") && read(w, "A.luau").includes("200")));

	fs.rmSync(file("bob", "New script.luau"));
	await until("a deletion reaches the teammate", () => !fs.existsSync(file("ann", "New script.luau")));

	edit("ann", "B.luau", "1", "'ann'");
	edit("bob", "B.luau", "1", "'bob'");
	await until("the same line edited twice is reported", () => [ann, bob].some((c) => c.log.includes("CONFLICT")));
	let [loser, who, other] = ann.log.includes("CONFLICT") ? [ann, "ann", "bob"] : [bob, "bob", "ann"];
	assert(read(who, "B.luau").includes(who) && !read(who, "B.luau").includes("<<<<"));
	console.log("ok  no conflict markers in the scripts");
	loser.stdin.write("mine\n");
	await until("'mine' settles it for both", () => read(other, "B.luau").includes(who));

	// Delete against edit, settled the other way, with one developer offline.
	await stop(bob);
	fs.rmSync(file("ann", "B.luau"));
	await until("deletion uploaded", () => !git(hub, "ls-tree", "-r", "--name-only", "main").includes("B.luau"));
	fs.writeFileSync(file("bob", "B.luau"), "return 'offline edit'\n");
	bob = start("Bob", [], path.join(base, "bob"));
	await until("asks before sharing earlier changes", () => bob.log.includes("[y/N]"));
	bob.stdin.write("y\n");
	await until("delete against edit is reported", () => bob.log.includes("CONFLICT"));
	bob.stdin.write("theirs\n");
	await until("'theirs' applies the deletion", () => !fs.existsSync(file("bob", "B.luau")));
	const backup = git(path.join(base, "bob"), "branch", "--list", "team-sync-backup/*").split("\n").pop().trim();
	assert(git(path.join(base, "bob"), "show", `${backup}:src/B.luau`).includes("offline edit"));
	console.log("ok  the discarded version is kept on a backup branch");

	fs.renameSync(hub, `${hub}.off`);
	edit("ann", "A.luau", "v5 = 5", "v5 = 500");
	await until("offline work is saved locally", () => ann.log.includes("Offline"));
	fs.renameSync(`${hub}.off`, hub);
	await until("and shared once back online", () => read("bob", "A.luau").includes("500"));

	// --studio: ask first, and let the plugin's Sync button answer.
	await stop(bob);
	bob = start("Bob", ["--studio", "--listen", "34899"], path.join(base, "bob"));
	await until("studio mode starts", () => bob.log.includes("is running"));
	const call = (method, where, headers) => fetch(`http://localhost:34899${where}`, { method, headers });
	const studio = { "x-team-sync": "studio", "x-roblox-user": "BobOnRoblox" };
	assert.equal((await call("POST", "/sync", {})).status, 403);
	assert.equal((await (await call("GET", "/status", studio)).json()).git, "Bob");
	const arrived = async (sha) => (await (await call("GET", `/status?has=${sha}`, studio)).json()).has;
	assert.equal(await arrived("0".repeat(40)), false);
	assert.equal(await arrived("--help"), false);
	console.log("ok  only the plugin can use the link");
	edit("ann", "A.luau", "v9 = 9", "v9 = 900");
	await until("shows who changed what", () => /Ann changed 1:\s+changed\s+src\/A\.luau/.test(bob.log));
	edit("bob", "A.luau", "v12 = 12", "v12 = 1200");
	await new Promise((r) => setTimeout(r, 3500));
	assert(!read("bob", "A.luau").includes("900") && !git(hub, "show", "main:src/A.luau").includes("1200"));
	console.log("ok  nothing comes in or goes out before the yes");
	await call("POST", "/sync", studio);
	await until("Sync brings it in and then sends mine", () => read("bob", "A.luau").includes("900") && read("ann", "A.luau").includes("1200"));
	const mate = path.join(base, "mate");
	git(base, "clone", "-q", hub, mate);
	fs.appendFileSync(path.join(mate, "src/A.luau"), "-- from my own Studio\n");
	git(mate, "-c", "user.name=x", "-c", "user.email=x@example.com", "commit", "-qam", "Studio: A.luau\n\nRoblox-User: BobOnRoblox");
	git(mate, "push", "-q");
	await until("my own Studio edits do not ask", () => read("bob", "A.luau").includes("own Studio"));
	await until("(and reach the other developer)", () => read("ann", "A.luau").includes("own Studio"));

	// Joining a teammate who is connected to Rojo: only with their newest work here.
	const ready = async () => (await (await call("GET", "/status?fresh=1", studio)).json()).ready;
	assert.equal(await ready(), true);
	edit("ann", "A.luau", "v15 = 15", "v15 = 1500");
	await until("a teammate's edit is uploaded", () => git(hub, "show", "main:src/A.luau").includes("1500"));
	assert.equal(await ready(), false);
	await call("POST", "/sync", studio);
	await until("and arrives after a yes", () => read("bob", "A.luau").includes("1500"));
	assert.equal(await ready(), true);
	assert.equal((await (await call("GET", "/status", studio)).json()).ready, false);
	console.log("ok  the plugin hears whether this folder is up to date");

	edit("ann", "A.luau", "v7 = 7", "v7 = 700");
	await stop(ann);
	if (process.platform === "win32") {
		// Windows cannot send Ctrl+C to another process, so stop() ended it abruptly,
		// like closing the window. The edit must then go up at the next start.
		ann = start("Ann", ["--yes"], path.join(base, "ann"));
		await until("an edit from just before a sudden stop uploads next time", () => git(hub, "show", "main:src/A.luau").includes("700"));
	} else {
		assert(git(hub, "show", "main:src/A.luau").includes("700"));
		console.log("ok  stopping uploads the last edit");
	}
	bob.stdin.write("yes\n");
	await until("everyone ends up the same", () => read("bob", "A.luau") === read("ann", "A.luau"));
	console.log("\nAll passed");
} finally {
	for (const child of children) child.kill("SIGKILL");
	try {
		fs.rmSync(base, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
	} catch (error) {
		// Windows can hold a stopped program's folder for a while. The results still stand.
		console.log(`Could not delete ${base}: ${error.code}`);
	}
}
