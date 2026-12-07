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
  dims: "same width and height (either way round)", date: "same capture date", type: "same file type", size: "same file size",
  name: "same file name and capture minute", blank: "nearly uniform pictures (black frames, blank scans)" };
const KIND = { folder: "Folder", lightroom: "Lightroom", library: "Photos library", photos: "System Photos library" };

let S = null, SOURCES = [], JOB = null, ERR = "", MSG = "", UPDATE = null, POLL = null;
let FIELDS = [];
// review state
let GROUPS = [], ACTIVE = null, DETAIL = null, FILT = new Set(), SHOW_SETTLED = false, ONLY_VIDEO = false, ONLY_HERE = false, HIDE_DISCARDED = false, RULE = null;

async function load() {
  try {
    [S, SOURCES, JOB] = await Promise.all([get("state"), get("sources"), get("job")]);
    if (route() === "review") GROUPS = await get("groups");
    if (route() === "clean") PENDING = null;
    ERR = "";
  } catch (e) { ERR = e.message; }
  render();
  watchJob();
}
window.onDataChanged = () => load();
window.addEventListener("hashchange", () => { ACTIVE = null; DETAIL = null; load(); });

function route() { return (location.hash.replace(/^#\/?/, "").split("/")[0]) || "sources"; }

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

function header() {
  const g = S?.sync || {};
  const syncTxt = !g.repo ? "not a git checkout" : [g.changes ? `${g.changes} unsaved` : "", g.ahead ? `${g.ahead} to push` : "", g.behind ? `${g.behind} to pull` : ""].filter(Boolean).join(" · ") || "up to date";
  const tab = (r, t) => `<a href="#/${r === "sources" ? "" : r}" class="${route() === r ? "on" : ""}">${t}</a>`;
  return `<div class="head"><div class="top">
      <div><h1>PhotoCatalog</h1><div class="sub">This Mac: <b>${esc(S?.machine)}</b> · ${esc(S?.user)} · ${num(S?.stats?.photos)} photos from ${num(S?.stats?.sources)} sources</div></div>
      <div class="sync"><span>${esc(syncTxt)}</span><button onclick="actions.sync()" ${S?.busy ? "disabled" : ""}>⇅ Sync</button></div>
    </div>
    ${UPDATE?.newer ? `<div class="job">PhotoCatalog ${esc(UPDATE.latest)} is available (you have ${esc(UPDATE.current)}). <button class="primary" onclick="actions.installUpdate()">Download & Install</button></div>` : ""}
    <nav class="tabs">${tab("sources", "Sources")}${tab("find", "Find duplicates")}${tab("review", "Review")}${tab("clean", "Clean & export")}${tab("help", "Help")}</nav>
    ${ERR ? `<div class="msg">${esc(ERR)}</div>` : ""}${MSG ? `<div class="job">${esc(MSG)} <a href="javascript:void(0)" onclick="MSG='';render()">✕</a></div>` : ""}
    <div id="jobbox">${jobBlock()}</div></div>`;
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
  const body = !S ? "" : r === "find" ? findPage() : r === "review" ? reviewPage() : r === "clean" ? cleanPage() : r === "help" ? helpPage() : sourcesPage();
  $("app").innerHTML = header() + body;
  if (r === "review") afterReview();
}

// ---------- sources ----------

function sourcesPage() {
  const rows = SOURCES.map(v => {
    const s = v.source;
    const where = v.on_this_mac ? `<span class="where">this Mac</span>` : `<span class="where away">${esc(v.place)}</span>`;
    const status = v.here ? "" : s.machine && s.machine !== S.machine ? `<div class="sub">On another Mac: import it there.</div>`
      : `<div class="sub">${s.machine ? "Not found on this Mac." : "Drive not connected."}</div>`;
    return `<tr><td><b>${esc(s.name)}</b> <span class="sub">${KIND[s.kind]}</span><div class="sub mono">${esc(s.path || "System Photo Library of " + s.user)}</div>${status}</td>
      <td>${where}</td>
      <td class="r num">${num(v.photos)}<div class="sub">${num(v.hashed)} compared by content${v.videos ? `, ${num(v.videos)} videos` : ""}</div></td>
      <td class="sub">${when(s.imported)}</td>
      <td class="r"><div class="btns" style="justify-content:flex-end">
        ${v.here ? `<button class="${s.imported ? "" : "primary"}" ${S.busy ? "disabled" : ""} onclick="actions.importSource('${s.id}', '${s.kind}')">${s.imported ? "Import again" : "Import"}</button>` : ""}
        <button onclick="actions.rename('${s.id}', ${esc(JSON.stringify(s.name))})">Rename</button>
        <button class="danger" onclick="actions.remove('${s.id}', ${esc(JSON.stringify(s.name))})">Remove</button></div></td></tr>`;
  }).join("");
  return `<div class="btns" style="margin:14px 0">
      <button class="primary" onclick="actions.add('folder')">Add folder…</button>
      <button onclick="actions.add('library')">Add Photos library…</button>
      <button onclick="actions.add('lightroom')">Add Lightroom catalog…</button>
      <button onclick="actions.add('photos')">Add this account's System Photos library</button>
      <span style="flex:1"></span>
      <button ${S.busy ? "disabled" : ""} onclick="actions.import1x()" title="Bring the sources, photos (with the hashes already computed) and decisions of a PhotoCatalog 1.x catalog">Import 1.x catalog (.db)…</button></div>
    <div class="tw">${SOURCES.length ? `<table><tr><th>Source</th><th>Where</th><th class="r">Photos</th><th>Last import</th><th></th></tr>${rows}</table>`
      : `<div class="empty">No sources yet. Add the folders, Lightroom catalogs and Photos libraries to compare.</div>`}</div>
    <p class="sub">Every source belongs to the Mac it was added on, or to an external drive when it is on one (/Volumes/…); a drive can be read from any Mac it is connected to.
    Sources of other Macs come with Sync and are shown, compared and decided on everywhere, but only their own Mac imports them or does something with their files.
    Importing again reads only new and changed files, and is safe to stop and continue.
    <b>Photos library</b> reads a .photoslibrary anywhere (on a drive too) without Photos: its database and originals, never changed.
    <b>System Photos library</b> goes through Photos (this account's library, photos in iCloud included).
    Photos from a 1.x catalog keep the hashes 1.x computed: importing their source again only checks them.</p>`;
}

// ---------- find ----------

let FIND = { signals: ["phash"], logic: "OR", keep: true };
function findPage() {
  const st = S.stats;
  return `<div class="cols" style="margin-top:14px"><div class="card">
      <div class="lbl">Photos are grouped when they share</div>
      ${SIGNALS.map(k => `<div><label class="ck"><input type="checkbox" ${FIND.signals.includes(k) ? "checked" : ""} onchange="FIND.signals = this.checked ? [...FIND.signals, '${k}'] : FIND.signals.filter(x => x !== '${k}')"> <b>${SIG[k]}</b></label><span class="sub">${SIG_HELP[k]}</span></div>`).join("")}
      <div class="lbl" style="margin-top:12px">Logic</div>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "OR" ? "checked" : ""} onchange="FIND.logic='OR'"> any of them (OR)</label>
      <label class="ck"><input type="radio" name="lg" ${FIND.logic === "AND" ? "checked" : ""} onchange="FIND.logic='AND'"> all of them (AND)</label>
      <div style="margin-top:12px"><label class="ck"><input type="checkbox" ${FIND.keep ? "checked" : ""} onchange="FIND.keep=this.checked"> Keep settled groups (one photo kept) as they are</label></div>
      <div class="btns"><button class="primary" ${S.busy ? "disabled" : ""} onclick="actions.find()">Find duplicates</button></div>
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
    const left = g.n - g.discards;
    if (!SHOW_SETTLED && !withSettled && left <= 1) return false;
    return true;
  });
}

function reviewPage() {
  const list = visible();
  const dots = g => `<span class="dots">${SIGNALS.map(k => `<i class="${g.signals[k] ? "y" : ""} ${k === "phash" ? "ph" : k === "fuzzy" ? "fz" : ""}" title="${SIG[k]}"></i>`).join("")}</span>`;
  const st = S.stats;
  return `<div class="rv-tools">
      <span class="sub">${num(list.length)}${list.length !== GROUPS.length ? " of " + num(GROUPS.length) : ""} groups · ${num(st.keep)} kept · ${num(st.discard)} discarded (${bytes(st.discard_bytes)})</span>
      <span style="flex:1"></span>
      <span class="sub" title="Settled groups included, also when hidden">For the groups that match the filters:</span>
      <button onclick="actions.rule('keep_unique')" title="Where only one photo is left, keep it">Keep the last one</button>
      <button onclick="actions.rule('prefer_resolution')">Prefer higher resolution</button>
      <button onclick="actions.rule('prefer_bigger')">Prefer bigger file</button>
      <button onclick="actions.rule('prefer_this_mac')" title="Discard copies that are not on this Mac or a connected drive">Prefer on this Mac</button>
      <button onclick="RULE = RULE ? null : {field: 'name', op: 'matches', value: '', negate: false}; render()">Prefer by field…</button>
      <button onclick="RULE = null; actions.dateRules()">Prefer by date…</button>
      <button class="danger" onclick="actions.resetDecisions()">Clear decisions</button>
    </div>
    ${RULE ? `<div class="rv-tools"><span class="sub">${RULE.negate ? "Discard" : "Keep"} the photos whose</span>
      <select style="width:auto" onchange="RULE.field=this.value; RULE.op=ruleOps()[0][0]; render()">${[["orig_or_name", "file name"], ["path", "path"], ["type", "file type"], ...FIELDS.map(f => [f.value, f.label.toLowerCase()])].map(([v, l]) => `<option value="${v}" ${RULE.field === v ? "selected" : ""}>${esc(l)}</option>`).join("")}</select>
      <select style="width:auto" onchange="RULE.op=this.value; render()">${ruleOps().map(([v, l]) => `<option value="${v}" ${RULE.op === v ? "selected" : ""}>${l}</option>`).join("")}</select>
      ${["set", "yes", "no"].includes(RULE.op) ? "" : `<input id="rulepat" type="text" style="width:220px" value="${esc(RULE.value || "")}" placeholder="${esc(rulePlaceholder())}" oninput="RULE.value=this.value" onkeydown="if(event.key==='Enter')actions.applyRule()">`}
      <label class="ck"><input type="checkbox" ${RULE.negate ? "checked" : ""} onchange="RULE.negate=this.checked; render()"> the opposite (discard those)</label>
      <button class="primary" onclick="actions.applyRule()">Apply</button>
      <button onclick="actions.rule('prefer_shorter_filename')">Shorter name</button><button onclick="actions.rule('prefer_longer_filename')">Longer name</button>
      <button onclick="actions.rule('prefer_has_original_filename')">Has original name</button>
      <button onclick="RULE=null; render()">Cancel</button></div>` : ""}
    <div class="rv"><div class="rv-left">
      <div class="sigf">${SIGNALS.map(k => `<span class="sf ${FILT.has(k) ? "on" : ""}" title="${SIG_HELP[k]}" onclick="FILT.has('${k}') ? FILT.delete('${k}') : FILT.add('${k}'); render()">${SIG[k]}</span>`).join("")}
        <span class="sf ${ONLY_VIDEO ? "on" : ""}" onclick="ONLY_VIDEO=!ONLY_VIDEO; render()" title="Only groups with videos">Video</span>
        <span class="sf ${ONLY_HERE ? "on" : ""}" onclick="ONLY_HERE=!ONLY_HERE; render()" title="Only groups with photos this Mac can show">Here</span>
        <span class="sf ${SHOW_SETTLED ? "on" : ""}" onclick="SHOW_SETTLED=!SHOW_SETTLED; render()" title="Also groups with one photo left">Settled</span>
        <span class="sf ${HIDE_DISCARDED ? "on" : ""}" onclick="HIDE_DISCARDED=!HIDE_DISCARDED; render()" title="Hide discarded photos in a group">Hide ✕</span></div>
      <div class="glist" id="glist">${list.map(g => `<div class="gi ${ACTIVE === g.id ? "on" : ""}" onclick="actions.open(${g.id})">
          <div class="nm">${esc(g.label || "group " + g.id)}</div><div class="sub">${g.n} photos${g.discards ? `, ${g.discards} discarded` : ""}${dots(g)}</div></div>`).join("")
          || `<div class="empty">${GROUPS.length ? "No group matches the filters." : `No groups yet: <a href="#/find">find duplicates</a>.`}</div>`}</div>
    </div><div class="rv-right" id="detail">${detailHtml()}</div></div>`;
}

// The conditions a "Prefer by field" rule can use on the chosen field, by the field's kind.
function ruleKind() { return (FIELDS.find(f => f.value === RULE.field) || {}).kind || "text"; }
function ruleOps() {
  return {
    text: [["matches", "matches"], ["set", "has a value"]],
    date: [["before", "is before"], ["after", "is after"], ["on", "is on"], ["set", "has a value"]],
    number: [["less", "is less than"], ["more", "is more than"], ["equal", "is"], ["set", "has a value"]],
    flag: [["yes", "is yes"], ["no", "is no"]],
  }[ruleKind()];
}
function rulePlaceholder() {
  if (ruleKind() === "date") return "YYYY, YYYY-MM or YYYY-MM-DD";
  if (ruleKind() === "number") return { size: "MB", dims: "pixels, longer side", exposure: "seconds, or 1/250", focal: "mm", fnum: "f-number, e.g. 2.8" }[RULE.field] || "number";
  return "regular expression, any case";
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
    const rows = FIELDS.filter(f => p.fields[f.value] != null && f.value !== "where").map(f => {
      let v = p.fields[f.value]; if (f.value === "size") v = bytes(+v);
      return `<tr class="${differs[f.value] ? "diff" : ""}"><td>${esc(f.label)}</td><td>${esc(v)}</td></tr>`;
    }).join("");
    return `<div class="pc ${cls}"><div class="img">${img}</div>
      <div style="padding:8px 10px 0"><span class="where ${p.here ? "" : "away"}">${esc(p.place)}</span> ${p.done ? `<span class="pill ok">${esc(p.done)}</span>` : ""}
        ${p.here && p.kind !== "photos" && p.kind !== "library" ? `<a href="javascript:void(0)" class="sub" onclick="actions.reveal(${esc(JSON.stringify(p.id))})">Show in Finder</a>` : ""}</div>
      <table>${rows}</table>
      <div class="dec"><button class="k ${p.decision === "keep" ? "on" : ""}" onclick="actions.decide([${esc(JSON.stringify(p.id))}], 'keep')">Keep</button>
        <button class="d ${p.decision === "discard" ? "on" : ""}" onclick="actions.decide([${esc(JSON.stringify(p.id))}], 'discard')">Discard</button>
        <button style="flex:0" title="Undecided" onclick="actions.decide([${esc(JSON.stringify(p.id))}], null)">✕</button></div></div>`;
  };
  const ids = JSON.stringify(ps.map(p => p.id));
  return `<div class="hd"><h2 style="margin:0">Group ${DETAIL.id} · ${ps.length} photos</h2><div class="btns" style="margin:0">
      <button onclick='actions.decide(${esc(ids)}, "keep")'>Keep all</button><button onclick='actions.decide(${esc(ids)}, "discard")'>Discard all</button>
      <button onclick='actions.decide(${esc(ids)}, null)'>Clear</button></div></div>
    <div class="sigs">${SIGNALS.map(k => `<span class="sig ${DETAIL.signals[k] ? "y" : ""}" title="${SIG_HELP[k]}">${DETAIL.signals[k] ? "✓" : "✗"} ${SIG[k]}</span>`).join("")}</div>
    <div class="cards">${ps.map(card).join("")}</div>`;
}

function afterReview() {
  const a = document.querySelector(".gi.on");
  if (a && !a.dataset.seen) { a.scrollIntoView({ block: "nearest" }); }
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
      <td class="r num">${p.done ? num(p.done) : "–"}</td>
      <td class="r">${p.here ? `<button ${S.busy ? "disabled" : ""} onclick="actions.clean('${p.source}', '${p.kind}')">${what}</button>` : ""}</td></tr>`;
  }).join("");
  return `<h2>Discarded photos</h2>
    <div class="tw">${PENDING.length ? `<table><tr><th>Source</th><th class="r">Here, to do</th><th class="r">Elsewhere</th><th class="r">Missing</th><th class="r">Done</th><th></th></tr>${rows}</table>`
      : `<div class="empty">Nothing discarded yet.</div>`}</div>
    <p class="sub"><b>Here</b>: on this Mac or a connected drive. <b>Elsewhere</b>: on another Mac (do it there after Sync) or on a drive that is not connected.
    <b>Missing</b>: should be here but the file is gone; importing the source again tidies the catalog.
    Nothing is deleted: folder photos are moved to a folder you choose (by date), Photos and Lightroom photos are put in an album, collection or keyword for you to delete there.</p>
    <h2>Export</h2><div class="card">Copy the photos into one folder, arranged by date (YYYY/MM/DD). Only photos this Mac can reach are copied; Photos library originals are downloaded from iCloud when needed.
      <div class="btns"><button onclick="actions.exportPhotos(false)">Export all not discarded…</button><button onclick="actions.exportPhotos(true)">Export only kept…</button></div></div>`;
}

// ---------- help ----------

function helpPage() {
  return `<div class="card" style="margin-top:14px;max-width:860px">
    <p><b>1. Sources.</b> Add folders, Lightroom Classic catalogs and this account's Photos library, then import them. Importing reads each photo's details and a small
    picture of it to compare content. It can be stopped and continued: files already read are skipped.</p>
    <p><b>2. Find duplicates</b> groups photos by the signals you choose. <b>3. Review</b> shows each group side by side (differences in red): keep or discard,
    one by one or with a rule for all the groups listed. <b>4. Clean</b> does something with the discards, never deleting them.</p>
    <p><b>Several Macs.</b> The catalog is a branch of your private data repository (folder ${esc(S?.data_folder)}); <b>Sync</b> commits, pulls and pushes.
    Every Mac has a name you choose (<b>PhotoCatalog → This Mac's Name…</b>; kept in <code>/Users/Shared/.machine-name</code>, shared with your other apps, never synced).
    Each source belongs to the Mac it was added on, or to an external drive. Photos on another Mac show where they are and can be decided on anywhere;
    only their own Mac imports them, shows them and moves them. A Mac that replaces an old one can take its name, and with it its sources.</p>
    <p><b>Photos library.</b> Read through macOS (allow access in System Settings → Privacy & Security → Photos). Photos kept only in iCloud are compared by their preview when the Mac has one.</p>
    <p class="sub">PhotoCatalog ${esc(S?.version)} · <a href="javascript:void(0)" onclick="actions.checkUpdate(true)">check for updates</a></p></div>`;
}

// ---------- actions ----------

window.actions = {
  sync: () => act(() => post("sync"), r => r.message),
  stop: () => post("job").then(load),
  add: kind => act(() => post("add", { kind }), r => r.cancelled ? "" : `Added ${r.name}. Import it to read its photos.`),
  importSource: (id, kind) => act(() => post("import", { source: id })),
  import1x: () => act(() => post("import-1x")),
  remove: (id, name) => { if (confirm(`Remove ${name} from the catalog?\n\nIts photos, decisions and group places are forgotten by the catalog. The photos themselves are not touched.`)) act(() => post("remove", { source: id })); },
  rename: (id, name) => { const n = prompt("Name of the source", name); if (n) act(() => post("rename-source", { source: id, name: n })); },
  find: () => act(() => post("find", { signals: FIND.signals, logic: FIND.logic, keep_resolved: FIND.keep })),
  open: async id => {
    ACTIVE = id;
    try { DETAIL = await get("group/" + id); } catch (e) { ERR = e.message; }
    document.querySelectorAll(".gi").forEach(el => el.classList.toggle("on", el.getAttribute("onclick") === `actions.open(${id})`));
    $("detail").innerHTML = detailHtml(); $("detail").scrollTop = 0;
  },
  decide: async (ids, action) => {
    try { S.stats = await post("decide", { ids, action }); } catch (e) { ERR = e.message; }
    for (const p of DETAIL?.photos || []) if (ids.includes(p.id)) p.decision = action;
    const g = GROUPS.find(x => x.id === ACTIVE);
    if (g && DETAIL) g.discards = DETAIL.photos.filter(p => p.decision === "discard").length;
    const scroll = $("glist")?.scrollTop, dscroll = $("detail")?.scrollTop;
    render(); if ($("glist")) $("glist").scrollTop = scroll; if ($("detail")) $("detail").scrollTop = dscroll;
  },
  rule: async (action, extra) => {
    const groups = visible(true).map(g => g.id);
    try { const r = await post("auto", { action, groups, ...(extra || {}) }); MSG = `${num(r.changed)} photos changed.`; RULE = null; }
    catch (e) { ERR = e.message; }
    GROUPS = await get("groups"); S = await get("state");
    if (ACTIVE) DETAIL = await get("group/" + ACTIVE).catch(() => null);
    render();
  },
  applyRule: () => {
    const needsValue = !["set", "yes", "no"].includes(RULE.op);
    const pattern = needsValue ? $("rulepat").value.trim() : ""; if (needsValue && !pattern) return;
    const f = RULE.field;
    const action = RULE.op !== "matches" ? "prefer_field"
      : f === "orig_or_name" ? "prefer_filename" : f === "path" ? "prefer_path" : f === "type" ? "prefer_type" : "prefer_field";
    actions.rule(action, { pattern, field: f === "orig_or_name" ? "name" : f, op: RULE.op, negate: RULE.negate });
  },
  dateRules: () => {
    const a = prompt("Keep the photo with the earliest or latest date, in each group:\n\n1 = earliest taken, 2 = latest taken, 3 = earliest added, 4 = latest added", "1");
    const m = { 1: "prefer_oldest_taken", 2: "prefer_newest_taken", 3: "prefer_oldest_added", 4: "prefer_newest_added" }[a?.trim()];
    if (m) actions.rule(m);
  },
  resetDecisions: () => {
    const gs = visible(true), filtered = gs.length < GROUPS.length;
    if (confirm(`Clear the decisions of ${filtered ? `the ${num(gs.length)} groups that match the filters` : `all ${num(gs.length)} groups`}, settled ones included?\n\nDiscards already handled (moved, added to an album) keep theirs.`))
      act(() => post("reset-decisions", { groups: gs.map(g => g.id) })).then(() => ACTIVE && actions.open(ACTIVE));
  },
  reveal: id => act(() => post("reveal", { id })),
  clean: (id, kind) => {
    let body = { source: id };
    if (kind === "photos" || kind === "library") {
      const n = prompt((kind === "library" ? "This library must be the System Photo Library in Photos while this runs.\n\n" : "")
        + "Add the discards to this album in Photos (created if needed):", "PhotoCatalog Discards"); if (!n) return; body.name = n;
    }
    if (kind === "lightroom") {
      const c = prompt("Mark the discards in Lightroom (quit Lightroom first).\n\nType a collection name, or keyword:NAME for a keyword:", "PhotoCatalog Discards"); if (!c) return;
      if (c.startsWith("keyword:")) { body.mode = "keyword"; body.name = c.slice(8).trim(); } else body.name = c;
    }
    PENDING = null; act(() => post("clean", body));
  },
  exportPhotos: keptOnly => act(() => post("export", { kept_only: keptOnly })),
  checkUpdate: async verbose => {
    try { UPDATE = await get("update"); } catch (e) { UPDATE = null; }
    if (verbose) MSG = UPDATE?.error ? "Could not check for updates: " + UPDATE.error : UPDATE?.newer ? "" : `PhotoCatalog ${UPDATE?.current} is up to date.`;
    render();
  },
  installUpdate: () => act(() => post("update/install"), "Installing… PhotoCatalog restarts by itself."),
};

get("fields").then(f => { FIELDS = f; }).finally(() => { load(); actions.checkUpdate(false); post("fetch").then(load).catch(() => {}); });
