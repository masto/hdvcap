"use strict";
// Catalog browser. All data comes from /api/state once; notes are saved with /api/note.

const $ = (s) => document.querySelector(s);
const video = $("#video");
let S;                       // state from the server
const tapes = new Map();     // tape id -> {id, takes, events, files, first, last}
const takeById = new Map();
const eventById = new Map();
const takesByFile = new Map();
let cur = { tape: null, take: null };
let query = "";

// ---------------------------------------------------------------- helpers

function el(tag, attrs = {}, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (k === "style" && typeof v === "object") Object.assign(e.style, v);
    else if (k === "dataset") Object.assign(e.dataset, v);
    else if (k in e && k !== "list") e[k] = v;
    else e.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids.flat(Infinity)) if (k !== null && k !== undefined && k !== false) e.append(k);
  return e;
}
const pad = (n) => String(n).padStart(2, "0");
function dur(s) {
  s = Math.round(s);
  const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
  return h ? `${h}:${pad(m)}:${pad(s % 60)}` : `${m}:${pad(s % 60)}`;
}
const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const parseDate = (s) => (s ? new Date(s.replace(" ", "T")) : null);
const day = (d) => `${DAYS[d.getDay()]} ${d.getDate()} ${MONTHS[d.getMonth()]} ${d.getFullYear()}`;
const clock = (d) => `${pad(d.getHours())}:${pad(d.getMinutes())}`;
function span(a, b) {
  if (!a) return "no date";
  if (!b || b - a < 60000) return `${day(a)}, ${clock(a)}`;
  if (a.toDateString() === b.toDateString()) return `${day(a)}, ${clock(a)}–${clock(b)}`;
  return `${day(a)} ${clock(a)} – ${day(b)} ${clock(b)}`;
}
function years(t) {
  const a = t.first?.getFullYear(), b = t.last?.getFullYear();
  return !a ? "no date" : a === b ? `${a}` : `${a}–${b}`;
}

// ---------------------------------------------------------------- notes

const keyOf = (t) => `${t.file}@${t.offset}`;
const notesFor = { takes: new Map(), events: new Map() };   // take/event id -> [note key, note]

function takeAt(file, offset) {
  // The take holding this byte offset; notes survive changes to the take rules this way.
  const list = takesByFile.get(file);
  if (!list) return null;
  let found = null;
  for (const t of list) if (t.offset <= offset) found = t; else break;
  return found;
}
function resolveNotes() {
  notesFor.takes.clear(); notesFor.events.clear();
  const place = (kind, key, note, toId) => {
    const at = key.lastIndexOf("@");
    const t = takeAt(key.slice(0, at), Number(key.slice(at + 1)));
    if (t) notesFor[kind].set(toId(t), [key, note]);
  };
  for (const [k, n] of Object.entries(S.notes.takes)) place("takes", k, n, (t) => t.id);
  for (const [k, n] of Object.entries(S.notes.events)) place("events", k, n, (t) => t.event);
}
const takeNote = (t) => notesFor.takes.get(t.id)?.[1] || {};
const eventNote = (e) => notesFor.events.get(e.id)?.[1] || {};
const tapeNote = (id) => S.notes.tapes[id] || {};

const pending = new Map();
function saveNote(kind, obj, fields) {
  // kind: takes | events | tapes. Saves under the object's own key; an older key that
  // resolved to it is cleared so the note isn't kept twice.
  let key, old;
  if (kind === "tapes") key = obj;
  else {
    const first = kind === "takes" ? obj : takeById.get(obj.takes[0]);
    key = keyOf(first);
    old = notesFor[kind].get(obj.id)?.[0];
  }
  const merged = { ...(kind === "tapes" ? tapeNote(obj) : (kind === "takes" ? takeNote(obj) : eventNote(obj))), ...fields };
  if (kind === "tapes") S.notes.tapes[key] = merged;
  else {
    if (old && old !== key) { delete S.notes[kind][old]; queue(kind, old, { text: "", title: "", star: false, done: false }); }
    S.notes[kind][key] = merged;
    notesFor[kind].set(obj.id, [key, merged]);
  }
  queue(kind, key, fields);
  updateProgress();
}
function queue(kind, key, fields) {
  const id = kind + "\n" + key;
  const p = pending.get(id) || { kind, key, fields: {} };
  Object.assign(p.fields, fields);
  clearTimeout(p.timer);
  p.timer = setTimeout(() => flush(id), 500);
  pending.set(id, p);
  status("Unsaved");
}
async function flush(id) {
  const p = pending.get(id);
  if (!p) return;
  pending.delete(id);
  const fields = Object.fromEntries(Object.entries(p.fields).filter(([k]) => allowed[p.kind].includes(k)));
  try {
    const r = await fetch("/api/note", { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ kind: p.kind, key: p.key, fields }) });
    if (!r.ok) throw new Error((await r.json()).error);
    if (!pending.size) status("Saved");
  } catch (e) {
    status("Not saved: " + e.message, true);
  }
}
const allowed = { takes: ["text", "star"], events: ["title", "text", "done"], tapes: ["text"] };
function status(msg, bad) { const s = $("#save-status"); s.textContent = msg; s.style.color = bad ? "#e57373" : ""; }
window.addEventListener("beforeunload", (e) => {
  for (const p of pending.values()) {
    const fields = Object.fromEntries(Object.entries(p.fields).filter(([k]) => allowed[p.kind].includes(k)));
    navigator.sendBeacon("/api/note", new Blob([JSON.stringify({ kind: p.kind, key: p.key, fields })], { type: "application/json" }));
  }
});

// ---------------------------------------------------------------- thumbnails

function thumb(file, t, h = 54) {
  const m = S.previews[file];
  if (!m) return el("div", { className: "thumb missing" }, "no preview");
  const th = m.thumbs, s = h / th.height, w = th.width * s;
  const last = Math.max(0, Math.floor((m.length - th.first) / th.every));
  const k = Math.min(last, Math.max(0, Math.round((t - th.first) / th.every)));
  const per = th.cols * th.rows, sheet = Math.floor(k / per) + 1, i = k % per;
  return el("div", { className: "thumb", style: {
    width: `${w}px`, height: `${h}px`,
    backgroundImage: `url("/c/${encodeURI(th.dir)}/${String(sheet).padStart(4, "0")}.jpg")`,
    backgroundSize: `${th.cols * w}px ${th.rows * h}px`,
    backgroundPosition: `${-(i % th.cols) * w}px ${-Math.floor(i / th.cols) * h}px` } });
}
function strip(t, n) {
  n = Math.max(1, Math.min(n, Math.ceil(t.length / 4)));
  const times = Array.from({ length: n }, (_, i) => t.start + t.length * (i + 0.5) / n);
  return el("div", { className: "strip" }, times.map((x) => {
    const d = thumb(t.file, x);
    d.addEventListener("click", (e) => { e.stopPropagation(); play(t, x); });
    return d;
  }));
}

// ---------------------------------------------------------------- tape list

function tapeLabel(id) {
  const t = tapes.get(id);
  const titled = t.events.map((e) => eventNote(e).title).filter(Boolean);
  return S.tapes[id]?.label || (titled.length ? titled.join(" · ") : "");
}
function renderTapeList() {
  const sort = $("#sort").value;
  const list = [...tapes.values()].sort((a, b) =>
    sort === "date" ? (a.first || Infinity) - (b.first || Infinity) || a.id.localeCompare(b.id) : a.id.localeCompare(b.id));
  $("#tape-list").replaceChildren(...list.map((t) => {
    const done = t.events.filter((e) => eventNote(e).done || eventNote(e).title).length;
    return el("li", { className: t.id === cur.tape ? "current" : "", dataset: { tape: t.id }, onclick: () => openTape(t.id) },
      el("div", { className: "tape-meta" }, el("span", { className: "tape-id" }, t.id), el("span", {}, years(t))),
      el("div", { className: "tape-label", title: tapeLabel(t.id) }, tapeLabel(t.id) || el("span", { className: "muted" }, "unlabeled")),
      el("div", { className: "tape-meta" }, el("span", {}, `${t.events.length} event${t.events.length > 1 ? "s" : ""} · ${dur(t.length)}`),
        el("span", {}, `${done}/${t.events.length}`)),
      el("div", { className: "bar" }, el("i", { style: { width: `${100 * done / t.events.length}%` } })));
  }));
}
function updateProgress() {
  let n = 0, d = 0;
  for (const e of eventById.values()) { n++; if (eventNote(e).title || eventNote(e).done) d++; }
  $("#progress").textContent = `${d} of ${n} events described`;
}

// ---------------------------------------------------------------- tape view

function openTape(id, takeId, autoplay = false) {
  query = ""; $("#search").value = "";
  cur.tape = id;
  const t = tapes.get(id);
  renderTape(t);
  renderTapeList();
  document.querySelector(`#tape-list li[data-tape="${id}"]`)?.scrollIntoView({ block: "nearest" });
  const take = takeById.get(takeId) || t.takes[0];
  play(take, take.start, autoplay);
  if (takeId) scrollToTake(take);
  else $("main").scrollTop = 0;
}

// Next or previous tape, in the order the tape list shows.
function stepTape(d) {
  const ids = [...document.querySelectorAll("#tape-list li")].map((li) => li.dataset.tape);
  const i = cur.tape ? ids.indexOf(cur.tape) + d : 0;
  if (i >= 0 && i < ids.length) openTape(ids[i], null, !video.paused);
}

function renderTape(t) {
  const info = S.tapes[t.id] || {};
  const head = el("div", { className: "tape-head" },
    el("h2", {}, `${t.id}  `, el("span", { className: "muted" }, info.label || "")),
    el("div", { className: "muted" }, `${span(t.first, t.last)} · ${t.events.length} events · ${t.takes.length} takes · ${dur(t.length)}`),
    info.notes && el("div", {}, info.notes),
    info.damage && el("div", { className: "damage" }, info.damage),
    el("textarea", { rows: 1, placeholder: "Notes about this tape", value: tapeNote(t.id).text || "",
      oninput: (e) => saveNote("tapes", t.id, { text: e.target.value }) }));
  $("#content").replaceChildren(head, ...t.events.map(renderEvent));
}

function renderEvent(e) {
  const n = eventNote(e);
  const sec = el("section", { className: "event" + (n.done ? " done" : ""), dataset: { event: e.id } });
  sec.append(el("div", { className: "event-head" },
    el("span", { className: "badge" }, e.id.slice(5)),
    el("span", { className: "event-when" }, `${span(parseDate(e.date), parseDate(e.dateEnd))} · ${e.takes.length} take${e.takes.length > 1 ? "s" : ""} · ${dur(e.length)}`),
    el("label", {}, el("input", { type: "checkbox", checked: !!n.done, onchange: (ev) => {
      saveNote("events", e, { done: ev.target.checked }); sec.classList.toggle("done", ev.target.checked); renderTapeList(); } }), "done"),
    el("input", { type: "text", className: "event-title", placeholder: "What is this event?", value: n.title || "",
      oninput: (ev) => saveNote("events", e, { title: ev.target.value }), onchange: renderTapeList }),
    el("textarea", { className: "event-text", rows: 1, placeholder: "Notes: who, where, what happens (#tags work in search)", value: n.text || "",
      oninput: (ev) => saveNote("events", e, { text: ev.target.value }) })));
  for (const id of e.takes) sec.append(renderTake(takeById.get(id)));
  return sec;
}

function renderTake(t) {
  const n = takeNote(t);
  const d = parseDate(t.date);
  const star = el("button", { className: "star" + (n.star ? " on" : ""), title: "Star (s)", textContent: "★",
    onclick: (ev) => { ev.stopPropagation(); toggleStar(t, star); } });
  return el("div", { className: "take" + (cur.take === t ? " current" : ""), dataset: { take: t.id }, onclick: () => play(t) },
    strip(t, 6),
    el("div", { className: "take-info" },
      el("div", { className: "take-line" }, el("b", {}, t.id.slice(5)), star,
        el("span", {}, d ? `${day(d)} ${clock(d)}:${pad(d.getSeconds())}` : "no date"),
        el("span", { className: "len" }, dur(t.length) + (t.interval ? " · time-lapse" : "") + (t.timecode ? ` · TC ${t.timecode}` : ""))),
      el("input", { type: "text", className: "take-note", placeholder: "Note on this take", value: n.text || "",
        onclick: (ev) => ev.stopPropagation(), oninput: (ev) => saveNote("takes", t, { text: ev.target.value }) }),
      t.length > LONG_TAKE ? overview(t) : null));
}
// A long take is usually one continuous shot, so there are no cuts to detect: show what's in it
// as a grid of thumbnails instead, one every OVERVIEW_EVERY seconds, built only when opened.
const LONG_TAKE = 180, OVERVIEW_EVERY = 20;
function overview(t) {
  const box = el("details", { className: "overview", onclick: (ev) => ev.stopPropagation() },
    el("summary", {}, `Overview: a frame every ${OVERVIEW_EVERY} s`));
  box.addEventListener("toggle", () => {
    if (!box.open || box.querySelector(".grid")) return;
    const cells = [];
    for (let x = 0; x < t.length; x += OVERVIEW_EVERY) {
      const at = t.start + x + 1;
      const cell = el("div", { className: "cell", title: `Play from ${dur(x)}`, onclick: () => play(t, at) }, thumb(t.file, at, 63), el("span", {}, dur(x)));
      cells.push(cell);
    }
    box.append(el("div", { className: "grid" }, cells));
  });
  return box;
}
function toggleStar(t, btn) {
  const on = !takeNote(t).star;
  saveNote("takes", t, { star: on });
  (btn || document.querySelector(`.take[data-take="${t.id}"] .star`))?.classList.toggle("on", on);
}
function scrollToTake(t) {
  const row = document.querySelector(`.take[data-take="${t.id}"]`);
  if (!row) return;
  const top = $(".player").offsetHeight, r = row.getBoundingClientRect(), m = $("main").getBoundingClientRect();
  if (r.top < m.top + top || r.bottom > m.bottom) $("main").scrollTop += r.top - m.top - top - 40;
}

// ---------------------------------------------------------------- player

let playingFile = null;
function play(t, at = t.start, autoplay = true) {
  const m = S.previews[t.file];
  setCurrent(t);
  location.replace(`#${t.tape}/${t.id}`);
  if (!m) {
    video.removeAttribute("src"); video.load(); playingFile = null;
    renderScrub();
    $("#no-preview").hidden = false;
    $("#no-preview").textContent = `No preview of ${t.file} yet. Run previews.py` + (S.originals ? ", or open the original in IINA." : ".");
    return;
  }
  $("#no-preview").hidden = true;
  const seek = () => {
    video.currentTime = at + m.videoStart + 0.01;
    video.playbackRate = Number($("#speed").value);
    if (autoplay) video.play().catch(() => {});
  };
  if (playingFile !== t.file) {
    playingFile = t.file;
    video.src = "/c/" + encodeURI(m.preview);
    renderScrub();
    video.addEventListener("loadedmetadata", seek, { once: true });
  } else seek();
}
function setCurrent(t) {
  if (cur.take === t) return;
  document.querySelector(".take.current")?.classList.remove("current");
  cur.take = t;
  document.querySelector(`.take[data-take="${t.id}"]`)?.classList.add("current");
  scrub.querySelector(".seg.current")?.classList.remove("current");
  scrub.querySelector(`.seg[data-take="${t.id}"]`)?.classList.add("current");
  const d = parseDate(t.date);
  $("#now").textContent = `${t.id} · ${d ? day(d) + " " + clock(d) : "no date"} · ${dur(t.length)}`;
}
function videoTime() { const m = S.previews[playingFile]; return m ? video.currentTime - m.videoStart : 0; }
video.addEventListener("timeupdate", () => {
  updateScrub();
  if (!playingFile || !cur.take) return;
  const t = videoTime();
  const take = takesByFile.get(playingFile)?.filter((x) => x.start <= t + 0.01).pop();
  if (!take) return;
  if (take !== cur.take) {
    if (!$("#through").checked && !video.paused && take.start > cur.take.start && cur.take.file === playingFile) {
      // Stop at the end of the take, and stay on it.
      video.pause();
      video.currentTime = cur.take.end - 0.1 + S.previews[playingFile].videoStart;
      return;
    }
    setCurrent(take);
    scrollToTake(take);
  }
});
video.addEventListener("ended", () => {
  if (!$("#through").checked) return;
  const tape = tapes.get(cur.take.tape), i = tape.takes.indexOf(cur.take);
  const next = tape.takes.slice(i + 1).find((x) => x.file !== playingFile);
  if (next) play(next);
});
video.addEventListener("play", () => ($("#play").textContent = "⏸"));
video.addEventListener("pause", () => ($("#play").textContent = "▶︎"));
function step(d) {
  if (!cur.take) return;
  const list = tapes.get(cur.take.tape).takes, i = list.indexOf(cur.take) + d;
  if (i >= 0 && i < list.length) { play(list[i], list[i].start, !video.paused || d > 0); scrollToTake(list[i]); }
}
$("#prev").onclick = () => step(-1);
$("#next").onclick = () => step(1);
$("#play").onclick = () => (video.paused ? video.play() : video.pause());
$("#speed").onchange = () => (video.playbackRate = Number($("#speed").value));
$("#through").checked = localStorage.getItem("through") !== "0";
$("#through").onchange = () => localStorage.setItem("through", $("#through").checked ? "1" : "0");
$("#iina").onclick = async () => {
  if (!cur.take) return;
  video.pause();
  const r = await fetch("/api/open", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ take: cur.take.id }) });
  if (!r.ok) status((await r.json()).error, true);
};

// ---------------------------------------------------------------- search

function searchText(parts) { return parts.filter(Boolean).join("\n").toLowerCase(); }
function renderSearch() {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  const hit = (s) => words.every((w) => s.includes(w));
  const evHits = [], takeHits = [];
  for (const e of eventById.values()) {
    const n = eventNote(e), info = S.tapes[e.tape] || {};
    if (hit(searchText([e.id, e.date, e.dateEnd, n.title, n.text, info.label, info.notes, tapeNote(e.tape).text]))) evHits.push(e);
  }
  for (const t of takeById.values()) {
    const n = takeNote(t);
    if ((n.text || n.star) && hit(searchText([t.id, t.date, n.text, n.star ? "starred ★" : ""]))) takeHits.push(t);
  }
  const mark = (s) => {
    if (!s) return "";
    const re = new RegExp(`(${words.map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|")})`, "gi");
    return s.split(re).map((p, i) => (i % 2 ? el("mark", {}, p) : p));
  };
  const evRow = (e) => {
    const n = eventNote(e), first = takeById.get(e.takes[0]);
    return el("div", { className: "hit", onclick: () => openTape(e.tape, e.takes[0], true) }, thumb(first.file, first.start + Math.min(3, first.length / 2)),
      el("div", {}, el("div", {}, el("b", {}, mark(n.title) || el("span", { className: "muted" }, "untitled"))),
        el("div", { className: "where" }, `${e.id} · ${span(parseDate(e.date), parseDate(e.dateEnd))}`, S.tapes[e.tape]?.label ? [" · ", mark(S.tapes[e.tape].label)] : null),
        n.text && el("div", {}, mark(n.text))));
  };
  const takeRow = (t) => el("div", { className: "hit", onclick: () => openTape(t.tape, t.id, true) }, thumb(t.file, t.start + Math.min(3, t.length / 2)),
    el("div", {}, el("div", {}, takeNote(t).star ? "★ " : "", mark(takeNote(t).text || "")),
      el("div", { className: "where" }, `${t.id} · ${t.date || "no date"} · ${eventNote(eventById.get(t.event)).title || ""}`)));
  $("#content").replaceChildren(el("div", { className: "results" },
    el("h2", {}, `${evHits.length} event${evHits.length === 1 ? "" : "s"}`), evHits.slice(0, 300).map(evRow),
    takeHits.length ? el("h2", {}, `${takeHits.length} take note${takeHits.length === 1 ? "" : "s"}`) : null, takeHits.slice(0, 300).map(takeRow)));
}
let searchTimer;
$("#search").addEventListener("input", (e) => {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => {
    query = e.target.value.trim();
    if (query) renderSearch(); else if (cur.tape) renderTape(tapes.get(cur.tape));
  }, 150);
});
$("#sort").onchange = () => { localStorage.setItem("sort", $("#sort").value); renderTapeList(); };
$("#next-untitled").onclick = () => {
  const order = [...tapes.values()].flatMap((t) => t.events);
  const start = cur.take ? order.indexOf(eventById.get(cur.take.event)) + 1 : 0;
  const e = [...order.slice(start), ...order.slice(0, start)].find((x) => !eventNote(x).title && !eventNote(x).done);
  if (e) { openTape(e.tape, e.takes[0], true); document.querySelector(`[data-event="${e.id}"] .event-title`)?.focus(); }
};

// ---------------------------------------------------------------- scrubber
// Spans the whole preview file; each take is a segment, so take boundaries are
// visible and hovering shows the thumbnail at that point.

const scrub = $("#scrub");
function takeAt(file, t) { return takesByFile.get(file)?.filter((x) => x.start <= t + 0.01).pop(); }
function renderScrub() {
  const m = S.previews[playingFile];
  scrub.hidden = !m;
  const segs = scrub.querySelector(".segs");
  segs.replaceChildren();
  if (!m) return;
  for (const t of takesByFile.get(playingFile) || []) {
    segs.append(el("div", { className: "seg" + (t === cur.take ? " current" : ""), dataset: { take: t.id },
      style: { left: `${100 * t.start / m.length}%`, width: `${100 * t.length / m.length}%` } }));
  }
  updateScrub();
}
function updateScrub(t = videoTime()) {
  const m = S.previews[playingFile];
  if (!m) { $("#time").textContent = ""; return; }
  const f = `${Math.min(100, Math.max(0, 100 * t / m.length))}%`;
  scrub.querySelector(".played").style.width = f;
  scrub.querySelector(".head").style.left = f;
  $("#time").textContent = `${dur(t)} / ${dur(m.length)}`;
}
function seekTo(t) {
  const m = S.previews[playingFile];
  if (!m) return;
  t = Math.min(m.length - 0.05, Math.max(0, t));
  const take = takeAt(playingFile, t);
  if (take && take !== cur.take) { setCurrent(take); scrollToTake(take); location.replace(`#${take.tape}/${take.id}`); }
  video.currentTime = t + m.videoStart;
  updateScrub(t);
}
function scrubTime(e) {
  const r = scrub.getBoundingClientRect();
  return Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)) * S.previews[playingFile].length;
}
let dragging = false, wasPlaying = false;
scrub.addEventListener("pointerdown", (e) => {
  if (!playingFile) return;
  dragging = true; wasPlaying = !video.paused;
  video.pause();
  scrub.setPointerCapture(e.pointerId);
  seekTo(scrubTime(e));
});
scrub.addEventListener("pointermove", (e) => {
  if (!playingFile) return;
  const t = scrubTime(e), take = takeAt(playingFile, t), tip = scrub.querySelector(".tip");
  tip.hidden = false;
  tip.querySelector(".tip-thumb").replaceChildren(thumb(playingFile, t, 72));
  const d = take && parseDate(take.date);
  const at = d ? new Date(d.getTime() + (t - take.start) * 1000) : null;
  tip.querySelector(".tip-text").textContent = `${take ? take.id + " · " : ""}${at ? clock(at) + ":" + pad(at.getSeconds()) + " · " : ""}${dur(t)}`;
  const w = scrub.getBoundingClientRect().width, x = e.clientX - scrub.getBoundingClientRect().left;
  tip.style.left = `${Math.min(w - tip.offsetWidth / 2, Math.max(tip.offsetWidth / 2, x))}px`;
  if (dragging) seekTo(t);
});
scrub.addEventListener("pointerleave", () => { if (!dragging) scrub.querySelector(".tip").hidden = true; });
const endDrag = (e) => {
  if (!dragging) return;
  dragging = false;
  if (!scrub.matches(":hover")) scrub.querySelector(".tip").hidden = true;
  if (wasPlaying) video.play().catch(() => {});
};
scrub.addEventListener("pointerup", endDrag);
scrub.addEventListener("pointercancel", endDrag);
video.addEventListener("seeked", () => updateScrub());

// ---------------------------------------------------------------- keyboard

document.addEventListener("keydown", (e) => {
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName) && document.activeElement.type !== "checkbox";
  if (e.key === "Escape") { document.activeElement.blur(); return; }
  if (typing || e.metaKey || e.ctrlKey || e.altKey) return;
  const sec = (k) => document.querySelector(`[data-event="${cur.take?.event}"] ${k}`);
  const act = {
    j: () => step(1), ArrowDown: () => step(1), k: () => step(-1), ArrowUp: () => step(-1),
    J: () => stepTape(1), K: () => stepTape(-1),
    " ": () => $("#play").click(),
    ArrowLeft: () => seekTo(videoTime() - (e.shiftKey ? 30 : 5)),
    ArrowRight: () => seekTo(videoTime() + (e.shiftKey ? 30 : 5)),
    t: () => sec(".event-title")?.focus(),
    n: () => document.querySelector(`.take[data-take="${cur.take?.id}"] .take-note`)?.focus(),
    s: () => cur.take && toggleStar(cur.take),
    d: () => sec("input[type=checkbox]")?.click(),
    "/": () => $("#search").focus(),
  }[e.key];
  if (act) { e.preventDefault(); act(); }
});

// ---------------------------------------------------------------- start

async function start() {
  S = await (await fetch("/api/state")).json();
  for (const t of S.takes) {
    t.end = t.start + t.length;
    takeById.set(t.id, t);
    if (!takesByFile.has(t.file)) takesByFile.set(t.file, []);
    takesByFile.get(t.file).push(t);
    if (!tapes.has(t.tape)) tapes.set(t.tape, { id: t.tape, takes: [], events: [], length: 0, first: null, last: null });
    const tape = tapes.get(t.tape);
    tape.takes.push(t);
    tape.length += t.length;
  }
  for (const list of takesByFile.values()) list.sort((a, b) => a.offset - b.offset);
  for (const e of S.events) {
    eventById.set(e.id, e);
    const tape = tapes.get(e.tape);
    tape.events.push(e);
    for (const [k, v] of [["first", parseDate(e.date)], ["last", parseDate(e.dateEnd)]])
      if (v && (!tape[k] || (k === "first" ? v < tape[k] : v > tape[k]))) tape[k] = v;
  }
  resolveNotes();
  $("#sort").value = localStorage.getItem("sort") || "id";
  $("#iina").disabled = !S.originals;
  if (!S.originals) $("#iina").title = "The original captures aren't reachable from here";
  updateProgress();
  const [tape, take] = location.hash.slice(1).split("/");
  openTape(tapes.has(tape) ? tape : tapes.keys().next().value, take);
}
start().catch((e) => { status("Couldn't start: " + e.message, true); console.error(e); });
