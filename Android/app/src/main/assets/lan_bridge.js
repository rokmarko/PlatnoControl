// LAN fast path for remote.php; injected by MainActivity.
// Watches the page's own "push_remote_command" API calls (remote.js: sendCommand -> apiPost,
// a POST to api.php with an x-www-form-urlencoded string body) and hands a copy of each command
// to the app (PlatnoLanOut.send), which forwards it over the LAN to the kiosk.
// The original request to the server is never changed or blocked: the screen script
// runs the LAN copy at once and ignores the server's echo of it.
(function () {
    'use strict';
    if (!window.PlatnoLanOut) return;

    var ACTION = 'push_remote_command';

    function fromPairs(get) {
        var c = get('command');
        return c ? { command: String(c), payload: get('payload') == null ? '' : String(get('payload')) } : null;
    }

    // Pull {command, payload} out of whatever the page sends: query string, form, or JSON.
    function extract(url, body) {
        var u;
        try { u = new URL(url, location.href); } catch (e) { return null; }
        var action = u.searchParams.get('action');
        var found = null;
        if ((typeof URLSearchParams !== 'undefined' && body instanceof URLSearchParams)
                || (typeof FormData !== 'undefined' && body instanceof FormData)) {
            if (!action) action = body.get('action');
            found = fromPairs(function (k) { return body.get(k); });
        } else if (typeof body === 'string' && body) {
            var t = body.trim();
            if (t.charAt(0) === '{') {
                try {
                    var j = JSON.parse(t);
                    if (!action) action = j.action;
                    var src = j.params || j.data || j;
                    found = fromPairs(function (k) { return src[k]; });
                } catch (e) { /* not JSON */ }
            } else {
                var p = new URLSearchParams(t);
                if (!action) action = p.get('action');
                found = fromPairs(function (k) { return p.get(k); });
            }
        }
        if (action !== ACTION && action !== 'send_remote_command') return null;
        return found || fromPairs(function (k) { return u.searchParams.get(k); });
    }

    var seq = 0;
    function forward(cmd) {
        if (!cmd) return;
        cmd.type = 'command';
        cmd.id = 'a' + Date.now().toString(36) + '-' + (++seq);
        try { window.PlatnoLanOut.send(JSON.stringify(cmd)); } catch (e) { /* app bridge gone */ }
    }

    var origFetch = window.fetch;
    if (origFetch) {
        window.fetch = function (input, init) {
            try {
                var url = typeof input === 'string' ? input : (input && input.url) || String(input);
                if (url.indexOf('api.php') >= 0 || (init && init.body)) {
                    forward(extract(url, init && init.body));
                }
            } catch (e) { /* never break the page's request */ }
            return origFetch.apply(this, arguments);
        };
    }

    var origOpen = XMLHttpRequest.prototype.open;
    var origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (method, url) {
        this.__platnoUrl = url;
        return origOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function (body) {
        try { forward(extract(this.__platnoUrl, body)); } catch (e) { /* ignore */ }
        return origSend.apply(this, arguments);
    };
})();
