// ==UserScript==
// @name         Platno - always-on remote poller
// @namespace    https://platno.hozana.si/
// @version      1.2.0
// @description  Own poll loop for remote commands on screen.php (1 s for 15 min, then 4 s, always active). The screen always starts empty: the last song is never restored after a reload.
// @match        https://platno.hozana.si/screen.php*
// @run-at       document-start
// @grant        none
// ==/UserScript==

// Runs in the page context (@grant none) so it can call the page's own functions
// (selectSong, nextStanza, ...) and read its top-level const/let (state, BREVIR_MAP, ...).
// @run-at document-start: needed to clear the saved last song before the page reads it.

(function () {
    'use strict';

    if (window.__platnoRemotePoller) return;   // never run two loops
    window.__platnoRemotePoller = true;

    // ---------------- Config ----------------
    const FAST_MS               = 1000;            // poll interval while "fast"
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

    const log = (...a) => { if (DEBUG) console.log('[platno-remote]', ...a); };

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
        const payload = String(cmd.payload == null ? '' : cmd.payload).trim();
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

    // ---------------- Polling ----------------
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
        pendingClose = false;                     // an explicit command always wins over the start tweak
        if (FAST_AFTER_COMMAND) fastUntil = Date.now() + FAST_WINDOW_MS;
        log('command', data);
        try { exec(data); } catch (err) { console.error('[platno-remote] command failed', data, err); }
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
        // Keep a steady cadence: subtract the time the request itself took.
        setTimeout(loop, Math.max(0, delay - (Date.now() - t0)));
    }

    // ---------------- Start ----------------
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
})();
