// End-to-end test of --folder: a developer whose project uses other paths.
// Run: node tools/team-sync/test-folder.mjs
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const tool = path.join(path.dirname(fileURLToPath(import.meta.url)), "team-sync.mjs");
const base = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "team sync folder ")));
const hub = path.join(base, "hub.git");
const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8", stdio: "pipe" }).trim();
const put = (root, files) => {
	for (const [name, text] of Object.entries(files)) {
		fs.mkdirSync(path.dirname(path.join(root, name)), { recursive: true });
		fs.writeFileSync(path.join(root, name), typeof text === "string" ? text : JSON.stringify(text));
	}
};
const get = (root, name) => (fs.existsSync(path.join(root, name)) ? fs.readFileSync(path.join(root, name), "utf8") : null);
const env = (name) => ({
	...process.env,
	GIT_AUTHOR_NAME: name,
	GIT_COMMITTER_NAME: name,
	GIT_CONFIG_COUNT: "2",
	GIT_CONFIG_KEY_0: "user.name",
	GIT_CONFIG_VALUE_0: name,
	GIT_CONFIG_KEY_1: "user.email",
	GIT_CONFIG_VALUE_1: `${name}@example.com`,
});
let child;
function start(...more) {
	child = spawn(process.execPath, [tool, "--no-rojo", "--settle", "1", "--poll", "1", "--folder", own, ...more], { cwd: clone, env: env("Fred") });
	child.log = "";
	for (const stream of [child.stdout, child.stderr]) stream.on("data", (d) => (child.log += d));
}
async function until(what, check) {
	const end = Date.now() + 15_000;
	while (Date.now() < end) {
		if (check()) return console.log(`ok  ${what}`);
		await new Promise((r) => setTimeout(r, 100));
	}
	throw new Error(`Timed out: ${what}\n${child?.log}`);
}
const ended = () => new Promise((r) => child.once("exit", r));
const mate = path.join(base, "mate");
const clone = path.join(base, "clone");
const own = path.join(base, "Freds game");
/** A teammate's change to the shared repository. */
function teammate(files) {
	git(mate, "pull", "-q", "--rebase", "origin", "main");
	for (const [name, text] of Object.entries(files)) {
		if (text === null) fs.rmSync(path.join(mate, name), { recursive: true });
		else put(mate, { [name]: text });
	}
	git(mate, "add", "-A");
	execFileSync("git", ["commit", "-qm", "mate"], { cwd: mate, env: env("Mate") });
	git(mate, "push", "-q", "origin", "HEAD:main");
}
const shared = (name) => {
	try {
		return execFileSync("git", ["show", `main:${name}`], { cwd: hub, encoding: "utf8", stdio: "pipe" });
	} catch {
		return null;
	}
};

try {
	const lines = Array.from({ length: 20 }, (_, i) => `local v${i} = ${i}\n`).join("");
	git(base, "init", "-q", "--bare", "-b", "main", hub);
	git(base, "init", "-q", "-b", "main", mate);
	git(mate, "remote", "add", "origin", hub);
	put(mate, {
		"default.project.json": { name: "t", tree: { $className: "DataModel", ServerScriptService: { Server: { $path: "src/ServerScriptService/Server" } }, ReplicatedStorage: { Shared: { $path: "src/ReplicatedStorage/Shared" }, Extra: { $path: "src/Extra" } } } },
		"src/ServerScriptService/Server/Main.server.luau": "print('github')\n",
		"src/ServerScriptService/Server/Doors.luau": lines,
		"src/ReplicatedStorage/Shared/init.luau": "return {}\n",
		"src/ReplicatedStorage/Shared/Net.luau": "return 'net'\n",
		"src/Extra/Only.luau": "return 1\n",
	});
	git(mate, "add", "-A");
	execFileSync("git", ["commit", "-qm", "seed"], { cwd: mate, env: env("Mate") });
	git(mate, "push", "-q", "origin", "main");
	git(base, "clone", "-q", hub, clone);

	// Same game, other folder names, .lua endings and Windows line endings.
	put(own, {
		"default.project.json": { name: "freds", tree: { $className: "DataModel", ServerScriptService: { Server: { $path: "server" } }, ReplicatedStorage: { Shared: { $path: "common/shared" } } } },
		"server/Main.server.lua": "print('fred')\n",
		"server/Doors.lua": lines.replace(/\n/g, "\r\n"),
		"server/FredsOwn.lua": "return 'fred'\n",
		"common/shared/init.lua": "return {}\n",
	});

	start();
	await until("lists the first sync and waits", () => child.log.includes("Anything else stops"));
	assert.match(child.log, /Already the same: 2/);
	assert.match(child.log, /will upload to everyone: 1\n\s+ServerScriptService\/Server\/FredsOwn/);
	assert.match(child.log, /added to your folder: 1\n\s+ReplicatedStorage\/Shared\/Net/);
	assert.match(child.log, /Different in each: 1\n\s+ServerScriptService\/Server\/Main \(server\)/);
	assert.match(child.log, /Left alone, no place[^\n]*: 1\n\s+ReplicatedStorage\/Extra\/Only/);
	child.stdin.write("no\n");
	await ended();
	assert.equal(get(own, "server/Main.server.lua"), "print('fred')\n");
	assert.equal(git(clone, "status", "--porcelain"), "");
	console.log("ok  stopping there changes nothing");

	start();
	await until("asks again", () => child.log.includes("Anything else stops"));
	child.stdin.write("github\n");
	await until("GitHub's version lands on his own path", () => get(own, "server/Main.server.lua") === "print('github')\n");
	const kept = path.join(base, "Freds game - replaced by Team Sync");
	assert.equal(get(path.join(kept, fs.readdirSync(kept)[0]), "server/Main.server.lua"), "print('fred')\n");
	console.log("ok  his replaced version is kept");
	await until("GitHub's extra script is added to his folder", () => get(own, "common/shared/Net.lua") === "return 'net'\n");
	await until("his extra script uploads to the shared path", () => shared("src/ServerScriptService/Server/FredsOwn.luau") === "return 'fred'\n");
	assert.ok(shared("src/Extra/Only.luau"), "a script his project has no place for stays on GitHub");

	put(own, { "server/Main.server.lua": "print('edited by fred')\n" });
	await until("his edit reaches GitHub", () => shared("src/ServerScriptService/Server/Main.server.luau") === "print('edited by fred')\n");
	teammate({ "src/ReplicatedStorage/Shared/Net.luau": "return 'net 2'\n", "src/ServerScriptService/Server/Main/Child.luau": "return 'child'\n" });
	await until("a teammate's edit reaches his path", () => get(own, "common/shared/Net.lua") === "return 'net 2'\n");
	await until("a script that gains a child becomes a folder", () => get(own, "server/Main/Child.lua") === "return 'child'\n" && get(own, "server/Main/init.server.lua") === "print('edited by fred')\n" && get(own, "server/Main.server.lua") === null);

	teammate({ "src/ServerScriptService/Server/Doors.luau": lines.replace("v1 = 1\n", "v1 = 'mate'\n") });
	put(own, { "server/Doors.lua": lines.replace("v18 = 18\n", "v18 = 'fred'\n").replace(/\n/g, "\r\n") });
	await until("edits to separate parts of one script combine for both", () => {
		const both = (text) => text?.includes("v1 = 'mate'") && text.includes("v18 = 'fred'");
		return both(shared("src/ServerScriptService/Server/Doors.luau")) && both(get(own, "server/Doors.lua"));
	});
	assert.ok(get(own, "server/Doors.lua").includes("\r\n") && !shared("src/ServerScriptService/Server/Doors.luau").includes("\r"));
	console.log("ok  each side keeps its own line endings");

	fs.rmSync(path.join(own, "server/FredsOwn.lua"));
	await until("his deletion reaches GitHub", () => shared("src/ServerScriptService/Server/FredsOwn.luau") === null);
	teammate({ "src/ServerScriptService/Server/Main/Child.luau": null });
	await until("a teammate's deletion reaches him", () => get(own, "server/Main/Child.lua") === null);

	child.kill("SIGINT");
	await ended();
	put(own, { "server/Main/init.server.lua": "print('while stopped')\n" });
	teammate({ "src/ReplicatedStorage/Shared/Net.luau": "return 'net 3'\n" });
	start();
	await until("starting again carries on, both ways", () => shared("src/ServerScriptService/Server/Main/init.server.luau") === "print('while stopped')\n" || shared("src/ServerScriptService/Server/Main.server.luau") === "print('while stopped')\n");
	await until("(and his folder is level)", () => get(own, "common/shared/Net.lua") === "return 'net 3'\n");

	const many = Object.fromEntries(Array.from({ length: 7 }, (_, i) => [`src/ReplicatedStorage/Shared/Many${i}.luau`, `return ${i}\n`]));
	teammate(many);
	await until("many files arrive", () => get(own, "common/shared/Many6.lua") !== null);
	fs.renameSync(path.join(own, "common"), path.join(own, "moved"));
	await until("a moved folder does not wipe GitHub", () => child.log.includes("Type  delete"));
	assert.ok(shared("src/ReplicatedStorage/Shared/Many0.luau"));
	fs.renameSync(path.join(own, "moved"), path.join(own, "common"));
	put(own, { "common/shared/Many0.lua": "return 'back'\n" });
	await until("and it carries on when the folder is back", () => shared("src/ReplicatedStorage/Shared/Many0.luau") === "return 'back'\n");

	console.log("\nAll passed");
} finally {
	child?.kill("SIGKILL");
	try {
		fs.rmSync(base, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
	} catch (error) {
		// Windows can hold a stopped program's folder for a while. The results still stand.
		console.log(`Could not delete ${base}: ${error.code}`);
	}
}
