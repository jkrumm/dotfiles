// usage: bun slice.ts <repo path> <out.json> [target lines] [path prefix ...]
const [,, repo, out, targetArg, ...only] = Bun.argv;
const target = Number(targetArg) || 3500;
const git = (...a: string[]) => Bun.spawnSync(["git", "-C", repo, ...a]).stdout.toString();
const sha = git("rev-parse", "--short", "HEAD").trim();
const code = /\.(ts|tsx|js|mjs|cjs|jsx|py|swift|sh|zsh|rs|astro|css|go|sql)$|(^|\/)(Makefile|Dockerfile[^/]*)$|\.mk$|^\.github\/.*\.ya?ml$/;
const skip = /(^|\/)(node_modules|vendor|vendored|third_party|dist|build|fixtures|__snapshots__|generated|evidence|archive|\.yarn)\/|\.(gen|generated|min)\.|\.d\.ts$|routeTree\.gen/;
type F = { file: string; lines: number };
const files: F[] = [], dropped: { file: string; why: string }[] = [];
for (const file of git("ls-files").split("\n").filter((f) => f && code.test(f))) {
  if (only.length && !only.some((p) => file.startsWith(p))) continue;
  if (skip.test(file)) { dropped.push({ file, why: "path" }); continue; }
  const h = Bun.file(repo + "/" + file);
  if (!(await h.exists())) continue;
  const text = await h.text();
  const lines = text.split("\n").length;
  if (/@generated|DO NOT EDIT|auto-generated/i.test(text.slice(0, 600))) { dropped.push({ file, why: "header" }); continue; }
  if (text.length / lines > 300) { dropped.push({ file, why: "long lines" }); continue; }
  files.push({ file, lines });
}
files.sort((a, b) => (a.file < b.file ? -1 : 1));
const slices: { id: string; lines: number; files: string[] }[] = [];
let cur: F[] = [], n = 0;
const flush = () => { if (cur.length) slices.push({ id: "s" + String(slices.length + 1).padStart(3, "0"), lines: n, files: cur.map((f) => f.file) }); cur = []; n = 0; };
const top = (f: string) => f.split("/").slice(0, 3).join("/");
for (const f of files) {
  if (cur.length && (n + f.lines > target * 1.25 || (n > target * 0.6 && top(f.file) !== top(cur[0].file)) || cur.length >= 45)) flush();
  cur.push(f); n += f.lines;
}
flush();
await Bun.write(out, JSON.stringify({ repo, sha, slices, dropped }, null, 1));
console.log(JSON.stringify({ sha, slices: slices.length, files: files.length, lines: files.reduce((a, f) => a + f.lines, 0), dropped: dropped.length }));
