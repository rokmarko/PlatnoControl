// ==UserScript==
// @name         Platno - screen (LAN link + remote poller)
// @namespace    https://platno.hozana.si/
// @version      2.4.0
// @description  Receives remote commands directly over the local LAN (via the platno_relay.py daemon on this PC) and pushes a live DOM mirror of the screen to the phone, which can also edit the screen's display settings. Keeps its own server poll loop as a fallback (1 s for 15 min, then 4 s); commands already received over the LAN are not executed a second time when the server echoes them. The screen always starts empty.
// @match        https://platno.hozana.si/screen.php*
// @run-at       document-start
// @grant        none
// @author       Claude AI (Rok Markovic)
// @homepageURL  https://github.com/rokmarko/PlatnoControl/tree/main/Script
// @updateURL    https://github.com/rokmarko/PlatnoControl/raw/refs/heads/main/Script/platno-screen-lan.user.js
// @downloadURL  https://github.com/rokmarko/PlatnoControl/raw/refs/heads/main/Script/platno-screen-lan.user.js
// ==/UserScript==

// Replaces platno-remote.user.js (disable that one: both would poll the server).
// Runs in the page context (@grant none) so it can call the page's own functions
// (selectSong, nextStanza, ...) and read its top-level const/let (state, BREVIR_MAP, ...).
// @run-at document-start: needed to clear the saved last song before the page reads it.

(function () {
    'use strict';

    if (window.__platnoRemotePoller) return;   // never run two loops
    window.__platnoRemotePoller = true;

    // ---------------- Config ----------------
    const FAST_MS               = 2000;            // poll interval while "fast"
    const SLOW_MS               = 4000;            // poll interval afterwards (also used after errors)
    const FAST_WINDOW_MS        = 15 * 60 * 1000;  // fast period after start
    const FAST_AFTER_COMMAND    = true;            // a received command restarts the fast period (false = strictly once after start)
    const IGNORE_BACKLOG        = true;            // first response only sets the baseline id, it is not executed
    const ANNOUNCE_ACTIVE       = true;            // tell the server a screen is listening (same call as the menu's Daljinec switch)
    const START_EMPTY           = true;            // never restore the last song after a reload
    const CLOSE_SEARCH_ON_START = true;            // ...and close the search box the page opens when there is nothing to restore
    const START_TIMEOUT_MS      = 20000;           // stop watching for that search box after this long
    const WAIT_MS               = 500;             // re-check interval while the page is not ready / not logged in
    const DEBUG                 = false;

    // LAN link (relay daemon on this PC, see Relay/README.md)
    const LAN_ENABLED     = !/[?&]lan=0\b/.test(location.search);   // screen.php?lan=0 turns it off
    const LAN_URL         = 'ws://127.0.0.1:8765/ws';
    // Probed over plain HTTP before each reconnect. Firefox delays a WebSocket to a host whose
    // earlier WebSocket connects failed (up to 60 s, network.websocket.delay-failed-reconnects),
    // so a WebSocket is only opened once the relay answers.
    const LAN_HEALTH_URL  = LAN_URL.replace(/^ws/, 'http').replace(/\/ws$/, '/health');
    const LAN_TOKEN       = '';                    // not needed: the relay checks the token for phones only
    const REFUSED_WAIT_MS = 5000;                  // relay refused this screen: don't hammer it
    const ECHO_WINDOW_MS  = 30000;                 // a LAN command's server echo is ignored within this time
    const QUEUE_MAX_AGE   = 10000;                 // LAN commands that arrive before the page is ready wait at most this long
    const LAN_PING_MS     = 15000;
    const LAN_DEAD_MS     = 40000;                 // nothing received for this long: reconnect
    const BACKOFF_MIN_MS  = 1000;
    const BACKOFF_MAX_MS  = 3000;                  // relay restarts are picked up within ~2 s
    const REPLACED_WAIT_MS = 60000;                // another screen.php took over the relay: retry this much later

    // DOM mirror
    const MIRROR_SELECTOR = 'body';                // what to mirror (the whole visible screen)
    const MIRROR_MIN_MS   = 150;                   // at most one snapshot per this interval
    const SCROLL_MIN_MS   = 50;                    // scroll positions are sent separately, more often
    const IMG_MAX_PX      = 1280;                  // images are inlined (downscaled) so the phone needs no login
    const IMG_CACHE_MAX   = 30;

    // Lyrics scroll speed (replaces the page's smoothScrollTo, see "Scroll speed" below)
    const SCROLL_OVERRIDE = !/[?&]scroll=native\b/.test(location.search);   // screen.php?scroll=native keeps the browser's
    const SCROLL_MS       = 500;                   // duration of one scroll step (stanza/page), any distance
    const SCROLL_MS_KEY   = 'platno_scroll_ms';    // localStorage override of SCROLL_MS (the phone's settings set it)
    const SCROLL_MS_MAX   = 2000;

    // ---------------- Start empty ----------------
    // The page re-shows the last song after a reload (restoreLastContent reads this key).
    // Removing it before the page runs makes the page start on its idle screen.
    if (START_EMPTY) {
        try { sessionStorage.removeItem('platno_last_content'); } catch (e) { /* storage unavailable */ }
    }

    // ---------------- State ----------------
    const startedAt  = Date.now();
    let lastId       = 0;
    let baselined    = !IGNORE_BACKLOG;
    let announced    = false;
    let fastUntil    = startedAt + FAST_WINDOW_MS;
    let pendingClose = START_EMPTY && CLOSE_SEARCH_ON_START;
    const pendingEcho = [];                       // LAN commands whose server copy is still expected

    const log = (...a) => { if (DEBUG) console.log('[platno-screen]', ...a); };

    // ---------------- Page helpers ----------------
    function pageReady() {
        return !!(window.PLATNO && window.PLATNO.loggedIn
            && typeof state !== 'undefined'
            && typeof selectSong === 'function' && typeof toggleLyrics === 'function'
            && typeof nextStanza === 'function' && typeof prevStanza === 'function'
            && typeof openBrevir === 'function' && typeof openRandomSong === 'function');
    }

    // The page's own Daljinec loop (menu switch) shows #remote-indicator while it runs.
    // If both loops ran, every command would execute twice (toggle twice = nothing).
    function builtInRemoteOn() {
        const el = document.getElementById('remote-indicator');
        return !!el && el.style.display === 'block';
    }

    function announce() {
        if (typeof apiPost === 'function') apiPost('set_remote_active', { active: '1' }, null, null);
    }

    // With nothing to restore the page opens its search box on start. Close it once, so the
    // screen is really empty. Anything the user or the remote does first cancels this.
    function closeAutoSearch() {
        if (!pendingClose) return;
        if (Date.now() - startedAt > START_TIMEOUT_MS) { pendingClose = false; return; }
        if (typeof state !== 'undefined' && state.searchOpen && typeof closeSearch === 'function') {
            pendingClose = false;
            log('closing auto-opened search');
            closeSearch();
        }
    }

    // ---------------- Command execution ----------------
    // Same routing as the keyboard handler: image songs and brevir have their own paging.
    function pageDown() {
        if (state.songType === 'images') {
            if (state.slideIndex + 1 < state.slides.length) showSlide(state.slideIndex + 1);
        } else if (state.currentSong && state.currentSong.isBrevir) {
            brevirPageDown();
        } else {
            nextStanza();
        }
    }

    function pageUp() {
        if (state.songType === 'images') {
            if (state.slideIndex > 0) showSlide(state.slideIndex - 1);
        } else if (state.currentSong && state.currentSong.isBrevir) {
            brevirPageUp();
        } else {
            prevStanza();
        }
    }

    function exec(cmd) {
        const payload = normPayload(cmd.payload);
        switch (cmd.command) {
            case 'song': {
                // "425" or "425,2" / "425.2" (song 425 from stanza/slide 2)
                const m = payload.match(/^(\d+)(?:[.,](\d+))?$/);
                if (!m) break;
                const n = m[2] ? parseInt(m[2], 10) : 0;
                selectSong(m[1], n > 1 ? n : undefined);
                break;
            }
            case 'toggle':
                if (state.currentSong) toggleLyrics();   // keyboard/touch paths guard the same way
                break;
            case 'page_down': pageDown(); break;
            case 'page_up':   pageUp();   break;
            case 'special': {
                if (/^0[1-4]$/.test(payload)) {
                    openRandomSong(RANDOM_CATEGORY_MAP[payload]);
                } else {
                    const code = payload === '000' ? '005' : payload;   // 000 = legacy alias for Vecernice
                    const key  = Object.keys(BREVIR_MAP).find(k => BREVIR_MAP[k].code === code);
                    if (key) openBrevir(key);
                }
                break;
            }
        }
    }

    function normPayload(p) { return String(p == null ? '' : p).trim(); }

    // ---------------- Screen settings (LAN only) ----------------
    // The phone edits a subset of the page's own settings (localStorage "platno_settings").
    // Each value is put into the page's settings form and the same event is fired as when a
    // person edits it, so the page's handler saves, applies and re-flows the text itself.
    const EDITABLE = {
        fontSize:      { id: 'set-font-size',      kind: 'range',    ev: 'input'  },
        fontFamily:    { id: 'set-font-family',    kind: 'select',   ev: 'change' },
        textColor:     { id: 'set-text-color',     kind: 'color',    ev: 'input'  },
        bgColor:       { id: 'set-bg-color',       kind: 'color',    ev: 'input'  },
        paddingLeft:   { id: 'set-padding-left',   kind: 'range',    ev: 'input'  },
        paddingRight:  { id: 'set-padding-right',  kind: 'range',    ev: 'input'  },
        paddingBottom: { id: 'set-padding-bottom', kind: 'range',    ev: 'input'  },
        caps:          { id: 'set-caps',           kind: 'checkbox', ev: 'change' },
        showChords:    { id: 'set-show-chords',    kind: 'checkbox', ev: 'change' },
        blankBlack:    { id: 'set-blank-black',    kind: 'checkbox', ev: 'change' },
        autoFontSize:  { id: 'set-auto-font',      kind: 'checkbox', ev: 'change' },
        bgMode:        { radio: 'bg-mode',         kind: 'radio',    ev: 'change' }
    };

    function currentSettings() {
        if (typeof loadSettings !== 'function') return null;
        const all = loadSettings(), out = {};
        for (const k in EDITABLE) out[k] = all[k];
        if (SCROLL_OVERRIDE) out.scrollMs = scrollMs();   // ours, not the page's (localStorage SCROLL_MS_KEY)
        return out;
    }

    // What the phone needs to build its editor: the values plus the form's own limits/choices.
    function settingsMessage() {
        const values = currentSettings();
        if (!values) return null;
        const limits = {};
        for (const k in EDITABLE) {
            const el = EDITABLE[k].kind === 'range' && document.getElementById(EDITABLE[k].id);
            if (el) limits[k] = [Number(el.min), Number(el.max)];
        }
        if (SCROLL_OVERRIDE) limits.scrollMs = [0, SCROLL_MS_MAX];
        const fontSel = document.getElementById(EDITABLE.fontFamily.id);
        const fonts = fontSel ? Array.from(fontSel.options).map(o => [o.value, o.text]) : [];
        const bgModes = Array.from(document.querySelectorAll('input[name="bg-mode"]')).map(r => {
            const label = r.closest('label');
            return [r.value, label ? label.textContent.trim() : r.value];
        });
        const P = window.PLATNO || {};
        return { type: 'settings', values: values, limits: limits, fonts: fonts, bgModes: bgModes,
                 userBg: !!P.userBgExists, sysBg: !!P.sysBgExists };
    }

    function setOne(key, value) {
        const f = EDITABLE[key];
        let el;
        if (f.kind === 'radio') {
            el = document.querySelector('input[name="' + f.radio + '"][value="' + CSS.escape(String(value)) + '"]');
            if (!el) return false;
            el.checked = true;
        } else {
            el = document.getElementById(f.id);
            if (!el) return false;
            if (f.kind === 'checkbox') {
                el.checked = !!value;
            } else if (f.kind === 'range') {
                const n = Math.round(Number(value));
                if (!isFinite(n)) return false;
                el.value = String(Math.max(Number(el.min), Math.min(Number(el.max), n)));
            } else if (f.kind === 'color') {
                if (!/^#[0-9a-fA-F]{6}$/.test(String(value))) return false;
                el.value = String(value).toLowerCase();
            } else if (f.kind === 'select') {
                if (!Array.from(el.options).some(o => o.value === value)) return false;
                el.value = value;
            }
        }
        el.dispatchEvent(new Event(f.ev, { bubbles: true }));
        return true;
    }

    // payload: JSON object with any of the EDITABLE keys. Only values that differ from the
    // saved ones are touched (bgMode, for one, also tells the server).
    function applySettingsPatch(payload) {
        let patch;
        try { patch = JSON.parse(payload); } catch (e) { return false; }
        if (!patch || typeof patch !== 'object') return false;
        const cur = currentSettings() || {};
        let ok = true;
        for (const k of Object.keys(patch)) {
            if (k === 'scrollMs' && SCROLL_OVERRIDE) {
                if (!setScrollMs(patch[k])) ok = false;
                continue;
            }
            if (!EDITABLE[k] || patch[k] === cur[k]) continue;
            if (!setOne(k, patch[k])) ok = false;
        }
        lastSettingsJson = '';                    // always answer with the resulting values
        return ok;
    }

    // A command came in: everything that follows from that, whichever path it used.
    function runCommand(cmd, source) {
        pendingClose = false;                     // an explicit command always wins over the start tweak
        if (FAST_AFTER_COMMAND) fastUntil = Date.now() + FAST_WINDOW_MS;
        log('command', source, cmd);
        try { exec(cmd); return true; }
        catch (err) { console.error('[platno-screen] command failed', cmd, err); return false; }
        finally { scheduleMirror(); }
    }

    // ---------------- Echo de-duplication ----------------
    // The phone sends each command over the LAN AND through the server. The LAN copy runs
    // immediately; its server copy (arriving 1-4 s later) must not run a second time.
    function expectEcho(cmd) {
        pendingEcho.push({ command: cmd.command, payload: normPayload(cmd.payload), until: Date.now() + ECHO_WINDOW_MS });
    }

    function consumeEcho(cmd) {
        const now = Date.now();
        while (pendingEcho.length && pendingEcho[0].until < now) pendingEcho.shift();
        const p = normPayload(cmd.payload);
        const i = pendingEcho.findIndex(e => e.command === cmd.command && e.payload === p);
        if (i < 0) return false;
        pendingEcho.splice(i, 1);
        return true;
    }

    // ---------------- Server polling (fallback path) ----------------
    async function pollOnce() {
        const base = (window.PLATNO && window.PLATNO.basePath) || '/';
        const res  = await fetch(base + 'api.php?action=poll_remote_command&last_id=' + lastId,
                                 { credentials: 'same-origin', cache: 'no-store' });
        if (!res.ok) throw new Error('HTTP ' + res.status);
        const body = await res.json();            // throws on HTML (e.g. redirect to login)
        if (!body.ok) throw new Error(body.error || 'API error');
        return body.data;
    }

    function handle(data) {
        if (!baselined) {
            baselined = true;
            if (data && data.id) { lastId = data.id; log('baseline id', lastId); }
            return;
        }
        if (!data || !data.command) return;
        lastId = data.id || lastId;               // advance first: a failing command is never replayed
        if (consumeEcho(data)) { log('server echo of LAN command skipped', data); return; }
        runCommand(data, 'server');
    }

    async function loop() {
        const t0 = Date.now();
        let delay = FAST_MS;
        try {
            if (!pageReady()) {
                delay = WAIT_MS;
            } else if (builtInRemoteOn()) {
                announced = false;                // page loop owns polling; re-announce once it stops
            } else {
                if (ANNOUNCE_ACTIVE && !announced) { announced = true; announce(); }
                handle(await pollOnce());
                delay = Date.now() < fastUntil ? FAST_MS : SLOW_MS;
            }
        } catch (err) {
            log('poll failed', err);
            delay = SLOW_MS;
        }
        // The page may become ready after the last DOM snapshot (idle screen, nothing moves):
        // make sure phones get the settings anyway. Sent only when they changed.
        if (wsReady) sendSettings();
        // Keep a steady cadence: subtract the time the request itself took.
        setTimeout(loop, Math.max(0, delay - (Date.now() - t0)));
    }

    // ---------------- LAN link ----------------
    let ws = null, wsReady = false, backoff = BACKOFF_MIN_MS, lastRx = 0;
    const lanQueue = [];                          // commands received before the page was ready

    function lanSend(obj) {
        if (!wsReady || !ws || ws.readyState !== 1) return false;
        try { ws.send(JSON.stringify(obj)); return true; } catch (e) { return false; }
    }

    function onLanCommand(m) {
        if (!m.command) return;
        if (!pageReady()) {
            lanQueue.push({ cmd: m, at: Date.now() });
            return;
        }
        if (m.command === 'settings') {           // LAN only: never comes through the server
            let ok = false;
            try { ok = applySettingsPatch(m.payload); }
            catch (err) { console.error('[platno-screen] settings failed', err); }
            lanSend({ type: ok ? 'ack' : 'nack', id: m.id });
            scheduleMirror();
            return;
        }
        expectEcho(m);
        const ok = runCommand(m, 'lan');
        lanSend({ type: ok ? 'ack' : 'nack', id: m.id });
    }

    function drainLanQueue() {
        if (!lanQueue.length || !pageReady()) return;
        const now = Date.now();
        while (lanQueue.length) {
            const q = lanQueue.shift();
            if (now - q.at <= QUEUE_MAX_AGE) onLanCommand(q.cmd);
            else lanSend({ type: 'nack', id: q.cmd.id, reason: 'expired' });
        }
    }

    function lanConnect() {
        wsReady = false;
        try { ws = new WebSocket(LAN_URL); } catch (e) { lanRetry(); return; }
        ws.onopen = function () {
            backoff = BACKOFF_MIN_MS;
            lastRx = Date.now();
            ws.send(JSON.stringify({ type: 'hello', role: 'screen', token: LAN_TOKEN }));
            wsReady = true;
            log('LAN connected');
            cssSig = '';                          // the relay may be new: resend everything
            scheduleMirror(true);
        };
        ws.onmessage = function (ev) {
            lastRx = Date.now();
            let m; try { m = JSON.parse(ev.data); } catch (e) { return; }
            if (!m || typeof m !== 'object') return;
            if (m.type === 'command') onLanCommand(m);
            else if (m.type === 'replaced') { backoff = REPLACED_WAIT_MS; log('replaced by another screen'); }
            else if (m.type === 'error') { backoff = REFUSED_WAIT_MS; console.warn('[platno-screen] relay refused:', m.reason); }
        };
        ws.onclose = function () { ws = null; wsReady = false; lanRetry(); };
        ws.onerror = function () { /* onclose follows */ };
    }

    function lanRetry() {
        setTimeout(lanProbe, backoff);
        backoff = backoff >= BACKOFF_MAX_MS ? backoff : Math.min(backoff * 2, BACKOFF_MAX_MS);
    }

    // Connects once the relay answers over HTTP; otherwise waits and tries again.
    function lanProbe() {
        fetch(LAN_HEALTH_URL, { mode: 'no-cors', cache: 'no-store' })
            .then(function () { lanConnect(); },
                  function () { lanRetry(); });     // refused: relay not up yet
    }

    function lanWatchdog() {
        if (ws && ws.readyState === 1) {
            if (Date.now() - lastRx > LAN_DEAD_MS) { log('LAN silent, reconnecting'); ws.close(); return; }
            ws.send(JSON.stringify({ type: 'ping', t: Date.now() }));
        }
    }

    // ---------------- DOM mirror ----------------
    let mirrorTimer = null, lastMirrorAt = 0, lastDomJson = '', lastStateJson = '', cssSig = '';
    let lastSettingsJson = '';
    const imgCache = new Map();                   // absolute src -> data URL ('' while loading)
    // Scrolling changes no DOM, so it is sent as its own small message. Every scrollable element
    // gets a stable id (data-msid) in the snapshot; the scroll message carries their positions.
    const scrollIds = new WeakMap();              // element -> id
    let scrollSeq = 0, scrollables = [];          // [[id, element], ...] of the last snapshot
    let scrollTimer = null, lastScrollAt = 0, lastScrollJson = '';

    function scheduleMirror(now) {
        if (!wsReady) return;
        if (now) lastDomJson = lastStateJson = lastScrollJson = lastSettingsJson = '';
        if (mirrorTimer) return;
        const wait = Math.max(0, MIRROR_MIN_MS - (Date.now() - lastMirrorAt));
        mirrorTimer = setTimeout(function () {
            mirrorTimer = null;
            lastMirrorAt = Date.now();
            try { sendMirror(); } catch (e) { console.error('[platno-screen] mirror failed', e); }
        }, wait);
    }

    function sendMirror() {
        if (!wsReady || !document.body) return;
        sendCssIfChanged();
        const root = document.querySelector(MIRROR_SELECTOR) || document.body;
        const msg = {
            type: 'dom',
            url:  location.href,
            w:    window.innerWidth,
            h:    window.innerHeight,
            root: attrsOf(document.documentElement),
            body: attrsOf(document.body),
            html: root === document.body ? snapshot(root) : snapshot(root, true)
        };
        const json = JSON.stringify(msg);
        if (json !== lastDomJson) { lastDomJson = json; lastScrollJson = ''; ws.send(json); }
        sendScroll();
        sendState();
        sendSettings();
    }

    function scheduleScroll() {
        if (!wsReady || scrollTimer) return;
        const wait = Math.max(0, SCROLL_MIN_MS - (Date.now() - lastScrollAt));
        scrollTimer = setTimeout(function () {
            scrollTimer = null;
            lastScrollAt = Date.now();
            // The page moves things on scroll (the yellow line): that DOM change is already queued.
            // Sending the scroll now would move the text without the line; sendMirror sends both.
            if (mirrorTimer) return;
            sendScroll();
        }, wait);
    }

    function sendScroll() {
        const se = document.scrollingElement || document.documentElement;
        const els = {};
        for (const [id, el] of scrollables) {
            if (el.isConnected && (el.scrollTop || el.scrollLeft)) els[id] = [el.scrollTop, el.scrollLeft];
        }
        const msg = { type: 'scroll', y: se.scrollTop, x: se.scrollLeft, els: els };
        const json = JSON.stringify(msg);
        if (json !== lastScrollJson) { lastScrollJson = json; lanSend(msg); }
    }

    function onScroll(e) {
        const t = e.target;
        if (t === document || t === document.documentElement || t === document.body || scrollIds.has(t)) {
            scheduleScroll();
        } else {
            scheduleMirror();                     // became scrollable after the last snapshot
        }
    }

    function attrsOf(el) {
        return { class: el.getAttribute('class') || '', style: el.getAttribute('style') || '' };
    }

    function sendState() {
        if (typeof state === 'undefined') return;
        let s;
        try {
            const cur = state.currentSong;
            s = {
                type:       'state',
                song:       cur ? (cur.number || cur.id || null) : null,
                title:      cur ? (cur.title || cur.name || null) : null,
                songType:   state.songType || null,
                isBrevir:   !!(cur && cur.isBrevir),
                slide:      typeof state.slideIndex === 'number' ? state.slideIndex : null,
                slides:     Array.isArray(state.slides) ? state.slides.length : null,
                searchOpen: !!state.searchOpen
            };
        } catch (e) { return; }
        const json = JSON.stringify(s);
        if (json !== lastStateJson) { lastStateJson = json; lanSend(s); }
    }

    // Settings change through the page's form, which always changes the DOM, so the mirror's
    // DOM watch is enough to notice them (from the phone or from the screen's own menu).
    function sendSettings() {
        if (!pageReady()) return;
        let m;
        try { m = settingsMessage(); } catch (e) { return; }
        if (!m) return;
        const json = JSON.stringify(m);
        if (json !== lastSettingsJson && lanSend(m)) lastSettingsJson = json;
    }

    function isHidden(el) {
        if (typeof el.checkVisibility === 'function') return !el.checkVisibility();
        return getComputedStyle(el).display === 'none';
    }

    // Serialized copy of what is visible: no scripts, no hidden parts, absolute URLs,
    // images/canvases inlined as data URLs.
    function snapshot(root, outer) {
        scrollables = [];
        const clone = root.cloneNode(true);
        walk(root, clone);
        return outer ? clone.outerHTML : clone.innerHTML;
    }

    function walk(src, dst) {
        const sKids = src.children, dKids = Array.from(dst.children);
        for (let i = 0; i < dKids.length; i++) {
            const s = sKids[i], d = dKids[i];
            const tag = s.tagName;
            if (tag === 'SCRIPT' || tag === 'NOSCRIPT' || tag === 'IFRAME' || tag === 'TEMPLATE'
                || tag === 'LINK' || tag === 'STYLE' || tag === 'META' || isHidden(s)) {
                d.remove();
                continue;
            }
            if (tag === 'IMG') {
                d.setAttribute('src', inlineImage(s));
                d.removeAttribute('srcset');
                d.removeAttribute('loading');
            } else if (tag === 'CANVAS') {
                const img = document.createElement('img');
                try { img.src = s.toDataURL('image/png'); } catch (e) { /* tainted */ }
                img.setAttribute('style', s.getAttribute('style') || '');
                img.setAttribute('class', s.getAttribute('class') || '');
                img.width = s.clientWidth; img.height = s.clientHeight;
                d.replaceWith(img);
                continue;
            } else if (tag === 'VIDEO' || tag === 'AUDIO') {
                d.removeAttribute('autoplay');
                if (s.poster) d.setAttribute('poster', s.poster);
            } else if (tag === 'A') {
                d.removeAttribute('href');
            } else if (tag === 'INPUT' || tag === 'TEXTAREA') {
                d.setAttribute('value', s.value);
                if (tag === 'TEXTAREA') d.textContent = s.value;
                d.removeAttribute('autofocus');
            }
            for (const a of Array.from(d.attributes)) {
                if (/^on/i.test(a.name)) d.removeAttribute(a.name);
            }
            if (s.scrollHeight > s.clientHeight + 1 || s.scrollWidth > s.clientWidth + 1) {
                let id = scrollIds.get(s);
                if (!id) { id = ++scrollSeq; scrollIds.set(s, id); }
                d.setAttribute('data-msid', String(id));
                scrollables.push([id, s]);
            }
            if (s.children.length) walk(s, d);
        }
    }

    // Images are served from platno.hozana.si behind the login; the phone's mirror page
    // can't rely on that cookie, so send them inline (downscaled, cached).
    function inlineImage(img) {
        const src = img.currentSrc || img.src;
        if (!src || src.startsWith('data:')) return src || '';
        const hit = imgCache.get(src);
        if (hit) return hit;
        if (hit === undefined && img.complete && img.naturalWidth) {
            try {
                const k = Math.min(1, IMG_MAX_PX / Math.max(img.naturalWidth, img.naturalHeight));
                const c = document.createElement('canvas');
                c.width = Math.round(img.naturalWidth * k);
                c.height = Math.round(img.naturalHeight * k);
                c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
                const url = c.toDataURL('image/jpeg', 0.8);
                if (imgCache.size >= IMG_CACHE_MAX) imgCache.delete(imgCache.keys().next().value);
                imgCache.set(src, url);
                return url;
            } catch (e) {
                imgCache.set(src, src);           // cross-origin: fall back to the plain URL
                return src;
            }
        }
        if (!img.complete) img.addEventListener('load', () => scheduleMirror(), { once: true });
        return src;
    }

    // ---------------- Stylesheets for the mirror ----------------
    function cssSignature() {
        let sig = '';
        for (const el of document.querySelectorAll('link[rel~="stylesheet"], style')) {
            sig += (el.href || '') + ':' + (el.textContent ? el.textContent.length : 0) + ':' + (el.disabled ? 0 : 1) + '|';
        }
        return sig + (document.adoptedStyleSheets ? document.adoptedStyleSheets.length : 0);
    }

    function absolutizeUrls(text, base) {
        return text.replace(/url\(\s*(['"]?)([^'")]+)\1\s*\)/g, function (m, q, u) {
            if (/^(data:|https?:|blob:|#)/i.test(u)) return m;
            try { return 'url("' + new URL(u, base).href + '")'; } catch (e) { return m; }
        });
    }

    function rulesText(sheet, links, depth) {
        let rules;
        try { rules = sheet.cssRules; } catch (e) { if (sheet.href) links.push(sheet.href); return ''; }
        const base = sheet.href || location.href;
        let out = '';
        for (const r of rules) {
            if (r.type === CSSRule.IMPORT_RULE && r.styleSheet && depth < 4) {
                out += rulesText(r.styleSheet, links, depth + 1);
            } else {
                out += absolutizeUrls(r.cssText, base) + '\n';
            }
        }
        const media = sheet.media && sheet.media.mediaText;
        return media && media !== 'all' ? '@media ' + media + ' {\n' + out + '}\n' : out;
    }

    function sendCssIfChanged() {
        const sig = cssSignature();
        if (sig === cssSig) return;
        cssSig = sig;
        const links = [];
        let text = '';
        for (const sheet of Array.from(document.styleSheets)) {
            if (!sheet.disabled) text += rulesText(sheet, links, 0);
        }
        for (const sheet of (document.adoptedStyleSheets || [])) text += rulesText(sheet, links, 0);
        lanSend({ type: 'css', url: location.href, text: text, links: links });
    }

    function startMirror() {
        const mo = new MutationObserver(function () { scheduleMirror(); });
        mo.observe(document.documentElement, {
            subtree: true, childList: true, attributes: true, characterData: true
        });
        window.addEventListener('resize', function () { scheduleMirror(); });
        document.addEventListener('transitionend', function () { scheduleMirror(); }, true);
        document.addEventListener('scroll', onScroll, true);                     // capture: element scrolls too
        document.addEventListener('scrollend', function () { scheduleScroll(); }, true);
        scheduleMirror(true);
    }

    // ---------------- Scroll speed ----------------
    // platno.js scrolls the lyrics with smoothScrollTo(wrap, y), i.e. wrap.scrollTo({behavior:
    // 'smooth'}), whose speed is the browser's own and can't be set. It is a global function
    // declaration, so replacing window.smoothScrollTo changes every caller. This one animates
    // scrollTop itself over SCROLL_MS. Override per screen without editing the script:
    //   localStorage.setItem('platno_scroll_ms', '800')   (0 = jump, removeItem = default)
    // Keeps the original's contract: clamps y, records pendingScroll, returns the clamped top.
    function scrollMs() {
        let v = NaN;
        try { v = parseFloat(localStorage.getItem(SCROLL_MS_KEY)); } catch (e) { /* storage unavailable */ }
        return isFinite(v) && v >= 0 ? Math.min(Math.round(v), SCROLL_MS_MAX) : SCROLL_MS;
    }

    // From the phone's settings editor ("scrollMs" in a settings patch).
    function setScrollMs(value) {
        const n = Math.round(Number(value));
        if (!isFinite(n)) return false;
        try { localStorage.setItem(SCROLL_MS_KEY, String(Math.max(0, Math.min(SCROLL_MS_MAX, n)))); }
        catch (e) { return false; }
        return true;
    }

    const scrollAnims = new WeakMap();            // wrap -> running animation
    function ease(t) { return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2; }   // in-out cubic

    function timedScrollTo(wrap, y) {
        const maxY = Math.max(0, wrap.scrollHeight - wrap.clientHeight);
        const top  = Math.min(maxY, Math.max(0, Math.round(y)));
        const mark = function () {
            if (typeof pendingScroll !== 'undefined') pendingScroll = { y: top, t: Date.now() };
        };
        mark();
        const prev = scrollAnims.get(wrap);
        if (prev) prev.cancelled = true;
        const ms = scrollMs(), from = wrap.scrollTop;
        if (ms === 0 || Math.abs(top - from) < 1) {
            scrollAnims.delete(wrap);
            wrap.scrollTo({ top: top, behavior: 'instant' });
            return top;
        }
        const anim = { cancelled: false, last: from };
        scrollAnims.set(wrap, anim);
        const start = performance.now();
        requestAnimationFrame(function step(now) {
            if (anim.cancelled) return;
            // Someone else moved it (new song resets scrollTop, mouse wheel, ...): stop here.
            if (Math.abs(wrap.scrollTop - anim.last) > 2 || !wrap.isConnected) { scrollAnims.delete(wrap); return; }
            const t = Math.min(1, (now - start) / ms);
            const pos = Math.round(from + (top - from) * ease(t));
            wrap.scrollTo({ top: pos, behavior: 'instant' });
            anim.last = wrap.scrollTop;           // may be clamped if the content shrank meanwhile
            mark();                               // effectiveScrollTop trusts the target only 450 ms
            if (t < 1) requestAnimationFrame(step); else scrollAnims.delete(wrap);
        });
        return top;
    }

    function installScrollSpeed() {
        if (window.smoothScrollTo === timedScrollTo) return true;
        if (typeof window.smoothScrollTo !== 'function') return false;
        window.smoothScrollTo = timedScrollTo;
        log('smoothScrollTo replaced, ms =', scrollMs());
        return true;
    }

    // ---------------- Start ----------------
    if (SCROLL_OVERRIDE && !installScrollSpeed()) {
        const t0 = Date.now();
        const scrollWatcher = setInterval(function () {
            if (installScrollSpeed() || Date.now() - t0 > START_TIMEOUT_MS) clearInterval(scrollWatcher);
        }, 50);
    }

    if (pendingClose) {
        // Any real input before the page's auto-opened search appears means the user is in charge.
        ['keydown', 'pointerdown', 'touchstart'].forEach(function (ev) {
            window.addEventListener(ev, function () { pendingClose = false; }, true);
        });
        const watcher = setInterval(function () {
            closeAutoSearch();
            if (!pendingClose) clearInterval(watcher);
        }, 50);
    }

    loop();

    if (LAN_ENABLED) {
        lanConnect();
        setInterval(drainLanQueue, 250);         // run commands that came in before the page was ready
        setInterval(lanWatchdog, LAN_PING_MS);
        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', startMirror, { once: true });
        } else {
            startMirror();
        }
    }
})();
