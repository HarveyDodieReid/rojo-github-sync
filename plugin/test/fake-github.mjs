// A stand-in for api.github.com with just the calls the plugin makes, backed by
// real git repositories, so ids, trees and fast-forward rules are git's own.
//   node fake-github.mjs <folder> [port]
// POST /_git/<owner>/<repo> with {"path": "content" | null} commits as a teammate.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";

const base = path.resolve(process.argv[2]);
const port = Number(process.argv[3] ?? 8931);
const who = { GIT_AUTHOR_NAME: "Dev", GIT_AUTHOR_EMAIL: "dev@example.com", GIT_COMMITTER_NAME: "Dev", GIT_COMMITTER_EMAIL: "dev@example.com" };
let requests = 0;

const server = http.createServer(async (req, res) => {
	const chunks = [];
	for await (const chunk of req) chunks.push(chunk);
	const body = Buffer.concat(chunks).toString();
	const url = new URL(req.url, "http://localhost");
	const send = (status, data) => {
		res.writeHead(status, { "content-type": typeof data === "string" ? "application/octet-stream" : "application/json" });
		res.end(typeof data === "string" ? data : JSON.stringify(data));
	};
	if (url.pathname === "/_requests") return send(200, { requests });
	const [, kind, owner, repo, rest = ""] = url.pathname.match(/^\/(repos|_git)\/([\w.-]+)\/([\w.-]+)(\/.*)?$/) ?? [];
	const dir = path.join(base, owner ?? "", `${repo}.git`);
	const git = (args, input, env = {}) =>
		execFileSync("git", args, { cwd: dir, input, encoding: "utf8", maxBuffer: 1 << 28, stdio: "pipe", env: { ...process.env, ...who, ...env } });
	const makeTree = (from, entries) => {
		const index = path.join(dir, `index-${process.hrtime.bigint()}`);
		const env = { GIT_INDEX_FILE: index };
		git(["read-tree", ...(from ? [from] : ["--empty"])], undefined, env);
		const lines = entries.map((e) => {
			const sha = e.content === undefined ? e.sha : git(["hash-object", "-w", "--stdin"], e.content).trim();
			return sha === null ? `0 ${"0".repeat(40)}\t${e.path}\n` : `100644 ${sha}\t${e.path}\n`;
		});
		git(["update-index", "--index-info"], lines.join(""), env);
		const tree = git(["write-tree"], undefined, env).trim();
		fs.rmSync(index, { force: true });
		return tree;
	};
	const tip = (branch) => {
		try {
			return git(["rev-parse", "--verify", "--quiet", `refs/heads/${branch}`]).trim();
		} catch {
			return null;
		}
	};
	try {
		if (!kind || !fs.existsSync(dir)) return send(404, { message: "Not Found" });
		if (kind === "_git") {
			const entries = Object.entries(JSON.parse(body)).map(([p, c]) => (c === null ? { path: p, sha: null } : { path: p, content: c }));
			const parent = tip("main");
			const tree = makeTree(parent, entries);
			const commit = git(["commit-tree", tree, ...(parent ? ["-p", parent] : []), "-m", `teammate\n\nRoblox-User: ${req.headers["x-user"] ?? "Teammate"}`]).trim();
			git(["update-ref", "refs/heads/main", commit]);
			return send(200, { sha: commit });
		}
		requests++;
		if (req.headers.authorization !== "Bearer good-token") return send(401, { message: "Bad credentials" });
		if (body.length > 1024 * 1024) return send(413, { message: "Too large" });
		const route = `${req.method} ${rest}`;
		let m;
		if (route === "GET ") return send(200, { default_branch: "main", permissions: { push: true } });
		if ((m = route.match(/^GET \/git\/ref\/heads\/(.+)$/))) {
			const sha = tip(m[1]);
			if (sha) return send(200, { object: { sha } });
			return git(["for-each-ref"]) ? send(404, { message: "Not Found" }) : send(409, { message: "Git Repository is empty." });
		}
		if ((m = route.match(/^GET \/git\/commits\/(\w+)$/))) return send(200, { tree: { sha: git(["rev-parse", `${m[1]}^{tree}`]).trim() } });
		if ((m = route.match(/^GET \/compare\/(\w+)\.\.\.(\w+)$/))) {
			const shas = git(["rev-list", "--reverse", `${m[1]}..${m[2]}`]).split("\n").filter(Boolean);
			const commits = shas.map((sha) => ({
				sha,
				parents: git(["log", "-1", "--format=%P", sha]).trim().split(" "),
				commit: { message: git(["log", "-1", "--format=%B", sha]), author: { name: git(["log", "-1", "--format=%an", sha]).trim() } },
			}));
			return send(200, { commits });
		}
		if ((m = route.match(/^GET \/commits\/(\w+)$/))) {
			const files = git(["diff-tree", "--root", "--no-commit-id", "-r", "--name-only", "-z", m[1]]).split("\0").filter(Boolean);
			return send(200, { files: files.map((filename) => ({ filename })) });
		}
		if ((m = route.match(/^GET \/git\/trees\/(\w+)$/))) {
			const tree = git(["ls-tree", "-r", "-t", "-z", m[1]]).split("\0").filter(Boolean).map((line) => {
				const [meta, file] = line.split("\t");
				const [mode, type, sha] = meta.split(" ");
				return { path: file, mode, type, sha };
			});
			return send(200, { sha: m[1], tree, truncated: false });
		}
		if ((m = route.match(/^GET \/git\/blobs\/(\w+)$/))) return send(200, git(["cat-file", "blob", m[1]]));
		if ((m = route.match(/^PUT \/contents\/(.+)$/))) {
			const data = JSON.parse(body);
			const tree = makeTree(tip(data.branch), [{ path: m[1], content: Buffer.from(data.content, "base64").toString() }]);
			git(["update-ref", `refs/heads/${data.branch}`, git(["commit-tree", tree, "-m", data.message]).trim()]);
			return send(201, {});
		}
		if (route === "POST /git/trees") {
			const data = JSON.parse(body);
			return send(201, { sha: makeTree(data.base_tree, data.tree) });
		}
		if (route === "POST /git/commits") {
			const data = JSON.parse(body);
			return send(201, { sha: git(["commit-tree", data.tree, ...data.parents.flatMap((p) => ["-p", p]), "-m", data.message]).trim() });
		}
		if (route === "POST /git/refs") {
			const { ref, sha } = JSON.parse(body);
			git(["update-ref", ref, sha, "0".repeat(40)]);
			return send(201, { ref });
		}
		if ((m = route.match(/^PATCH \/git\/refs\/heads\/(.+)$/))) {
			const { sha } = JSON.parse(body);
			if (git(["merge-base", tip(m[1]), sha]).trim() !== tip(m[1])) return send(422, { message: "Update is not a fast forward" });
			git(["update-ref", `refs/heads/${m[1]}`, sha]);
			return send(200, { object: { sha } });
		}
		send(404, { message: `No route ${route}` });
	} catch (error) {
		send(500, { message: String(error.stderr || error) });
	}
});
server.listen(port, "127.0.0.1", () => console.log(`fake GitHub on ${port}`));
