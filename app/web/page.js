// Runs Claude Code, as Anthropic publishes it, in Linux in this page. Claude.swift controls it.
const cfg = JSON.parse(decodeURIComponent(location.hash.slice(1)) || "{}");
const base = location.href.replace(/[^/]*(#.*)?$/, ""), $ = (id) => document.getElementById(id);
const tell = (k, more = {}) => globalThis.webkit?.messageHandlers?.claude?.postMessage({ k, ...more });
const fail = (where, e) => tell("problem", { where, text: String(e?.message ?? e).slice(0, 300) });
addEventListener("unhandledrejection", (e) => fail("page", e.reason));

// iOS slows a hidden page down a lot, unless it records. The sound isn't used.
let mic, asking;
async function record() {
  if (mic?.readyState === "live") return true;
  return (asking ??= (async () => {
    try {
      const s = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
      mic = s.getAudioTracks()[0];
      mic.onended = () => { mic = undefined; tell("mic", { on: false }); };
      mic.onmute = () => tell("mic", { on: false });
      mic.onunmute = () => tell("mic", { on: true });
      return true;
    } catch (e) { fail("microphone", e); return false; } finally { asking = undefined; }
  })());
}
const quiet = () => { mic?.stop(); mic = undefined; };

let vm;
const sh = async (cmd, user) => { const r = await vm.exec("sh", ["-c", cmd], { timeout: 60000, ...(user && { user }) }); return { ok: r.exitCode === 0, text: (r.stdout + r.stderr).trim() }; };
const log = (text) => tell("log", { text });

// Linux keeps changes in memory for some seconds. When iOS ends the app before they are saved, they are lost.
let saved = Promise.resolve();
const save = () => (saved = saved.then(() => vm.sync()).then(() => true, (e) => { log(`couldn't save: ${e?.message ?? e}`); return false; }));
// Claude Code replaces its login now and then, and the old one stops working. So a new one is saved at once.
// Only the file's name is looked at, never what is in it.
async function watch() {
  const p = await vm.spawn("sh", ["-c", "mkdir -p -m 700 ~/.claude && exec inotifyd - ~/.claude:wyd"], { pty: false });
  (async () => {
    const d = new TextDecoder(); let buf = "";
    for (const r = p.stdout.getReader(); ;) {
      const x = await r.read(); if (x.done) break;
      const all = (buf + d.decode(x.value, { stream: true })).split("\n"); buf = all.pop();
      const what = all.map((l) => l.split("\t")).filter((l) => l[2] === ".credentials.json").map((l) => l[0]);
      if (what.length && await save()) log(what.at(-1) === "d" ? "the login was removed" : "the login changed and is saved");
    }
    log("no longer watching the login");
  })().catch((e) => log(`no longer watching the login: ${e?.message ?? e}`));
}
async function state() {
  if (!(await sh("command -v /usr/bin/claude")).ok) return tell("state", { is: "missing" });
  const s = await sh("/usr/bin/claude auth status");
  // Only whether it is signed in, and whether to a plan or to the Console. The account stays in there.
  tell("state", { is: s.ok ? "ready" : "signed out", console: s.ok && !/"authMethod":\s*"claude\.ai"/.test(s.text) });
  if (!s.ok) log((await sh("test -s ~/.claude/.credentials.json")).ok ? "signed out, with a login file" : "signed out, without a login file");
  if (s.ok) warm();
  return s.ok;
}

// Anthropic's signed package for Alpine: https://code.claude.com/docs/en/setup
const install = `set -e
key=/etc/apk/keys/claude-code.rsa.pub
wget -q -O /tmp/key https://downloads.claude.ai/keys/claude-code.rsa.pub
echo "395759c1f7449ef4cdef305a42e820f3c766d6090d142634ebdb049f113168b6  /tmp/key" | sha256sum -c - >/dev/null
mv /tmp/key $key
repo=https://downloads.claude.ai/claude-code/apk/stable
grep -qxF $repo /etc/apk/repositories || echo $repo >> /etc/apk/repositories
apk add --no-cache --no-progress bash claude-code`;

// Changed in hotwheelz3000/airswipe-app: shows during a task that iOS lets this page run.
let busy = false;
setInterval(() => { if (busy) tell("beat"); }, 1000);

let proc, ready; // the next task's Claude Code, already started
const clean = { DISABLE_AUTOUPDATER: "1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1", ...cfg.env };
function warm() { return (ready ??= begin().catch((e) => { ready = undefined; fail("start", e); })); }
async function begin() {
  const mcp = JSON.stringify({ mcpServers: { phone: { type: "http", url: "http://phone.airswipe/mcp", headers: { Authorization: `Bearer ${cfg.token}` } } } });
  const p = await vm.spawn("/usr/bin/claude", ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
    "--model", cfg.model, "--effort", cfg.effort, "--max-turns", "40", "--no-session-persistence",
    "--tools", "", "--allowedTools", "mcp__phone__act", "--strict-mcp-config", "--mcp-config", mcp,
    "--setting-sources", "", "--disable-slash-commands", "--system-prompt", cfg.instructions], { pty: false, cwd: "/tmp", env: clean });
  const me = { p, w: p.stdin.getWriter(), used: false };
  const lines = async (stream, f) => { let buf = ""; const d = new TextDecoder(); for (const r = stream.getReader(); ;) { const x = await r.read(); if (x.done) return; buf += d.decode(x.value, { stream: true }); for (let i; (i = buf.indexOf("\n")) >= 0; buf = buf.slice(i + 1)) f(buf.slice(0, i)); } };
  let err = "";
  lines(p.stderr, (l) => { err = (err + "\n" + l).slice(-300); });
  lines(p.stdout, (l) => {
    let m; try { m = JSON.parse(l); } catch { return; }
    if (proc !== me) return;
    if (m.type === "result") tell("result", { ok: !m.is_error, text: m.result ?? m.errors?.join("; ") ?? m.subtype ?? "", turns: m.num_turns ?? 0 });
    // The login may have ended during the task.
    if (m.type === "result") { save(); if (m.is_error) state(); }
  }).then(async () => { const e = await p.ended; if (proc === me) { proc = undefined; tell("ended", { text: err.trim() || JSON.stringify(e) }); } else if (!me.used) ready = undefined; });
  return me;
}
const send = (me, content) => me.w.write(JSON.stringify({ type: "user", message: { role: "user", content } }) + "\n");
const end = () => { const me = proc; proc = undefined; me?.p.kill("SIGKILL"); };

let login, page, way = "--claudeai";
$("open").onclick = () => (page ? tell("browse", { url: page }) : airswipe.login(way));
globalThis.airswipe = {
  record, quiet, save,
  async install() { const r = await sh(install, "root").catch((e) => ({ ok: false, text: e.message })); if (r.ok) await save(); else fail("install", r.text.slice(-300)); await state(); },
  async login(how) {
    way = how; page = undefined;
    login?.kill("SIGKILL"); $("out").textContent = ""; let shown;
    const p = login = await vm.spawn("/usr/bin/claude", ["auth", "login", how], { cols: 400, rows: 40, env: { ...clean, BROWSER: "/bin/false" } });
    const d = new TextDecoder(); let all = "";
    for (const r = p.output.getReader(); ;) {
      const x = await r.read(); if (x.done) break;
      all += d.decode(x.value, { stream: true });
      const text = all.replace(/\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-z]/g, "").replace(/\r/g, "");
      // Only what went wrong. The rest is for a terminal.
      $("out").textContent = text.split("\n").filter((l) => /error|invalid|fail|expired/i.test(l) && !l.includes("https://")).at(-1)?.trim() ?? "";
      const url = text.match(/https:\/\/(claude\.ai|claude\.com|platform\.claude\.com|console\.anthropic\.com)\/\S+(?=\s)/)?.[0]; // whole, once a space follows
      if (url && url !== shown) { shown = url; page = url; tell("browse", { url }); }
    }
    if (login === p) {
      login = page = undefined;
      await save();
      if (!(await state())) $("out").textContent ||= "The sign-in ended. Open Claude’s page to try again.";
    }
  },
  async logout() { end(); (await ready)?.p.kill("SIGKILL"); ready = undefined; await sh("/usr/bin/claude auth logout"); await save(); await state(); },
  async configure(model, effort, instructions) {
    if (cfg.model === model && cfg.effort === effort && cfg.instructions === instructions) return;
    Object.assign(cfg, { model, effort, instructions });
    const old = ready; if (!old) return;
    ready = undefined;
    const me = await old; if (me) { me.used = true; me.p.kill("SIGKILL"); }
    warm();
  },
  async start(content) { busy = true; end(); const me = await warm(); if (!me) return tell("ended", { text: "Claude Code didn't start" }); ready = undefined; me.used = true; proc = me; await send(me, content); },
  say(content) { if (proc) send(proc, content); else tell("ended", { text: "it had already ended" }); },
  end() { busy = false; end(); warm(); },
};
$("form").onsubmit = (e) => { e.preventDefault(); const code = $("in").value.trim(); if (code) login?.write(code + "\r"); $("in").value = ""; };

try {
  const { createKernel, checkSupport } = await import(base + "runtime/web.mjs");
  const s = await checkSupport();
  if (!s.ok) { tell("state", { is: "unsupported" }); throw new Error(s.problems.join(" ")); }
  vm = await createKernel({
    worker: true, memoryMiB: 512, distro: base + "runtime/alpine.erofs",
    net: { kind: "net", backend: { kind: "wisp", servers: `${base.replace("http", "ws")}wisp/` } },
    disks: [cfg.disk ?? { kind: "data", template: "bundled", backend: "opfs" }], log: () => {},
  });
  vm.exited?.then((e) => tell("dead", { text: String(e?.reason ?? "") }));
  await watch().catch((e) => log(`can't watch the login: ${e?.message ?? e}`));
  await state();
} catch (e) { fail("Linux", e); }
