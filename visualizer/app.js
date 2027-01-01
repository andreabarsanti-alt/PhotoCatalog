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

const SIGNALS = ["phash", "fuzzy", "dims", "date", "type", "size", "name", "samename", "blank"];
const SIG = { phash: "pHash", fuzzy: "Fuzzy", dims: "Dims", date: "Date", type: "Type", size: "Size", name: "Name", samename: "File name", blank: "Blank" };
const SIG_HELP = { phash: "the same picture (perceptual hash)", fuzzy: "nearly the same picture (light edits, other compression)",
  dims: "same width and height (either way round)", date: "same capture date and time, to the second", type: "same file type", size: "same file size",
  name: "same file name and capture minute", samename: "same file name, whatever the date (many different photos share one: confirm with pHash)", blank: "nearly uniform pictures (black frames, blank scans)" };
// a catalog's kind, and what else to know of it
const kindPill = c => `<span class="pill">${KIND[c.kind]}</span>${c.zip ? ` <span class="pill warn" title="PhotoCatalog never changes it">zipped, read only</span>` : ""}`;
const KIND = { local: "Local catalog", folder: "Folder", lightroom: "Lightroom catalog", library: "Photos library", photos: "System Photos library", finalcut: "Final Cut" };

// A dialog over the page: resolves with { value: the button's value (null: cancelled), input: the text typed }.
function dialog({ title, html, input, select, buttons }) {
  return new Promise(done => {
    const box = document.createElement("div"); box.className = "dlg";
    box.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,.45);display:flex;align-items:center;justify-content:center;z-index:50";
    box.innerHTML = `<div class="card" style="max-width:560px;width:90%;box-shadow:0 10px 40px rgba(0,0,0,.35)"><h2 style="margin:0 0 8px">${esc(title)}</h2>
      <div>${html}</div>${input ? `<div style="margin-top:10px"><label class="sub">${esc(input.label)}</label><input type="text" id="dlgin" style="width:100%;margin-top:4px" value="${esc(input.value || "")}" list="dlglist"><datalist id="dlglist">${(input.suggest || []).map(v => `<option value="${esc(v)}">`).join("")}</datalist></div>` : ""}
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
// the catalogs, and apart the hidden ones (only their own page works on them); the one open: what it says of itself, its folders, the photos shown and those chosen
let CATS = [], HIDDEN = [], OPEN = null, CT = { dir: "", kids: {}, open: new Set(), filter: "", page: null, limit: 120, pick: new Set() };
// the catalogs Duplicates works on (none chosen: all)
let SCOPE = [], PLACES = [];      // the catalogs and the drives (or Macs) Duplicates works on: [] all, [NONE] none; SCOPE [EVERY]: all photos, also those in no catalog
const NONE = "none", EVERY = "everything", isScope = id => id === NONE || id === EVERY || CATS.some(c => c.id === id);
let FOLD = { cats: false, places: true, hidden: false, lightroom: false, library: false };      // the lists that are open
// the kind of catalogs the Catalogs tab lists ("": all); only what is shown there
let CKIND = "";
const CKINDS = [["lightroom", "Lightroom", ["lightroom"]], ["photos", "Photos", ["library", "photos"]], ["finalcut", "Final Cut", ["finalcut"]], ["local", "Local", ["local"]]];
// Explore: what can be searched (from the app), what is asked, the photos found
let XF = null, XQ = { filters: {}, catalogs: [], sort: "newest" }, XR = null, XERR = "", XSEQ = 0, XTIMER = null;
let VID = null, VOPT = { place: "", find: "", settled: false, limit: 100 }, VORDER = null;
let S = null, JOB = null, ERR = "", MSG = "", UPDATE = null, POLL = null;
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
function saveFlow() { post("draft", { ...FLOW, signals: [...FILT], video: ONLY_VIDEO, here: ONLY_HERE, drives: ACROSS, catalogs: ONLY_CATS, mode: MODE, seq: SEQ, scope: SCOPE, places: PLACES, fold: FOLD, ckind: CKIND }).catch(() => {}); }
async function loadFlow() {
  try {
    const d = await get("draft"); if (!d) return;
    FLOW = { name: d.name || "", steps: d.steps || [], replace: d.replace !== false, finish: d.finish !== false };
    FILT = new Set(d.signals || []); ONLY_VIDEO = !!d.video; ONLY_HERE = !!d.here; ACROSS = !!d.drives; ONLY_CATS = !!d.catalogs;
    SCOPE = d.scope || []; PLACES = d.places || []; FOLD = { ...FOLD, ...d.fold }; CKIND = d.ckind || "";
    MODE = d.mode === "seq" ? "seq" : "flow"; if (d.seq) SEQ = { name: d.seq.name || "", presets: d.seq.presets || [], replace: d.seq.replace !== false };
  } catch (e) { }
}

async function load() {
  try {
    let all; [S, all, JOB] = await Promise.all([get("state"), get("catalogs"), get("job")]);
    CATS = all.filter(c => !c.hidden); HIDDEN = all.filter(c => c.hidden);
    SCOPE = SCOPE.filter(isScope);
    if (route() === "review") {
      [GROUPS, PRESETS] = await Promise.all([get("groups"), get("presets")]);
      if (ACTIVE != null) DETAIL = GROUPS.some(g => g.id === ACTIVE) ? await get("group/" + ACTIVE) : null;     // a check may have split it
    }
    if (route() === "clean") PENDING = null;
    if (route() === "catalogs") { FOUND = await get("found"); SH = await post("shared/view"); COVER = null; }
    if (route() === "catalog") await loadCatalog();
    if (route() === "finalcut") {
      const path = fcPath(); if (FC && FC.path !== path) { FC = null; FCPICK = new Set(); FCOPEN = new Set(); FCALL = false; FCOUT = null; render(); }
      const r = await post("finalcut", { path });
      if (route() === "finalcut" && fcPath() === path) { FC = r; const off = fcOffered(r); FCPICK = new Set([...FCPICK].filter(p => off.has(p)));
        // after the page: it looks through all the videos
        if (r.here) post("finalcut/outside", { path }).then(o => { if (FC?.path === path) { FCOUT = o; if (route() === "finalcut" && !document.querySelector(".dlg")) render(); } }).catch(() => {}); }
    }
    if (route() === "explore") { XF = XF || await get("explore"); XQ.catalogs = XQ.catalogs.filter(isScope); XV = {}; await Promise.all([explore(false, true), xSuggest()]); }
    if (route() === "files") {
      const id = filesDrive(), other = FOTHER; if (FD && (FD.id || "") !== id) FD = null;
      const r = id ? await post("file-duplicates/drive", { drive: id, other: FOTHER, limit: FLIMIT }) : { rows: await post("file-duplicates", {}) };
      if (route() === "files" && filesDrive() === id && other === FOTHER) FD = r;
    }
    if (route() === "videos") { const was = J(chosen()), r = await post("videos", { ...VOPT, catalogs: chosen() }); if (was === J(chosen()) || !VID) VID = r; }
    if (route() === "find") { const sc = SCOPE, r = await post("readiness", { catalogs: sc }); if (sc === SCOPE || !READY) READY = r; }
    ERR = "";
  } catch (e) { ERR = e.message; }
  render();
  watchJob();
}
window.onDataChanged = () => load();
// Automatic Sync: its status, drawn alone; and whether the catalog can be read again now (not while typing, in a dialog, in Review, or with photos chosen).
window.onSync = s => { if (!S) return; S.sync = s; if ($("syncline")) $("syncline").innerHTML = syncLine(); if ($("syncalert")) $("syncalert").innerHTML = syncAlert(); };
window.canReload = () => { const a = document.activeElement;
  return !document.querySelector(".dlg") && !(a?.matches("input[type=text], input[type=search], input:not([type]), textarea") && a.value) && !(route() === "review" && ACTIVE != null) && !(route() === "videos" && routeId() === "review") && EDIT == null && DRAG == null
    && !(route() === "explore" && XR && xCount()) && !(route() === "catalog" && CT.pick.size); };
function syncLine() {
  const g = S?.sync || {}, t = !g.repo ? "not a git checkout" : [g.changes ? `${g.changes} unsaved` : "", g.ahead ? `${g.ahead} to push` : "", g.behind ? `${g.behind} to pull` : ""].filter(Boolean).join(" · ") || "up to date";
  const more = g.waiting ? "changes came in from another Mac: shown when you finish here, or with Sync" : g.error ? "automatic Sync: " + g.error : g.note;
  return esc(t) + (more ? `<br><small>${esc(more)}</small>` : "");
}
const syncAlert = () => S?.sync?.alert ? `<div class="msg">${esc(S.sync.alert)}</div>` : "";
window.addEventListener("hashchange", () => { ACTIVE = null; DETAIL = null; ERR = ""; load(); });

function route() { const r = (location.hash.replace(/^#\/?/, "").split("/")[0]) || "catalogs"; return ["sources", "photos", "lightroom"].includes(r) ? "catalogs" : r; }
const routeId = () => location.hash.split("/")[2] || "";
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
  catch (e) { ERR = e.message; }
  finally { const err = ERR; await load(); if (err && !ERR) { ERR = err; render(); } }      // reading everything again does not hide what went wrong
}

// ---------- frame ----------

// Duplicates: photos or videos first, then the same three steps.
const videoRoute = () => route() === "videos" || (route() === "clean" && routeId() === "videos");
function stepsBar(r) {
  const vid = videoRoute(), step = r === "clean" ? "clean" : r === "review" || routeId() === "review" ? "review" : "find";
  const to = (v, s) => s === "clean" ? `#/clean/${v ? "videos" : "photos"}` : v ? (s === "review" ? "#/videos/review" : "#/videos") : `#/${s}`;
  const st = (s, n, t) => `<a href="${to(vid, s)}" class="${step === s ? "on" : ""}"><b>${n}</b> ${t}</a>`, kind = (v, t) => `<a href="${to(v, step)}" class="${vid === v ? "on" : ""}">${t}</a>`;
  return `<nav class="steps">${kind(false, "Photos")}${kind(true, "Videos")}<span style="margin:0 10px">|</span>${st("find", 1, "Find")}<span>›</span>${st("review", 2, "Review")}<span>›</span>${st("clean", 3, "Clean & export")}</nav>`;
}

function header() {
  const tab = (r, t) => `<a href="#/${r === "catalogs" ? "" : r}" class="${route() === r || (r === "catalogs" && ["catalog", "finalcut"].includes(route())) || (r === "find" && DUP.includes(route())) ? "on" : ""}">${t}</a>`;
  return `<div class="head"><div class="top">
      <div><h1>PhotoCatalog</h1><div class="sub">This Mac: <b>${esc(S?.machine)}</b> · ${esc(S?.user)} · ${headCounts()}</div></div>
      <div class="sync"><span id="syncline">${syncLine()}</span><button onclick="actions.sync()" ${S?.busy ? "disabled" : ""}>⇅ Sync</button>
        <button onclick="actions.discardLocal()" ${S?.busy ? "disabled" : ""} title="Drop this Mac's changes not synced and take GitHub's version">Discard this Mac's changes…</button></div>
    </div>
    <div id="syncalert">${syncAlert()}</div>
    ${UPDATE?.newer ? `<div class="job">PhotoCatalog ${esc(UPDATE.latest)} is available (you have ${esc(UPDATE.current)}). <button class="primary" onclick="actions.installUpdate()">Download & Install</button></div>` : ""}
    <nav class="tabs">${tab("catalogs", "Catalogs")}${tab("explore", "Explore")}${tab("files", "Duplicates (File)")}${tab("find", "Duplicates (Images)")}${tab("help", "Help")}</nav>
    ${ERR ? `<div class="msg">${esc(ERR)}</div>` : ""}${MSG ? `<div class="job">${esc(MSG)} <a href="javascript:void(0)" onclick="MSG='';render()">✕</a></div>` : ""}
    <div id="jobbox">${jobBlock()}</div></div>`;
}

const plural = (x, w) => `${num(x)} ${w}${x === 1 ? "" : "s"}`;
function headCounts() { return `${plural(S?.stats?.photos ?? 0, "photo")} in ${plural(CATS.length, "catalog")}`; }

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
  const page = !S ? "" : r === "find" ? findPage() : r === "review" ? reviewPage() : r === "videos" ? videosPage() : r === "clean" ? cleanPage() : r === "help" ? helpPage() : r === "catalog" ? catalogPage() : r === "finalcut" ? finalCutPage() : r === "explore" ? explorePage() : r === "files" ? filesPage() : catalogsPage();
  const body = S && DUP.includes(r) ? stepsBar(r) + (r === "find" || (r === "videos" && routeId() !== "review") ? scopeBar() + (r === "videos" ? driveBar() : "") : "") + page : page;
  // drawing the page again (a task ended, a Sync) does not interrupt typing
  const el = document.activeElement, typing = $("app").contains(el) && el.id && el.matches("input[type=text], input[type=search]") ? [el.id, el.selectionStart, el.selectionEnd] : null;
  $("app").innerHTML = header() + body;
  if (typing && $(typing[0])) { $(typing[0]).focus(); $(typing[0]).setSelectionRange(typing[1], typing[2]); }
  if (r === "review") afterReview();
  document.querySelectorAll("[data-part='1']").forEach(c => { c.indeterminate = true; });
}

// ---------- catalogs ----------

const J = x => esc(JSON.stringify(x)), OFF = () => S.busy ? "disabled" : "";

// Lists to choose from, with an "All" row: [] is all, so that what is added later counts too; [NONE] is none.
let STIMER = null;
const chosen = () => [...SCOPE, ...PLACES.map(p => "place:" + p)];       // what a request takes: catalogs and drives
const ticked = (l, id) => !l.length || l.includes(id);
function tick(l, id, all) {
  if (id == null) return l.length ? [] : [NONE];
  const now = l.length ? l.filter(x => x !== NONE) : [...all], n = now.includes(id) ? now.filter(x => x !== id) : [...now, id];
  return !n.length ? [NONE] : all.every(x => n.includes(x)) ? [] : n;
}
// The same for catalogs, with "All photos" above them: it has them all, so a catalog unticked under it leaves the others.
const allCats = () => CATS;
// Explore also looks in the Final Cut libraries: together they are like one more catalog there
const xCats = () => XF?.finalcut ? [...CATS, { id: "finalcut", name: "Final Cut libraries", kind: "finalcut", photos: XF.finalcut }] : CATS;
const tickCat = (l, id, cats = CATS) => id === EVERY ? (l.includes(EVERY) ? [] : [EVERY]) : tick(l.includes(EVERY) ? [] : l, id, cats.map(c => c.id));
const chosenText = (names, of, what) => names.length === of ? `all ${plural(of, what)}` : !names.length ? `<span class="warnt">none chosen</span>` : `${num(names.length)} of ${plural(of, what)} · ${esc(names.join(", "))}`;
const fold = (k, title, html) => `<details class="pick" ${FOLD[k] ? "open" : ""} ontoggle="if (FOLD.${k} !== this.open) { FOLD.${k} = this.open; saveFlow(); }"><summary>${title}</summary>${html}</details>`;

const placeName = p => p.replace(/^(drive|this) /, m => m[0].toUpperCase() + m.slice(1));
// The drives (or Macs) of the videos. For photos the same choice is in the table of details and fingerprints (prepCard).
function driveBar() {
  const all = VID?.drives || [], on = all.filter(d => ticked(PLACES, d.place));
  if (all.length < 2) return "";
  const row = (id, name, checked, part, n) => `<tr><td><label class="ck"><input type="checkbox" ${checked ? "checked" : ""} data-part="${part ? 1 : 0}" onchange="actions.place(${id})"> ${name}</label></td><td class="r num">${n}</td></tr>`;
  return fold("places", `<b>Where</b>: ${chosenText(on.map(d => d.place), all.length, "drive")}`, `<div class="tw" style="margin-top:8px"><table><tr><th>Search on</th><th class="r">Videos</th></tr>
    ${row("null", "<b>All</b>", on.length > 0, on.length > 0 && on.length < all.length, "")}${all.map(d => row(J(d.place), esc(placeName(d.place)), ticked(PLACES, d.place), false, num(d.videos))).join("")}</table></div>`);
}

// What Duplicates (or Explore) works on: all the catalogs, those chosen, or all photos.
function scopeBar(chosen = SCOPE, action = "scope", CATS = allCats()) {
  if (!CATS.length) return "";
  const every = chosen.includes(EVERY); if (every) chosen = [];
  const on = CATS.filter(c => ticked(chosen, c.id));
  const row = (id, name, sub, checked, part, photos) => `<tr><td><label class="ck"><input type="checkbox" ${checked ? "checked" : ""} data-part="${part ? 1 : 0}" onchange="actions.${action}(${id})"> ${name}</label> ${sub}</td><td class="r num">${photos}</td></tr>`;
  return fold("cats", `<b>Look in</b>: ${every ? "all photos" : chosenText(on.map(c => c.name), CATS.length, "catalog")}`, `<div class="tw" style="margin-top:8px"><table>
    ${row(J(EVERY), "<b>All photos</b>", `<span class="sub">also those in no catalog</span>`, every, false, num(S.stats?.all_photos ?? 0))}
    ${row("null", "<b>All catalogs</b>", on.length < CATS.length ? `<span class="sub">${num(on.length)} of ${num(CATS.length)} chosen</span>` : "", on.length > 0, on.length > 0 && on.length < CATS.length, "")}
    ${CATS.map(c => row(J(c.id), esc(c.name), `${kindPill(c)} <span class="sub">${esc(c.place || "")}</span>`, ticked(chosen, c.id), false, num(c.photos))).join("")}</table></div>`);
}

// A photo in a grid (Catalogs, Explore). `pick`: chosen by a click ({ on, click }); `date`, `more`: html to show instead of the date taken, and below; `tip`: shown over it.
function photoCard(x, { pick, date, more = "", tip = "" } = {}) {
  const on = pick?.on;
  const tags = [x.status === "missing" ? `<span class="pill bad">missing</span>` : x.status === "unknown" ? `<span class="pill warn">not found</span>` : x.status === "unlisted" ? `<span class="pill warn">not listed</span>` : "",
    x.decision === "discard" ? `<span class="pill bad">discarded</span>` : "", x.others.length ? `<span class="pill" title="Also in ${esc(x.others.join(", "))}">+ ${esc(x.others.join(", "))}</span>` : "", more].join(" ");
  return `<div class="ph ${on ? "on" : ""}" title="${esc([x.path || x.name, tip].filter(Boolean).join("\n"))}" ${pick ? `onclick="${pick.click}"` : ""}>
      <div class="im">${x.here ? `<img loading="lazy" src="photo://preview/${encodeURIComponent(x.id)}" onerror="this.parentNode.textContent='No preview'">` : `<span>${["missing", "unknown"].includes(x.status) ? "Not found" : "Not here now"}</span>`}${pick ? `<input type="checkbox" ${on ? "checked" : ""} tabindex="-1">` : ""}</div>
      <div class="fn">${esc(x.name)}</div><div class="sub">${[date ?? esc((x.taken || "").slice(0, 10)), x.video ? "video" : "", x.here && ["folder", "lightroom"].includes(x.kind) ? `<a href="javascript:void(0)" onclick="event.stopPropagation(); actions.reveal(${J(x.id)})">Finder</a>` : ""].filter(Boolean).join(" · ")}</div>${tags}</div>`;
}

// The first tab: every catalog, what needs attention in each, and the photos in none.
function catalogsPage() {
  const all = [...CATS, ...HIDDEN], found = FOUND.filter(f => !f.source), kinds = CKINDS.filter(([, , ks]) => all.some(c => ks.includes(c.kind)) || found.some(f => ks.includes(f.kind)));
  const fcs = found.filter(f => f.kind === "finalcut");
  // a kind that is no longer there: all are listed
  const kind = kinds.length > 1 ? kinds.find(([id]) => id === CKIND) : null, of = c => !kind || kind[2].includes(c.kind), cats = CATS.filter(of), hid = HIDDEN.filter(of);
  const pick = (id, t, n) => `<a class="${(kind?.[0] || "") === id ? "on" : ""}" href="javascript:void(0)" onclick="actions.catKind('${id}')">${t} <b>${num(n)}</b></a>`;
  const bar = kinds.length > 1 ? `<nav class="steps">${pick("", "All", CATS.length + fcs.length)}${kinds.map(([id, t, ks]) => pick(id, t, id === "finalcut" ? fcs.length : CATS.filter(c => ks.includes(c.kind)).length)).join("")}</nav>` : "";
  const checks = c => [c.broken ? `<span class="badt">${c.kind === "local" ? `${plural(c.broken, "folder")} not found` : "not found at its place"}</span>` : "",
    c.missing ? `<span class="warnt">${num(c.missing)} missing</span>` : "", c.unlisted ? `<span class="warnt">${num(c.unlisted)} not listed</span>` : "",
    c.multi ? `${num(c.multi)} also in another catalog` : "", c.leaving ? `${num(c.leaving)} to take out` : ""].filter(Boolean).map(x => `<div class="sub">${x}</div>`).join("");
  const row = c => `<tr class="link" onclick="location.hash='#/catalog/${c.id}'"><td><b><a href="#/catalog/${c.id}">${esc(c.name)}</a></b> ${kindPill(c)}
        <div class="sub mono">${c.kind === "local" ? plural(c.folders, "folder") : esc(c.path)}</div></td>
      <td>${c.place ? `<span class="where ${c.here ? "" : "away"}">${esc(c.place)}</span>` : ""}</td>
      <td class="r num">${num(c.photos)}<div class="sub">${c.videos ? plural(c.videos, "video") : ""}</div></td>
      <td>${checks(c) || (c.photos ? `<span class="pill ok">nothing to fix</span>` : `<span class="sub">${c.kind === "local" ? "empty" : "not read yet"}</span>`)}</td>
      <td class="sub">${c.read ? when(c.read) : ""}</td></tr>`;
  const table = l => `<table><tr><th>Catalog</th><th>Where</th><th class="r">Photos</th><th>Checks</th><th>Last read</th></tr>${l.map(row).join("")}</table>`;
  const hidden = !hid.length ? "" : fold("hidden", `<b>Hidden</b>: ${plural(hid.length, "catalog")}`, `<p class="sub">Left out of Explore, Duplicates (Images) and the counts below. Open one to see its photos, or to show it again.</p><div class="tw">${table(hid)}</div>`);
  const none = !CATS.length ? `<div class="empty">${HIDDEN.length ? "Every catalog is hidden." : "No catalogs yet."} Read a Lightroom catalog or a Photos library, or make a local catalog and add folders to it.</div>`
    : !cats.length ? `<div class="empty">None of this kind${hid.length ? " but the hidden ones" : ""}.</div>` : "";
  return `<div class="btns" style="margin:14px 0"><button class="primary" onclick="actions.newCatalog()">New local catalog…</button>
      <button ${OFF()} onclick="actions.add('lightroom')">Add Lightroom catalog…</button><button ${OFF()} onclick="actions.add('library')">Add Photos library…</button>
      <button ${OFF()} onclick="actions.add('finalcut')">Add Final Cut library…</button>      <button ${OFF()} onclick="actions.add('photos')">Add this account's System Photos library</button></div>
    ${waitingNote()}${bar}${kind?.[0] === "finalcut" ? "" : `<div class="tw">${none || table(cats)}</div>${hidden}`}${!kind || kind[0] === "finalcut" ? finalCutTable(fcs) : ""}
    ${["lightroom", "library"].filter(k => !kind || kind[2].includes(k)).map(foundTable).join("")}${CATS.length ? coverage() : ""}`;
}

// ---------- one catalog ----------

const isCatalog = id => [...CATS, ...HIDDEN].some(c => c.id === id);
const samePlace = () => OPEN && OPEN.row.id === routeId();
// counted apart: the page does not wait for it
let PREP = null;
function loadPrep(id) {
  post("readiness", { catalogs: [id] }).then(r => { PREP = { ...r, id }; if (routeId() === id && $("prep")) $("prep").innerHTML = r.photos ? prepCard(PREP, id) : ""; }).catch(() => {});
}
// What Lightroom keeps beside the catalog: measured apart, there can be many files.
let LRF = null;
function loadLrFiles(c) {
  if (LRF?.id !== c.id) LRF = null;
  if (c.kind !== "lightroom" || c.zip || !c.here || c.broken) { LRF = null; return; }
  post("lightroom-files", { id: c.id }).then(r => { LRF = { ...r, id: c.id }; if (routeId() === c.id && $("lrfiles")) $("lrfiles").innerHTML = lrFiles(); }).catch(() => {});
}
function lrFiles() {
  const l = LRF, sum = l.items.reduce((a, x) => a + x.bytes, 0), can = l.items.filter(x => !x.keep).reduce((a, x) => a + x.bytes, 0);
  return !l.items.length ? "" : fold("lrfiles", `<b>Previews and other files of Lightroom</b>: ${bytes(sum)}${can ? `, ${bytes(can)} can be removed` : ""}`, `${l.open ? `<div class="sub warnt" style="margin:8px 0">Lightroom is open: quit it before removing anything.</div>` : ""}
    <div class="tw"><table>${l.items.map(x => `<tr><td><b>${x.what}</b> <span class="sub mono">${esc(x.name)}</span><div class="sub">${esc(x.note)}.</div>${x.keep ? `<div class="sub">${x.keep.startsWith("only shown") ? "O" + esc(x.keep.slice(1)) : `Stay: ${esc(x.keep)}`}.</div>` : ""}</td><td class="r num">${bytes(x.bytes)}</td>
      <td class="r">${x.keep ? "" : `<button class="small danger" ${l.open ? "disabled" : OFF()} onclick="actions.lrTrash(${J(x.name)})">Move to the Trash…</button>`}</td></tr>`).join("")}</table></div>`);
}
async function loadCatalog() {
  const id = routeId();
  if (!isCatalog(id)) { OPEN = null; return; }
  if (!samePlace()) { CT = { dir: "", kids: {}, open: new Set(), filter: "", page: null, limit: 120, pick: new Set() }; SHOW_TREE = false; TOPEN = new Set(); }
  const o = await post("catalog/open", { id });
  const kids = Object.fromEntries(await Promise.all(["", ...CT.open].map(async d => [d, await post("catalog/folders", { id, dir: d })])));
  if (id !== routeId()) return;
  OPEN = o; CT.kids = kids; CT.pick = new Set(); loadPrep(id); loadLrFiles(o.row);
  if (CT.filter === "fix" && !fixCount(o)) CT.filter = "";
  if (CT.filter === "multi" && !o.row.multi || CT.filter === "only" && !o.only || CT.filter === "leaving" && !o.row.leaving) CT.filter = "";
  if (o.row.kind === "local") { SH = await post("shared/view", { catalog: id }); if (SHOW_TREE) await loadTree(); }
  await loadPage();
}
async function loadPage() {
  if (CT.filter === "fix") { CT.page = null; return; }
  const id = routeId(), p = await post("catalog/photos", { id, dir: CT.dir, filter: CT.filter, limit: CT.limit });
  if (id === routeId()) CT.page = p;
}
const fixCount = o => o.row.missing + o.row.unlisted + o.row.broken;

function catalogPage() {
  if (!samePlace()) return isCatalog(routeId()) ? `<p class="sub">Loading…</p>` : `<div class="empty">This catalog is no longer here. <a href="#/">All catalogs</a></div>`;
  const c = OPEN.row, local = c.kind === "local", id = J(c.id), name = J(c.name);
  const away = c.broken && !local ? `<div class="msg">It is no longer at <span class="mono">${esc(c.path)}</span>. <button class="small" ${OFF()} onclick="actions.relocate(${id})">Choose where it is now…</button></div>`
    : !c.here && !local ? `<div class="sub warnt" style="margin-top:6px">${c.machine && c.machine !== S.machine ? `On ${esc(c.machine)}: read and change it there.` : "Its drive is not connected: this is what was read last."}</div>` : "";
  const tab = (f, t) => `<a class="${CT.filter === f ? "on" : ""}" href="javascript:void(0)" onclick="actions.filter('${f}')">${t}</a>`;
  const bad = fixCount(OPEN);
  const head = `<div class="hd" style="margin-top:16px;flex-wrap:wrap"><div><a href="#/">‹ Catalogs</a><h2 style="margin:4px 0 0">${esc(c.name)} ${kindPill(c)}${c.hidden ? ` <span class="pill warn">hidden</span>` : ""}</h2>
      <div class="sub">${plural(c.photos, "photo")}${c.videos ? ` (${plural(c.videos, "video")})` : ""} · ${bytes(c.bytes)}${c.read ? ` · read ${when(c.read)}` : ""} ${c.path ? `· <span class="mono">${esc(c.path)}</span>` : ""}</div></div>
      <div class="btns" style="margin:0">
        ${c.hidden ? `<button class="primary" ${OFF()} onclick="actions.hide(${id}, ${name}, false)">Show again</button>` : `<button class="primary" ${c.photos ? "" : "disabled"} onclick="actions.duplicatesIn(${id})">Find duplicates</button>
        <button ${OFF()} title="Leave it out of everything but this page. Nothing is forgotten" onclick="actions.hide(${id}, ${name}, true)">Hide…</button>`}
        ${local ? (c.photos || c.folders ? `<button ${OFF()} title="List its folders again" onclick="actions.refresh(${id})">Refresh</button>` : "") : c.here ? `<button ${OFF()} onclick="actions.refresh(${id})">${c.read ? "Read again" : "Read"}</button>` : ""}
        ${c.kind === "library" && c.here ? `<button ${c.out ? "hidden" : ""} ${OFF()} title="A Lightroom catalog of the same photos, which stay in the library" onclick="actions.toLightroom(${id})">${c.linked ? "Add new photos to its Lightroom catalog…" : "Make a Lightroom catalog…"}</button>${c.linked ? `<button class="${c.out ? "" : "primary"}" ${OFF()} title="Its photos go to folders by date, the Lightroom catalog follows them, and the library is retired" onclick="actions.moveOut(${id})">${c.out ? "Take out new photos…" : "Move its photos to folders…"}</button>` : ""}` : ""}
        <button onclick="actions.rename(${id}, ${name}, ${local})">Rename</button><button class="danger" ${OFF()} onclick="actions.remove(${id}, ${name}, ${local})">Remove</button></div></div>${away}
      ${c.hidden ? `<div class="sub" style="margin-top:6px">Hidden: Explore, Duplicates (Images) and Clean leave it out, and its ratings and keywords are not used. The file, tags and decisions stay.</div>` : ""}${linkNote(c)}`;
  return `${head}${local ? foldersBox() : ""}<div id="prep">${PREP?.id === c.id && PREP.photos ? prepCard(PREP, c.id) : ""}</div><div id="lrfiles">${LRF?.id === c.id ? lrFiles() : ""}</div>
    <nav class="steps">${tab("", "Photos")}${bad ? tab("fix", `To fix <b>${num(bad)}</b>`) : ""}${c.multi ? tab("multi", `Also in another catalog <b>${num(c.multi)}</b>`) : ""}${OPEN.only && OPEN.only < c.photos ? tab("only", `Only in this catalog <b>${num(OPEN.only)}</b>`) : ""}${c.leaving ? tab("leaving", `To take out <b>${num(c.leaving)}</b>`) : ""}</nav>
    ${CT.filter === "fix" ? fixPage() : photosPane()}`;
}

// A Photos library and the Lightroom catalog made from it.
function linkNote(c) {
  const o = c.linked && [...CATS, ...HIDDEN].find(x => x.id === c.linked), a = o && `<a href="#/catalog/${encodeURIComponent(o.id)}">${esc(o.name)}</a>`;
  if (c.out) return `<div class="card" style="margin-top:10px"><b>Retired.</b> All its photos are in <span class="mono">${esc(c.out)}</span>${a ? `, where the Lightroom catalog ${a} uses them` : ""}. When you have checked them there, delete the library's file in Finder. Don't delete the photos inside Photos: with iCloud Photos on, they would go from iCloud and from your other devices too.</div>`;
  if (o?.out) return `<div class="sub" style="margin-top:6px">Made from the Photos library ${a}: its photos are now in <span class="mono">${esc(o.out)}</span>.</div>`;
  return o ? `<div class="sub" style="margin-top:6px">${c.kind === "library" ? `Linked to the Lightroom catalog ${a}, which lists the originals in this library. To leave Photos, move its photos to folders: the catalog follows them and the library is retired.` : `Made from the Photos library ${a}: the originals are inside it. In Lightroom, don't move, rename or delete them on disk, and don't remove the library.`}</div>`
    : c.kind === "photos" ? `<div class="sub" style="margin-top:6px">To make a Lightroom catalog of it, add its file too (Add Photos library…, usually in Pictures).</div>` : "";
}

function photosPane() {
  const c = OPEN.row, p = CT.page;
  if (!c.photos) return `<div class="empty">${c.kind === "local" ? "Add the folders with your photos." : "No photos: read it first."}</div>`;
  const row = (d, depth) => `<div class="fo ${CT.dir === d.dir ? "on" : ""}" style="padding-left:${6 + depth * 14}px" onclick="actions.dir(${J(d.dir)})" title="${esc(d.dir)}">
      <span class="tw1">${d.folders ? `<a href="javascript:void(0)" onclick="event.stopPropagation(); actions.openFolder(${J(d.dir)})">${CT.open.has(d.dir) ? "▾" : "▸"}</a>` : ""}</span><span class="fn">${esc(d.name)}</span><span class="num sub">${num(d.photos)}</span></div>
      ${CT.open.has(d.dir) ? (CT.kids[d.dir] || []).map(k => row(k, depth + 1)).join("") : ""}`;
  const multi = CT.filter === "multi", all = multi && p?.ids?.length && CT.pick.size === p.ids.length;
  const where = c.kind === "lightroom" ? `the collection “${esc(OPEN.take_out)}”` : `the album “${esc(OPEN.take_out)}”`;
  const bar = multi && c.zip ? `<div class="card sub" style="margin-bottom:10px">These pictures are in another catalog too. This one is zipped, so nothing can be taken out of it.</div>`
    : multi ? `<div class="card" style="margin-bottom:10px"><div class="sub">These pictures are in another catalog too: the same file, or a copy found by Find duplicates. To keep a picture in one catalog only, choose it here and take it out (a zipped catalog doesn't count as the other one):
        ${c.kind === "local" ? "this catalog leaves it out. The file stays where it is." : `it goes to ${where}, and you remove it there. The file stays where it is until you do.`}</div>
        <div class="btns"><label class="ck"><input type="checkbox" ${all ? "checked" : ""} onchange="actions.pickAllPhotos(this.checked)"> All ${num(p?.total)}${CT.dir ? " in this folder" : ""}</label>
        <button class="primary" ${CT.pick.size && c.here && !S.busy ? "" : "disabled"} onclick="actions.takeOut()">Take ${CT.pick.size ? num(CT.pick.size) + " " : ""}out of ${esc(c.name)}…</button></div></div>`
    : CT.filter === "only" ? `<div class="card sub" style="margin-bottom:10px">In no other catalog, as this file or as a copy found by <a href="#/find">Find duplicates</a>. Hidden catalogs don't count.</div>`
    : CT.filter === "leaving" ? `<div class="card sub" style="margin-bottom:10px">${c.kind === "lightroom" ? `Waiting in ${where} in Lightroom: open it, select all, remove them from the catalog (not from disk), then <b>Read again</b> here. To keep one, take it out of the collection.`
        : `Waiting in ${where} in Photos: delete them there, then <b>Read again</b> here. <button class="small" ${OFF()} onclick="actions.stay()">Keep them all after all</button>`}</div>` : "";
  return `<div class="cp"><div class="tw folders"><div class="fo ${CT.dir ? "" : "on"}" onclick="actions.dir('')"><span class="tw1"></span><span class="fn"><b>All</b></span><span class="num sub">${num(c.photos)}</span></div>
      ${(CT.kids[""] || []).map(d => row(d, 0)).join("")}</div>
    <div style="min-width:0">${bar}${p ? `<div class="sub" style="margin-bottom:8px">${plural(p.total, "photo")}${CT.dir ? ` in <span class="mono">${esc(CT.dir)}</span>` : ""}</div>
      <div class="phs">${p.photos.map(x => photoCard(x, { pick: multi && !c.zip && { on: CT.pick.has(x.entry || x.id), click: `actions.pickPhoto(${J(x.entry || x.id)})` } })).join("")}</div>${p.total > p.photos.length ? `<div class="btns"><button onclick="actions.more()">Show more (${num(p.total - p.photos.length)} left)</button></div>` : ""}` : ""}</div></div>`;
}

// What the catalog lists and is not there: say where it is now, or list it.
function fixPage() {
  const c = OPEN.row, m = OPEN.missing, sug = (x, go) => x.suggestion ? `<div class="sub">Found at <span class="mono">${esc(x.suggestion.path)}</span> (${num(x.suggestion.found)} of ${num(x.suggestion.of)}, ${esc(x.suggestion.place)})</div>` : "";
  const rows = m.map(x => `<tr><td><span class="mono">${esc(x.dir)}</span>${x.own && x.photos < x.of ? `<details><summary>${num(x.photos)} of its ${num(x.of)} files</summary><div class="sub">${x.names.map(esc).join(", ")}${x.photos > x.names.length ? " …" : ""}</div></details>` : ""}
        <div class="sub">${x.unknown ? `${esc(x.place)} is not connected here, and no list says what is on it` : x.own ? "deleted, renamed or moved one by one" : "no longer there"}</div>${sug(x)}</td>
      <td class="r num">${num(x.photos)}</td><td class="r"><div class="btns" style="justify-content:flex-end;margin:0">${x.own ? `<span class="sub">fix them in Lightroom</span>` : c.zip ? `<span class="sub">zipped: can't be changed</span>` : !c.here ? `<span class="sub">do this where the catalog is</span>`
        : `${x.suggestion ? `<button class="primary" ${OFF()} onclick="actions.map(${J(x.dir)}, ${J(x.suggestion.path)})">It is there now…</button>` : ""}<button ${OFF()} onclick="actions.map(${J(x.dir)})">Choose where it is…</button>`}</div></td></tr>`).join("");
  const un = OPEN.unlisted.map(x => `<tr><td class="mono">${esc(x.dir)}</td><td class="r num">${num(x.photos)}</td><td class="r"><button ${OFF()} onclick="actions.addPath(${J(x.dir)})">List this folder</button></td></tr>`).join("");
  const gone = (OPEN.folders || []).filter(f => f.state === "gone").map(f => `<tr><td><span class="mono">${esc(f.path)}</span><div class="sub">${esc(f.place)}</div>${sug(f)}</td>
      <td class="r"><div class="btns" style="justify-content:flex-end;margin:0">${f.suggestion ? `<button class="primary" ${OFF()} onclick="actions.mapFolder(${J(f.source)}, ${J(f.dir)}, ${J(f.suggestion.path)})">It is there now</button>` : ""}
      <button ${OFF()} onclick="actions.mapFolder(${J(f.source)}, ${J(f.dir)})">Choose where it is…</button><button class="danger" ${OFF()} onclick="actions.include(${J(f.source)}, ${J(f.dir)}, false)">Take out</button></div></td></tr>`).join("");
  return `${rows ? `<h2>Missing photos</h2><p class="sub">The catalog lists them where they are not. ${c.zip ? "" : "Say where the folder is now, and the Lightroom catalog is changed to point there (as its <i>Find Missing Folder</i> does), with Lightroom closed and a backup first."}</p>
      <div class="tw"><table><tr><th>Folder in the catalog</th><th class="r">Photos</th><th></th></tr>${rows}</table></div>` : ""}
    ${un ? `<h2>Not listed</h2><p class="sub">The files are there, but in no folder ${SH?.folder === null ? "PhotoCatalog lists" : "Backup Manager keeps"}: they can't be compared until it is listed.</p><div class="tw"><table><tr><th>Folder</th><th class="r">Photos</th><th></th></tr>${un}</table></div>` : ""}
    ${gone ? `<h2>Folders not found</h2><div class="tw"><table>${gone}</table></div>` : ""}
    ${!rows && !un && !gone && c.broken ? `<div class="empty">Choose where the catalog is now, above.</div>` : ""}`;
}

// A local catalog's folders: chosen in Backup Manager's drives (connected or not), or in Finder.
function foldersBox() {
  const fs = OPEN.folders || [], st = { ok: "", away: "not here now", nolist: "its list is not on this Mac: sync Backup Manager", gone: "not found" };
  const rows = fs.map(f => `<div class="tr"><span class="mono" style="overflow-wrap:anywhere">${esc(f.path)}</span>${f.own ? ` <span class="sub">only the files directly in it</span>` : ""}
      ${st[f.state] ? `<span class="sub ${f.state === "gone" ? "badt" : "warnt"}">${st[f.state]}</span>` : ""}<span class="num sub" style="margin-left:auto">${num(f.photos)}</span>
      <button class="small" ${OFF()} title="Nothing is deleted" onclick="actions.include(${J(f.source)}, ${J(f.dir)}, false)">Take out</button></div>`).join("");
  const main = (SH?.items || []).filter(i => !i.copy_of), copies = (SH?.items || []).filter(i => i.copy_of);
  const row = i => treeRow(i.source, i.root, 0, `${i.copy_of ? `<span class="pill">backup copy of ${esc(i.copy_of)}</span> ` : ""}<span class="sub">${esc(i.drive ? "drive" : i.place)}${i.here ? "" : " · not here now"} · scanned ${when(i.scanned)}</span>`, !i.read);
  const tree = SHOW_TREE ? `<div class="tw tree" style="margin-top:8px">${main.map(row).join("")}
      ${copies.length ? `<div class="tr"><a href="javascript:void(0)" onclick="SHOW_COPIES=!SHOW_COPIES; render()">${SHOW_COPIES ? "▾" : "▸"} ${num(copies.length)} backup copies</a></div>${SHOW_COPIES ? copies.map(row).join("") : ""}` : ""}</div>
      <p class="sub">Tick the folders of this catalog. A folder inside one can be left out.</p>` : "";
  return `<div class="card" style="margin-top:12px"><div class="hd"><b>${plural(fs.length, "folder")}${OPEN.single ? ` and ${plural(OPEN.single, "photo")} added one by one` : ""}</b><div class="btns" style="margin:0">
      ${main.length ? `<button class="${fs.length || SHOW_TREE ? "" : "primary"}" onclick="actions.showTree()">${SHOW_TREE ? "Close" : "Choose from the drives…"}</button>` : ""}<button class="${main.length || fs.length ? "" : "primary"}" ${OFF()} onclick="actions.addFolder()">Add folder…</button></div></div>
      ${!SH?.folder ? `<div class="sub">With Backup Manager, folders can be chosen on drives not connected too. <a href="javascript:void(0)" onclick="actions.chooseBM()">Choose its data folder…</a></div>` : ""}
      ${rows && !SHOW_TREE ? (fs.length > 6 ? `<details><summary>Show them</summary>${rows}</details>` : rows) : ""}${tree}</div>`;
}

// A catalog lists files of the same names in a folder of the same name at another place: a copy of them here, or
// the place Lightroom's folder was moved to.
function twinNote(t) {
  const j = J, where = t.dir ? `<span class="mono">${esc(t.dir)}</span>: ` : "";
  if (t.copy) return `<div class="sub twin">${where}a copy of ${esc(t.name)}'s <span class="mono">${esc(t.path)}</span> (${num(t.files)})
    <a href="javascript:void(0)" onclick="actions.twinCopy(${j(t)}, false)">not a copy</a></div>`;
  return `<div class="sub twin" title="Matched by folder name and file names: the files are not where the catalog says">${where}${esc(t.name)} lists ${t.files === t.of ? "the same" : `${num(t.files)} of these ${num(t.of)}`} files
    at <span class="mono">${esc(t.path)}</span><div class="btns" style="margin-top:4px">
    <button class="small" ${S.busy ? "disabled" : ""} onclick="actions.twinCopy(${j(t)}, true)" title="Both places have them: count these as catalogued by a copy (nothing written to the catalog)">It's a copy</button>
    ${CATS.find(c => c.id === t.catalog)?.zip ? "" : `<button class="small" ${S.busy ? "disabled" : ""} onclick="actions.twinMove(${j(t)})" title="The folder was moved here: point ${esc(t.name)} at this place (as Lightroom's Find Missing Folder does)">Lightroom's folder moved here</button>`}</div></div>`;
}

// Changes made here that Backup Manager was not told yet.
function waitingNote() {
  return SH?.waiting ? `<div class="msg">${num(SH.waiting)} file${SH.waiting === 1 ? "" : "s"} moved or changed here ${SH.waiting === 1 ? "is" : "are"} not in Backup Manager's lists yet${SH.error ? ": " + esc(SH.error) : "."}
      <button class="small" ${OFF()} onclick="actions.retryBM()">Try again</button></div>` : "";
}
function treeRow(src, d, depth, note, unread) {
  const k = src + "|" + d.dir, open = TOPEN.has(k), a = esc(JSON.stringify(d.dir));
  const kids = open ? (TREE[k] || []).map(c => treeRow(src, c, depth + 1, "")).join("") : "";
  return `<div class="tr" style="padding-left:${10 + depth * 22}px"><span class="tw1">${d.folders && !unread ? `<a href="javascript:void(0)" onclick="actions.openDir('${src}', ${a})">${open ? "▾" : "▸"}</a>` : ""}</span>
    <input type="checkbox" ${d.state !== "off" ? "checked" : ""} data-part="${d.state === "part" ? 1 : ""}" ${S.busy ? "disabled" : ""} onchange="actions.include('${src}', ${a}, this.checked)">
    <span class="${d.state === "off" ? "sub" : ""}">${depth ? esc(d.name) : `<b>${esc(d.name)}</b>`}</span> ${note} <span class="num sub" style="margin-left:auto">${unread ? "" : num(d.photos)}</span></div>${kids}`;
}
async function loadTree() {
  const parts = await Promise.all([...TOPEN].map(async k => { const i = k.indexOf("|"); try { return [k, await post("shared/folders", { catalog: routeId(), source: k.slice(0, i), dir: k.slice(i + 1) })]; } catch (e) { return [k, []]; } }));
  TREE = Object.fromEntries(parts);
}

// The Final Cut libraries in Backup Manager's lists, and those added by hand: their page reads them.
function finalCutTable(l) {
  return !l.length ? "" : `<div class="tw" style="margin-top:14px"><table><tr><th>Final Cut library</th><th>Where</th><th class="r">Originals</th><th></th></tr>${l.map(f => { const to = `#/finalcut/${encodeURIComponent(f.path)}`;
    return `<tr class="link" onclick="location.hash=${J(to)}"><td><b><a href="${to}">${esc(f.name)}</a></b> <span class="pill">Final Cut library</span>${f.backup ? ` <span class="pill">backup</span>` : ""}<div class="sub mono">${esc(f.path)}</div></td><td><span class="where ${f.here ? "" : "away"}">${esc(f.place)}</span></td>
      <td class="r num">${num(f.files)}<div class="sub">${num(f.videos)} videos · ${bytes(f.size)}</div></td><td class="sub">${f.here ? "Proxies, missing originals, caches" : "connect it to see its details"}</td></tr>`; }).join("")}</table></div>`;
}

// Catalogs and libraries in Backup Manager's lists, not read yet.
function foundTable(kind) {
  const all = FOUND.filter(f => f.kind === kind && !f.source), list = all.filter(f => !f.backup), backups = all.filter(f => f.backup), here = list.filter(f => f.here);
  if (!all.length) return "";
  const row = f => `<tr><td><b>${esc(f.name)}</b>${f.zip ? ` <span class="pill" title="Read only; hidden once read, until you show it">zipped</span>` : ""}<div class="sub mono">${esc(f.path)}</div></td><td><span class="where ${f.here ? "" : "away"}">${esc(f.place)}</span></td>
      <td class="r num">${kind === "lightroom" ? bytes(f.size) : `${num(f.files)}<div class="sub">${num(f.videos)} videos · ${bytes(f.size)}</div>`}</td>
      <td class="r">${f.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.readFound([${esc(JSON.stringify(f.path))}])">Read</button>`
        : `<span class="sub">${f.machine && f.machine !== S.machine ? "read it on its Mac" : f.machine ? "not found" : "connect the drive to read it"}</span>`}</td></tr>`;
  const table = l => `<div class="tw"><table><tr><th>${kind === "lightroom" ? "Catalog" : "Library"}</th><th>Where</th><th class="r">${kind === "lightroom" ? "Size" : "Originals"}</th><th></th></tr>${l.map(row).join("")}</table></div>`;
  return fold(kind, `<b>Not read yet</b>: ${plural(list.length || backups.length, kind === "lightroom" ? "Lightroom catalog" : "Photos library").replace("librarys", "libraries")} found in Backup Manager's lists${list.length ? "" : ", in backup folders"}`, `<div class="hd" style="margin:8px 0"><div class="sub">${`Reading takes the ${kind === "lightroom" ? "list of photos, ratings and keywords" : "list of photos and their details"}; nothing in them is changed.${list.some(f => f.zip) ? " The zipped ones go under Hidden." : ""}`}</div>
      ${here.length > 1 ? `<button class="primary" ${S.busy ? "disabled" : ""} onclick="actions.readFound(null, '${kind}')">Read the ${num(here.length)} connected</button>` : ""}</div>
    ${list.length ? table(list) : ""}${backups.length ? `<details style="margin-top:8px"><summary>${num(backups.length)} in backup folders</summary>${table(backups)}</details>` : ""}`);
}

// ---------- a Final Cut library ----------

let FC = null, FCPICK = new Set(), FCOPEN = new Set(), FCALL = false, FCOUT = null;      // FCOUT: its originals that are also elsewhere; the library open; the files and folders ticked; events unfolded; all events shown
const fcPath = () => decodeURIComponent(location.hash.replace(/^#\/finalcut\/?/, "").replace(/^#.*/, ""));
const fcMedia = e => [...e.proxies, ...e.optimized];
// everything that can be moved to the Trash now: path → bytes
const fcOffered = l => new Map(l.events.flatMap(e => [...fcMedia(e).filter(m => m.state === "found"), ...[e.render, e.analysis].filter(f => f && !f.keep)].map(x => [x.path, x.bytes])));
function finalCutPage() {
  const path = fcPath(), back = `<a href="#/">‹ Catalogs</a>`;
  if (!FC || FC.path !== path) return ERR ? back : `${back}<p class="sub">Reading the library and comparing the proxies with their originals…</p>`;
  const l = FC, sum = (a, f) => a.reduce((x, y) => x + f(y), 0), ev = l.events, media = ev.flatMap(fcMedia), prox = ev.flatMap(e => e.proxies), opt = ev.flatMap(e => e.optimized), off = fcOffered(l);
  const caches = ev.flatMap(e => [e.render, e.analysis]).filter(Boolean), lost = sum(ev, e => e.lost.length), count = (a, s) => a.filter(m => m.state === s).length;
  const tile = (big, label, more) => `<div class="card" style="flex:1;min-width:170px"><div style="font-size:24px;font-weight:600">${big}</div><div><b>${label}</b></div><div class="sub">${more}</div></div>`;
  const states = a => a.length ? [["found", "with the original"], ["only", "only copy"], ["unsure", "not sure"]].map(([s, t]) => [count(a, s), t]).filter(x => x[0]).map(([n, t]) => `${num(n)} ${t}`).join(" · ") : "none";
  const head = `<div class="hd" style="margin-top:16px;flex-wrap:wrap"><div>${back}<h2 style="margin:4px 0 0">${esc(l.name)} <span class="pill">Final Cut library</span></h2>
      <div class="sub">${esc(l.place)} · <span class="mono">${esc(l.path)}</span></div></div>
      <div class="btns" style="margin:0">${l.here ? `<button onclick="actions.fcReveal('')">Show in Finder</button><button onclick="load()">Read again</button>` : ""}${l.added ? `<button class="danger" ${OFF()} onclick="actions.fcRemove()">Remove</button>` : ""}</div></div>`;
  if (!l.here) return `${head}<div class="empty">Its drive or Mac is not here now: connect it to see what is in the library.</div>`;
  const pill = m => m.state === "found" ? `<span class="pill ok">original found</span>` : m.state === "only" ? `<span class="pill bad">only copy</span>` : `<span class="pill warn">not sure</span>`;
  const box = (p, ok) => `<input type="checkbox" ${FCPICK.has(p) ? "checked" : ""} ${ok ? "" : `disabled style="opacity:.3"`} onchange="actions.fcPick([${J(p)}], this.checked)">`;
  const file = m => `<tr><td style="width:20px">${box(m.path, m.state === "found")}</td><td><span class="mono" style="overflow-wrap:anywhere">${esc(m.name)}</span> ${pill(m)}
      <div class="sub" style="overflow-wrap:anywhere">${m.original ? `Original: <a href="javascript:void(0)" onclick="actions.fcReveal(${J(m.original)})" title="Show in Finder">${esc(m.original.startsWith(l.path + "/") ? m.original.slice(l.path.length + 1) : m.original)}</a>` : `Stays: ${esc(m.why)}`}</div></td>
      <td class="r num">${m.seconds ? `${Math.floor(m.seconds / 60)}:${String(Math.floor(m.seconds % 60)).padStart(2, "0")}` : ""}</td><td class="r num">${bytes(m.bytes)}</td><td class="r"><button class="small" onclick="actions.fcReveal(${J(m.path)})">Finder</button></td></tr>`;
  const list = (title, note, a) => { if (!a.length) return "";
    const ok = a.filter(m => m.state === "found").map(m => m.path), all = ok.length && ok.every(p => FCPICK.has(p));
    return `<div class="hd" style="margin-top:12px"><div><b>${title}</b> <span class="sub">${plural(a.length, "file")}, ${bytes(sum(a, m => m.bytes))} · ${states(a)}</span></div>
      ${ok.length ? `<button class="small" onclick="actions.fcPick(${J(ok)}, ${!all})">${all ? "Untick them" : ok.length === 1 ? "Tick the one with the original" : `Tick the ${num(ok.length)} with the original`}</button>` : ""}</div>${note ? `<div class="sub">${note}</div>` : ""}<table>${a.map(file).join("")}</table>`; };
  const cache = (f, title, note) => !f ? "" : `<tr><td style="width:20px">${box(f.path, !f.keep)}</td><td><b>${title}</b> <span class="sub">${note}</span>${f.keep ? `<div class="sub">Stay: ${esc(f.keep)}.</div>` : ""}</td><td class="r num">${bytes(f.bytes)}</td></tr>`;
  const short = e => [e.lost.length ? `<span class="badt">${plural(e.lost.length, "original")} missing</span>` : "", e.proxies.length ? `proxies ${bytes(sum(e.proxies, m => m.bytes))}${count(e.proxies, "only") ? `, <span class="warnt">${num(count(e.proxies, "only"))} only copy</span>` : ""}` : "",
    e.optimized.length ? `optimized ${bytes(sum(e.optimized, m => m.bytes))}` : "", e.render ? `render ${bytes(e.render.bytes)}` : "", e.analysis ? `analysis ${bytes(e.analysis.bytes)}` : "", e.whole ? "" : `<span class="badt">not all could be read</span>`].filter(Boolean).join(" · ");
  const outs = n => (FCOUT || []).filter(o => o.event.normalize("NFC") === n.normalize("NFC")), names = m => Object.entries(m).map(([n, c]) => `${num(c)} in ${esc(n)}`).join(", ");
  const outRow = o => `<tr><td><span class="mono" style="overflow-wrap:anywhere">${esc(o.dir)}</span> <span class="where ${o.away ? "away" : ""}">${esc(o.place)}</span>
      <div class="sub">${plural(o.files, "video")}, ${bytes(o.bytes)}${o.other ? ` · <span class="warnt">on another drive than the library: it may be your backup of these videos</span>` : ""}</div>
      ${Object.keys(o.lightroom).length ? `<div class="sub">Used by Lightroom, can't be moved from here: ${names(o.lightroom)}</div>` : ""}${o.linked ? `<div class="sub">${num(o.linked)} used from there by a Final Cut library: can't be moved</div>` : ""}
      ${o.photos ? `<div class="sub">In a Photos library: delete them in Photos if you want</div>` : ""}${o.fixed ? `<div class="sub">${num(o.fixed)} hidden or inside a library: can't be moved</div>` : ""}${o.tagged ? `<div class="sub">${num(o.tagged)} with tags in PhotoCatalog: can't be moved from here</div>` : ""}
      ${Object.keys(o.catalogs).length ? `<div class="sub warnt">Moved out, they leave these catalogs: ${names(o.catalogs)}</div>` : ""}
      <details><summary class="sub">The videos</summary><table>${o.list.map(x => `<tr><td class="mono" style="overflow-wrap:anywhere">${esc(x.name)}${x.name.toLowerCase() !== x.original.toLowerCase() ? ` <span class="sub">in Final Cut: ${esc(x.original)}</span>` : ""}</td><td class="r num">${bytes(x.bytes)}</td></tr>`).join("")}</table>${o.files > o.list.length ? `<p class="sub">… and ${num(o.files - o.list.length)} more</p>` : ""}</details></td>
    <td class="r" style="white-space:nowrap;vertical-align:top">${o.away ? `<span class="sub">${esc(o.away)}</span>` : o.movable ? `<button class="small" ${OFF()} onclick="actions.fcOutside(${J(o.event)}, ${J(o.dir)})">Move ${o.movable === 1 ? "this copy" : `these ${num(o.movable)} copies`} out…</button>` : ""}</td></tr>`;
  const outList = e => { const a = outs(e.name); return !a.length ? "" : `<div class="hd" style="margin-top:12px"><div><b>Originals also elsewhere</b> <span class="sub">same size; compared by content before anything is moved. The ones in Final Cut always stay.</span></div></div><table>${a.map(outRow).join("")}</table>`; };
  // a video in several folders counts once for each: only what the folders hold is said
  const outShort = e => { const a = outs(e.name); return a.length ? ` · ${bytes(sum(a, o => o.bytes))} in copies elsewhere` : ""; };
  const event = e => `<div class="card" style="margin-bottom:10px"><div class="hd" style="cursor:pointer" onclick="actions.fcOpen(${J(e.name)})"><div><b>${FCOPEN.has(e.name) ? "▾" : "▸"} ${esc(e.name)}</b> <span class="sub">${plural(e.originals, "original")}${e.linked ? ` (${num(e.linked)} outside the library)` : ""}, ${bytes(e.bytes)}</span></div><span class="sub">${(short(e) + outShort(e)).replace(/^ · /, "")}</span></div>
    ${!FCOPEN.has(e.name) ? "" : `${e.render || e.analysis ? `<table>${cache(e.render, "Render files", "Final Cut makes them again when you play or export")}${cache(e.analysis, "Analysis files", "Final Cut makes them again")}</table>` : ""}
      ${e.lost.length ? `<details style="margin-top:12px"><summary><b>Missing originals</b>: ${num(e.lost.length)} links that lead nowhere from here</summary><table>${e.lost.map(x => `<tr><td><span class="mono" style="overflow-wrap:anywhere">${esc(x.name)}</span><div class="sub" style="overflow-wrap:anywhere">${esc(x.target)}</div></td><td class="r sub">${esc(x.why)}</td></tr>`).join("")}</table></details>` : ""}
      ${list("Optimized media", "Large copies made for smoother editing.", e.optimized)}${list("Proxies", "Small copies for editing. An <b>only copy</b> has no original here: it always stays.", e.proxies)}${outList(e)}`}</div>`;
  const busyEv = ev.filter(e => e.lost.length || fcMedia(e).length || outs(e.name).length || (e.render?.bytes || 0) + (e.analysis?.bytes || 0) >= 1e8), shown = FCALL ? ev : busyEv;
  const picked = [...FCPICK].filter(p => off.has(p)), size = picked.reduce((x, p) => x + off.get(p), 0), cacheOk = caches.filter(f => !f.keep).map(f => f.path);
  return `${head}<div style="display:flex;gap:12px;flex-wrap:wrap;margin:14px 0">
      ${tile(num(sum(ev, e => e.originals)), "originals", `${bytes(sum(ev, e => e.bytes))} in ${plural(ev.length, "event")}${FCOUT ? (FCOUT.length ? ` · copies elsewhere: ${bytes(sum(FCOUT, o => o.bytes))}` : " · none also elsewhere") : " · looking for copies elsewhere…"}`)}
      ${tile(num(lost), "missing originals", lost ? "links that lead nowhere from this Mac" : "every original is there")}
      ${tile(bytes(sum(prox, m => m.bytes)), "proxies", states(prox))}
      ${tile(bytes(sum(opt, m => m.bytes)), "optimized media", states(opt))}
      ${tile(bytes(sum(caches, f => f.bytes)), "render and analysis files", `${bytes(sum(caches.filter(f => !f.keep), f => f.bytes))} can be removed`)}</div>
    ${l.open ? `<div class="msg">Final Cut Pro is open: quit it before removing anything.</div>` : ""}${l.outside ? `<div class="msg">This library keeps its caches outside, in <span class="mono">${esc(l.outside)}</span>: they are not shown here.</div>` : ""}
    <div class="card" style="position:sticky;top:0;z-index:5;margin-bottom:12px"><div class="btns" style="margin:0"><button class="danger" ${picked.length && !l.open ? OFF() : "disabled"} onclick="actions.fcClean()">Move ${picked.length ? `${bytes(size)} ` : ""}to the Trash…</button>
      ${cacheOk.length ? `<button onclick="actions.fcPick(${J(cacheOk)}, ${!cacheOk.every(p => FCPICK.has(p))})">${cacheOk.every(p => FCPICK.has(p)) ? "Untick" : "Tick"} all removable render and analysis files</button>` : ""}
      <span class="sub">${picked.length ? `${num(picked.length)} chosen` : "Open an event and tick what to remove. Only what has its original can be ticked."}</span></div></div>
    ${shown.map(event).join("") || `<div class="empty">Nothing to see to: no proxies, no missing originals and hardly any caches.</div>`}
    ${ev.length > busyEv.length ? `<div class="btns"><button onclick="FCALL=!FCALL; render()">${FCALL ? "Show only the events with something to see to" : `Show the other ${plural(ev.length - busyEv.length, "event")}`}</button></div>` : ""}`;
}

// ---------- explore ----------

// How each kind of filter is asked for; the filters themselves come from the app (Explore.filters).
const XFILTER = {
  text: f => `<input type="search" id="xf-${f.id}" placeholder="${esc(f.hint)}" value="${esc(XQ.filters[f.id] || "")}" ${f.suggest ? `list="xv-${f.suggest}"` : ""} oninput="actions.xSet('${f.id}', this.value)" style="width:240px">`,
  date: f => ["from", "to"].map(k => `<span class="sub">${k}</span> <input type="text" id="xf-${f.id}-${k}" title="${esc(f.hint)}" placeholder="YYYY-MM-DD" value="${esc(XQ.filters[f.id]?.[k] || "")}"
      oninput="actions.xSet('${f.id}', { ...XQ.filters['${f.id}'], ${k}: this.value })" style="width:115px">`).join(" "),
  // any detail of the photos: a list of conditions
  details: f => (XQ.filters[f.id] || []).map((c, i) => {
    const d = XF.details.find(x => x.id === c.field), pick = (l, v, k) => `<select style="width:auto" onchange="actions.xCond(${i}, '${k}', this.value)">${l.map(o => `<option value="${o.id}" ${o.id === v ? "selected" : ""}>${esc(o.label)}</option>`).join("")}</select>`;
    return `<span class="btns xcond">${pick(XF.details, c.field, "field")}${pick(XF.ops[d.kind], c.op, "op")}${XNOVAL.includes(c.op) ? "" : `<input type="text" id="xc-${i}" value="${esc(c.value)}" placeholder="${esc(XHINT[c.field] || (d.kind === "date" ? "YYYY-MM-DD" : ""))}" ${d.suggest ? `list="xv-${d.id}"` : ""}
        oninput="actions.xCond(${i}, 'value', this.value)" style="width:150px">`}<a href="javascript:void(0)" title="Remove" onclick="actions.xCond(${i})">✕</a></span>`; }).join("")
    + `<button class="small" onclick="actions.xCond(-1)">+ Camera, rating, size…</button>`,
};
const XNOVAL = ["set", "unset", "yes", "no"], XHINT = { size: "MB", dims: "longer side, pixels", exposure: "1/250", iso: "400", focal: "mm", fnum: "2.8", rating: "0 to 5", type: "JPEG" };
const xGiven = v => typeof v === "string" ? v.trim() : Array.isArray(v) ? v.some(c => XNOVAL.includes(c.op) || c.value.trim()) : Object.values(v || {}).some(x => x.trim());
const xAsked = () => Object.values(XQ.filters).some(xGiven);

// The photos chosen: those in `ids`, or (`all`) all that were found but those.
const xNone = () => ({ all: false, ids: new Set(), last: null });
let XP = xNone(), XV = {};
const xOn = id => XP.all !== XP.ids.has(id), xCount = () => XP.all ? (XR?.total || 0) - XP.ids.size : XP.ids.size;
const xChosen = () => XP.all ? { ...XR.asked, all: true, except: [...XP.ids] } : { ids: [...XP.ids], catalogs: XR.asked.catalogs };

// Asks for the photos; `more`: those after the ones shown; `again`: as many as are shown. An answer that comes after a newer question is dropped.
async function explore(more, again) {
  const n = ++XSEQ, shown = XR?.photos.length || 0, asked = JSON.parse(JSON.stringify(XQ));
  try {
    const r = await post("explore", { ...asked, offset: more ? shown : 0, limit: more ? 240 : again ? Math.min(1000, Math.max(120, shown)) : 120 });
    if (n !== XSEQ) return;
    XR = { ...r, asked, photos: more ? [...XR.photos, ...r.photos] : r.photos }; XERR = "";
  } catch (e) { if (n === XSEQ) XERR = e.message; }
}
// The values to suggest for the filters shown.
async function xSuggest() {
  const want = [...XF.filters.map(f => f.suggest), ...(XQ.filters.details || []).map(c => c.field).filter(f => XF.details.find(d => d.id === f)?.suggest)].filter(f => f && !XV[f]);
  for (const f of new Set(want)) { XV[f] = await post("explore/values", { field: f }).catch(() => []); }
  if (want.length && $("xlists")) $("xlists").innerHTML = xLists();
}
const xLists = () => Object.entries(XV).map(([f, l]) => `<datalist id="xv-${f}">${l.map(v => `<option value="${esc(v)}">`).join("")}</datalist>`).join("");

function explorePage() {
  if (!CATS.length) return `<div class="empty">No catalogs yet: add one in <a href="#/">Catalogs</a>.</div>`;
  if (!XF) return `<p class="sub">Loading…</p>`;
  return `<div class="card" style="margin-top:14px"><div class="btns" style="margin:0;gap:8px 18px">${XF.filters.map(f => `<span class="btns" style="margin:0;${f.kind === "details" ? "flex-basis:100%" : ""}"><b>${esc(f.label)}</b> ${XFILTER[f.kind](f)}</span>`).join("")}</div>
      <div class="btns" style="margin-top:8px">${scopeBar(XQ.catalogs, "xScope", xCats())}<select style="width:auto;margin-left:auto" onchange="actions.xSort(this.value)">${XF.sorts.map(s => `<option value="${s.id}" ${XQ.sort === s.id ? "selected" : ""}>${esc(s.label)}</option>`).join("")}</select></div></div>
    <div id="xlists">${xLists()}</div><div id="xbar">${xBar()}</div><div id="xres">${exploreResults()}</div>`;
}

// How many photos, and what to do with those chosen.
function xBar() {
  if (XERR || !XR) return "";
  const n = xCount(), asked = xAsked() || XQ.catalogs.length, b = (f, t, tip) => `<button class="small" title="${esc(tip)}" ${f === "xTag" ? "" : OFF()} onclick="actions.${f}()">${t}</button>`;
  return `<div class="hd"><span class="sub">${plural(XR.total, "photo")}${asked ? " found" : ""}${n ? ` · <b style="color:var(--ink)">${num(n)} chosen</b>` : XR.total ? " · click photos to choose them, ⇧ click for all those between" : ""}</span>
      <span class="btns" style="margin:0">${XR.total && n < XR.total ? `<button class="small" onclick="actions.xAll()">Choose all ${num(XR.total)}</button>` : ""}${n ? `<button class="small" onclick="actions.xNone()">Choose none</button>` : ""}
      ${asked ? `<button class="small" onclick="actions.xClear()">Clear search</button>` : ""}</span></div>
    ${n ? `<div class="btns">${b("xTag", "Tags…", "Give them tags, or take them away. Kept in PhotoCatalog, on all your Macs")}${b("xLightroom", "Lightroom keyword or collection…", "Those that a Lightroom catalog lists")}
      ${b("xAlbum", "Photos album…", "Those in a Photos library")}${b("xCatalog", "Add to a local catalog…", "The files stay where they are")}${b("xCopy", "Copy to a folder…", "By date; the photos stay where they are")}</div>` : ""}`;
}

function exploreResults() {
  if (XERR) return `<p class="warnt">${esc(XERR)}</p>`;
  if (!XR) return `<p class="sub">Loading…</p>`;
  const card = (h, i) => photoCard(h.photo, { pick: { on: xOn(h.photo.id), click: `actions.xPick(${i}, event.shiftKey)` }, tip: h.keywords.length ? "Keywords: " + h.keywords.join(", ") : "",
    date: !h.date ? "no date" : h.file_date ? `<span title="The file's date: when it was taken is not known${h.catalogs.some(c => c.library) ? "" : " (Read details, in Duplicates (Images) → Find, reads it)"}">file ${esc(h.date.slice(0, 10))}</span>` : esc(h.date.slice(0, 10)),
    more: `<span class="pill ${h.photo.here ? "ok" : "warn"}" title="${h.photo.here ? "Where it is" : "Where it is: not reachable now"}">${esc(placeName(h.place))}</span> ` + h.catalogs.map(c => `<a class="pill" href="${c.library ? `#/finalcut/${encodeURIComponent(c.library)}` : `#/catalog/${c.id}`}" title="Open ${esc(c.name)}" onclick="event.stopPropagation()">${esc(c.name)}</a>`).join(" ") + (h.catalogs.length ? "" : `<span class="pill">in no catalog</span>`) + h.tags.map(t => ` <span class="pill ok" title="Tag">${esc(t)}</span>`).join("") });
  const left = XR.total - XR.photos.length;
  return `${XR.total ? `<div class="phs" id="xphs">${XR.photos.map(card).join("")}</div>` : `<div class="empty">${xAsked() || XQ.catalogs.length ? "No photos found." : "The catalogs have no photos yet."}</div>`}
    ${left > 0 ? `<div class="btns"><button onclick="actions.xMore()">Show more (${num(left)} left)</button></div>` : ""}`;
}

// ---------- duplicates (file): Backup Manager's lists ----------

let FD = null, FLIMIT = 50, FOTHER = false;      // the drives ({ rows }), or the drive open
const filesDrive = () => decodeURIComponent(location.hash.replace(/^#\/files\/?/, "").replace(/^#.*/, ""));
function filesPage() {
  const id = filesDrive(), intro = `Photos and videos whose file is more than once on the <b>same physical drive</b> (its volumes together; a Mac counts as one), from Backup Manager's lists: same name, in a folder of the same name, same size and date. The same file on two drives is a copy, not a duplicate. Open a drive to see also those under other names or in other folders.`;
  if (!FD) return ERR ? "" : `<p class="sub">Reading Backup Manager's lists…</p>`;
  if (!id) return !FD.rows ? "" : `<p class="sub">${intro}</p>
    <div class="tw"><table><tr><th>Drive</th><th>Scanned</th><th class="r">Files duplicated</th><th class="r">Extra copies</th><th class="r">Space they take</th></tr>${FD.rows.map(d =>
      `<tr><td><a href="#/files/${encodeURIComponent(d.id)}"><b>${esc(d.label)}</b></a>${d.here ? ` <span class="pill ok">here</span>` : ""}</td><td class="sub">${d.scanned ? when(d.scanned) : ""}</td>
        ${d.files ? `<td class="r num">${num(d.files)}</td><td class="r num">${num(d.extra)}</td><td class="r num">${bytes(d.bytes)}</td>` : `<td class="r sub">none</td><td></td><td></td>`}</tr>`).join("")}</table></div>
    <p class="sub">After changes made in Finder or another app, scan the drive in Backup Manager. What PhotoCatalog moves is reported to it.</p>`;
  if (FD.id !== id) return `<p class="sub">Loading…</p>`;
  const names = m => Object.entries(m).map(([n, c]) => `${num(c)} in ${esc(n)}`).join(", ");
  // what happens when the copies in one folder stay
  const row = (g, f, i) => { const k = f.keep, n = k.free + k.repoint, two = g.folders.length === 2, them = two && g.files === 1 ? "The other copy" : "The other copies";
    return `<tr><td><span class="mono" style="overflow-wrap:anywhere">${esc(f.shown)}</span>${f.label ? ` <span class="pill">${esc(f.label)}</span>` : ""}
      <div class="sub">${Object.keys(f.lightroom).length ? `Used by Lightroom: ${names(f.lightroom)}.` : "Not used by Lightroom."}</div>
      ${f.away ? "" : `<div class="sub"><b>If ${g.files === 1 ? "this one stays" : "these stay"}:</b> ${n ? `${num(n)} of the other ${g.files * (g.folders.length - 1) === 1 ? "copy" : "copies"} moved out.` : "nothing can be moved out."}
        ${k.repoint ? `Lightroom (${k.changes.map(esc).join(", ")}) then uses ${g.files === 1 ? "this one" : "these"} instead of ${num(k.repoint)} of them; edits and keywords are kept.` : ""}
        ${k.merge ? `${num(k.merge)} ${k.merge === 1 ? "is" : "are"} in the catalog twice: ${k.merge === 1 ? "it becomes a virtual copy" : "they become virtual copies"} of the photo that stays, with ${k.merge === 1 ? "its" : "their"} own edits.` : ""}
        ${k.away ? `${num(k.away)} can't be reached now.` : ""}${k.fixed ? ` ${num(k.fixed)} hidden or inside a library: stay.` : ""}</div>`}
      ${f.away ? "" : Object.entries(k.stays).map(([why, c]) => `<div class="sub">${num(c)} can't be moved: ${esc(why)}.</div>`).join("")}
      ${!f.away && Object.keys(k.catalogs).length + Object.keys(k.leaves).length ? `<div class="sub warnt" title="Unless the copy that stays is in them too">${them} leave${them.endsWith("y") ? "s" : ""} these catalogs: ${names(sumOf(k.catalogs, k.leaves))}</div>` : ""}</td>
    <td class="r" style="white-space:nowrap">${f.away ? `<span class="sub">${esc(f.away)}</span>` : `<button class="small" onclick="actions.fileReveal(${J(g.id)}, ${i})">Show in Finder</button>
      <button class="small primary" ${n ? OFF() : "disabled"} title="The other copies are moved to a folder you choose. Nothing is deleted" onclick="actions.fileKeep(${J(g.id)}, ${i})">Keep ${g.files === 1 ? "this one" : "these"}…</button>`}</td></tr>`; };
  const tab = (o, t) => `<a class="${FOTHER === o ? "on" : ""}" href="javascript:void(0)" onclick="actions.fileList(${o})">${t}</a>`;
  return `<p class="sub"><a href="#/files">← All drives</a></p><h2 style="margin:6px 0">${esc(FD.label)}</h2>
    <nav class="steps">${tab(false, "Same name and folder name")}${tab(true, "Other names or folders")}</nav>
    ${FD.other !== FOTHER ? `<p class="sub">Loading…</p>` : `${FD.files ? `<p><b>${plural(FD.files, "file")}</b> ${FOTHER ? "probably more than once on this drive, under another name (photo-1, photo copy…) or in a folder of another name" : "more than once on this drive"}; the extra copies take ${bytes(FD.bytes)}.${FD.scanned ? ` <span class="sub">Scanned ${when(FD.scanned)}.</span>` : ""}</p>
    <p class="sub">Each box is a set of files that are in all the places it shows. Choose the place whose copies stay: the others are moved out, to a folder you choose, and nothing is deleted. Each file is first compared with the one that stays${FOTHER ? ": here they only have the same size and type and a similar name or the same date, so some may turn out to be different, and those stay" : ""}. Backup Manager's lists are updated right after. If this drive has a backup, do the same there.</p>` : `<div class="empty">${FOTHER ? "No likely copies under other names or in other folders." : "No photo or video is on this drive more than once under the same name."}</div>`}
    ${FD.groups.map(g => `<div class="card" style="margin-bottom:12px"><div class="hd"><b>${plural(g.files, "file")}, ${g.files === 1 ? "" : "each "}in ${g.folders.length} ${FOTHER ? "copies" : "folders"}</b><span class="num">${bytes(g.bytes)} extra</span></div>
      <table>${g.folders.map((f, i) => row(g, f, i)).join("")}</table>
      <details><summary class="sub">The files</summary><table>${g.list.map(x => `<tr>${(x.names || [x.name]).map(n => `<td class="mono" style="overflow-wrap:anywhere">${esc(n)}</td>`).join("")}<td class="r num">${bytes(x.size)}</td></tr>`).join("")}</table>${g.files > g.list.length ? `<p class="sub">… and ${num(g.files - g.list.length)} more</p>` : ""}</details></div>`).join("")}
    ${FD.total > FD.groups.length ? `<div class="btns"><button onclick="FLIMIT+=200; load()">Show more (${num(FD.total - FD.groups.length)} left)</button></div>` : ""}`}`;
}
const sumOf = (a, b) => { const r = { ...a }; for (const [n, x] of Object.entries(b)) r[n] = (r[n] || 0) + x; return r; };

// ---------- videos ----------

function videosPage() {
  if (!VID) return `<p class="sub">Loading…</p>`;
  const v = VID, places = v.places.filter(p => p.kind !== "finalcut");
  const order = (VORDER || (VORDER = places.map(p => p.place))).filter(p => places.some(x => x.place === p));
  for (const p of places) if (!order.includes(p.place)) order.push(p.place);
  VORDER = order;
  const by = Object.fromEntries(v.places.map(p => [p.place, p])), kindName = { folder: "", library: "Photos library", finalcut: "Final Cut library" };
  const tile = (big, label, sub) => `<div class="card" style="flex:1;min-width:180px"><div style="font-size:26px;font-weight:600">${big}</div><div><b>${label}</b></div><div class="sub">${sub}</div></div>`;
  const orderHtml = order.map((p, i) => `<div class="tr" draggable="true" ondragstart="DRAG=${i}" ondragover="event.preventDefault()" ondrop="actions.movePlace(DRAG, ${i})">
      <span class="sub num" style="width:20px">${i + 1}</span><b>${esc(by[p].name)}</b> <span class="sub">${esc(by[p].where)}${kindName[by[p].kind] ? " · " + kindName[by[p].kind] : ""} · ${num(by[p].videos)} videos</span>
      <span style="margin-left:auto" class="ctl"><button class="small" ${i ? "" : "disabled"} onclick="actions.movePlace(${i}, ${i - 1})" title="Prefer it more">↑</button>
      <button class="small" ${i < order.length - 1 ? "" : "disabled"} onclick="actions.movePlace(${i}, ${i + 1})" title="Prefer it less">↓</button></span></div>`).join("");
  const copy = c => {
    const id = esc(JSON.stringify(c.id)), fixed = c.kind === "finalcut" ? `<span class="pill">Final Cut: stays</span>` : "";
    return `<div class="tr ${c.decision === "discard" ? "gone" : ""}"><div style="min-width:0;flex:1"><b>${esc(c.name)}</b> <span class="where ${c.here ? "" : "away"}">${esc(c.place_name)}</span>
        ${c.id && c.here && c.kind === "folder" ? `<a href="javascript:void(0)" class="sub" onclick="actions.reveal(${id})">Show in Finder</a>` : ""}<div class="sub mono" style="overflow-wrap:anywhere">${esc(c.path)}</div></div>
      ${c.done ? `<span class="pill ok">${esc(c.done)}</span>` : fixed || `<span class="ctl"><button class="small ${c.decision === "keep" ? "kept" : ""}" onclick="actions.video(${id}, '${c.decision === "keep" ? "" : "keep"}')">Keep</button>
        <button class="small ${c.decision === "discard" ? "disc" : ""}" onclick="actions.video(${id}, '${c.decision === "discard" ? "" : "discard"}')">Discard</button></span>`}</div>`;
  };
  const sets = v.sets.map(s => { const pic = s.copies.find(c => c.here && c.id);
    return `<div class="card vset"><div class="vpic">${pic ? `<img loading="lazy" src="photo://preview/${encodeURIComponent(pic.id)}" onerror="this.remove()">` : `<span class="sub">not connected</span>`}<div class="num">${bytes(s.size)}</div></div>
      <div style="flex:1;min-width:0">${s.copies.map(copy).join("")}</div></div>`; }).join("");
  const head = `<div style="display:flex;gap:12px;flex-wrap:wrap;margin:14px 0">
      ${tile(num(v.total), "sets of the same size", `among ${num(v.videos)} videos in ${SCOPE.includes(EVERY) && !PLACES.length ? "all your drives and folders" : chosen().length ? "the catalogs and drives chosen" : "your catalogs"}`)}
      ${tile(bytes(v.extra), "in extra copies", "still to decide")}
      ${tile(num(v.discards), "discarded", v.discards ? `${bytes(v.discard_bytes)} · <a href="#/clean/videos">Clean →</a>` : "nothing yet")}</div>
    ${routeId() === "review" ? "" : `<p class="sub">Videos of exactly the same size are almost always the same video, whatever their names. No drive is needed to decide. Before a video is moved, Clean compares it with the copy that stays:
    if they differ, or can't be compared then, it stays where it is.</p>
    <div class="btns"><button class="primary" ${v.total ? "" : "disabled"} onclick="location.hash='#/videos/review'">Review ${num(v.total)} sets →</button></div>`}`;
  if (routeId() !== "review") return head;
  return `${head}<div class="card" style="margin:12px 0"><details ${v.discards ? "" : "open"}><summary style="font-size:14px;color:var(--ink)"><b>Decide all at once</b>: which copy stays?</summary>
      <p class="sub">Of each set, the copy in the first of these places stays and the others are discarded. Change the order with the arrows or by dragging. What you decided by hand is not changed.</p>
      <div class="tw">${orderHtml}</div>
      <div class="btns"><button class="primary" ${S.busy || !v.total ? "disabled" : ""} onclick="actions.keepFirst()">Keep the first, discard the others</button>
      <button ${S.busy || !v.discards ? "disabled" : ""} onclick="actions.clearVideos()">Undo these decisions</button></div></details></div>
    <div class="btns" style="margin:14px 0"><input type="search" id="vfind" placeholder="Name or folder" value="${esc(VOPT.find)}" onchange="VOPT.find=this.value; VOPT.limit=100; load()" style="max-width:240px">
      <select style="width:auto" onchange="VOPT.place=this.value; VOPT.limit=100; load()"><option value="">In any place</option>${v.places.map(p => `<option value="${esc(p.place)}" ${VOPT.place === p.place ? "selected" : ""}>${esc(p.name)} (${esc(p.where)})</option>`).join("")}</select>
      <label class="ck"><input type="checkbox" ${VOPT.settled ? "checked" : ""} onchange="VOPT.settled=this.checked; load()"> Also decided sets</label>
      <span class="sub">${num(v.matching)} sets, the biggest videos first</span></div>
    ${sets || `<div class="empty">${v.total ? "Every set is decided." : "No videos of the same size."}</div>`}
    ${v.matching > v.sets.length ? `<div class="btns"><button onclick="VOPT.limit+=200; load()">Show more</button></div>` : ""}`;
}

// ---------- find ----------

let FIND = { signals: ["phash"], logic: "OR", keep: true }, READY = null;
// what each signal needs besides the list: the details (quick to read) or the fingerprints (slow)
const NEEDS = { phash: "prints", fuzzy: "prints", blank: "prints", date: "details", dims: "details", name: "details" };
// Details and fingerprints: how many photos have them, in all and by drive or Mac, and the buttons to read or make the
// missing ones. In Find for the catalogs under Look in, in a catalog's page for that one (`cat`).
function prepCard(rd, cat, all) {
  const rows = all || rd.rows || [], on = r => ticked(PLACES, r.place), n = rows.filter(on).length;
  const box = (checked, some, click) => cat ? "" : `<input type="checkbox" ${checked ? "checked" : ""} data-part="${some ? 1 : 0}" onchange="${click}"> `;
  const cell = (x, photos, prints, place) => {
    const pct = photos ? Math.floor(100 * x.ready / photos) : 100, left = x.here + x.elsewhere, args = `${prints}, ${place == null ? "null" : J(place)}, ${cat ? J(cat) : "null"}`;
    const why = !left ? "Nothing left to do" : !x.here ? `Not reachable now: ${place == null ? "connect a drive" : place.startsWith("drive ") ? "connect the " + place : "do it on " + place}` : S.busy ? "Wait until the running task ends" : x.elsewhere ? `${num(x.elsewhere)} more are not reachable now` : "";
    return `<td><b>${pct}%</b> <span class="sub">${left ? `${num(left)} missing` : "all done"}</span></td><td class="r"><button class="small" title="${esc(why)}" ${x.here && !S.busy ? "" : "disabled"} onclick="actions.prepare(${args})">${prints ? "Add fingerprints" : "Read details"}${x.here ? ` (${num(x.here)})` : ""}</button></td>`;
  };
  const line = (r, name, place) => `<tr><td><label class="ck">${place == null ? box(n > 0, n > 0 && n < rows.length, "actions.place(null)") : box(on(r), false, `actions.place(${J(place)})`)}${name}</label>${r.details.elsewhere + r.prints.elsewhere && !(r.details.here + r.prints.here) ? ` <span class="pill warn">not reachable now</span>` : ""}</td><td class="r num">${num(r.photos)}</td>${cell(r.details, r.photos, false, place)}${cell(r.prints, r.photos, true, place)}</tr>`;
  const names = rows.filter(on).map(r => r.place);
  return fold("places", `<b>Where</b>: ${cat ? plural(rows.length, "place") + ", details and fingerprints" : chosenText(names, rows.length, "drive")}`, `<div class="tw" style="margin-top:8px"><table><tr><th>${cat ? "Where" : "Search on"}</th><th class="r">Photos</th><th colspan="2">Details</th><th colspan="2">Fingerprints (pHash)</th></tr>
      ${rows.length === 1 ? "" : line(rd, `<b>All</b>${n < rows.length && !cat ? ` <span class="sub">${num(n)} of ${num(rows.length)} chosen</span>` : ""}`, null)}${rows.map(r => line(r, esc(placeName(r.place)), r.place)).join("")}</table></div>
    <p class="sub" style="margin:6px 0 0"><b>Details</b> (capture date, camera, dimensions): quick, also read when a folder is added or refreshed. <b>Fingerprints</b> compare pictures by their content: slow, each whole picture is read; stop any time, they go on where they stopped.${cat ? "" : " Not needed for all photos: with AND, below, only the likely copies get them."}</p>`);
}
const add = (a, b) => ({ ready: a.ready + b.ready, here: a.here + b.here, elsewhere: a.elsewhere + b.elsewhere });
function findPage() {
  const none = { ready: 0, here: 0, elsewhere: 0 }, st = S.stats, every = READY?.rows || [];
  // what the ticked drives have
  const rd = every.filter(r => ticked(PLACES, r.place)).reduce((a, r) => ({ photos: a.photos + r.photos, details: add(a.details, r.details), prints: add(a.prints, r.prints) }), { photos: 0, details: none, prints: none });
  const prints = FIND.signals.some(k => NEEDS[k] === "prints"), quick = FIND.signals.filter(k => NEEDS[k] !== "prints");
  // all must match: the quick signals choose the photos, only those are fingerprinted
  const some = prints && FIND.logic === "AND" && quick.length > 0, all = prints && !some;
  const needDetails = rd.details.here > 0 && FIND.signals.some(k => NEEDS[k] === "details");
  const needPrep = needDetails || prints && rd.prints.here > 0;
  const label = !needPrep ? "Find duplicates" : some ? "Find, fingerprinting only the candidates"
    : all && rd.prints.here ? `Make ${num(rd.prints.here)} fingerprints and find` : `Read ${num(rd.details.here)} details and find`;
  const prep = prepCard(rd, null, every);
  return `${prep}<div class="cols" style="margin-top:14px"><div class="card">
      <div class="lbl">Photos are grouped when they share</div>
      ${SIGNALS.map(k => `<div><label class="ck"><input type="checkbox" ${FIND.signals.includes(k) ? "checked" : ""} onchange="FIND.signals = this.checked ? [...FIND.signals, '${k}'] : FIND.signals.filter(x => x !== '${k}'); render()"> <b>${SIG[k]}</b></label><span class="sub">${SIG_HELP[k]}${NEEDS[k] && rd[NEEDS[k]].ready < rd.photos ? ` · needs ${NEEDS[k] === "prints" ? "fingerprints" : "details"}` : ""}</span></div>`).join("")}
      <div class="lbl" style="margin-top:12px">Logic</div>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "OR" ? "checked" : ""} onchange="FIND.logic='OR'; render()"> any of them (OR)</label>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "AND" ? "checked" : ""} onchange="FIND.logic='AND'; render()"> all of them (AND)</label>
      <p class="sub" style="margin:6px 0 0">${some ? `Photos are first compared by ${quick.map(k => SIG[k]).join(" and ")}; only those that match are fingerprinted.` : prints && quick.length ? "With OR every photo needs its fingerprint. To fingerprint only the likely copies, choose AND, or leave pHash out and check the groups in Review." : !prints ? "In Review, Check with pHash compares the pictures of the groups found." : ""}</p>
      <div style="margin-top:12px"><label class="ck"><input type="checkbox" ${FIND.keep ? "checked" : ""} onchange="FIND.keep=this.checked"> Keep the groups already decided (one photo kept) as they are</label></div>
      <div class="btns"><button class="primary" ${S.busy || !rd.photos ? "disabled" : ""} title="${rd.photos ? "" : "No photos in the catalogs and drives chosen"}" onclick="actions.find(${needPrep})">${label}</button>
        ${needPrep ? `<button ${S.busy ? "disabled" : ""} onclick="actions.find(false)" title="With the details and fingerprints there are now">Find now</button>` : ""}</div>
    </div><div class="card"><div class="lbl">So far</div><dl>
      ${S.search ? `<dt>Last search</dt><dd>${when(S.search.at)}, in ${S.search.catalogs.length ? S.search.catalogs.map(esc).join(", ") : "all catalogs"}</dd>` : ""}
      <dt>Photos</dt><dd>${num(st.photos)}</dd><dt>Groups</dt><dd>${num(st.groups)} <a href="#/review">review →</a></dd>
      <dt>Kept</dt><dd>${num(st.keep)}</dd><dt>Discarded</dt><dd>${num(st.discard)} (${bytes(st.discard_bytes)})</dd></dl>
      <p class="sub">A search replaces the groups of the last one, except those already decided. Every group gets all nine signals, so Review can filter on any of them. Groups whose pictures match by content come first.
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

// The groups listed if the filters were off: all of them, or only those on what the fingerprints say (`prints`), which
// hide the very groups still to be checked.
function withoutFilters(prints) {
  const was = [FILT, ONLY_VIDEO, ONLY_HERE, ACROSS, ONLY_CATS];
  FILT = new Set(prints ? [...FILT].filter(k => NEEDS[k] !== "prints") : []);
  if (!prints) ONLY_VIDEO = ONLY_HERE = ACROSS = ONLY_CATS = false;
  const l = visible();
  [FILT, ONLY_VIDEO, ONLY_HERE, ACROSS, ONLY_CATS] = was;
  return l;
}
function noGroups() {
  if (!GROUPS.length) return `<div class="empty">No groups yet: <a href="#/find">find duplicates</a>.</div>`;
  const n = withoutFilters().length, on = [...[...FILT].map(k => SIG[k]), ONLY_VIDEO && "With video", ONLY_HERE && "On this Mac", ACROSS && "Across drives", ONLY_CATS && "In 2+ catalogs"].filter(Boolean);
  return n ? `<div class="empty">${num(n)} group${n === 1 ? "" : "s"} hidden by the filter${on.length === 1 ? "" : "s"} ${esc(on.join(", "))}.<div class="btns" style="justify-content:center"><button onclick="actions.noFilters()">Show them</button></div></div>` : `<div class="empty">No group to list.</div>`;
}

function hiddenNote(list) {
  const acc = SHOW_ACCEPTED ? 0 : GROUPS.filter(g => g.accepted).length, settled = SHOW_SETTLED ? 0 : visible(true).length - list.length;
  const parts = [settled ? `${num(settled)} settled` : "", acc ? `${num(acc)} accepted` : ""].filter(Boolean);
  return parts.length ? ` (${parts.join(", ")} hidden)` : "";
}

// Whether the pictures of a group are still to be compared, and what comparing them said.
const toCheck = g => !g.signals.phash && !g.accepted && g.unchecked > 0 && g.here > 0;
function checkNote(g) {
  if (g.signals.phash) return "";
  if (g.unchecked) return `<div class="sub" title="No fingerprint yet, or the photo can't be read from here">${g.unchecked === g.n ? "pictures not compared" : `${num(g.unchecked)} not compared`}</div>`;
  if (g.match === 0) return `<div class="sub warnt" title="The pHash says that these are different pictures. It can miss crops and heavy edits.">checked: different pictures</div>`;
  return g.match > 0 ? `<div class="sub warnt" title="The pHash says that only some of these are the same picture">checked: only some the same</div>` : "";
}

function reviewPage() {
  const list = visible(), st = S.stats;
  const dots = g => `<span class="dots">${SIGNALS.map(k => `<i class="${g.signals[k] ? "y" : ""} ${k === "phash" ? "ph" : k === "fuzzy" ? "fz" : ""}" title="${SIG[k]}"></i>`).join("")}</span>`;
  const chip = (on, click, label, title) => `<span class="sf ${on ? "on" : ""}" title="${esc(title)}" onclick="${click}; render()">${label}</span>`;
  return `<div class="rv-tools"><span class="sub">${num(GROUPS.length)} groups · ${num(st.keep)} kept · ${num(st.discard)} discarded (${bytes(st.discard_bytes)})${S.search?.catalogs.length ? ` · searched in ${S.search.catalogs.map(esc).join(", ")}` : ""}</span>
      ${(ids => ids.length ? `<button ${S.busy ? "disabled" : ""} title="Makes the fingerprints of the photos of the groups listed (not of all photos) and compares their pictures. A group with different pictures is split. Decisions stay." onclick="actions.check(withoutFilters(true).filter(toCheck).map(g => g.id))">Check ${num(ids.length)} group${ids.length === 1 ? "" : "s"} with pHash</button>` : "")(withoutFilters(true).filter(toCheck))}
      ${st.discard_outside ? `<span class="warnt" title="Discards of photos that are in no group (decided before the last Find duplicates). Clean & export still handles them.">· ${num(st.discard_outside)} of them in no group</span>` : ""}</div>
    ${MODE === "seq" ? seqPanel() : flowPanel()}
    <div class="rv"><div class="rv-left">
      <div class="sigf vt">${chip(SHOW_SETTLED, "SHOW_SETTLED=!SHOW_SETTLED", "Show settled", "Also list the groups with one photo left")}${chip(SHOW_ACCEPTED, "SHOW_ACCEPTED=!SHOW_ACCEPTED", "Show accepted", "Also list the groups you accepted as not duplicates (all photos kept)")}${chip(HIDE_DISCARDED, "HIDE_DISCARDED=!HIDE_DISCARDED", "Hide discarded", "Hide the discarded photos of a group")}</div>
      <div class="sub" style="padding:6px 12px;border-bottom:1px solid var(--ln)">${num(list.length)} groups listed${hiddenNote(list)}</div>
      <div class="glist" id="glist">${list.map(g => `<div class="gi ${ACTIVE === g.id ? "on" : ""}" onclick="actions.open(${g.id})">
          <div class="nm">${g.accepted ? `<span class="pill ok">accepted</span> ` : ""}${esc(g.label || "group " + g.id)}</div><div class="sub">${g.n} photos${g.discards ? `, ${g.discards} discarded` : ""}${dots(g)}</div>${checkNote(g)}</div>`).join("")
          || noGroups()}</div>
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
  rating, pick, color, wb (from the Lightroom catalogs that list it), lightroom (their names), catalogs (names of all the catalogs it is in), source, kind (folder, library, photos), here.
  <b>The group</b>: count, min("added"), max("size"). A photo without a field the formula uses is left undecided; has("caption") tests one.
  <b>Examples</b>:<br><code>added == min("added")</code> the earliest added
  <br><code>kind == "library" &amp;&amp; size &gt; 2</code>
  <br><code>/^IMG_\\d+/.test(orig) &amp;&amp; !edited</code>
  <br><code>taken &lt; "2020" || model.includes("iPhone")</code>
  <br><code>catalogs.includes("Travel")</code> those in the catalog Travel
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
      <div class="sigf" style="grid-template-columns:1fr 1fr"><span class="sf ${ONLY_VIDEO ? "on" : ""}" onclick="ONLY_VIDEO=!ONLY_VIDEO; saveFlow(); render()" title="Only groups with a video">With video</span><span class="sf ${ONLY_HERE ? "on" : ""}" onclick="ONLY_HERE=!ONLY_HERE; saveFlow(); render()" title="Only groups with photos this Mac can reach">On this Mac</span><span class="sf ${ACROSS ? "on" : ""}" onclick="ACROSS=!ACROSS; saveFlow(); render()" title="Only groups with copies on more than one disk (external drives, or Macs): hides the groups whose copies are all on the same disk. Shows every photo of the groups it keeps.">Across drives</span><span class="sf ${ONLY_CATS ? "on" : ""}" onclick="ONLY_CATS=!ONLY_CATS; saveFlow(); render()" title="Only groups whose picture is in more than one catalog (photos not discarded), even when it is one file">In 2+ catalogs</span></div>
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
    ${checkNote({ ...DETAIL, n: ps.length })}${toCheck({ ...DETAIL, here: ps.filter(p => p.here).length }) ? `<div class="btns"><button ${S.busy ? "disabled" : ""} onclick="actions.check([${DETAIL.id}])">Check with pHash</button></div>` : ""}
    <div class="cards">${ps.map(card).join("")}</div>`;
}

function afterReview() {
  const a = document.querySelector(".gi.on");
  if (a && !a.dataset.seen) { a.scrollIntoView({ block: "nearest" }); }
}

// ---------- photos in no catalog, or in several ----------

let COVER = null, PICK = {}, OPEN_SRC = {};
const MAX_DIRS = 300;
function coverage() {
  if (!COVER) { get("coverage").then(c => { COVER = c; if (route() === "catalogs") render(); }).catch(e => { ERR = e.message; render(); }); return `<p class="sub">Checking…</p>`; }
  const c = COVER, looseN = c.loose.reduce((a, l) => a + l.photos, 0), looseB = c.loose.reduce((a, l) => a + l.bytes, 0);
  const dirsN = c.loose.reduce((a, l) => a + l.folders.length, 0), pct = c.folder_photos ? Math.floor(100 * c.catalogued / c.folder_photos) : 100;
  const stale = c.stale ? `<div class="msg">Photos were listed after the last search for duplicates, so photos already in a catalog or library may show here as missing from one.
      <a href="#/find">Find duplicates</a> again for an up-to-date answer.</div>` : "";
  if (!c.catalogs) return "";
  const tile = (big, label, sub) => `<div class="card" style="flex:1;min-width:200px;margin:0"><div style="font-size:26px;font-weight:600">${big}</div><div><b>${label}</b></div><div class="sub">${sub}</div></div>`;
  const several = c.multi_groups + c.multi_files;
  const tiles = `<h2>Are all photos in a catalog?</h2><p class="sub">All the photos in ${S && SH?.folder ? "Backup Manager's drives and folders" : "the folders listed"}. Only those in a catalog take part in Duplicates (Images), unless All photos is chosen there.</p><div style="display:flex;gap:12px;flex-wrap:wrap;margin:14px 0">
      ${tile(`${pct}%`, "are in a catalog", `${num(c.catalogued)} of ${num(c.folder_photos)} (discards left out)${c.sent ? ` · ${num(c.sent)} added to Photos here` : ""}${c.copies ? ` · ${num(c.copies)} copies of catalogued files` : ""}`)}
      ${tile(num(looseN), "in none", (looseN ? `${bytes(looseB)} in ${num(dirsN)} folder${dirsN === 1 ? "" : "s"} ` : c.hidden ? "" : "Every photo is in a catalog.") + (c.hidden ? `<div>${num(c.hidden)} only in hidden catalogs</div>` : ""))}
      ${tile(num(c.one), "in one", "as this file, or as a copy")}
      ${tile(num(several), "in more than one", several ? `${c.multi_groups ? `${num(c.multi_groups)} as copies (<a href="javascript:void(0)" onclick="actions.reviewMulti()">review them</a>)` : ""}${c.multi_groups && c.multi_files ? " · " : ""}${c.multi_files ? `${num(c.multi_files)} as one file in several catalogs` : ""}` : "Each picture is in one catalog at most.")}</div>`;
  const looseHtml = c.loose.map(l => {
    const pick = PICK[l.source] || new Set(), open = OPEN_SRC[l.source] ?? c.loose.length === 1, dirName = d => d === "." || d.endsWith("/.") ? d.slice(0, -2) : d, own = d => d === "." || d.endsWith("/.");
    const rows = l.folders.slice(0, MAX_DIRS).map(f => `<tr><td style="width:24px"><input type="checkbox" ${pick.has(f.dir) ? "checked" : ""} onchange="actions.pickDir('${l.source}', ${esc(JSON.stringify(f.dir))}, this.checked)"></td>
        <td><span class="mono">${esc(dirName(f.dir) || (own(f.dir) ? l.root : "(all of it)"))}</span>${own(f.dir) ? ` <span class="sub">only files directly in it</span>` : ""}${(f.namesakes || []).map(twinNote).join("")}${l.here ? ` <a href="javascript:void(0)" class="sub" onclick="actions.revealDir('${l.source}', ${esc(JSON.stringify(f.dir))})">Show in Finder</a>` : ""}</td>
        <td class="r num">${num(f.photos)}${f.videos ? `<div class="sub">${num(f.videos)} videos</div>` : ""}${f.unhashed ? `<div class="sub warnt" title="No preview could be made: compared by name, date and size only">${num(f.unhashed)} not compared by content</div>` : ""}</td>
        <td class="r num">${bytes(f.bytes)}</td></tr>`).join("");
    const more = l.folders.length > MAX_DIRS ? `<tr><td></td><td class="sub" colspan="3">and ${num(l.folders.length - MAX_DIRS)} more folders </td></tr>` : "";
    const paths = l.folders.map(f => (l.root + "/" + dirName(f.dir)).replace(/\/$/, "")).join("\n");
    return `<div class="card"><div class="hd" style="display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap">
        <div><a href="javascript:void(0)" onclick="OPEN_SRC['${l.source}']=!${open}; render()">${open ? "▾" : "▸"} <b>${esc(l.name)}</b></a> <span class="where ${l.here ? "" : "away"}">${esc(l.place)}</span>
          <span class="sub">${num(l.photos)} photos · ${bytes(l.bytes)} · ${num(l.folders.length)} folder${l.folders.length === 1 ? "" : "s"}</span></div>
        <div class="btns" style="margin:0"><button class="primary" ${S.busy || !pick.size ? "disabled" : ""} onclick="actions.toCatalog('${l.source}')">Add ${pick.size ? num(pick.size) + " " : "the "}chosen to a catalog…</button>${l.here ? `<button ${S.busy || !pick.size ? "disabled" : ""} onclick="actions.addToPhotos('${l.source}', true)">Copy to Photos…</button>
          <button ${S.busy || !pick.size ? "disabled" : ""} onclick="actions.addInLightroom('${l.source}')">Add in Lightroom…</button>` : ""}</div></div>
      ${open ? `<div class="tw" style="margin-top:8px"><table><tr><th>${true ? `<input type="checkbox" title="All" ${pick.size && pick.size === Math.min(l.folders.length, MAX_DIRS) ? "checked" : ""} onchange="actions.pickAll('${l.source}', this.checked)">` : ""}</th><th>Folder</th><th class="r">Photos</th><th class="r">Size</th></tr>${rows}${more}</table></div>
      <details style="margin-top:8px"><summary class="sub">The folder paths</summary><p class="sub">In Lightroom Classic: <b>File → Import Photos and Video</b>, choose the folder, choose <b>Add</b> at the top (the files stay where they are), Import.
        Then read the catalog again here: the photos count as catalogued.</p>
        <textarea readonly rows="${Math.min(8, l.folders.length)}" class="mono" style="width:100%" onclick="this.select()">${esc(paths)}</textarea></details>` : ""}</div>`;
  }).join("");
  const multi = c.multi.map(m => `<tr><td>${m.catalogs.map(esc).join(" <span class='sub'>+</span> ")}
      ${m.files ? `<details><summary class="sub">the files</summary><pre class="mono" style="white-space:pre-wrap">${esc(m.paths.join("\n"))}${m.files > m.paths.length ? `\n… and ${num(m.files - m.paths.length)} more` : ""}</pre></details>` : ""}</td>
      <td class="r num">${m.groups ? num(m.groups) : "–"}</td><td class="r num">${m.files ? num(m.files) : "–"}</td></tr>`).join("");
  return `${tiles}${stale}
    ${looseHtml ? `<h2>In no catalog</h2><p class="sub">Tick folders and add them to a local catalog; or copy them into this account's Photos library, or import them in Lightroom.</p>${looseHtml}` : ""}
    ${multi ? `<h2>In more than one catalog</h2><p class="sub">As one file that several catalogs have: open one of them and take it out there (<b>Also in another catalog</b>). As copies: review them as duplicates.</p>
      <div class="tw"><table><tr><th>In these catalogs</th><th class="r">Copies (groups)</th><th class="r">One file</th></tr>${multi}</table></div>${c.multi_groups ? `<div class="btns"><button onclick="actions.reviewMulti()">Review the copies</button></div>` : ""}` : ""}`;
}

// ---------- clean & export ----------

let PENDING = null;
function cleanPage() {
  const vid = videoRoute(), what = vid ? "videos" : "photos";
  if (!PENDING) { get("pending/" + what).then(p => { if (route() === "clean" && vid === videoRoute()) { PENDING = p; render(); } }); return `<p class="sub">Loading…</p>`; }
  const rows = PENDING.map(p => {
    const what = p.kind === "folder" ? "Move them out of the folder…" : p.kind === "photos" || p.kind === "library" ? "Add them to an album in Photos…" : "Mark them in Lightroom…";
    return `<tr><td><b>${esc(p.name)}</b> <span class="sub">${KIND[p.kind]} · ${esc(p.place)}</span></td>
      <td class="r num">${num(p.here)}<div class="sub">${bytes(p.here_bytes)}</div>${p.hidden ? `<div class="sub warnt" title="Once moved, those catalogs will list them as missing">${num(p.hidden)} also in hidden or zipped catalogs</div>` : ""}</td>
      <td class="r num">${p.elsewhere ? num(p.elsewhere) : "–"}</td><td class="r num">${p.missing ? `<span class="warnt">${num(p.missing)}</span>` : "–"}</td>
      <td class="r num">${p.done ? num(p.done) : "–"}${p.shared ? `<div class="sub warnt" title="Another source (a Lightroom catalog, a folder around it) keeps the same file: it stays where it is. Discard it there too, or keep it here.">${num(p.shared)} left in place</div>` : ""}</td>
      <td class="r">${p.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.clean('${p.source}', '${p.kind}')">${what}</button>` : ""}</td></tr>`;
  }).join("");
  return `<h2>Discarded ${what}</h2>
    <div class="tw">${PENDING.length ? `<table><tr><th>Source</th><th class="r">Here, to do</th><th class="r">Elsewhere</th><th class="r">Missing</th><th class="r">Done</th><th></th></tr>${rows}</table>`
      : `<div class="empty">Nothing discarded yet.</div>`}</div>
    <p class="sub"><b>Here</b>: on this Mac or a connected drive. <b>Elsewhere</b>: on another Mac (do it there after Sync) or on a drive that is not connected.
    <b>Missing</b>: should be here but the file is gone; refreshing the folder tidies the catalog.
    Nothing is deleted: ${vid ? "each video is compared with the copy that stays, then " : ""}files in folders are moved to a folder you choose (by date), those of Photos and Lightroom are put in an album, collection or keyword for you to delete there.</p>
    <h2>Export</h2><div class="card">Copy the ${what} into one folder, arranged by date (YYYY/MM/DD). Only those this Mac can reach are copied; Photos library originals are downloaded from iCloud when needed.
      <div class="btns"><button onclick="actions.exportPhotos(false)">Export all not discarded…</button><button onclick="actions.exportPhotos(true)">Export only kept…</button></div></div>`;
}

// ---------- help ----------

function helpPage() {
  return `<div class="card" style="margin-top:14px;max-width:860px">
    <p><b>Catalogs.</b> Photos belong to catalogs. A <b>Lightroom catalog</b> (only the .lrcat is read, not the drives) and a <b>Photos library</b> hold what they list. A <b>local catalog</b> is made here, of the folders you add.
    Open one to see its photos by folder (a Photos library: by month) and what needs attention: photos missing (say where the folder is now, and the Lightroom catalog is changed to point there), and photos also in another catalog (take them out of one).
    A Lightroom catalog is changed only with Lightroom closed, after a backup.</p>
    <p><b>Hidden and zipped catalogs.</b> <b>Hide…</b> in a catalog's page leaves it out of Explore, Duplicates (Images), Clean and Export, and its ratings and keywords are not used. Nothing is forgotten: it is under <b>Hidden</b> in Catalogs, where it can be opened or shown again (then run Find duplicates again).
    A zipped Lightroom catalog (.lrcat.zip, or a backup's .zip) can be read too. It starts hidden, is never changed, and doesn't count as the other catalog when photos are taken out of one. Clean says how many files hidden or zipped catalogs also have: those catalogs will list them as missing.</p>
    <p><b>Explore.</b> Finds photos in all the catalogs, or those you choose, by name, folder, date, tag, keyword and any other detail (camera, rating, size…), on drives not connected too. The original videos in Final Cut libraries are found too, by name, library, event, date, size and tag (<b>Look in</b> can leave them out). A photo whose capture date is not known is found by its file's date.
    Click photos to choose them, then give them <b>tags</b> (PhotoCatalog's own), a <b>Lightroom</b> keyword or collection, put them in a <b>Photos</b> album or a local catalog, or copy them to a folder. Details of files are read when a folder is added; those of Lightroom and Photos at once.</p>
    <p><b>Backup Manager keeps the files.</b> Its drives and Mac folders are where a local catalog's folders are chosen, connected or not, and where the files of the catalogs are looked up. What PhotoCatalog moves is reported to it. After moving files in Finder, scan there, or Refresh a catalog here.
    Its folders are in PhotoCatalog only once a catalog has them.</p>
    <p><b>Videos.</b> In Duplicates (Images) choose Videos, then the same steps: Find shows how many have exactly the same size, Review lists them, the biggest first. Clean compares their content before it moves one. Videos in Final Cut libraries are only shown there.</p>
    <p><b>Lightroom's previews.</b> A Lightroom catalog's page shows how much its previews and helper files take. They can go to the Trash with Lightroom closed; it makes them again. The previews stay while a photo of the catalog can't be found: one may be the only picture left of it. Smart previews, edit data and backups are only shown.</p>
    <p><b>Final Cut libraries.</b> In Catalogs, those in Backup Manager's lists, and those you add with <b>Add Final Cut library…</b>. Click one (its drive connected) to see its events: missing originals, proxies, optimized media, render and analysis files. For each proxy it says <b>original found</b> (a video of the same name and length, that can be read), <b>only copy</b> (no original) or <b>not sure</b> (another length, or the original can't be reached from here).
    You can move to the Trash the proxies and optimized files whose original was found, and the render and analysis files of events with all their originals. Everything is checked again just before; the rest always stays. Final Cut must be closed.
    <b>Originals also elsewhere</b> are the folders with videos of the same size as an event's. You can move those copies out, each compared by content first: the ones in Final Cut always stay, and the library may then hold the only copy.</p>
    <p><b>Duplicates (File).</b> Photos and videos whose file is more than once on one drive, straight from Backup Manager's lists (which has the other files too). For each set choose the folder to move the copies out of. Each is moved only after its content was compared with a copy that stays, to a folder “PhotoCatalog Duplicates” where you choose; nothing is deleted. Files that a Lightroom catalog lists (and the .xmp or JPG that goes with them), hidden ones and those inside libraries can't be moved from here; when Lightroom uses every copy, use Duplicates (Images). Backup Manager is told at once and its lists follow.</p>
    <p><b>Duplicates (Images).</b> In all the catalogs, or those you choose. <b>1. Find</b> groups photos by the signals you choose. Some need the photos' <b>details</b> (quick, read when a folder is added), some their <b>fingerprints</b> (slow: the whole picture is read; stop and continue any time). <b>Read details</b> and <b>Add fingerprints</b> are there by drive, and in the page of each catalog.
    To fingerprint only the likely copies, choose quick signals and pHash with “all of them (AND)”, or find by quick signals and then <b>Check with pHash</b> in Review. <b>Look in</b> and <b>Where</b> choose the catalogs and the drives searched: both count. <b>2. Review</b> shows each group side by side (differences in red): keep or discard,
    one by one, or with a flow: rules applied in order, saved as presets. <b>3. Clean</b> does something with the discards, never deleting them.</p>
    <p><b>Several Macs.</b> The catalog is a branch of your private data repository (folder ${esc(S?.data_folder)}); <b>Sync</b> commits, pulls and pushes; it also runs by itself (<b>PhotoCatalog → Automatic Sync</b>).
    Every Mac has a name you choose (<b>PhotoCatalog → This Mac's Name…</b>; kept in <code>/Users/Shared/.machine-name</code>, shared with your other apps, never synced).
    Each catalog and folder belongs to the Mac it was added on, or to an external drive. Photos on another Mac show where they are and can be decided on anywhere;
    only their own Mac lists them, prepares them, shows them and moves them. A Mac that replaces an old one can take its name, and with it its catalogs and folders.</p>
    <p><b>In Lightroom and discarded.</b> A folder photo that a Lightroom catalog lists is one photo: discarding it moves the file away and marks it in the catalog (a collection or keyword), so you remove it in Lightroom.</p>
    <p><b>A Lightroom catalog of a Photos library.</b> On the library's page, <b>Make a Lightroom catalog…</b> makes one that lists the same originals, which stay in the library, with their keywords, captions, places and albums. The two are linked:
    a photo counts once, and later you can add the new ones. While they are in the library, never move, rename or delete those photos on disk in Lightroom.</p>
    <p><b>From Photos to Lightroom.</b> Then <b>Move its photos to folders…</b>, on the same page, takes them out of the library into folders by year and month, under their real names; the Lightroom catalog follows them and the library is retired (under Hidden).
    <b>Copy</b> leaves the library whole, for you to delete in Finder later; <b>Move</b> takes the originals out of it, so have a backup first. It doesn't start if any original is only in iCloud.</p>
    <p><b>Photos library.</b> Read through macOS (allow access in System Settings → Privacy & Security → Photos). Photos kept only in iCloud are compared by their preview when the Mac has one.</p>
    <p class="sub">PhotoCatalog ${esc(S?.version)} · <a href="javascript:void(0)" onclick="actions.checkUpdate(true)">check for updates</a></p></div>`;
}

// ---------- actions ----------

window.actions = {
  sync: () => act(() => post("sync"), r => r.message),
  discardLocal: () => { if (confirm("Take GitHub's version of the catalog?\n\nThis Mac's changes not synced yet (sources, decisions, groups) are dropped from the catalog. "
      + "They are kept as a git tag in the data folder, so they can be recovered. Your photos are not touched.")) act(() => post("discard-local"), r => r.message); },
  stop: () => post("job").then(load),
  add: kind => act(() => post("add", { kind }), r => r.cancelled ? "" : `Added ${r.name}.${r.hidden ? " It is zipped, so it is under Hidden: open it there to show it." : ""}`),
  refresh: id => act(() => post("catalog/refresh", { id })),
  toLightroom: async id => {
    const c = OPEN.row, l = [...CATS, ...HIDDEN].find(x => x.id === c.linked);
    if (l) {
      const b = await askBackup([l.name], `the photos of <b>${esc(c.name)}</b> it doesn't have yet are added, with their keywords and albums. Nothing in it is changed or removed.`);
      return b === null ? undefined : act(() => post("catalog/to-lightroom", { id, backup: b }));
    }
    const d = await dialog({ title: "Make a Lightroom catalog", html: `<p>A new Lightroom catalog lists the photos of <b>${esc(c.name)}</b> <b>where they are</b>, inside the library. Nothing is copied, moved or removed, and Photos keeps working as before.</p>
        <p><b>It gets</b> dates, places, camera details, keywords, captions and titles; albums become collections, favorites are flagged. Photos edited in Photos are in a collection <b>Edited in Photos</b>: Lightroom shows their originals, without those edits.</p>
        <p><b>Left out</b>: photos whose original is only in iCloud (download them in Photos, then add them here later), the video part of Live Photos, and the second file of RAW + JPG pairs.</p>
        <p class="sub warnt">In Lightroom, never move, rename or delete these photos on disk, or save metadata to the files: it would damage the Photos library. Removing them from the catalog is fine.</p>
        <p class="sub">Next, choose where the catalog goes.</p>`, buttons: [{ label: "Cancel", value: false }, { label: "Choose the folder…", value: true, primary: true }] });
    if (d.value) act(() => post("catalog/to-lightroom", { id }));
  },
  moveOut: async id => {
    const c = OPEN.row;
    let p; try { ERR = ""; MSG = "Looking for the originals…"; render(); p = await post("catalog/move-out", { id }); } catch (e) { ERR = e.message; } finally { MSG = ""; render(); }
    if (!p || p.cancelled) return;
    const to = `<span class="mono">${esc(p.to)}</span>`;
    const space = p.clones ? `They are on the same disk, where a copy takes no more space.` : `${bytes(p.bytes)} to copy, ${bytes(p.free)} free there.`;
    const d = await dialog({ title: "Move the photos to folders", html: `<p>${plural(p.photos, "photo")} of <b>${esc(c.name)}</b> go to ${to}, in a folder for each year and month, under their real names. None of the originals is only in iCloud. The Lightroom catalog <b>${esc(p.lightroom)}</b> then uses them there, with its edits, keywords and collections, and the library is retired.</p>
        <p>Next to them go the videos of Live Photos, the RAW files of pairs${p.edited ? ` and the edited version of ${plural(p.edited, "photo")} (<span class="mono">-edited</span>)` : ""}. RAW files and edited versions are in Lightroom too.</p>
        ${p.no_edit ? `<p class="warnt">${plural(p.no_edit, "photo")} edited in Photos ${p.no_edit === 1 ? "has" : "have"} no edited version on this disk: only the original goes.</p>` : ""}
        ${p.left ? `<p class="warnt">${plural(p.left, "other file")} stay only in the library: Recently Deleted, the other frames of bursts and the like. Details lists some.</p>` : ""}
        <p><b>Copy</b>: the library stays whole, and you delete it later, when you have checked. ${space}${p.copy ? "" : ` <b class="warnt">Not enough space.</b>`}</p>
        <p><b>Move</b>: each original leaves the library once it is safe in its folder. It can't be undone.${p.move ? "" : ` <b class="warnt">Not enough space for this either.</b>`}</p>`,
      buttons: [{ label: "Cancel", value: null }].concat(p.move ? [{ label: "Move…", value: "move", primary: !p.copy }] : [], p.copy ? [{ label: "Copy", value: "copy", primary: true }] : []) });
    if (!d.value) return;
    if (d.value === "move") {
      const w = await dialog({ title: "Do you have a backup of the Photos library?", html: `<p>The originals are taken out of <b>${esc(c.name)}</b>. Afterwards Photos can't open them, and the only way back is a backup of the library.</p>
          <p>Make one before you go on (Time Machine, or a copy of <span class="mono">${esc(c.path)}</span> on another drive), and quit Photos.</p>`,
        buttons: [{ label: "Cancel", value: null, primary: true }, { label: "I have a backup: move them", value: "yes" }] });
      if (!w.value) return;
    }
    const b = await askBackup([p.lightroom], "its photos will point to the new folders. Edits, keywords and collections are kept.");
    if (b !== null) act(() => post("catalog/move-out", { id, to: p.to, how: d.value, backed: d.value === "move", backup: b }));
  },
  newCatalog: async () => { const n = await actions.makeCatalog(); if (n) location.hash = "#/catalog/" + n; },
  makeCatalog: async () => {
    const d = await dialog({ title: "New local catalog", html: `<p class="sub">Then add folders to it. The files stay where they are.</p>`, input: { label: "Name" }, buttons: [{ label: "Cancel", value: null }, { label: "Create", value: "go", primary: true }] });
    if (!d.value) return null;
    try { ERR = ""; return (await post("catalog/new", { name: d.input })).id; } catch (e) { ERR = e.message; render(); return null; }
  },
  scope: id => { SCOPE = tickCat(SCOPE, id); VORDER = null; saveFlow(); render(); clearTimeout(STIMER); STIMER = setTimeout(load, 400); },     // several ticks, one count
  place: p => {
    const vid = route() === "videos"; PLACES = tick(PLACES, p, ((vid ? VID?.drives : READY?.rows) || []).map(r => r.place)); saveFlow(); render();
    if (vid) { VORDER = null; clearTimeout(STIMER); STIMER = setTimeout(load, 400); }
  },
  duplicatesIn: id => { SCOPE = CATS.length > 1 ? [id] : []; VORDER = null; saveFlow(); location.hash = "#/find"; },
  // Explore: only the photos are drawn again while typing. Another search chooses none.
  xRun: async more => { await explore(more); if ($("xres")) { $("xres").innerHTML = exploreResults(); $("xbar").innerHTML = xBar(); } },
  xSoon: () => { XP = xNone(); clearTimeout(XTIMER); XTIMER = setTimeout(() => actions.xRun(), 250); },
  xSet: (id, v) => { XQ.filters[id] = v; actions.xSoon(); },
  // a condition: -1 a new one; no `key`: removed
  xCond: (i, key, v) => {
    const l = XQ.filters.details = [...(XQ.filters.details || [])], kind = f => XF.details.find(d => d.id === f).kind;
    if (i < 0) l.push({ field: "model", op: XF.ops[kind("model")][0].id, value: "" });
    else if (!key) l.splice(i, 1);
    else { l[i] = { ...l[i], [key]: v }; if (key === "field") { l[i].op = XF.ops[kind(v)][0].id; l[i].value = ""; } }
    if (key !== "value") { render(); xSuggest(); if (key || i < 0) $("xc-" + (i < 0 ? l.length - 1 : i))?.focus(); }
    actions.xSoon();
  },
  xSort: s => { XQ.sort = s; actions.xRun(); },
  xScope: id => { XQ.catalogs = tickCat(XQ.catalogs, id, xCats()); render(); actions.xSoon(); },
  xMore: () => actions.xRun(true),
  xClear: () => { XQ.filters = {}; XQ.catalogs = []; render(); actions.xSoon(); },
  // choosing photos: only the cards that change are touched, so the previews stay
  xPick: (i, range) => {
    const id = k => XR.photos[k].photo.id, on = !xOn(id(i)), from = range && XP.last != null && XP.last < XR.photos.length ? XP.last : i;
    for (let k = Math.min(from, i); k <= Math.max(from, i); k++) if (xOn(id(k)) !== on) XP.ids.has(id(k)) ? XP.ids.delete(id(k)) : XP.ids.add(id(k));
    XP.last = i; actions.xMark();
  },
  xAll: () => { XP = { ...xNone(), all: true }; actions.xMark(); },
  xNone: () => { XP = xNone(); actions.xMark(); },
  xMark: () => {
    [...($("xphs")?.children || [])].forEach((c, i) => { const on = xOn(XR.photos[i].photo.id); c.classList.toggle("on", on); c.querySelector("input").checked = on; });
    $("xbar").innerHTML = xBar();
  },
  // what is chosen, said by the app; null when it can't
  xLook: async () => { try { ERR = ""; return await post("explore/selection", xChosen()); } catch (e) { ERR = e.message; render(); return null; } },
  // the photos stay chosen when it was cancelled or failed
  xDo: (what, body) => { const sel = xChosen(); return act(async () => { const r = await post("explore/" + what, { ...sel, ...body }); if (!r.cancelled) XP = xNone(); return r; }, r => r.message || ""); },
  xTag: async () => {
    const v = await actions.xLook(); if (!v) return;
    const d = await dialog({ title: `Tags of ${plural(v.total, "photo")}`, html: `<p class="sub">Tags are PhotoCatalog's own: they are not written in the photos or in their catalogs, and Sync takes them to your other Macs.</p>
        ${v.tags.length ? `<div>They have: ${v.tags.map(t => `<span class="pill ok">${esc(t.name)}${t.photos < v.total ? ` · ${num(t.photos)}` : ""}</span>`).join(" ")}</div>` : ""}`,
      input: { label: "Tags, with commas between them", suggest: XV.tags }, buttons: [{ label: "Cancel", value: null }, ...(v.tags.length ? [{ label: "Remove", value: "untag" }] : []), { label: "Add", value: "tag", primary: true }] });
    if (d.value && d.input) actions.xDo(d.value, { name: d.input });
  },
  xLightroom: async () => {
    const v = await actions.xLook(); if (!v) return;
    const here = v.lightroom.filter(l => l.here), away = v.lightroom.filter(l => !l.here), names = l => l.map(x => `${num(x.photos)} in <b>${esc(x.name)}</b>`).join(", ");
    if (!here.length) return void dialog({ title: "Lightroom", html: `<p>${away.length ? `These photos are in ${names(away)}, which can't be changed from here now.` : "None of these photos is in a Lightroom catalog that can be changed."}</p><p class="sub">Tags work on any photo.</p>`, buttons: [{ label: "OK", value: null, primary: true }] });
    const d = await dialog({ title: "Lightroom keyword or collection", html: `<p>${names(here)}, of the ${plural(v.total, "photo")} chosen. ${away.length ? `<span class="warnt">Not here now, not changed: ${names(away)}.</span>` : ""}</p>
        <p class="sub">Only the catalog is changed. A keyword or collection of this name is used if there is one.</p>`,
      input: { label: "Name", suggest: XV.tags }, buttons: [{ label: "Cancel", value: null }, { label: "Put in a collection", value: "collection" }, { label: "Add the keyword", value: "keyword", primary: true }] });
    if (!d.value || !d.input) return;
    const keyword = d.value === "keyword", backup = await askBackup(here.map(l => l.name), `the photos ${keyword ? "get the keyword" : "are put in the collection"} “${esc(d.input)}”.`);
    if (backup != null) actions.xDo("lightroom", { name: d.input, keyword, backup });
  },
  xAlbum: async () => {
    const v = await actions.xLook(); if (!v) return;
    const here = v.libraries.filter(l => l.here), n = here.reduce((a, l) => a + l.photos, 0);
    if (!n) return void dialog({ title: "Photos album", html: `<p>${v.libraries.length ? "The Photos library of these photos can't be changed from here now." : "None of these photos is in a Photos library."}</p>`, buttons: [{ label: "OK", value: null, primary: true }] });
    const d = await dialog({ title: "Photos album", html: `<p>${here.map(l => `${num(l.photos)} in <b>${esc(l.name)}</b>`).join(", ")}, of the ${plural(v.total, "photo")} chosen.</p><p class="sub">A library must be the System Photo Library while this runs. The album is made if there is none of this name.</p>`,
      input: { label: "Album" }, buttons: [{ label: "Cancel", value: null }, { label: "Add to the album", value: "go", primary: true }] });
    if (d.value && d.input) actions.xDo("album", { name: d.input });
  },
  xCatalog: async () => {
    const v = await actions.xLook(); if (!v) return;
    const d = await dialog({ title: "Add to a local catalog", html: `<p>${v.files === v.total ? plural(v.total, "photo") : `${num(v.files)} of the ${plural(v.total, "photo")} chosen: the others are in a Photos library, or in no folder listed`}. The files stay where they are.</p>`,
      select: { label: "Catalog", options: [...CATS.filter(c => c.kind === "local").map(c => ({ value: c.id, label: c.name })), { value: "", label: "New local catalog…" }] },
      buttons: [{ label: "Cancel", value: null }, { label: "Add", value: "go", primary: true }] });
    if (!d.value) return;
    const id = d.select || await actions.makeCatalog();
    if (id) actions.xDo("catalog", { catalog: id });
  },
  xCopy: () => actions.xDo("copy", {}),
  // the open catalog
  filter: async f => { CT.filter = f; CT.limit = 120; CT.pick = new Set(); await loadPage().catch(e => { ERR = e.message; }); render(); },
  dir: async d => { CT.dir = d; CT.limit = 120; CT.pick = new Set(); await loadPage().catch(e => { ERR = e.message; }); actions.redraw(); },
  more: async () => { CT.limit = Math.min(1000, CT.limit + 240); await loadPage(); actions.redraw(); },
  openFolder: async d => { if (CT.open.has(d)) CT.open.delete(d); else { CT.kids[d] = await post("catalog/folders", { id: routeId(), dir: d }).catch(() => []); CT.open.add(d); } actions.redraw(); },
  redraw: () => { const f = document.querySelector(".folders")?.scrollTop, y = window.scrollY; render(); const n = document.querySelector(".folders"); if (n) n.scrollTop = f || 0; window.scrollTo(0, y); },
  pickPhoto: k => { CT.pick.has(k) ? CT.pick.delete(k) : CT.pick.add(k); actions.redraw(); },
  pickAllPhotos: on => { CT.pick = new Set(on ? CT.page.ids : []); actions.redraw(); },
  takeOut: async () => {
    const c = OPEN.row, n = CT.pick.size, ids = [...CT.pick]; let backup = true;
    if (c.kind === "local") { if (!confirm(`Take ${plural(n, "photo")} out of ${c.name}?\n\nThey stay in the other catalogs, and the files stay where they are.`)) return; }
    else if (c.kind === "lightroom") { backup = await askBackup([c.name], `${plural(n, "photo")} ${n === 1 ? "is" : "are"} put in the collection “${esc(OPEN.take_out)}”, for you to remove from the catalog in Lightroom.`); if (backup == null) return; }
    else if (!confirm(`${c.kind === "library" ? "This library must be the System Photo Library in Photos while this runs.\n\n" : ""}Put ${plural(n, "photo")} in the album “${OPEN.take_out}” in Photos, for you to delete there?`)) return;
    act(() => post("catalog/take-out", { id: c.id, ids, backup }), r => r.message || "");
  },
  stay: () => act(() => post("catalog/stay", { id: routeId() })),
  map: (dir, to) => act(async () => {
    const r = await post("catalog/map-check", { id: routeId(), dir, new: to });
    if (r.cancelled) return r;
    const backup = await askBackup([OPEN.row.name], `its folder <span class="mono">${esc(dir)}</span> will point to <span class="mono">${esc(r.path)}</span>, where ${num(r.found)} of its ${num(r.of)} missing photos are.`);
    if (backup == null) return { cancelled: true };
    return post("lightroom-move", { catalogs: [OPEN.row.id], old: dir, new: r.path, backup });
  }, ""),
  mapFolder: (source, dir, to) => act(() => post("catalog/map", { id: routeId(), source, dir, new: to }), r => r.path ? `The folder is now ${r.path}.` : ""),
  addFolder: () => act(() => post("catalog/add-folder", { id: routeId() }), r => r.cancelled ? "" : `Added ${r.name}.`),
  toCatalog: async sid => {
    const l = COVER.loose.find(x => x.source === sid), dirs = [...(PICK[sid] || [])], locals = CATS.filter(c => c.kind === "local");
    const d = await dialog({ title: "Add to a local catalog", html: `<p>${plural(dirs.length, "folder")} of <b>${esc(l.name)}</b>. The files stay where they are.</p>`,
      select: { label: "Catalog", options: [...locals.map(c => ({ value: c.id, label: c.name })), { value: "", label: "A new one…" }] },
      buttons: [{ label: "Cancel", value: null }, { label: "Add", value: "go", primary: true }] });
    if (!d.value) return;
    const id = d.select || await actions.makeCatalog(); if (!id) return;
    delete PICK[sid];
    act(async () => { for (const dir of dirs) await post("catalog/include", { id, source: sid, dir, on: true }); }, `Added ${plural(dirs.length, "folder")}.`);
  },
  catKind: k => { CKIND = k; saveFlow(); render(); },
  hide: (id, name, on) => {
    if (on && !confirm(`Hide ${name}?\n\nExplore, Duplicates (Images), Videos, Clean and Export leave it out, and its ratings and keywords are not used. Nothing is forgotten: it is under Hidden in Catalogs, where it can be shown again.\n\nPhotos in no other catalog leave the duplicate groups.`)) return;
    act(() => post("catalog/hide", { id, on }), on ? `${name} is hidden: it is under Hidden in Catalogs.` : `${name} is shown again. Run Find duplicates again to bring its photos back in the groups.`);
  },
  remove: (id, name, local) => { if (confirm(local ? `Remove the local catalog ${name}?\n\nThe photos themselves are not touched. What is known of folders added by hand that no other catalog has is forgotten.`
      : `Remove ${name} from the list?\n\nWhat PhotoCatalog knows of it is forgotten. The catalog itself and its photos are not touched.`)) act(async () => { await post(local ? "catalog/delete" : "remove", local ? { id } : { source: id }); location.hash = "#/"; }); },
  relocate: id => act(async () => {
    const r = await post("relocate", { source: id });
    if (r.cancelled) return r;
    if (r.missing) alert(`${num(r.missing)} of the ${num(r.checked)} photos checked are not in the new place. Refresh it to update the list.`);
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
  openDir: async (source, dir) => { const k = source + "|" + dir; if (TOPEN.has(k)) TOPEN.delete(k); else { TOPEN.add(k); TREE[k] = await post("shared/folders", { catalog: routeId(), source, dir }).catch(() => []); } render(); },
  include: (source, dir, on) => act(() => post("catalog/include", { id: routeId(), source, dir, on })),
  readFound: (paths, kind) => act(() => post("found", { paths: paths || FOUND.filter(f => f.kind === kind && f.here && !f.source && !f.backup).map(f => f.path) })),
  video: async (id, action) => { ERR = ""; try { await post("videos/decide", { id, action: action || null, catalogs: SCOPE }); } catch (e) { ERR = e.message; }
    // the set stays on the page while it is decided
    const y = window.scrollY, r = await post("videos", { ...VOPT, catalogs: chosen(), settled: true, find: "", place: "", limit: 1 }).catch(() => null);
    for (const s of VID.sets) for (const c of s.copies) if (c.id === id && !ERR) c.decision = action || null;
    if (r) Object.assign(VID, { extra: r.extra, discards: r.discards, discard_bytes: r.discard_bytes });
    render(); window.scrollTo(0, ERR ? 0 : y); },
  movePlace: (from, to) => { if (from == null || from === to) return; const [p] = VORDER.splice(from, 1); VORDER.splice(to, 0, p); DRAG = null; render(); },
  keepFirst: () => act(() => post("videos/keep-first", { order: VORDER, catalogs: chosen() }), r => `${num(r.discarded)} videos discarded (${bytes(r.bytes)}), ${num(r.kept)} kept. Nothing is moved until you Clean.`),
  clearVideos: () => act(() => post("videos/clear", { catalogs: chosen() }), r => `${num(r.cleared)} decisions undone.`),
  addPath: path => act(() => post("add", { kind: "folder", path }), r => `Added ${r.name}: its photos are listed.`),
  rename: (id, name, local) => { const n = prompt("Name of the catalog", name); if (n) act(() => local ? post("catalog/rename", { id, name: n }) : post("rename-source", { source: id, name: n })); },
  find: prepare => act(() => post("find", { signals: FIND.signals, logic: FIND.logic, keep_resolved: FIND.keep, prepare: !!prepare, catalogs: chosen() })),
  prepare: (fingerprints, place, cat) => act(() => post("prepare", { catalogs: cat ? [cat] : SCOPE, fingerprints, ...(place != null ? { places: [place] } : !cat && PLACES.length ? { places: PLACES } : {}) })),
  noFilters: () => { FILT = new Set(); ONLY_VIDEO = ONLY_HERE = ACROSS = ONLY_CATS = false; saveFlow(); render(); },
  check: ids => act(() => post("check", { groups: ids })),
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
  lrTrash: async name => {
    const x = LRF.items.find(i => i.name === name), id = LRF.id;
    const d = await dialog({ title: `Move the ${x.what.toLowerCase()} to the Trash`, html: `<p><span class="mono">${esc(name)}</span>, ${bytes(x.bytes)}. ${esc(x.note)}.</p>
        <p class="sub">Photos, edits and the catalog are not touched. The space is free only when you empty the Trash.</p>`, buttons: [{ label: "Cancel", value: null }, { label: "Move to the Trash", value: "go", primary: true }] });
    if (d.value) act(() => post("lightroom-files/trash", { id, name }));
  },
  fcOpen: name => { FCOPEN.has(name) ? FCOPEN.delete(name) : FCOPEN.add(name); render(); },
  fcPick: (paths, on) => { for (const p of paths) on ? FCPICK.add(p) : FCPICK.delete(p); render(); },
  fcReveal: file => act(() => post("finalcut/reveal", { path: FC.path, file })),
  fcRemove: () => { if (confirm(`Remove ${FC.name} from the list?\n\nThe library itself and its videos are not touched.`)) act(async () => { await post("finalcut/remove", { path: FC.path }); location.hash = "#/"; }); },
  fcOutside: async (event, dir) => {
    const o = FCOUT.find(x => x.event === event && x.dir === dir), c = Object.entries(o.catalogs);
    const d = await dialog({ title: "Move the copies outside Final Cut", html: `<p>${plural(o.movable, "video")} in <span class="mono" style="overflow-wrap:anywhere">${esc(dir)}</span> that ${o.movable === 1 ? "is" : "are"} also in <b>${esc(event)}</b>. Each is compared with the one in Final Cut, then moved to a folder you choose; nothing is deleted.</p>
        <p class="sub warnt">Then the library may hold the only copy of these videos${o.other ? ", and this folder is on another drive: it may be their backup" : " on this drive"}.</p>
        ${c.length ? `<p class="sub warnt">They leave these catalogs: ${c.map(([n, x]) => `${num(x)} in ${esc(n)}`).join(", ")}.</p>` : ""}<p class="sub">A Final Cut library not connected now, or another app, that uses these files from there will miss them.</p>`,
      buttons: [{ label: "Cancel", value: null }, { label: "Choose where…", value: "go", primary: true }] });
    if (d.value) act(() => post("finalcut/outside-move", { path: FC.path, event, dir }));
  },
  fcClean: async () => {
    const off = fcOffered(FC), files = [...FCPICK].filter(p => off.has(p)), has = d => files.filter(p => p.includes(`/${d}/`)).length, prox = has("Proxy Media"), opt = has("High Quality Media"), rest = files.length - prox - opt;
    const trouble = rest && FC.events.some(e => e.lost.length || fcMedia(e).some(m => m.state !== "found"));
    const d = await dialog({ title: "Move to the Trash", html: `<p>From <b>${esc(FC.name)}</b>, ${bytes(files.reduce((x, p) => x + off.get(p), 0))}: ${[prox ? `<b>${plural(prox, "proxy").replace("proxys", "proxies")}</b>` : "", opt ? plural(opt, "optimized file") : "", rest ? `the render or analysis files of ${plural(rest, "folder")}` : ""].filter(Boolean).join(", ")}.</p>
        <p class="sub">Each proxy and optimized file is compared once more with its original just before; in doubt it stays. The space is free only when you empty the Trash.</p>
        ${trouble ? `<p class="sub warnt">Other events of this library have missing originals. If a project uses videos from those events, Final Cut can't render those parts again.</p>` : ""}`,
      buttons: [{ label: "Cancel", value: null }, { label: "Move to the Trash", value: "go", primary: true }] });
    if (d.value) act(() => post("finalcut/clean", { path: FC.path, files }));
  },
  fileReveal: (group, from) => act(() => post("file-duplicates/reveal", { drive: FD.id, other: FOTHER, group, from })),
  fileList: other => { if (FOTHER === other) return; FOTHER = other; FLIMIT = 50; render(); load(); },
  fileKeep: async (group, i) => {
    const g = FD.groups.find(g => g.id === group), f = g.folders[i], k = f.keep;
    // with those Lightroom uses, or only the others
    let lightroom = false, backup = false;
    if (k.repoint) {
      const d = await dialog({ title: "Lightroom uses some of these copies", html: `<p>The copies in <span class="mono">${esc(f.shown)}</span>${f.label ? ` (${esc(f.label)})` : ""} stay. ${k.changes.map(n => `<b>${esc(n)}</b>`).join(", ")} will use them instead of <b>${plural(k.repoint, "file")}</b> moved out: edits, keywords and collections are kept.</p>
          ${k.merge ? `<p><b>${num(k.merge)}</b> of these ${k.merge === 1 ? "is" : "are"} in the catalog twice: the photo that stays remains the real one, and ${k.merge === 1 ? "the other becomes a virtual copy" : "the others become virtual copies"} of it, with ${k.merge === 1 ? "its" : "their"} own edits.</p>` : ""}
          <p>Quit Lightroom Classic first. PhotoCatalog can back the catalog up next to it, in a <span class="mono">PhotoCatalog Backups</span> folder.</p>`,
        buttons: [{ label: "Cancel", value: null }, ...(k.free ? [{ label: `Only the ${num(k.free)} it doesn't use`, value: "free" }] : []), { label: "I have a backup: go on", value: "nobackup" }, { label: "Back up and go on", value: "backup", primary: true }] });
      if (!d.value) return;
      lightroom = d.value !== "free"; backup = d.value === "backup";
    }
    const c = Object.entries(lightroom ? sumOf(k.catalogs, k.leaves) : k.catalogs);
    if (c.length && !confirm(`${c.map(([n, x]) => `${num(x)} in ${n}`).join(", ")}: once moved away, these photos are no longer in those catalogs, unless the copy that stays is in them too.\n\nContinue?`)) return;
    act(() => post("file-duplicates/move", { drive: FD.id, other: FOTHER, group, keep: i, lightroom, backup }));
  },
  reveal: id => act(() => post("reveal", { id })),
  clean: async (id, kind) => {
    let body = { source: id, videos: videoRoute() };
    const pend = PENDING?.find(p => p.source === id), lr = Object.entries(pend?.lightroom || {});
    if (kind === "folder" && pend?.hidden && !confirm(`${num(pend.hidden)} of the ${num(pend.here)} files to move ${pend.hidden === 1 ? "is" : "are"} also in hidden or zipped catalogs.\n\nThose catalogs are not changed: once the files are moved, they will list them as missing. Continue?`)) return;
    if (kind === "folder" && lr.length) {
      const d = await dialog({ title: "Discards that Lightroom lists", html: `<p>${lr.map(([n, c]) => `${num(c)} in <b>${esc(n)}</b>`).join(", ")}.
          They are moved away like the others. Where an <b>identical file</b> of the same group stays on that drive, Lightroom is changed to use it, with all its edits (a virtual copy, if the catalog has that one too).
          The others are marked in the catalog first, so you can remove them in Lightroom (it then shows them as missing).</p>`,
        input: { label: "Put them in this collection (or keyword:NAME for a keyword)", value: "PhotoCatalog Discards" },
        buttons: [{ label: "Cancel", value: null }, { label: "Continue", value: "go", primary: true }] });
      if (!d.value || !d.input) return;
      if (d.input.startsWith("keyword:")) { body.mode = "keyword"; body.name = d.input.slice(8).trim(); } else body.name = d.input;
      const b = await askBackup(lr.map(([n]) => n), `the discards with an identical file that stays use that one, the others are put in ${body.mode === "keyword" ? "the keyword" : "the collection"} “${esc(body.name)}”.`);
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
    const cats = CATS.filter(c => c.kind === "lightroom" && c.here && !c.zip);
    const d = await dialog({ title: "Add in Lightroom", html: `<p>${num(n)} photos in ${num(nf)} folder${nf === 1 ? "" : "s"} of <b>${esc(l.name)}</b>. PhotoCatalog can't import into Lightroom itself:
        it opens Lightroom, shows ${nf === 1 ? "the folder" : "the folders"} in Finder and copies ${nf === 1 ? "its path" : "their paths"}. Then, in Lightroom:</p>
        <ol style="margin:0 0 0 18px;padding:0"><li>Drag ${nf === 1 ? "the folder" : "each folder"} from Finder onto Lightroom (or <b>File → Import Photos and Video…</b> and choose it on the left).</li>
        <li>At the top of the import window choose <b>Add</b>: the files stay where they are.</li><li>Click <b>Import</b>.</li></ol>
        <p class="sub">Then click <b>Read again</b> on the catalog here: the photos count as catalogued.</p>`,
      select: cats.length ? { label: "Open this catalog in Lightroom", options: [...cats.map(c => ({ value: c.id, label: c.name })), { value: "", label: "The one Lightroom opens" }] } : null,
      buttons: [{ label: "Cancel", value: null }, { label: "Open Lightroom", value: "go", primary: true }] });
    if (!d.value) return;
    act(() => post("lightroom-open", { source: sid, dirs, catalog: d.select || null }),
      r => `Lightroom is opening${r.catalog ? ` on ${r.catalog}` : ""}; ${r.folders === 1 ? "the folder is" : `the ${num(r.folders)} folders are`} in Finder and on the clipboard. After the import, click Read again on the catalog.`);
  },
  reviewMulti: () => {
    FILT = new Set(["phash"]); ONLY_VIDEO = false; ONLY_HERE = false; ACROSS = false; ONLY_CATS = true; saveFlow();
    location.hash = "#/review";
  },
  exportPhotos: keptOnly => act(() => post("export", { kept_only: keptOnly, videos: videoRoute() })),
  checkUpdate: async verbose => {
    try { UPDATE = await get("update"); } catch (e) { UPDATE = null; }
    if (verbose) MSG = UPDATE?.error ? "Could not check for updates: " + UPDATE.error : UPDATE?.newer ? "" : `PhotoCatalog ${UPDATE?.current} is up to date.`;
    render();
  },
  installUpdate: () => act(() => post("update/install"), "Installing… PhotoCatalog restarts by itself."),
};

Promise.all([get("fields").then(f => { FIELDS = f; }), loadFlow()]).finally(() => { load(); actions.checkUpdate(false); post("fetch").then(load).catch(() => {}); });
