// PhotoCatalog page. Talks to the app through window.webkit.messageHandlers.api (see API.swift).
const BRIDGE = window.webkit?.messageHandlers?.api;
async function api(method, path, body) {
  if (!BRIDGE) throw new Error("Open this page in the PhotoCatalog app.");
  return JSON.parse(await BRIDGE.postMessage({ method, path, body: body ? JSON.stringify(body) : null }));
}
const get = p => api("GET", "/api/" + p), post = (p, b) => api("POST", "/api/" + p, b || {});

const esc = s => String(s ?? "").replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
const num = n => (n ?? 0).toLocaleString("en-US");
const bytes = n => !n ? "0 B" : n < 1024 ? n + " B" : n < 1048576 ? (n / 1024).toFixed(0) + " KB" : n < 1073741824 ? (n / 1048576).toFixed(1) + " MB" : (n / 1073741824).toFixed(2) + " GB";
const when = s => s ? new Date(s).toLocaleString("en-GB", { day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" }) : "never";
const $ = id => document.getElementById(id);

const SIGNALS = ["phash", "fuzzy", "dims", "date", "type", "size", "name", "blank"];
const SIG = { phash: "pHash", fuzzy: "Fuzzy", dims: "Dims", date: "Date", type: "Type", size: "Size", name: "Name", blank: "Blank" };
const SIG_HELP = { phash: "the same picture (perceptual hash)", fuzzy: "nearly the same picture (light edits, other compression)",
  dims: "same width and height (either way round)", date: "same capture date and time, to the second", type: "same file type", size: "same file size",
  name: "same file name and capture minute", blank: "nearly uniform pictures (black frames, blank scans)" };
const KIND = { folder: "Folder", lightroom: "Lightroom catalog", library: "Photos library", photos: "System Photos library" };

// A dialog over the page: resolves with { value: the button's value (null: cancelled), input: the text typed }.
function dialog({ title, html, input, select, buttons }) {
  return new Promise(done => {
    const box = document.createElement("div");
    box.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.45);display:flex;align-items:center;justify-content:center;z-index:50";
    box.innerHTML = `<div class="card" style="max-width:560px;width:90%;box-shadow:0 10px 40px rgba(0,0,0,.35)"><h2 style="margin:0 0 8px">${esc(title)}</h2>
      <div>${html}</div>${input ? `<div style="margin-top:10px"><label class="sub">${esc(input.label)}</label><input id="dlgin" style="width:100%;margin-top:4px" value="${esc(input.value || "")}"></div>` : ""}
      ${select ? `<div style="margin-top:10px"><label class="sub">${esc(select.label)}</label><select id="dlgsel" style="width:100%;margin-top:4px">${select.options.map(o => `<option value="${esc(o.value)}">${esc(o.label)}</option>`).join("")}</select></div>` : ""}
      <div style="display:flex;justify-content:flex-end;gap:8px;margin-top:14px">${buttons.map((b, i) => `<button data-i="${i}" class="${b.primary ? "primary" : ""}">${esc(b.label)}</button>`).join("")}</div></div>`;
    const close = v => { const t = box.querySelector("#dlgin")?.value?.trim() ?? "", sel = box.querySelector("#dlgsel")?.value ?? ""; box.remove(); done({ value: v, input: t, select: sel }); };
    box.querySelectorAll("button").forEach(b => b.onclick = () => close(buttons[+b.dataset.i].value));
    box.onclick = e => { if (e.target === box) close(null); };
    document.body.appendChild(box);
    box.querySelector("#dlgin, button.primary")?.focus();
  });
}

// Before PhotoCatalog changes Lightroom catalogs: back them up (PhotoCatalog can copy them), Lightroom closed.
async function askBackup(names, what) {
  const r = await dialog({ title: "Back up the Lightroom catalog first", html: `<p>PhotoCatalog is about to change ${names.map(n => `<b>${esc(n)}</b>`).join(", ")}: ${what}</p>
      <p>Quit Lightroom Classic first. Back the catalog up before it is changed: PhotoCatalog can copy it next to it, in a <span class="mono">PhotoCatalog Backups</span> folder.</p>`,
    buttons: [{ label: "Cancel", value: null }, { label: "I have a backup: change it", value: "nobackup" }, { label: "Back up and change", value: "backup", primary: true }] });
  return r.value == null ? null : r.value === "backup";
}

// Backup Manager's drives and folders, the folders open in "What to include", and the catalogs and libraries in its lists
let SH = null, TREE = {}, TOPEN = new Set(), SHOW_TREE = false, SHOW_COPIES = false, FOUND = [];
let VID = null, VOPT = { place: "", find: "", settled: false, limit: 100 }, VORDER = null;
let S = null, SOURCES = [], JOB = null, ERR = "", MSG = "", UPDATE = null, POLL = null;
let FIELDS = [];
// review state
let GROUPS = [], ACTIVE = null, DETAIL = null, FILT = new Set(), SHOW_SETTLED = false, SHOW_ACCEPTED = false, ONLY_VIDEO = false, ONLY_HERE = false, ACROSS = false, ONLY_CATS = false, HIDE_DISCARDED = false;
// the flow: rules run in order on the groups that match the filters; kept between launches, saved as presets in the catalog
let FLOW = { name: "", steps: [], replace: true, finish: true }, RESULT = null, PRESETS = [], DRAG = null;
// a sequence: saved flows run in order (MODE switches the column between the two)
let BAND = true, MODE = "flow", SEQ = { name: "", presets: [], replace: true }, SEQRESULT = null, SEQPICK = "";
const FLOWS = () => PRESETS.filter(p => !p.presets), SEQS = () => PRESETS.filter(p => p.presets);
let DRAFT = { action: "prefer_resolution", field: "taken", op: "earliest", value: "", negate: false };
let EDIT = null;   // the rule being changed in the editor (its index), or null: the editor adds a new one
function saveFlow() { post("draft", { ...FLOW, signals: [...FILT], video: ONLY_VIDEO, here: ONLY_HERE, drives: ACROSS, catalogs: ONLY_CATS, mode: MODE, seq: SEQ }).catch(() => {}); }
async function loadFlow() {
  try {
    const d = await get("draft"); if (!d) return;
    FLOW = { name: d.name || "", steps: d.steps || [], replace: d.replace !== false, finish: d.finish !== false };
    FILT = new Set(d.signals || []); ONLY_VIDEO = !!d.video; ONLY_HERE = !!d.here; ACROSS = !!d.drives; ONLY_CATS = !!d.catalogs;
    MODE = d.mode === "seq" ? "seq" : "flow"; if (d.seq) SEQ = { name: d.seq.name || "", presets: d.seq.presets || [], replace: d.seq.replace !== false };
  } catch (e) { }
}

async function load() {
  try {
    [S, SOURCES, JOB] = await Promise.all([get("state"), get("sources"), get("job")]);
    if (route() === "review") [GROUPS, PRESETS] = await Promise.all([get("groups"), get("presets")]);
    if (route() === "clean") PENDING = null;
    if (route() === "sources" || route() === "lightroom") { [SH, FOUND] = await Promise.all([get("shared"), get("found")]); if (SHOW_TREE) await loadTree(); }
    if (route() === "videos") VID = await post("videos", VOPT);
    if (route() === "find") READY = await get("readiness");
    if (route() === "lightroom") { COVER = null; LRV = null; }
    ERR = "";
  } catch (e) { ERR = e.message; }
  render();
  watchJob();
}
window.onDataChanged = () => load();
window.addEventListener("hashchange", () => { ACTIVE = null; DETAIL = null; load(); });

function route() { const r = (location.hash.replace(/^#\/?/, "").split("/")[0]) || "sources"; return r === "catalogs" ? "lightroom" : r === "photos" ? "sources" : r; }
const DUP = ["find", "review", "videos", "clean"];

function watchJob() {
  const running = JOB && !JOB.finished;
  if (running && !POLL) POLL = setInterval(async () => {
    try { JOB = await get("job"); } catch (e) { }
    if (!JOB || JOB.finished) { clearInterval(POLL); POLL = null; load(); } else renderJob();
  }, 700);
}

async function act(fn, ok) {
  try { ERR = ""; const r = await fn(); if (ok) MSG = typeof ok === "function" ? ok(r) : ok; return r; }
  catch (e) { ERR = e.message; render(); }
  finally { await load(); }
}

// ---------- frame ----------

// Duplicates: one job in three steps.
function stepsBar(r) {
  const st = (k, n, t) => `<a href="#/${k}" class="${r === k ? "on" : ""}"><b>${n}</b> ${t}</a>`;
  return `<nav class="steps"><span class="sub">Photos</span>${st("find", 1, "Prepare & find")}<span>›</span>${st("review", 2, "Review")}
    <span class="sub" style="margin-left:18px">Videos</span>${st("videos", "", "Same size")}<span style="margin-left:18px">›</span>${st("clean", "", "Clean & export")}</nav>`;
}

function header() {
  const g = S?.sync || {};
  const syncTxt = !g.repo ? "not a git checkout" : [g.changes ? `${g.changes} unsaved` : "", g.ahead ? `${g.ahead} to push` : "", g.behind ? `${g.behind} to pull` : ""].filter(Boolean).join(" · ") || "up to date";
  const tab = (r, t) => `<a href="#/${r === "sources" ? "" : r}" class="${route() === r || (r === "find" && DUP.includes(route())) ? "on" : ""}">${t}</a>`;
  return `<div class="head"><div class="top">
      <div><h1>PhotoCatalog</h1><div class="sub">This Mac: <b>${esc(S?.machine)}</b> · ${esc(S?.user)} · ${headCounts()}</div></div>
      <div class="sync"><span>${esc(syncTxt)}</span><button onclick="actions.sync()" ${S?.busy ? "disabled" : ""}>⇅ Sync</button>
        <button onclick="actions.discardLocal()" ${S?.busy ? "disabled" : ""} title="Drop this Mac's changes not synced and take GitHub's version">Discard this Mac's changes…</button></div>
    </div>
    ${UPDATE?.newer ? `<div class="job">PhotoCatalog ${esc(UPDATE.latest)} is available (you have ${esc(UPDATE.current)}). <button class="primary" onclick="actions.installUpdate()">Download & Install</button></div>` : ""}
    <nav class="tabs">${tab("sources", "Photos")}${tab("lightroom", "Lightroom")}${tab("find", "Duplicates")}${tab("help", "Help")}</nav>
    ${ERR ? `<div class="msg">${esc(ERR)}</div>` : ""}${MSG ? `<div class="job">${esc(MSG)} <a href="javascript:void(0)" onclick="MSG='';render()">✕</a></div>` : ""}
    <div id="jobbox">${jobBlock()}</div></div>`;
}

function headCounts() {
  const n = k => SOURCES.filter(v => k.includes(v.source.kind)).length, plural = (x, w) => `${num(x)} ${w}${x === 1 ? "" : "s"}`;
  const lr = n(["lightroom"]), lib = n(["library", "photos"]);
  return [`${num(S?.stats?.photos)} photos in ${plural(n(["folder"]), "folder")}${lib ? ` and ${plural(lib, "Photos library").replace("librarys", "libraries")}` : ""}`,
    lr ? plural(lr, "Lightroom catalog") : ""].filter(Boolean).join(" · ");
}

function jobBlock() {
  if (!JOB) return "";
  const pct = JOB.total ? Math.min(100, 100 * JOB.done / JOB.total) : 0;
  if (JOB.finished) {
    if (!JOB.error && !JOB.result) return "";
    return `<div class="job"><b>${esc(JOB.title)}</b>: ${JOB.error ? `<span class="badt">${esc(JOB.error)}</span>` : esc(JOB.result)}
      ${JOB.log.length ? `<details><summary>Details (${JOB.log.length})</summary><pre>${esc(JOB.log.join("\n"))}</pre></details>` : ""}</div>`;
  }
  return `<div class="job"><div class="hd"><b>${esc(JOB.title)}</b><button onclick="actions.stop()">Stop</button></div>
    <div class="prog ${JOB.total ? "" : "ind"}"><i style="width:${pct}%"></i></div>
    <div class="sub">${JOB.total ? `${num(JOB.done)} of ${num(JOB.total)}` : ""} ${esc(JOB.detail)}</div>
    ${JOB.log.length ? `<details><summary>Details</summary><pre>${esc(JOB.log.slice(-40).join("\n"))}</pre></details>` : ""}</div>`;
}
function renderJob() { const b = $("jobbox"); if (b) b.innerHTML = jobBlock(); }

function render() {
  const r = route();
  document.body.classList.toggle("review", r === "review");
  const page = !S ? "" : r === "find" ? findPage() : r === "review" ? reviewPage() : r === "videos" ? videosPage() : r === "clean" ? cleanPage() : r === "lightroom" ? lightroomPage() : r === "help" ? helpPage() : photosPage();
  const body = S && DUP.includes(r) ? stepsBar(r) + page : page;
  $("app").innerHTML = header() + body;
  if (r === "review") afterReview();
  document.querySelectorAll("[data-part='1']").forEach(c => { c.indeterminate = true; });
}

// ---------- sources ----------

// What the Lightroom catalogs say about a folder: known as soon as it is added (from the catalogs' lists), before importing.
function lrNote(v) {
  const cats = Object.entries(v.lightroom || {}), twins = "";      // namesakes: under the folder's name (twinNote)
  if (!cats.length) return LRCOUNT() ? `<div class="sub">in no Lightroom catalog</div>` : "";
  const list = cats.map(([n, c]) => `${esc(n)} ${num(c)}`).join(", ");
  return `<div class="sub" title="Photos the Lightroom catalogs list inside this folder">Lightroom: ${list}</div>`
    + (v.photos ? `<div class="sub">${num(v.in_lightroom)} of ${num(v.photos)} in a catalog</div>` : "") + twins;
}

// A catalog lists files of the same names in a folder of the same name at another place: a copy of them here, or
// the place Lightroom's folder was moved to.
function twinNote(t) {
  const j = x => esc(JSON.stringify(x)), where = t.dir ? `<span class="mono">${esc(t.dir)}</span>: ` : "";
  if (t.copy) return `<div class="sub twin">${where}a copy of ${esc(t.name)}'s <span class="mono">${esc(t.path)}</span> (${num(t.files)})
    <a href="javascript:void(0)" onclick="actions.twinCopy(${j(t)}, false)">not a copy</a></div>`;
  return `<div class="sub twin" title="Matched by folder name and file names: the files are not where the catalog says">${where}${esc(t.name)} lists ${t.files === t.of ? "the same" : `${num(t.files)} of these ${num(t.of)}`} files
    at <span class="mono">${esc(t.path)}</span><div class="btns" style="margin-top:4px">
    <button class="small" ${S.busy ? "disabled" : ""} onclick="actions.twinCopy(${j(t)}, true)" title="Both places have them: count these as catalogued by a copy (nothing written to the catalog)">It's a copy</button>
    <button class="small" ${S.busy ? "disabled" : ""} onclick="actions.twinMove(${j(t)})" title="The folder was moved here: point ${esc(t.name)} at this place (as Lightroom's Find Missing Folder does)">Lightroom's folder moved here</button></div></div>`;
}
const LRCOUNT = () => SOURCES.filter(x => x.source.kind === "lightroom").length;

// Photos: everything you have, in folders and Photos libraries. Adding one lists its photos at once (no picture is
// opened); Duplicates → Prepare reads them for comparing.
function photosPage() {
  return `<h2>Folders</h2>${sharedBox()}${sourcesPage("folders")}<h2>Photos libraries</h2>${sourcesPage("photos")}${foundTable("library")}
    <h2>Final Cut libraries</h2>${foundTable("finalcut")}
    <p class="sub">${SH?.folder ? `The drives and Mac folders are Backup Manager's, with the files it listed: scan them there (or <b>Scan</b> here) to see new files. What PhotoCatalog moves is reported to it at once.
    Backup copies are left out, so that a backup never counts as a duplicate.` : `Adding a folder lists its photos at once.`} No picture is opened:
    <b>Duplicates → Prepare</b> reads them (details and fingerprints) when you look for duplicates.
    Folders on another Mac or a drive not connected are shown and decided on everywhere, but only where their files can be read are they prepared or moved.
    <b>Photos library</b> reads a .photoslibrary anywhere (on a drive too) without Photos, never changing it; <b>System Photos library</b> goes through Photos (this account's library, iCloud included).</p>`;
}

function sourcesPage(tab) {
  const list = SOURCES.filter(v => tab === "photos" ? v.source.kind === "library" || v.source.kind === "photos" : v.source.kind === "folder");
  const rows = list.map(v => {
    const s = v.source;
    const where = v.on_this_mac ? `<span class="where">this Mac</span>` : `<span class="where away">${esc(v.place)}</span>`;
    const status = !v.listed ? `<div class="sub warnt">Not in Backup Manager's data on this Mac: sync Backup Manager.</div>` : v.here ? "" : s.machine && s.machine !== S.machine ? `<div class="sub">On another Mac${v.shared ? "" : ": refresh it there"}.</div>`
      : `<div class="sub">${s.machine ? "Not found on this Mac." : "Drive not connected."}</div>`;
    return `<tr><td><b>${esc(s.name)}</b> <span class="sub">${v.shared ? (s.machine ? "Mac folder" : "Drive") : KIND[s.kind]}</span>${v.partly ? ` <span class="pill">partly left out</span>` : ""}<div class="sub mono">${esc(s.path || "System Photo Library of " + s.user)}</div>${status}${(v.namesakes || []).map(twinNote).join("")}</td>
      <td>${where}</td>
      <td class="r num">${num(v.photos)}<div class="sub">${v.videos ? `${num(v.videos)} videos · ` : ""}${v.prepared >= v.photos ? (v.photos ? "prepared" : "") : `${num(v.photos - v.prepared)} to prepare`}</div>
        ${s.kind === "folder" ? lrNote(v) : ""}</td>
      <td class="sub">${when(s.imported)}</td>
      <td class="r"><div class="btns" style="justify-content:flex-end">
        ${v.here ? `<button class="${s.imported ? "" : "primary"}" ${S.busy ? "disabled" : ""} onclick="actions.importSource('${s.id}', '${s.kind}')" title="${v.shared ? "Backup Manager lists its files again" : ""}">${v.shared ? "Scan" : s.imported ? "Refresh" : "List"}</button>` : ""}
        ${v.shared && v.listed ? `<button ${S.busy ? "disabled" : ""} onclick="actions.include('${s.id}', '', false)" title="Leave all of it out of PhotoCatalog. Nothing is deleted.">Leave out</button></div></td></tr>` : `${s.kind === "folder" || s.kind === "library" ? `<button ${S.busy ? "disabled" : ""} title="The ${s.kind === "folder" ? "folder" : "library"} was moved or copied elsewhere: point the source there, keeping its photos, decisions and groups, without importing it again" onclick="actions.relocate('${s.id}')">Moved…</button>` : ""}
        <button onclick="actions.rename('${s.id}', ${esc(JSON.stringify(s.name))})">Rename</button>
        <button class="danger" onclick="actions.remove('${s.id}', ${esc(JSON.stringify(s.name))})">Remove</button></div></td></tr>`}`;
  }).join("");
  const table = `<div class="tw">${list.length ? `<table><tr><th>${tab === "photos" ? "Library" : "Folder"}</th><th>Where</th><th class="r">Photos</th><th>Last listed</th><th></th></tr>${rows}</table>`
      : `<div class="empty">${tab === "photos" ? "No Photos library yet." : "No folders yet. Add the folders with your photos."}</div>`}</div>`;
  if (tab === "photos") return `<div class="btns" style="margin:10px 0">
      <button onclick="actions.add('library')">Add Photos library…</button>
      <button onclick="actions.add('photos')">Add this account's System Photos library</button></div>${table}`;
  return `<div class="btns" style="margin:10px 0"><button class="primary" onclick="actions.add('folder')">Add folder…</button></div>${table}`;
}

// ---------- Backup Manager's folders ----------

function sharedBox() {
  if (!SH) return "";
  if (!SH.folder) return `<div class="card" style="margin:10px 0">Backup Manager's data was not found on this Mac. With it, all your drives and folders appear here by themselves.
      <div class="btns"><button onclick="actions.chooseBM()">Choose its data folder…</button></div></div>`;
  const wait = SH.waiting ? `<div class="msg">${num(SH.waiting)} file${SH.waiting === 1 ? "" : "s"} moved or changed here ${SH.waiting === 1 ? "is" : "are"} not in Backup Manager's lists yet${SH.error ? ": " + esc(SH.error) : "."}
      <button class="small" ${S.busy ? "disabled" : ""} onclick="actions.retryBM()">Try again</button></div>` : "";
  const main = SH.items.filter(i => !i.copy_of), copies = SH.items.filter(i => i.copy_of), used = main.filter(i => i.used).length;
  const row = i => treeRow(i.source, i.root, 0, `${i.copy_of ? `<span class="pill">backup copy of ${esc(i.copy_of)}</span> ` : ""}<span class="sub">${esc(i.drive ? "drive" : i.place)} · scanned ${when(i.scanned)}</span>`, !i.read);
  const tree = SHOW_TREE ? `<div class="tw tree" style="margin-top:8px">${main.map(row).join("")}
      ${copies.length ? `<div class="tr"><a href="javascript:void(0)" onclick="SHOW_COPIES=!SHOW_COPIES; render()">${SHOW_COPIES ? "▾" : "▸"} ${num(copies.length)} backup copies, left out</a></div>${SHOW_COPIES ? copies.map(row).join("") : ""}` : ""}</div>
      <p class="sub">Untick what PhotoCatalog should ignore, such as music covers or book covers. Nothing is deleted, and ticking it again brings everything back.</p>` : "";
  return `${wait}<div class="card" style="margin:10px 0"><div class="hd"><div><b>${num(used)} of ${num(main.length)}</b> drives and Mac folders from Backup Manager
      ${copies.length ? `<span class="sub">· ${num(copies.filter(i => !i.used).length)} backup copies left out</span>` : ""}</div>
      <button onclick="actions.showTree()">${SHOW_TREE ? "Close" : "Choose what to include…"}</button></div>${tree}</div>`;
}
function treeRow(src, d, depth, note, unread) {
  const k = src + "|" + d.dir, open = TOPEN.has(k), a = esc(JSON.stringify(d.dir));
  const kids = open ? (TREE[k] || []).map(c => treeRow(src, c, depth + 1, "")).join("") : "";
  return `<div class="tr" style="padding-left:${10 + depth * 22}px"><span class="tw1">${d.folders && !unread ? `<a href="javascript:void(0)" onclick="actions.openDir('${src}', ${a})">${open ? "▾" : "▸"}</a>` : ""}</span>
    <input type="checkbox" ${d.state !== "off" ? "checked" : ""} data-part="${d.state === "part" ? 1 : ""}" ${S.busy ? "disabled" : ""} onchange="actions.include('${src}', ${a}, this.checked)">
    <span class="${d.state === "off" ? "sub" : ""}">${depth ? esc(d.name) : `<b>${esc(d.name)}</b>`}</span> ${note} <span class="num sub" style="margin-left:auto">${unread ? "" : num(d.photos)}</span></div>${kids}`;
}
async function loadTree() {
  const parts = await Promise.all([...TOPEN].map(async k => { const i = k.indexOf("|"); try { return [k, await post("shared/folders", { source: k.slice(0, i), dir: k.slice(i + 1) })]; } catch (e) { return [k, []]; } }));
  TREE = Object.fromEntries(parts);
}

// Catalogs and libraries in Backup Manager's lists, not read yet (Final Cut: only shown).
function foundTable(kind) {
  const all = FOUND.filter(f => f.kind === kind && !f.source), list = all.filter(f => !f.backup), backups = all.filter(f => f.backup), here = list.filter(f => f.here);
  if (kind === "finalcut" && !all.length) return `<div class="tw"><div class="empty">None in Backup Manager's lists.</div></div>`;
  if (!all.length) return "";
  const row = f => `<tr><td><b>${esc(f.name)}</b><div class="sub mono">${esc(f.path)}</div></td><td><span class="where ${f.here ? "" : "away"}">${esc(f.place)}</span></td>
      <td class="r num">${kind === "lightroom" ? bytes(f.size) : `${num(f.files)}<div class="sub">${num(f.videos)} videos · ${bytes(f.size)}</div>`}</td>
      <td class="r">${kind === "finalcut" ? "" : f.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.readFound([${esc(JSON.stringify(f.path))}])">Read</button>`
        : `<span class="sub">${f.machine && f.machine !== S.machine ? "read it on its Mac" : f.machine ? "not found" : "connect the drive to read it"}</span>`}</td></tr>`;
  const table = l => `<div class="tw"><table><tr><th>${kind === "lightroom" ? "Catalog" : "Library"}</th><th>Where</th><th class="r">${kind === "lightroom" ? "Size" : "Originals"}</th><th></th></tr>${l.map(row).join("")}</table></div>`;
  const what = kind === "lightroom" ? "catalogs" : "libraries";
  return `<div class="hd" style="margin:14px 0 8px"><div class="sub">${kind === "finalcut" ? "Shown only: PhotoCatalog never changes them. Their videos are compared in <a href='#/videos'>Duplicates → Videos</a>, so you see what they also hold."
      : `<b>${num(list.length)}</b> ${what} found in Backup Manager's lists, not read yet. Reading takes the ${kind === "lightroom" ? "list of photos, ratings and keywords" : "list of photos and their details"}; nothing in them is changed.`}</div>
      ${kind !== "finalcut" && here.length > 1 ? `<button class="primary" ${S.busy ? "disabled" : ""} onclick="actions.readFound(null, '${kind}')">Read the ${num(here.length)} connected</button>` : ""}</div>
    ${list.length ? table(list) : ""}${backups.length ? `<details style="margin-top:8px"><summary>${num(backups.length)} in backup folders</summary>${table(backups)}</details>` : ""}`;
}

// ---------- videos ----------

function videosPage() {
  if (!VID) return `<p class="sub">Loading…</p>`;
  const v = VID, places = v.places.filter(p => p.kind !== "finalcut");
  const order = (VORDER || (VORDER = places.map(p => p.place))).filter(p => places.some(x => x.place === p));
  for (const p of places) if (!order.includes(p.place)) order.push(p.place);
  VORDER = order;
  const by = Object.fromEntries(v.places.map(p => [p.place, p])), kindName = { folder: "", library: "Photos library", unread: "Photos library, not read yet", finalcut: "Final Cut library" };
  const tile = (big, label, sub) => `<div class="card" style="flex:1;min-width:180px"><div style="font-size:26px;font-weight:600">${big}</div><div><b>${label}</b></div><div class="sub">${sub}</div></div>`;
  const orderHtml = order.map((p, i) => `<div class="tr" draggable="true" ondragstart="DRAG=${i}" ondragover="event.preventDefault()" ondrop="actions.movePlace(DRAG, ${i})">
      <span class="sub num" style="width:20px">${i + 1}</span><b>${esc(by[p].name)}</b> <span class="sub">${esc(by[p].where)}${kindName[by[p].kind] ? " · " + kindName[by[p].kind] : ""} · ${num(by[p].videos)} videos</span>
      <span style="margin-left:auto" class="ctl"><button class="small" ${i ? "" : "disabled"} onclick="actions.movePlace(${i}, ${i - 1})" title="Prefer it more">↑</button>
      <button class="small" ${i < order.length - 1 ? "" : "disabled"} onclick="actions.movePlace(${i}, ${i + 1})" title="Prefer it less">↓</button></span></div>`).join("");
  const copy = c => {
    const id = esc(JSON.stringify(c.id)), fixed = c.kind === "finalcut" ? `<span class="pill">Final Cut: stays</span>` : c.kind === "unread" ? `<span class="pill" title="Read this Photos library first (Photos tab) to discard its videos">library not read: stays</span>` : "";
    return `<div class="tr ${c.decision === "discard" ? "gone" : ""}"><div style="min-width:0;flex:1"><b>${esc(c.name)}</b> <span class="where ${c.here ? "" : "away"}">${esc(c.place_name)}</span>
        ${c.id && c.here && c.kind === "folder" ? `<a href="javascript:void(0)" class="sub" onclick="actions.reveal(${id})">Show in Finder</a>` : ""}<div class="sub mono" style="overflow-wrap:anywhere">${esc(c.path)}</div></div>
      ${c.done ? `<span class="pill ok">${esc(c.done)}</span>` : fixed || `<span class="ctl"><button class="small ${c.decision === "keep" ? "kept" : ""}" onclick="actions.video(${id}, '${c.decision === "keep" ? "" : "keep"}')">Keep</button>
        <button class="small ${c.decision === "discard" ? "disc" : ""}" onclick="actions.video(${id}, '${c.decision === "discard" ? "" : "discard"}')">Discard</button></span>`}</div>`;
  };
  const sets = v.sets.map(s => { const pic = s.copies.find(c => c.here && c.id);
    return `<div class="card vset"><div class="vpic">${pic ? `<img loading="lazy" src="photo://preview/${encodeURIComponent(pic.id)}" onerror="this.remove()">` : `<span class="sub">not connected</span>`}<div class="num">${bytes(s.size)}</div></div>
      <div style="flex:1;min-width:0">${s.copies.map(copy).join("")}</div></div>`; }).join("");
  return `<div style="display:flex;gap:12px;flex-wrap:wrap;margin:14px 0">
      ${tile(num(v.total), "sets of the same size", `among ${num(v.videos)} videos in folders and libraries read, and those only listed`)}
      ${tile(bytes(v.extra), "in extra copies", "still to decide")}
      ${tile(num(v.discards), "discarded", v.discards ? `${bytes(v.discard_bytes)} · <a href="#/clean">Clean →</a>` : "nothing yet")}</div>
    <p class="sub">Videos of exactly the same size are almost always the same video, whatever their names. No drive is needed to decide. Before a video is moved, Clean compares it with the copy that stays:
    if they differ, or can't be compared then, it stays where it is.${v.unread ? ` ${num(v.unread)} copies are in Photos libraries <a href="#/">not read yet</a>.` : ""}</p>
    <div class="card" style="margin:12px 0"><details ${v.discards ? "" : "open"}><summary style="font-size:14px;color:var(--ink)"><b>Decide all at once</b>: which copy stays?</summary>
      <p class="sub">Of each set, the copy in the first of these places stays and the others are discarded. Change the order with the arrows or by dragging. What you decided by hand is not changed.</p>
      <div class="tw">${orderHtml}</div>
      <div class="btns"><button class="primary" ${S.busy || !v.total ? "disabled" : ""} onclick="actions.keepFirst()">Keep the first, discard the others</button>
      <button ${S.busy || !v.discards ? "disabled" : ""} onclick="actions.clearVideos()">Undo these decisions</button></div></details></div>
    <div class="btns" style="margin:14px 0"><input type="search" id="vfind" placeholder="Name or folder" value="${esc(VOPT.find)}" onchange="VOPT.find=this.value; VOPT.limit=100; load()" style="max-width:240px">
      <select style="width:auto" onchange="VOPT.place=this.value; VOPT.limit=100; load()"><option value="">In any place</option>${v.places.map(p => `<option value="${esc(p.place)}" ${VOPT.place === p.place ? "selected" : ""}>${esc(p.name)} (${esc(p.where)})</option>`).join("")}</select>
      <label class="ck"><input type="checkbox" ${VOPT.settled ? "checked" : ""} onchange="VOPT.settled=this.checked; load()"> Also decided sets</label>
      <span class="sub">${num(v.matching)} sets, the largest first</span></div>
    ${sets || `<div class="empty">${v.total ? "Every set is decided." : "No videos of the same size."}</div>`}
    ${v.matching > v.sets.length ? `<div class="btns"><button onclick="VOPT.limit+=200; load()">Show more</button></div>` : ""}`;
}

// ---------- find ----------

let FIND = { signals: ["phash"], logic: "OR", keep: true }, READY = null;
// what each signal needs: the fingerprints (Prepare), the details (Prepare), or only the list
const NEEDS = { phash: "prep", fuzzy: "prep", date: "prep", dims: "prep", blank: "prep", name: "prep" };
function findPage() {
  const st = S.stats, rd = READY || { photos: 0, prepared: 0, here: 0, elsewhere: 0 };
  const needPrep = FIND.signals.some(k => NEEDS[k]) && rd.here > 0;
  const pct = rd.photos ? Math.floor(100 * rd.prepared / rd.photos) : 100;
  const prep = `<div class="card" style="margin-top:14px"><div class="hd" style="display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap">
      <div><div class="lbl">Prepare</div><b>${pct}%</b> of ${num(rd.photos)} photos prepared
        ${rd.here ? ` · <b>${num(rd.here)}</b> to prepare on this Mac` : ""}${rd.elsewhere ? ` · <span class="sub">${num(rd.elsewhere)} on another Mac or a drive not connected</span>` : ""}</div>
      ${rd.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.prepare()">Prepare ${num(rd.here)} photos</button>` : `<span class="pill ok">ready</span>`}</div>
      <p class="sub" style="margin:6px 0 0">Preparing opens each photo once: it reads its details (capture date, camera, dimensions) and makes its fingerprints, to compare pictures by their content.
      It takes a while on a big drive; stop it any time, it goes on where it stopped. Photos not prepared are compared by name, size and type only.</p></div>`;
  return `${prep}<div class="cols" style="margin-top:14px"><div class="card">
      <div class="lbl">Photos are grouped when they share</div>
      ${SIGNALS.map(k => `<div><label class="ck"><input type="checkbox" ${FIND.signals.includes(k) ? "checked" : ""} onchange="FIND.signals = this.checked ? [...FIND.signals, '${k}'] : FIND.signals.filter(x => x !== '${k}'); render()"> <b>${SIG[k]}</b></label><span class="sub">${SIG_HELP[k]}${NEEDS[k] && rd.prepared < rd.photos ? " · needs Prepare" : ""}</span></div>`).join("")}
      <div class="lbl" style="margin-top:12px">Logic</div>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "OR" ? "checked" : ""} onchange="FIND.logic='OR'"> any of them (OR)</label>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "AND" ? "checked" : ""} onchange="FIND.logic='AND'"> all of them (AND)</label>
      <div style="margin-top:12px"><label class="ck"><input type="checkbox" ${FIND.keep ? "checked" : ""} onchange="FIND.keep=this.checked"> Keep the groups already decided (one photo kept) as they are</label></div>
      <div class="btns"><button class="primary" ${S.busy ? "disabled" : ""} onclick="actions.find(${needPrep})">${needPrep ? `Prepare ${num(rd.here)} photos and find` : "Find duplicates"}</button>
        ${needPrep ? `<button ${S.busy ? "disabled" : ""} onclick="actions.find(false)" title="Only the photos already prepared are compared by these signals">Find now</button>` : ""}</div>
    </div><div class="card"><div class="lbl">Catalog</div><dl>
      <dt>Photos</dt><dd>${num(st.photos)}</dd><dt>Groups</dt><dd>${num(st.groups)} <a href="#/review">review →</a></dd>
      <dt>Kept</dt><dd>${num(st.keep)}</dd><dt>Discarded</dt><dd>${num(st.discard)} (${bytes(st.discard_bytes)})</dd></dl>
      <p class="sub">Every group gets all eight signals, so Review can filter on any of them. Groups whose pictures match by content come first.
      Pictures with no preview on any Mac (videos, photos only in iCloud) are compared by their details only.</p></div></div>`;
}

// ---------- review ----------

// The groups the list shows. Rules and Clear decisions also act on the settled groups the list hides
// (one photo left): otherwise a rule that settles most groups could not be undone, nor "Keep the last one" find them.
function visible(withSettled) {
  return GROUPS.filter(g => {
    if (![...FILT].every(s => g.signals[s])) return false;
    if (ONLY_VIDEO && !g.video) return false;
    if (ONLY_HERE && !g.here) return false;
    if (ACROSS && g.disks < 2) return false;
    if (ONLY_CATS && g.catalogs < 2) return false;
    // settled: one file left (the same file in a folder and a catalog counts once). Groups in several catalogs
    // stay listed with that filter on: one file in two catalogs is what it looks for.
    // accepted as not duplicates (all kept for good): hidden, and rules leave them alone
    if (g.accepted && !SHOW_ACCEPTED) return false;
    const left = g.left ?? g.n - g.discards;
    if (!SHOW_SETTLED && !withSettled && left <= 1 && !ONLY_CATS) return false;
    return true;
  });
}

function hiddenNote(list) {
  const acc = SHOW_ACCEPTED ? 0 : GROUPS.filter(g => g.accepted).length, settled = SHOW_SETTLED ? 0 : visible(true).length - list.length;
  const parts = [settled ? `${num(settled)} settled` : "", acc ? `${num(acc)} accepted` : ""].filter(Boolean);
  return parts.length ? ` (${parts.join(", ")} hidden)` : "";
}

function reviewPage() {
  const list = visible(), st = S.stats;
  const dots = g => `<span class="dots">${SIGNALS.map(k => `<i class="${g.signals[k] ? "y" : ""} ${k === "phash" ? "ph" : k === "fuzzy" ? "fz" : ""}" title="${SIG[k]}"></i>`).join("")}</span>`;
  const chip = (on, click, label, title) => `<span class="sf ${on ? "on" : ""}" title="${esc(title)}" onclick="${click}; render()">${label}</span>`;
  return `<div class="rv-tools"><span class="sub">${num(GROUPS.length)} groups · ${num(st.keep)} kept · ${num(st.discard)} discarded (${bytes(st.discard_bytes)})</span>
      ${st.discard_outside ? `<span class="warnt" title="Discards of photos that are in no group (decided before the last Find duplicates). Clean & export still handles them.">· ${num(st.discard_outside)} of them in no group</span>` : ""}</div>
    ${MODE === "seq" ? seqPanel() : flowPanel()}
    <div class="rv"><div class="rv-left">
      <div class="sigf vt">${chip(SHOW_SETTLED, "SHOW_SETTLED=!SHOW_SETTLED", "Show settled", "Also list the groups with one photo left")}${chip(SHOW_ACCEPTED, "SHOW_ACCEPTED=!SHOW_ACCEPTED", "Show accepted", "Also list the groups you accepted as not duplicates (all photos kept)")}${chip(HIDE_DISCARDED, "HIDE_DISCARDED=!HIDE_DISCARDED", "Hide discarded", "Hide the discarded photos of a group")}</div>
      <div class="sub" style="padding:6px 12px;border-bottom:1px solid var(--ln)">${num(list.length)} groups listed${hiddenNote(list)}</div>
      <div class="glist" id="glist">${list.map(g => `<div class="gi ${ACTIVE === g.id ? "on" : ""}" onclick="actions.open(${g.id})">
          <div class="nm">${g.accepted ? `<span class="pill ok">accepted</span> ` : ""}${esc(g.label || "group " + g.id)}</div><div class="sub">${g.n} photos${g.discards ? `, ${g.discards} discarded` : ""}${dots(g)}</div></div>`).join("")
          || `<div class="empty">${GROUPS.length ? "No group to list." : `No groups yet: <a href="#/find">find duplicates</a>.`}</div>`}</div>
    </div><div class="rv-right" id="detail">${detailHtml()}</div></div>`;
}

// ---------- the flow ----------

const STEP_TYPES = [
  ["prefer_resolution", "Keep the highest resolution"], ["prefer_bigger", "Keep the biggest file"],
  ["prefer_this_mac", "Keep the copies on this Mac or a connected drive"], ["prefer_has_original_filename", "Keep those with an original file name"],
  ["prefer_shorter_filename", "Keep the shortest file name"], ["prefer_longer_filename", "Keep the longest file name"],
  ["prefer_field", "Keep by a field…"], ["prefer_formula", "Keep where a formula is true…"],
  ["prefer_in_lightroom", "Keep those in a Lightroom catalog"], ["keep_one", "Keep any one (they are the same)"],
];
const FORMULA_HELP = `<details class="fhelp"><summary>Fields and examples</summary>
  <div>A JavaScript expression, true for the photos to keep, tried on each photo still undecided in a group.
  <b>Fields</b>: name, orig, path, type, size (MB), w, h, dims (longer side), taken, added, modified ("YYYY-MM-DDTHH:MM:SS"),
  make, model, lens, focal, fnum, iso, exposure, lat, lon, caption, keywords (list), edited, favorite, live, burst, video, gray,
  rating, pick, color, wb (from the Lightroom catalogs that list it), lightroom (their names), source, kind (folder, library, photos), here.
  <b>The group</b>: count, min("added"), max("size"). A photo without a field the formula uses is left undecided; has("caption") tests one.
  <b>Examples</b>:<br><code>added == min("added")</code> the earliest added
  <br><code>kind == "library" &amp;&amp; size &gt; 2</code>
  <br><code>/^IMG_\\d+/.test(orig) &amp;&amp; !edited</code>
  <br><code>taken &lt; "2020" || model.includes("iPhone")</code>
  <br><code>has("lat") &amp;&amp; keywords.length &gt; 0</code></div></details>`;
const NO_VALUE = ["set", "yes", "no", "earliest", "latest", "smallest", "largest"];
const RULE_FIELDS = () => [["orig_or_name", "file name (original, else on disk)"], ...FIELDS.filter(f => f.value !== "hash").map(f => [f.value, f.label.toLowerCase()])];
function fieldKind(f) { return (FIELDS.find(x => x.value === f) || {}).kind || "text"; }
function fieldOps(f) {
  return {
    text: [["matches", "matches"], ["set", "has a value"]],
    date: [["earliest", "is earlier than the others"], ["latest", "is later than the others"], ["before", "is before"], ["after", "is after"], ["on", "is on"], ["set", "has a value"]],
    number: [["largest", "is the largest"], ["smallest", "is the smallest"], ["more", "is more than"], ["less", "is less than"], ["equal", "is"], ["set", "has a value"]],
    flag: [["yes", "is yes"], ["no", "is no"]],
  }[fieldKind(f)];
}
function valueHint(f) {
  const k = fieldKind(f);
  if (k === "date") return "YYYY, YYYY-MM or YYYY-MM-DD";
  if (k === "number") return { size: "MB", dims: "pixels, longer side", exposure: "seconds, or 1/250", focal: "mm", fnum: "f-number, e.g. 2.8" }[f] || "number";
  return "regular expression, any case";
}
// Rules the editor can show (older saved rules with retired actions can only be removed or moved).
function editable(st) { return STEP_TYPES.some(t => t[0] === st.action); }
function stepText(st) {
  if (st.action === "prefer_formula") return `${st.negate ? "<b>Discard</b>" : "Keep"} where <code>${esc(st.value)}</code>`;
  if (st.action !== "prefer_field") return esc((STEP_TYPES.find(t => t[0] === st.action) || [, st.action])[1]);
  const fl = (RULE_FIELDS().find(x => x[0] === st.field) || [, st.field])[1], op = (fieldOps(st.field).find(x => x[0] === st.op) || [, st.op])[1];
  return `${st.negate ? "<b>Discard</b>" : "Keep"} those whose <b>${esc(fl)}</b> ${esc(op)}${NO_VALUE.includes(st.op) ? "" : ` <code>${esc(st.value)}</code>`}`;
}

// The flow and the sequence: a band above the groups and photos, read from left to right.
const ARROW = `<div class="b-arrow">›</div>`;
function bandStart(kind) {
  const isSeq = kind === "seq", name = isSeq ? SEQ.name : FLOW.name, list = isSeq ? SEQS() : FLOWS();
  const changed = isSeq ? (() => { const sv = list.find(p => p.name === SEQ.name); return sv && canon({ presets: sv.presets, replace: sv.replace !== false }) !== canon({ presets: SEQ.presets, replace: SEQ.replace }); })()
    : FLOW.name && canon(presetOf(FLOW.name)) !== canon(currentPreset(FLOW.name));
  const t = (m, l) => `<a class="${MODE === m ? "on" : ""}" onclick="MODE='${m}'; saveFlow(); render()">${l}</a>`;
  return `<div class="b-sec" style="width:230px"><div class="fl-tabs">${t("flow", "Flow")}${t("seq", "Sequence")}<a class="hide" onclick="BAND=false; render()" title="Hide">▴</a></div>
    <select onchange="actions.${isSeq ? "loadSeq" : "loadPreset"}(this.value)"><option value="">${name ? `— new ${isSeq ? "sequence" : "flow"} —` : "— not saved —"}</option>${list.map(p => `<option ${p.name === name ? "selected" : ""}>${esc(p.name)}</option>`).join("")}</select>
    <div class="btns"><button onclick="actions.${isSeq ? "saveSeq" : "savePreset"}(false)" ${name ? "" : "disabled"}>Save</button><button onclick="actions.${isSeq ? "saveSeq" : "savePreset"}(true)">Save as…</button>${name ? `<button class="danger" onclick="actions.${isSeq ? "deleteSeq" : "deletePreset"}()" title="Delete">✕</button>` : ""}</div>
    ${changed ? `<div class="sub warnt">Changed since it was saved.</div>` : ""}</div>`;
}

function bandClosed(label, run) {
  return `<div class="band closed"><a onclick="BAND=true; render()">▾ ${label}</a>${run}</div>`;
}

function flowPanel() {
  const scope = visible(true).length, d = DRAFT, isField = d.action === "prefer_field", r = RESULT;
  const runBtn = `<button class="primary" ${FLOW.steps.length || FLOW.finish ? "" : "disabled"} onclick="actions.runFlow()">Run on ${num(scope)} groups</button>`;
  if (!BAND) return bandClosed(`Flow${FLOW.name ? ` “${esc(FLOW.name)}”` : ""} · ${FLOW.steps.length} rule${FLOW.steps.length === 1 ? "" : "s"}`, runBtn);
  return `<div class="band">${bandStart("flow")}${ARROW}
    <div class="b-sec" style="width:250px"><div class="lbl">1 · Groups that share</div>
      <div class="sigf">${SIGNALS.map(k => `<span class="sf ${FILT.has(k) ? "on" : ""}" title="${SIG_HELP[k]}" onclick="actions.toggleSignal('${k}')">${SIG[k]}</span>`).join("")}</div>
      <div class="sigf" style="grid-template-columns:1fr 1fr"><span class="sf ${ONLY_VIDEO ? "on" : ""}" onclick="ONLY_VIDEO=!ONLY_VIDEO; saveFlow(); render()" title="Only groups with a video">With video</span><span class="sf ${ONLY_HERE ? "on" : ""}" onclick="ONLY_HERE=!ONLY_HERE; saveFlow(); render()" title="Only groups with photos this Mac can reach">On this Mac</span><span class="sf ${ACROSS ? "on" : ""}" onclick="ACROSS=!ACROSS; saveFlow(); render()" title="Only groups with copies on more than one disk (external drives, or Macs): hides the groups whose copies are all on the same disk. Shows every photo of the groups it keeps.">Across drives</span><span class="sf ${ONLY_CATS ? "on" : ""}" onclick="ONLY_CATS=!ONLY_CATS; saveFlow(); render()" title="Only groups whose picture is in more than one Lightroom catalog or Photos library (photos not discarded), even when it is one file">In 2+ catalogs</span></div>
      <div class="sub">${scope === GROUPS.length ? `All ${num(scope)} groups` : `${num(scope)} of ${num(GROUPS.length)} groups`}, settled included. None chosen: all.</div></div>${ARROW}
    <div class="b-sec b-grow"><div class="lbl">2 · Rules, from left to right <span class="sub" style="text-transform:none;letter-spacing:0">— each decides only what the ones before left undecided; drag to reorder</span></div>
      <div class="b-steps">${FLOW.steps.map((st, i) => `<div class="step${EDIT === i ? " editing" : ""}" draggable="true" ondragstart="DRAG=${i}" ondragover="event.preventDefault()" ondrop="actions.moveStep(DRAG, ${i})">
          <div class="hd"><span class="n">${i + 1}</span><span class="ctl">${editable(st) ? `<a onclick="actions.editStep(${i})" title="Change">✎</a>` : ""}<a onclick="actions.moveStep(${i}, ${i - 1})" title="Earlier">←</a><a onclick="actions.moveStep(${i}, ${i + 1})" title="Later">→</a><a onclick="actions.removeStep(${i})" title="Remove">✕</a></span></div>
          <div class="tx"${editable(st) ? ` ondblclick="actions.editStep(${i})" title="Double-click to change"` : ""}>${stepText(st)}</div>${r && r.steps[i] != null ? `<div class="sub okt">→ ${num(r.steps[i])} discarded</div>` : ""}</div>`).join("")}
        <div class="step add${EDIT != null ? " editing" : ""}">${EDIT != null ? `<div class="n">Changing rule ${EDIT + 1}</div>` : ""}
          <select onchange="DRAFT.action=this.value; render()">${STEP_TYPES.map(([v, l]) => `<option value="${v}" ${d.action === v ? "selected" : ""}>${l}</option>`).join("")}</select>
          ${isField ? `<select onchange="DRAFT.field=this.value; DRAFT.op=fieldOps(this.value)[0][0]; render()">${RULE_FIELDS().map(([v, l]) => `<option value="${v}" ${d.field === v ? "selected" : ""}>${esc(l)}</option>`).join("")}</select>
            <select onchange="DRAFT.op=this.value; render()">${fieldOps(d.field).map(([v, l]) => `<option value="${v}" ${d.op === v ? "selected" : ""}>${l}</option>`).join("")}</select>
            ${NO_VALUE.includes(d.op) ? "" : `<input id="draftval" type="text" value="${esc(d.value)}" placeholder="${esc(valueHint(d.field))}" oninput="DRAFT.value=this.value" onkeydown="if(event.key==='Enter')actions.addStep()">`}` : ""}
          ${d.action === "prefer_formula" ? `<textarea id="draftformula" rows="2" spellcheck="false" class="mono" placeholder='added == min("added")' oninput="DRAFT.formula=this.value">${esc(d.formula || "")}</textarea>` : ""}
          ${isField || d.action === "prefer_formula" ? `<label class="ck"><input type="checkbox" ${d.negate ? "checked" : ""} onchange="DRAFT.negate=this.checked"> the opposite: discard those</label>` : ""}
          ${EDIT != null ? `<div class="btns"><button class="primary" onclick="actions.addStep()">Save rule ${EDIT + 1}</button><button onclick="actions.cancelEdit()">Cancel</button></div>` : `<button onclick="actions.addStep()">+ Add rule</button>`}${d.action === "prefer_formula" ? FORMULA_HELP : ""}</div></div></div>${ARROW}
    <div class="b-sec" style="width:250px"><div class="lbl">3 · Run</div>
      <label class="ck"><input type="checkbox" ${FLOW.finish ? "checked" : ""} onchange="FLOW.finish=this.checked; saveFlow(); render()"> Then keep the last photo left in each group</label>
      <label class="ck" title="Decisions you made by hand, and discards already handled, always stay."><input type="checkbox" ${FLOW.replace ? "checked" : ""} onchange="FLOW.replace=this.checked; saveFlow(); render()"> Replace what rules decided before (yours stay)</label>
      <div class="btns">${runBtn}<button class="danger" onclick="actions.resetDecisions()">Clear…</button></div>
      ${r ? `<div class="sub" style="margin-top:6px">Last run: ${num(r.steps.reduce((a, b) => a + b, 0))} discarded${r.finish ? `, ${num(r.finish)} kept as the last one` : ""}${r.cleared ? `; ${num(r.cleared)} earlier rule decisions replaced` : ""}.</div>` : ""}</div>
  </div>`;
}

// The groups a saved flow works on (settled included), from its filters.
function groupsFor(p) {
  return GROUPS.filter(g => (p.signals || []).every(s => g.signals[s]) && (!p.video || g.video) && (!p.here || g.here) && (!p.drives || g.disks >= 2) && (!p.catalogs || g.catalogs >= 2));
}

function seqPanel() {
  const r = SEQRESULT, flows = FLOWS();
  const scope = new Set(SEQ.presets.flatMap(n => { const p = flows.find(x => x.name === n); return p ? groupsFor(p).map(g => g.id) : []; })).size;
  const runBtn = `<button class="primary" ${SEQ.presets.length ? "" : "disabled"} onclick="actions.runSeq()">Run on ${num(scope)} groups</button>`;
  if (!BAND) return bandClosed(`Sequence${SEQ.name ? ` “${esc(SEQ.name)}”` : ""} · ${SEQ.presets.length} preset${SEQ.presets.length === 1 ? "" : "s"}`, runBtn);
  return `<div class="band">${bandStart("seq")}${ARROW}
    <div class="b-sec b-grow"><div class="lbl">Presets, from left to right <span class="sub" style="text-transform:none;letter-spacing:0">— each on its own groups with its own rules, deciding only what the ones before left undecided; drag to reorder</span></div>
      <div class="b-steps">${SEQ.presets.map((n, i) => {
        const p = flows.find(x => x.name === n), res = r && r.runs[i];
        return `<div class="step" draggable="true" ondragstart="DRAG=${i}" ondragover="event.preventDefault()" ondrop="actions.moveSeq(DRAG, ${i})">
          <div class="hd"><span class="n">${i + 1}</span><span class="ctl"><a onclick="actions.editPreset(${esc(JSON.stringify(n))})" title="Open in Flow">✎</a><a onclick="actions.moveSeq(${i}, ${i - 1})" title="Earlier">←</a><a onclick="actions.moveSeq(${i}, ${i + 1})" title="Later">→</a><a onclick="actions.removeSeq(${i})" title="Remove">✕</a></span></div>
          <div class="tx"><b>${esc(n)}</b></div>
          ${p ? `<div class="sub">${p.signals?.length ? p.signals.map(s => SIG[s]).join(" + ") : "all"} groups (${num(groupsFor(p).length)}) · ${p.steps.length} rule${p.steps.length === 1 ? "" : "s"}${p.finish ? " · then keep the last one" : ""}</div>` : `<div class="sub badt">No longer saved: it will be skipped.</div>`}
          ${res ? `<div class="sub okt">→ ${num(res.steps.reduce((a, b) => a + b, 0))} discarded${res.finish ? `, ${num(res.finish)} kept` : ""}</div>` : ""}</div>`;
      }).join("")}
        <div class="step add">${flows.length ? `<select onchange="SEQPICK=this.value">${flows.map(p => `<option ${p.name === SEQPICK ? "selected" : ""}>${esc(p.name)}</option>`).join("")}</select>
          <button onclick="actions.addSeq()">+ Add preset</button>` : `<div class="sub">Save a flow as a preset first (Flow).</div>`}</div></div></div>${ARROW}
    <div class="b-sec" style="width:250px"><div class="lbl">Run</div>
      <label class="ck" title="Decisions you made by hand, and discards already handled, always stay."><input type="checkbox" ${SEQ.replace ? "checked" : ""} onchange="SEQ.replace=this.checked; saveFlow(); render()"> Replace what rules decided before (yours stay)</label>
      <div class="btns">${runBtn}<button class="danger" onclick="actions.resetDecisions()">Clear…</button></div>
      ${r ? `<div class="sub" style="margin-top:6px">Last run: ${num(r.runs.reduce((a, x) => a + x.steps.reduce((b, c) => b + c, 0), 0))} discarded, ${num(r.runs.reduce((a, x) => a + x.finish, 0))} kept${r.cleared ? `; ${num(r.cleared)} earlier rule decisions replaced` : ""}.</div>` : ""}</div>
  </div>`;
}

// JSON with sorted keys and no empty values, to compare a flow with its saved preset
function canon(v) {
  const c = x => Array.isArray(x) ? x.map(c) : x && typeof x === "object"
    ? Object.fromEntries(Object.keys(x).sort().filter(k => x[k] != null && x[k] !== "").map(k => [k, c(x[k])])) : x;
  return JSON.stringify(c(v));
}
function currentPreset(name) {
  return { name, steps: FLOW.steps, signals: [...FILT].sort(), video: ONLY_VIDEO, here: ONLY_HERE, drives: ACROSS, catalogs: ONLY_CATS, replace: FLOW.replace, finish: FLOW.finish };
}
function presetOf(name) {
  const p = PRESETS.find(x => x.name === name); if (!p) return null;
  return { name, steps: p.steps.map(st => Object.fromEntries(Object.entries(st).filter(([, v]) => v != null))), signals: [...(p.signals || [])].sort(), video: !!p.video, here: !!p.here, drives: !!p.drives, catalogs: !!p.catalogs, replace: p.replace !== false, finish: !!p.finish };
}

function detailHtml() {
  if (!DETAIL) return `<div class="empty">← Choose a group.</div>`;
  const ps = DETAIL.photos;
  const keys = FIELDS.map(f => f.value);
  const differs = {};
  for (const k of keys) differs[k] = !["path", "where", "source", "hash"].includes(k) && new Set(ps.map(p => p.fields[k] ?? "")).size > 1;
  const card = p => {
    const cls = p.decision === "keep" ? "keep" : p.decision === "discard" ? "discard" : "";
    if (HIDE_DISCARDED && p.decision === "discard") return "";
    const img = p.here ? `<img src="photo://preview/${encodeURIComponent(p.id)}" onerror="this.parentNode.textContent='No preview'">`
      : `${p.kind === "photos" || p.kind === "library" ? "Photos library" : "File"} on ${esc(p.place)}`;
    // a field any photo of the group has is shown for all, "—" where unknown, so differences are visible
    const rows = FIELDS.filter(f => f.value !== "where" && ps.some(x => x.fields[f.value] != null)).map(f => {
      let v = p.fields[f.value]; if (v == null) v = "—"; else if (f.value === "size") v = bytes(+v);
      return `<tr class="${differs[f.value] ? "diff" : ""}"><td>${esc(f.label)}</td><td>${esc(v)}</td></tr>`;
    }).join("");
    return `<div class="pc ${cls}"><div class="img">${img}</div>
      <div style="padding:8px 10px 0"><span class="where ${p.here ? "" : "away"}">${esc(p.place)}</span> ${p.done ? `<span class="pill ok">${esc(p.done)}</span>` : ""}
        ${p.same?.length ? `<span class="pill" title="This very file is also in ${esc(p.same.join(", "))}. Rules never discard one of them while keeping the other, and Clean never moves it out of its folder while another source keeps it.">same file as ${esc(p.same.join(", "))}</span>` : ""}
        ${p.held ? `<span class="pill warnt" title="Clean leaves it in its folder while ${esc(p.held)} keeps the same file. Discard it there too to remove it, or keep it here.">stays: ${esc(p.held)} keeps it</span>` : ""}
        ${p.lightroom?.length ? `<span class="pill" title="${esc(p.lightroom.map(l => `${l.catalog}: ${l.rating != null ? "★" + l.rating : "no rating"}${l.pick === 1 ? ", picked" : l.pick === -1 ? ", rejected" : ""}${l.edited ? ", edited" : ""}${l.color ? ", " + l.color : ""}${l.keywords?.length ? " · " + l.keywords.join(", ") : ""}`).join("\n"))}">Lightroom: ${esc(p.lightroom.map(l => l.catalog).join(", "))}</span>` : ""}
        ${p.sent ? `<span class="pill" title="PhotoCatalog added it to Photos on ${esc(when(p.sent))}">added to Photos</span>` : ""}
        ${p.here && p.kind !== "photos" && p.kind !== "library" ? `<a href="javascript:void(0)" class="sub" onclick="actions.reveal(${esc(JSON.stringify(p.id))})">Show in Finder</a>` : ""}</div>
      <table>${rows}</table>
      <div class="dec"><button class="k ${p.decision === "keep" ? "on" : ""}" onclick="actions.decide([${esc(JSON.stringify(p.id))}], 'keep')">Keep</button>
        <button class="d ${p.decision === "discard" ? "on" : ""}" onclick="actions.decide([${esc(JSON.stringify(p.id))}], 'discard')">Discard</button>
        <button style="flex:0" title="Undecided" onclick="actions.decide([${esc(JSON.stringify(p.id))}], null)">✕</button></div></div>`;
  };
  const ids = JSON.stringify(ps.map(p => p.id));
  return `<div class="hd"><h2 style="margin:0">Group ${DETAIL.id} · ${ps.length} photos</h2><div class="btns" style="margin:0">
      <button onclick='actions.decide(${esc(ids)}, "keep")'>Keep all</button><button onclick='actions.decide(${esc(ids)}, "discard")'>Discard all</button>
      <button onclick='actions.decide(${esc(ids)}, null)'>Clear</button>
      ${DETAIL.accepted ? "" : `<button title="These are not duplicates: keep every photo and take the group off the list for good (a new Find duplicates does not bring it back, unless another copy joins it)" onclick="actions.accept(${DETAIL.id})">Keep all for good</button>`}</div></div>
    ${DETAIL.accepted ? `<div class="sub" style="margin:6px 0"><span class="pill ok">Accepted</span> Not duplicates: all photos kept for good; hidden from the list and left alone by rules.
      <a href="javascript:void(0)" onclick="actions.accept(${DETAIL.id}, true)">Undo</a></div>` : ""}
    <div class="sigs">${SIGNALS.map(k => `<span class="sig ${DETAIL.signals[k] ? "y" : ""}" title="${SIG_HELP[k]}">${DETAIL.signals[k] ? "✓" : "✗"} ${SIG[k]}</span>`).join("")}</div>
    <div class="cards">${ps.map(card).join("")}</div>`;
}

function afterReview() {
  const a = document.querySelector(".gi.on");
  if (a && !a.dataset.seen) { a.scrollIntoView({ block: "nearest" }); }
}

// ---------- catalogs ----------

// Lightroom catalogs: an index of the folders' photos (read without the drives), then the catalog hygiene: folder
// photos in no Lightroom catalog or Photos library, in one, and in more than one.
let COVER = null, LRV = null, PICK = {}, OPEN_SRC = {}, OPEN_CAT = {};
const MAX_DIRS = 300;
function lightroomPage() {
  if (!COVER || !LRV) {
    Promise.all([get("coverage"), get("lightroom")]).then(([c, l]) => { COVER = c; LRV = l; render(); }).catch(e => { ERR = e.message; render(); });
    return `<p class="sub">Loading…</p>`;
  }
  const rows = LRV.map(v => {
    const s = v.source, missing = v.missing.reduce((a, m) => a + m.photos, 0), open = OPEN_CAT[s.id];
    const status = v.here ? "" : `<div class="sub">${s.machine && s.machine !== S.machine ? "On another Mac: read it there." : "Drive not connected."}</div>`;
    const miss = v.missing.map(m => `<tr><td class="mono">${esc(m.root)}</td><td class="r num">${num(m.photos)}</td>
        <td class="r">${m.source ? `<span class="sub" title="That folder is a source already: its files are no longer there, or it was not refreshed since they arrived">in ${esc(m.source)}: refresh it</span>`
          : m.exists ? `<button ${S.busy ? "disabled" : ""} onclick="actions.addPath(${esc(JSON.stringify(m.root))})">Add this folder</button>` : `<span class="sub">not on this Mac now</span>`}</td></tr>`).join("");
    return `<tr><td><b>${esc(s.name)}</b><div class="sub mono">${esc(s.path)}</div>${status}</td><td><span class="where ${v.here ? "" : "away"}">${esc(v.place)}</span></td>
      <td class="r num">${num(v.photos)}<div class="sub">${num(v.in_folders)} in folders${v.marked ? ` · ${num(v.marked)} discard${v.marked === 1 ? "" : "s"} marked` : ""}</div>
        ${missing ? `<div class="sub warnt"><a href="javascript:void(0)" onclick="OPEN_CAT['${s.id}']=!${!!open}; render()">${num(missing)} in no folder ${open ? "▾" : "▸"}</a></div>` : ""}</td>
      <td class="sub">${when(s.imported)}</td>
      <td class="r"><div class="btns" style="justify-content:flex-end">
        ${v.here ? `<button class="${s.imported ? "" : "primary"}" ${S.busy ? "disabled" : ""} onclick="actions.importSource('${s.id}', 'lightroom')">${s.imported ? "Read again" : "Read"}</button>` : ""}
        <button onclick="actions.rename('${s.id}', ${esc(JSON.stringify(s.name))})">Rename</button>
        <button class="danger" onclick="actions.remove('${s.id}', ${esc(JSON.stringify(s.name))})">Remove</button></div></td></tr>
      ${open && miss ? `<tr><td colspan="5" style="padding:0 12px 12px"><div class="sub" style="margin:6px 0">Photos the catalog lists in folders that are no source here, by the catalog's folders:</div>
        <table><tr><th>Folder</th><th class="r">Photos</th><th></th></tr>${miss}</table></td></tr>` : ""}`;
  }).join("");
  const cats = `<div class="btns" style="margin:14px 0"><button onclick="actions.add('lightroom')">Add Lightroom catalog…</button></div>${foundTable("lightroom")}<h2>Catalogs read</h2>
    <div class="tw">${LRV.length ? `<table><tr><th>Catalog</th><th>Where</th><th class="r">Photos</th><th>Last read</th><th></th></tr>${rows}</table>`
      : `<div class="empty">No Lightroom catalog yet.</div>`}</div>
    <p class="sub">A catalog is read, not imported: PhotoCatalog takes the list of its photos and what Lightroom knows of them (rating, pick, label, keywords, edits),
    and finds each photo in your folders (Photos tab) by its path. Only the .lrcat is needed, not the drives its photos are on. Photos it lists in folders that are no source show under
    <b>in no folder</b>: add those folders to compare them. PhotoCatalog changes a catalog only when you ask (marking discards, a folder moved), with Lightroom closed and a backup first.</p>`;
  return cats + coverage();
}

function coverage() {
  const c = COVER, looseN = c.loose.reduce((a, l) => a + l.photos, 0), looseB = c.loose.reduce((a, l) => a + l.bytes, 0);
  const dirsN = c.loose.reduce((a, l) => a + l.folders.length, 0), pct = c.folder_photos ? Math.floor(100 * c.catalogued / c.folder_photos) : 100;
  const stale = c.stale ? `<div class="msg">Photos were listed after the last search for duplicates, so photos already in a catalog or library may show here as missing from one.
      <a href="#/find">Find duplicates</a> again for an up-to-date answer.</div>` : "";
  if (!c.catalogs) return "";
  const tile = (big, label, sub) => `<div class="card" style="flex:1;min-width:200px;margin:0"><div style="font-size:26px;font-weight:600">${big}</div><div><b>${label}</b></div><div class="sub">${sub}</div></div>`;
  const several = c.multi_groups + c.multi_files;
  const tiles = `<h2>Are all photos in a catalog?</h2><div style="display:flex;gap:12px;flex-wrap:wrap;margin:14px 0">
      ${tile(`${pct}%`, "of folder photos are catalogued", `${num(c.catalogued)} of ${num(c.folder_photos)} (discards left out)${c.in_lightroom ? ` · ${num(c.in_lightroom)} listed by a Lightroom catalog` : ""}${c.sent ? ` · ${num(c.sent)} added to Photos here` : ""}${c.copies ? ` · ${num(c.copies)} copies of catalogued files` : ""}`)}
      ${tile(num(looseN), "in none", looseN ? `${bytes(looseB)} in ${num(dirsN)} folder${dirsN === 1 ? "" : "s"} of ${num(c.loose.length)} source${c.loose.length === 1 ? "" : "s"}` : "Every folder photo is in a catalog or library.")}
      ${tile(num(c.one), "in one", "a Lightroom catalog, or a Photos library (as a copy)")}
      ${tile(num(several), "in more than one", several ? `${c.multi_groups ? `${num(c.multi_groups)} as copies (<a href="javascript:void(0)" onclick="actions.reviewMulti()">review them</a>)` : ""}${c.multi_groups && c.multi_files ? " · " : ""}${c.multi_files ? `${num(c.multi_files)} as one file in several Lightroom catalogs` : ""}` : "Each picture is in one catalog or library at most.")}</div>`;
  const looseHtml = c.loose.map(l => {
    const pick = PICK[l.source] || new Set(), open = OPEN_SRC[l.source] ?? c.loose.length === 1;
    const rows = l.folders.slice(0, MAX_DIRS).map(f => `<tr><td style="width:24px"><input type="checkbox" ${pick.has(f.dir) ? "checked" : ""} ${l.here ? "" : "disabled"} onchange="actions.pickDir('${l.source}', ${esc(JSON.stringify(f.dir))}, this.checked)"></td>
        <td><span class="mono">${esc(f.dir || "(the folder itself)")}</span>${(f.namesakes || []).map(twinNote).join("")}${l.here ? ` <a href="javascript:void(0)" class="sub" onclick="actions.revealDir('${l.source}', ${esc(JSON.stringify(f.dir))})">Show in Finder</a>` : ""}</td>
        <td class="r num">${num(f.photos)}${f.videos ? `<div class="sub">${num(f.videos)} videos</div>` : ""}${f.unhashed ? `<div class="sub warnt" title="No preview could be made: compared by name, date and size only">${num(f.unhashed)} not compared by content</div>` : ""}</td>
        <td class="r num">${bytes(f.bytes)}</td></tr>`).join("");
    const more = l.folders.length > MAX_DIRS ? `<tr><td></td><td class="sub" colspan="3">and ${num(l.folders.length - MAX_DIRS)} more folders (Add all to Photos includes them)</td></tr>` : "";
    const paths = l.folders.map(f => (l.root + "/" + f.dir).replace(/\/$/, "")).join("\n");
    return `<div class="card"><div class="hd" style="display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap">
        <div><a href="javascript:void(0)" onclick="OPEN_SRC['${l.source}']=!${open}; render()">${open ? "▾" : "▸"} <b>${esc(l.name)}</b></a> <span class="where ${l.here ? "" : "away"}">${esc(l.place)}</span>
          <span class="sub">${num(l.photos)} photos · ${bytes(l.bytes)} · ${num(l.folders.length)} folder${l.folders.length === 1 ? "" : "s"}</span></div>
        <div class="btns" style="margin:0">${l.here ? `<button ${S.busy || !pick.size ? "disabled" : ""} onclick="actions.addToPhotos('${l.source}', true)">Add the ${pick.size ? num(pick.size) + " " : ""}chosen folder${pick.size === 1 ? "" : "s"} to Photos…</button>
          <button ${S.busy ? "disabled" : ""} onclick="actions.addToPhotos('${l.source}', false)">Add all to Photos…</button>
          <button onclick="actions.addInLightroom('${l.source}')">Add ${pick.size ? "the chosen" : "all"} in Lightroom…</button>` : `<span class="sub">Connect the drive (or use its Mac) to add them.</span>`}</div></div>
      ${open ? `<div class="tw" style="margin-top:8px"><table><tr><th>${l.here ? `<input type="checkbox" title="All" ${pick.size && pick.size === Math.min(l.folders.length, MAX_DIRS) ? "checked" : ""} onchange="actions.pickAll('${l.source}', this.checked)">` : ""}</th><th>Folder</th><th class="r">Photos</th><th class="r">Size</th></tr>${rows}${more}</table></div>
      <details style="margin-top:8px"><summary class="sub">The folder paths</summary><p class="sub">In Lightroom Classic: <b>File → Import Photos and Video</b>, choose the folder, choose <b>Add</b> at the top (the files stay where they are), Import.
        Then read the catalog again here: the photos count as catalogued.</p>
        <textarea readonly rows="${Math.min(8, l.folders.length)}" class="mono" style="width:100%" onclick="this.select()">${esc(paths)}</textarea></details>` : ""}</div>`;
  }).join("");
  const multi = c.multi.map(m => `<tr><td>${m.catalogs.map(esc).join(" <span class='sub'>+</span> ")}
      ${m.files ? `<details><summary class="sub">the files</summary><pre class="mono" style="white-space:pre-wrap">${esc(m.paths.join("\n"))}${m.files > m.paths.length ? `\n… and ${num(m.files - m.paths.length)} more` : ""}</pre></details>` : ""}</td>
      <td class="r num">${m.groups ? num(m.groups) : "–"}</td><td class="r num">${m.files ? num(m.files) : "–"}</td></tr>`).join("");
  return `${stale}${tiles}
    <h2>In no catalog</h2>
    <p class="sub">Folder photos with no copy in a Lightroom catalog or Photos library (as the same file, or among the duplicates found).
      Catalogue them: <b>Add to Photos</b> copies them into this account's library, in an album, once per picture and never twice;
      <b>Add in Lightroom</b> opens Lightroom with the folders ready to import (Lightroom can only import them itself). Not worth keeping? Discard them in Review.</p>
    ${looseHtml || `<div class="empty">None. Every folder photo is in a catalog or library.</div>`}
    <h2>In more than one catalog</h2>
    <p class="sub">The same picture in several Lightroom catalogs or Photos libraries: as copies (duplicate groups: review them, discard the copies to tidy, and Clean moves
      them away and marks them in their catalog), or as one file that several Lightroom catalogs list (remove it in Lightroom from the catalogs that should not have it).</p>
    ${multi ? `<div class="tw"><table><tr><th>In these catalogs and libraries</th><th class="r">Copies (groups)</th><th class="r">One file</th></tr>${multi}</table></div>${c.multi_groups ? `<div class="btns"><button class="primary" onclick="actions.reviewMulti()">Review the copies</button></div>` : ""}`
      : `<div class="empty">None.</div>`}`;
}

// ---------- clean & export ----------

let PENDING = null;
function cleanPage() {
  if (!PENDING) { get("pending").then(p => { PENDING = p; render(); }); return `<p class="sub">Loading…</p>`; }
  const rows = PENDING.map(p => {
    const what = p.kind === "folder" ? "Move them out of the folder…" : p.kind === "photos" || p.kind === "library" ? "Add them to an album in Photos…" : "Mark them in Lightroom…";
    return `<tr><td><b>${esc(p.name)}</b> <span class="sub">${KIND[p.kind]} · ${esc(p.place)}</span></td>
      <td class="r num">${num(p.here)}<div class="sub">${bytes(p.here_bytes)}</div></td>
      <td class="r num">${p.elsewhere ? num(p.elsewhere) : "–"}</td><td class="r num">${p.missing ? `<span class="warnt">${num(p.missing)}</span>` : "–"}</td>
      <td class="r num">${p.done ? num(p.done) : "–"}${p.shared ? `<div class="sub warnt" title="Another source (a Lightroom catalog, a folder around it) keeps the same file: it stays where it is. Discard it there too, or keep it here.">${num(p.shared)} left in place</div>` : ""}</td>
      <td class="r">${p.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.clean('${p.source}', '${p.kind}')">${what}</button>` : ""}</td></tr>`;
  }).join("");
  return `<h2>Discarded photos and videos</h2>
    <div class="tw">${PENDING.length ? `<table><tr><th>Source</th><th class="r">Here, to do</th><th class="r">Elsewhere</th><th class="r">Missing</th><th class="r">Done</th><th></th></tr>${rows}</table>`
      : `<div class="empty">Nothing discarded yet.</div>`}</div>
    <p class="sub"><b>Here</b>: on this Mac or a connected drive. <b>Elsewhere</b>: on another Mac (do it there after Sync) or on a drive that is not connected.
    <b>Missing</b>: should be here but the file is gone; refreshing the folder tidies the catalog.
    Nothing is deleted: folder photos are moved to a folder you choose (by date), Photos and Lightroom photos are put in an album, collection or keyword for you to delete there.</p>
    <h2>Export</h2><div class="card">Copy the photos into one folder, arranged by date (YYYY/MM/DD). Only photos this Mac can reach are copied; Photos library originals are downloaded from iCloud when needed.
      <div class="btns"><button onclick="actions.exportPhotos(false)">Export all not discarded…</button><button onclick="actions.exportPhotos(true)">Export only kept…</button></div></div>`;
}

// ---------- help ----------

function helpPage() {
  return `<div class="card" style="margin-top:14px;max-width:860px">
    <p><b>Photos.</b> Your folders and Photos libraries (names, sizes, dates); no picture is opened.
    <b>Lightroom.</b> Your Lightroom Classic catalogs: they are read (only the .lrcat, not the drives) and matched to the folders' photos, both ways, as soon as either is added.</p>
    <p><b>Backup Manager keeps the files.</b> Its drives and Mac folders are the folders here, with the files it listed: nothing is listed twice, and what PhotoCatalog moves is reported to it.
    PhotoCatalog keeps the rest: fingerprints, details, decisions, what the Lightroom catalogs and Photos libraries say. Choose what to include on the Photos tab. After moving files in Finder, scan in Backup Manager.
    Moving files on a drive makes its backup copy differ: Backup Manager shows it, and you update the copy.</p>
    <p><b>Videos.</b> Duplicates → Videos lists videos of exactly the same size. Clean compares their content before it moves one. Videos in Final Cut libraries are only shown.</p>
    <p><b>Duplicates.</b> <b>1. Prepare & find</b>: Prepare opens each photo once to read its details and make its fingerprints (stop and continue any time), then Find groups photos by the signals you choose. <b>2. Review</b> shows each group side by side (differences in red): keep or discard,
    one by one, or with a flow: rules applied in order, saved as presets. <b>3. Clean</b> does something with the discards, never deleting them.</p>
    <p><b>Several Macs.</b> The catalog is a branch of your private data repository (folder ${esc(S?.data_folder)}); <b>Sync</b> commits, pulls and pushes.
    Every Mac has a name you choose (<b>PhotoCatalog → This Mac's Name…</b>; kept in <code>/Users/Shared/.machine-name</code>, shared with your other apps, never synced).
    Each source belongs to the Mac it was added on, or to an external drive. Photos on another Mac show where they are and can be decided on anywhere;
    only their own Mac lists them, prepares them, shows them and moves them. A Mac that replaces an old one can take its name, and with it its sources.</p>
    <p><b>Lightroom catalogs</b> also shows whether every folder photo is in a catalog: in none (Add to Photos, or add its folder in Lightroom), in one, or in more than one
    (copies to tidy in Review, or one file that several catalogs list). A folder photo that a catalog lists is one photo: discarding it moves the file away and
    marks it in the catalog (a collection or keyword), so you remove it in Lightroom. PhotoCatalog changes a catalog only with Lightroom closed, and asks you to back it up first.</p>
    <p><b>Photos library.</b> Read through macOS (allow access in System Settings → Privacy & Security → Photos). Photos kept only in iCloud are compared by their preview when the Mac has one.</p>
    <p class="sub">PhotoCatalog ${esc(S?.version)} · <a href="javascript:void(0)" onclick="actions.checkUpdate(true)">check for updates</a></p></div>`;
}

// ---------- actions ----------

window.actions = {
  sync: () => act(() => post("sync"), r => r.message),
  discardLocal: () => { if (confirm("Take GitHub's version of the catalog?\n\nThis Mac's changes not synced yet (sources, decisions, groups) are dropped from the catalog. "
      + "They are kept as a git tag in the data folder, so they can be recovered. Your photos are not touched.")) act(() => post("discard-local"), r => r.message); },
  stop: () => post("job").then(load),
  add: kind => act(() => post("add", { kind }), r => r.cancelled ? "" : `Added ${r.name}.`),
  importSource: (id, kind) => act(() => post("import", { source: id })),
  remove: (id, name) => { if (confirm(`Remove ${name} from the catalog?\n\nIts photos, decisions and group places are forgotten by the catalog. The photos themselves are not touched.`)) act(() => post("remove", { source: id })); },
  relocate: id => act(async () => {
    const r = await post("relocate", { source: id });
    if (r.cancelled) return r;
    if (r.missing) alert(`${num(r.missing)} of the ${num(r.checked)} photos checked are not in the new place. Refresh ${r.name} to update the catalog.`);
    const ls = (r.lightroom || []).filter(l => l.here);
    if (ls.length) {
      const backup = await askBackup(ls.map(l => l.name), `${ls.map(l => `${num(l.photos)} of its photos`).join(", ")} ${ls.length > 1 ? "are" : "are"} in <span class="mono">${esc(r.old)}</span>.
        Its folders there will point to <span class="mono">${esc(r.new)}</span>, so Lightroom finds them (as its <i>Find Missing Folder</i> does), and PhotoCatalog matches them again.`);
      if (backup != null) await post("lightroom-move", { source: id, old: r.old, catalogs: ls.map(l => l.source), backup });
      else r.skipped = ls.map(l => l.name);
    }
    return r;
  }, r => r?.cancelled ? "" : `${r.name} now points to its new place; nothing was listed again.`
    + (r.skipped ? ` ${r.skipped.join(", ")} still point${r.skipped.length > 1 ? "" : "s"} to the old place: its photos there are in no folder until Lightroom finds them.` : "")),
  twinCopy: (t, on) => act(() => post("lightroom-copy", { source: t.source, dir: t.dir, catalog: t.catalog, path: t.path, copy: on })),
  twinMove: t => act(async () => {
    const backup = await askBackup([t.name], `${esc(t.name)} lists ${num(t.files)} photos at <span class="mono">${esc(t.path)}</span>, where they no longer are.
      That folder will point to <span class="mono">${esc(t.folder)}</span>, so Lightroom finds them there (as its <i>Find Missing Folder</i> does), and PhotoCatalog matches them.
      Only do this if the folder was moved: if both places still have the files, it is a copy.`);
    if (backup == null) return { cancelled: true };
    return post("lightroom-move", { source: t.source, old: t.path, new: t.folder, catalogs: [t.catalog], backup });
  }, r => r?.cancelled ? "" : `${t.name} now points to ${t.folder}.`),
  chooseBM: () => act(() => post("shared/choose")),
  retryBM: () => act(() => post("shared/retry")),
  showTree: async () => { SHOW_TREE = !SHOW_TREE; if (SHOW_TREE) await loadTree(); render(); },
  openDir: async (source, dir) => { const k = source + "|" + dir; if (TOPEN.has(k)) TOPEN.delete(k); else { TOPEN.add(k); TREE[k] = await post("shared/folders", { source, dir }).catch(() => []); } render(); },
  include: (source, dir, on) => act(() => post("shared/include", { source, dir, on })),
  readFound: (paths, kind) => act(() => post("found", { paths: paths || FOUND.filter(f => f.kind === kind && f.here && !f.source && !f.backup).map(f => f.path) })),
  video: async (id, action) => { ERR = ""; try { await post("videos/decide", { id, action: action || null }); } catch (e) { ERR = e.message; }
    // the set stays on the page while it is decided
    const y = window.scrollY, r = await post("videos", { ...VOPT, settled: true, find: "", place: "", limit: 1 }).catch(() => null);
    for (const s of VID.sets) for (const c of s.copies) if (c.id === id && !ERR) c.decision = action || null;
    if (r) Object.assign(VID, { extra: r.extra, discards: r.discards, discard_bytes: r.discard_bytes });
    render(); window.scrollTo(0, ERR ? 0 : y); },
  movePlace: (from, to) => { if (from == null || from === to) return; const [p] = VORDER.splice(from, 1); VORDER.splice(to, 0, p); DRAG = null; render(); },
  keepFirst: () => act(() => post("videos/keep-first", { order: VORDER }), r => `${num(r.discarded)} videos discarded (${bytes(r.bytes)}), ${num(r.kept)} kept. Nothing is moved until you Clean.`),
  clearVideos: () => act(() => post("videos/clear"), r => `${num(r.cleared)} decisions undone.`),
  addPath: path => act(() => post("add", { kind: "folder", path }), r => `Added ${r.name}: its photos are listed.`),
  rename: (id, name) => { const n = prompt("Name of the source", name); if (n) act(() => post("rename-source", { source: id, name: n })); },
  find: prepare => act(() => post("find", { signals: FIND.signals, logic: FIND.logic, keep_resolved: FIND.keep, prepare: !!prepare })),
  prepare: () => act(() => post("prepare")),
  open: async id => {
    ACTIVE = id;
    try { DETAIL = await get("group/" + id); } catch (e) { ERR = e.message; }
    document.querySelectorAll(".gi").forEach(el => el.classList.toggle("on", el.getAttribute("onclick") === `actions.open(${id})`));
    $("detail").innerHTML = detailHtml(); $("detail").scrollTop = 0;
  },
  decide: async (ids, action) => {
    try { S.stats = await post("decide", { ids, action }); } catch (e) { ERR = e.message; }
    for (const p of DETAIL?.photos || []) if (ids.includes(p.id)) p.decision = action;
    // again from the app: what is left, the catalogs, and which discards stay in place depend on the decisions
    if (ACTIVE) DETAIL = await get("group/" + ACTIVE).catch(() => DETAIL);
    const g = GROUPS.find(x => x.id === ACTIVE);
    if (g && DETAIL) { g.discards = DETAIL.photos.filter(p => p.decision === "discard").length; g.left = DETAIL.left; g.catalogs = DETAIL.catalogs; }
    const scroll = $("glist")?.scrollTop, dscroll = $("detail")?.scrollTop;
    render(); if ($("glist")) $("glist").scrollTop = scroll; if ($("detail")) $("detail").scrollTop = dscroll;
  },
  // not duplicates: keep all for good and go on to the next group of the list (undo: list it again)
  accept: async (id, undo) => {
    const before = visible(), i = before.findIndex(g => g.id === id);
    try { S.stats = await post("accept", { group: id, undo: !!undo }); GROUPS = await get("groups"); } catch (e) { ERR = e.message; render(); return; }
    const after = visible(), next = undo ? id : (after.find(g => before.findIndex(x => x.id === g.id) > i) || after[after.length - 1])?.id;
    const scroll = $("glist")?.scrollTop;
    if (next != null) { ACTIVE = next; DETAIL = await get("group/" + next).catch(() => null); } else { ACTIVE = null; DETAIL = null; }
    render(); if ($("glist")) $("glist").scrollTop = scroll;
  },
  toggleSignal: k => { FILT.has(k) ? FILT.delete(k) : FILT.add(k); saveFlow(); render(); },
  addStep: async () => {
    const d = DRAFT, st = { action: d.action };
    if (d.action === "prefer_field") {
      Object.assign(st, { field: d.field, op: d.op, negate: d.negate });
      if (!NO_VALUE.includes(d.op)) { const v = ($("draftval")?.value || "").trim(); if (!v) { ERR = "Type a value for the rule."; return render(); } st.value = v; }
    }
    if (d.action === "prefer_formula") Object.assign(st, { value: ($("draftformula")?.value || "").trim(), negate: d.negate });
    try { await post("check-step", st); } catch (e) { ERR = e.message; return render(); }
    ERR = "";
    if (EDIT != null && EDIT < FLOW.steps.length) FLOW.steps = FLOW.steps.map((x, j) => j === EDIT ? st : x);
    else FLOW.steps = [...FLOW.steps, st];
    EDIT = null; RESULT = null; if (d.action === "prefer_formula") DRAFT.formula = ""; saveFlow(); render();
  },
  // Puts a rule in the editor below the rules; saving it replaces the rule in its place.
  editStep: i => {
    const st = FLOW.steps[i]; if (!st || !editable(st)) return;
    DRAFT = { ...DRAFT, action: st.action, negate: !!st.negate };
    if (st.action === "prefer_field") Object.assign(DRAFT, { field: st.field, op: st.op, value: st.value || "" });
    if (st.action === "prefer_formula") DRAFT.formula = st.value || "";
    EDIT = i; ERR = ""; render();
  },
  cancelEdit: () => { EDIT = null; ERR = ""; render(); },
  removeStep: i => { FLOW.steps = FLOW.steps.filter((_, j) => j !== i); EDIT = EDIT === i ? null : EDIT != null && EDIT > i ? EDIT - 1 : EDIT; RESULT = null; saveFlow(); render(); },
  moveStep: (from, to) => {
    if (from == null || to < 0 || to >= FLOW.steps.length || from === to) return;
    const st = [...FLOW.steps], [x] = st.splice(from, 1); st.splice(to, 0, x);
    if (EDIT != null) { const ix = [...FLOW.steps.keys()], [e] = ix.splice(from, 1); ix.splice(to, 0, e); EDIT = ix.indexOf(EDIT); }
    FLOW.steps = st; DRAG = null; RESULT = null; saveFlow(); render();
  },
  runFlow: async () => {
    const groups = visible(true).map(g => g.id);
    try { ERR = ""; RESULT = await post("flow", { steps: FLOW.steps, groups, replace: FLOW.replace, finish: FLOW.finish, name: FLOW.name }); }
    catch (e) { ERR = e.message; RESULT = null; }
    [GROUPS, S] = await Promise.all([get("groups"), get("state")]);
    if (ACTIVE) DETAIL = await get("group/" + ACTIVE).catch(() => null);
    render();
  },
  loadPreset: name => {
    const p = presetOf(name);
    if (!p) { FLOW = { name: "", steps: [], replace: true, finish: true }; }
    else { FLOW = { name, steps: p.steps, replace: p.replace, finish: p.finish }; FILT = new Set(p.signals); ONLY_VIDEO = p.video; ONLY_HERE = p.here; ACROSS = p.drives; ONLY_CATS = p.catalogs; }
    EDIT = null; RESULT = null; saveFlow(); render();
  },
  savePreset: async asNew => {
    let name = FLOW.name;
    if (asNew || !name) { name = (prompt("Name of the preset", FLOW.name || "") || "").trim(); if (!name) return; }
    if (PRESETS.some(p => p.name === name && p.presets)) { ERR = `“${name}” is already the name of a sequence.`; return render(); }
    if (asNew && name !== FLOW.name && PRESETS.some(p => p.name === name) && !confirm(`Replace the preset “${name}”?`)) return;
    try { ERR = ""; await post("presets", currentPreset(name)); FLOW.name = name; saveFlow(); MSG = `Preset “${name}” saved.`; PRESETS = await get("presets"); }
    catch (e) { ERR = e.message; }
    render();
  },
  deletePreset: async () => {
    if (!FLOW.name || !confirm(`Delete the preset “${FLOW.name}”? The flow stays here, not saved.`)) return;
    try { await post("presets", { name: FLOW.name, steps: [], deleted: true }); FLOW.name = ""; saveFlow(); PRESETS = await get("presets"); } catch (e) { ERR = e.message; }
    render();
  },
  addSeq: () => { const n = SEQPICK || FLOWS()[0]?.name; if (!n) return; SEQ.presets = [...SEQ.presets, n]; SEQRESULT = null; saveFlow(); render(); },
  removeSeq: i => { SEQ.presets = SEQ.presets.filter((_, j) => j !== i); SEQRESULT = null; saveFlow(); render(); },
  moveSeq: (from, to) => {
    if (from == null || to < 0 || to >= SEQ.presets.length || from === to) return;
    const l = [...SEQ.presets], [x] = l.splice(from, 1); l.splice(to, 0, x);
    SEQ.presets = l; DRAG = null; SEQRESULT = null; saveFlow(); render();
  },
  editPreset: name => { actions.loadPreset(name); MODE = "flow"; saveFlow(); render(); },
  runSeq: async () => {
    const flows = FLOWS(), runs = [];
    for (const n of SEQ.presets) { const p = flows.find(x => x.name === n); runs.push(p ? { steps: p.steps, groups: groupsFor(p).map(g => g.id), finish: !!p.finish } : { steps: [], groups: [], finish: false }); }
    try { ERR = ""; SEQRESULT = await post("flow", { runs, replace: SEQ.replace, name: SEQ.name }); } catch (e) { ERR = e.message; SEQRESULT = null; }
    [GROUPS, S] = await Promise.all([get("groups"), get("state")]);
    if (ACTIVE) DETAIL = await get("group/" + ACTIVE).catch(() => null);
    render();
  },
  loadSeq: name => {
    const p = SEQS().find(x => x.name === name);
    SEQ = p ? { name, presets: [...p.presets], replace: p.replace !== false } : { name: "", presets: [], replace: true };
    SEQRESULT = null; saveFlow(); render();
  },
  saveSeq: async asNew => {
    let name = SEQ.name;
    if (asNew || !name) { name = (prompt("Name of the sequence", SEQ.name || "") || "").trim(); if (!name) return; }
    const other = PRESETS.find(p => p.name === name);
    if (other && !other.presets) { ERR = `“${name}” is already the name of a preset.`; return render(); }
    if (asNew && name !== SEQ.name && other && !confirm(`Replace the sequence “${name}”?`)) return;
    try { ERR = ""; await post("presets", { name, steps: [], presets: SEQ.presets, replace: SEQ.replace }); SEQ.name = name; saveFlow(); MSG = `Sequence “${name}” saved.`; PRESETS = await get("presets"); }
    catch (e) { ERR = e.message; }
    render();
  },
  deleteSeq: async () => {
    if (!SEQ.name || !confirm(`Delete the sequence “${SEQ.name}”? Its presets stay.`)) return;
    try { await post("presets", { name: SEQ.name, steps: [], deleted: true }); SEQ.name = ""; saveFlow(); PRESETS = await get("presets"); } catch (e) { ERR = e.message; }
    render();
  },
  resetDecisions: () => {
    const gs = visible(true), all = gs.length === GROUPS.length, out = S.stats.discard_outside;
    if (confirm(`Clear the decisions of ${all ? `all ${num(gs.length)} groups${out ? `, and the ${num(out)} discards of photos in no group` : ""}` : `the ${num(gs.length)} groups that share the chosen signals`}?\n\nDiscards already handled (moved, added to an album) keep theirs.`))
      act(() => post("reset-decisions", all ? {} : { groups: gs.map(g => g.id) })).then(() => { RESULT = null; if (ACTIVE) actions.open(ACTIVE); });
  },
  reveal: id => act(() => post("reveal", { id })),
  clean: async (id, kind) => {
    let body = { source: id };
    const pend = PENDING?.find(p => p.source === id), lr = Object.entries(pend?.lightroom || {});
    if (kind === "folder" && lr.length) {
      const d = await dialog({ title: "Discards that Lightroom lists", html: `<p>${lr.map(([n, c]) => `${num(c)} in <b>${esc(n)}</b>`).join(", ")}.
          They are moved away like the others, and marked in the catalog first so you can remove them in Lightroom (it then shows them as missing).</p>`,
        input: { label: "Put them in this collection (or keyword:NAME for a keyword)", value: "PhotoCatalog Discards" },
        buttons: [{ label: "Cancel", value: null }, { label: "Continue", value: "go", primary: true }] });
      if (!d.value || !d.input) return;
      if (d.input.startsWith("keyword:")) { body.mode = "keyword"; body.name = d.input.slice(8).trim(); } else body.name = d.input;
      const b = await askBackup(lr.map(([n]) => n), `the discards are put in ${body.mode === "keyword" ? "the keyword" : "the collection"} “${esc(body.name)}”.`);
      if (b == null) return; body.backup = b;
    }
    if (kind === "photos" || kind === "library") {
      const n = prompt((kind === "library" ? "This library must be the System Photo Library in Photos while this runs.\n\n" : "")
        + "Add the discards to this album in Photos (created if needed):", "PhotoCatalog Discards"); if (!n) return; body.name = n;
    }
    if (kind === "lightroom") {
      const c = prompt("Mark the discards in Lightroom (quit Lightroom first).\n\nType a collection name, or keyword:NAME for a keyword:", "PhotoCatalog Discards"); if (!c) return;
      if (c.startsWith("keyword:")) { body.mode = "keyword"; body.name = c.slice(8).trim(); } else body.name = c;
      const b = await askBackup([pend?.name || "the catalog"], `the discards are put in ${body.mode === "keyword" ? "the keyword" : "the collection"} “${esc(body.name)}”.`);
      if (b == null) return; body.backup = b;
    }
    PENDING = null; act(() => post("clean", body));
  },
  pickDir: (sid, dir, on) => { const s = PICK[sid] = PICK[sid] || new Set(); on ? s.add(dir) : s.delete(dir); render(); },
  pickAll: (sid, on) => { const l = COVER.loose.find(x => x.source === sid); PICK[sid] = new Set(on ? l.folders.slice(0, MAX_DIRS).map(f => f.dir) : []); render(); },
  revealDir: (sid, dir) => act(() => post("reveal-folder", { source: sid, dir })),
  addToPhotos: (sid, chosen) => {
    const l = COVER.loose.find(x => x.source === sid), dirs = chosen ? [...(PICK[sid] || [])] : null;
    const n = chosen ? l.folders.filter(f => PICK[sid].has(f.dir)).reduce((a, f) => a + f.photos, 0) : l.photos;
    const album = prompt(`Add ${num(n)} photos of ${l.name} to this account's Photos library (${S.user} on ${S.machine})?\n\n`
      + "Photos copies them in (and to iCloud, if it is on); the files here are not touched. They are also put in this album:", "Added by PhotoCatalog");
    if (album == null) return;
    delete PICK[sid];
    act(() => post("add-to-photos", { source: sid, dirs, album }));
  },
  // Lightroom can't be asked to import: open it, with the folders in Finder (drag them onto it) and their paths on the clipboard.
  addInLightroom: async sid => {
    const l = COVER.loose.find(x => x.source === sid), pick = PICK[sid], dirs = pick?.size ? [...pick] : null;
    const n = dirs ? l.folders.filter(f => pick.has(f.dir)).reduce((a, f) => a + f.photos, 0) : l.photos, nf = dirs ? dirs.length : l.folders.length;
    const cats = (LRV || []).filter(c => c.here);
    const d = await dialog({ title: "Add in Lightroom", html: `<p>${num(n)} photos in ${num(nf)} folder${nf === 1 ? "" : "s"} of <b>${esc(l.name)}</b>. PhotoCatalog can't import into Lightroom itself:
        it opens Lightroom, shows ${nf === 1 ? "the folder" : "the folders"} in Finder and copies ${nf === 1 ? "its path" : "their paths"}. Then, in Lightroom:</p>
        <ol style="margin:0 0 0 18px;padding:0"><li>Drag ${nf === 1 ? "the folder" : "each folder"} from Finder onto Lightroom (or <b>File → Import Photos and Video…</b> and choose it on the left).</li>
        <li>At the top of the import window choose <b>Add</b>: the files stay where they are.</li><li>Click <b>Import</b>.</li></ol>
        <p class="sub">Then click <b>Read again</b> on the catalog here: the photos count as catalogued.</p>`,
      select: cats.length ? { label: "Open this catalog in Lightroom", options: [...cats.map(c => ({ value: c.source.id, label: c.source.name })), { value: "", label: "The one Lightroom opens" }] } : null,
      buttons: [{ label: "Cancel", value: null }, { label: "Open Lightroom", value: "go", primary: true }] });
    if (!d.value) return;
    act(() => post("lightroom-open", { source: sid, dirs, catalog: d.select || null }),
      r => `Lightroom is opening${r.catalog ? ` on ${r.catalog}` : ""}; ${r.folders === 1 ? "the folder is" : `the ${num(r.folders)} folders are`} in Finder and on the clipboard. After the import, click Read again on the catalog.`);
  },
  reviewMulti: () => {
    FILT = new Set(["phash"]); ONLY_VIDEO = false; ONLY_HERE = false; ACROSS = false; ONLY_CATS = true; saveFlow();
    location.hash = "#/review";
  },
  exportPhotos: keptOnly => act(() => post("export", { kept_only: keptOnly })),
  checkUpdate: async verbose => {
    try { UPDATE = await get("update"); } catch (e) { UPDATE = null; }
    if (verbose) MSG = UPDATE?.error ? "Could not check for updates: " + UPDATE.error : UPDATE?.newer ? "" : `PhotoCatalog ${UPDATE?.current} is up to date.`;
    render();
  },
  installUpdate: () => act(() => post("update/install"), "Installing… PhotoCatalog restarts by itself."),
};

Promise.all([get("fields").then(f => { FIELDS = f; }), loadFlow()]).finally(() => { load(); actions.checkUpdate(false); post("fetch").then(load).catch(() => {}); });
