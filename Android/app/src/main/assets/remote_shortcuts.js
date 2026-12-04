// Keyboard shortcuts for the projector remote; injected by MainActivity into remote.php.
(function () {
    'use strict';

    // Če to ni stran daljinca, ne naredi ničesar
    if (!document.getElementById('btn-toggle') || !document.getElementById('song-search')) return;

    function $(id) { return document.getElementById(id); }
    function clickById(id) { $(id).click(); }

    function moveSearchActive(dir) {
        var items = Array.prototype.slice.call($('search-results').children);
        if (!items.length) return;
        var cur = items.findIndex(function (el) { return el.classList.contains('kb-active'); });
        items.forEach(function (el) { el.classList.remove('kb-active'); el.style.background = ''; });
        var next = cur < 0 ? (dir > 0 ? 0 : items.length - 1)
                           : (cur + dir + items.length) % items.length;
        items[next].classList.add('kb-active');
        items[next].style.background = '#4338ca';   // indigo-700; inline, ker Tailwind razreda morda ni
        items[next].scrollIntoView({ block: 'nearest' });
    }

    function resetSearch() {
        $('song-search').value = '';
        $('song-search').dispatchEvent(new Event('input'));   // stran sama skrije rezultate in gumbe
    }

    // Odstrani fokus z gumba/elementa (ne z iskalnega polja), da presledek ne sproži njegovega klika.
    function releaseFocus() {
        var a = document.activeElement;
        if (a && a !== document.body && a !== document.documentElement && a.id !== 'song-search' && a.blur) a.blur();
    }

    // Presledek, ki smo ga obdelali ob pritisku: pogoltni tudi spust (gumbi se kliknejo ob keyup).
    var spaceHandled = false;
    document.addEventListener('keyup', function (e) {
        if (e.key === ' ' && spaceHandled) {
            spaceHandled = false;
            e.preventDefault();
            e.stopPropagation();
        }
    }, true);

    document.addEventListener('keydown', function (e) {
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        // Med vlečenjem v sporedu ne posegaj (remote.js doda ring-2 na vlečeni element)
        if (document.querySelector('#setlist-items .ring-2')) return;

        var t         = e.target;
        var onButton  = !!t.closest('button');
        var modalOpen = !$('preview-modal').classList.contains('hidden');
        var navKey    = e.key === 'ArrowDown' || e.key === 'ArrowUp' || e.key === 'Enter' || e.key === 'Escape';
        // Android: med pisanjem je beseda v "composing" stanju (isComposing); navigacijske
        // tipke vseeno obdelaj, sicer jih prevzame WebView-jeva prostorska navigacija.
        if (e.isComposing && !navKey) return;

        var resultsOpen = !$('search-results').classList.contains('hidden');
        var inSearch  = t.id === 'song-search'
                     // fokus je ušel iz polja (npr. na body ali na rezultat), rezultati pa so odprti
                     || (resultsOpen && navKey && !onButton
                         && (t === document.body || t === document.documentElement || !!t.closest('#search-results')));
        if (inSearch && t.id !== 'song-search') $('song-search').focus();

        if (modalOpen) {
            if (e.key === 'Escape') { e.preventDefault(); clickById('btn-preview-close'); }
            else if (e.key === 'Enter' && !onButton) { e.preventDefault(); clickById('btn-preview-show'); }
            return;
        }

        if (inSearch) {
            var results = $('search-results');
            var active  = results.querySelector('.kb-active') || results.firstElementChild;
            var actionsVisible = $('song-actions').style.display === 'flex';

            if (e.key === 'ArrowDown')    { e.preventDefault(); moveSearchActive(1); }
            else if (e.key === 'ArrowUp') { e.preventDefault(); moveSearchActive(-1); }
            else if (e.key === 'Enter') {
                e.preventDefault();
                // Enter na rezultatu: izberi pesem in jo takoj prikaži; Shift+Enter: dodaj v spored
                if (!results.classList.contains('hidden') && active) {
                    active.click();                          // izbere pesem (ali pošlje brevir)
                    actionsVisible = $('song-actions').style.display === 'flex';
                }
                if (actionsVisible) clickById(e.shiftKey ? 'btn-add-setlist' : 'btn-show-song');
                $('song-search').blur();                     // puščice spet upravljajo projekcijo
            }
            else if (e.key === 'Escape')  { e.preventDefault(); resetSearch(); $('song-search').blur(); }
            return;
        }

        if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.isContentEditable) return;

        switch (e.key) {
            case 'ArrowUp':   case 'PageUp':   e.preventDefault(); clickById('btn-page-up');   return;
            case 'ArrowDown': case 'PageDown': e.preventDefault(); clickById('btn-page-down'); return;
            case 'ArrowLeft':  e.preventDefault(); if (!e.repeat) clickById('btn-setlist-prev'); return;
            case 'ArrowRight': e.preventDefault(); if (!e.repeat) clickById('btn-setlist-next'); return;
            case ' ':
                // Presledek je vedno "prikaži/skrij besedilo". Najprej sprosti fokus, sicer bi
                // brskalnik (ob spustu tipke) kliknil element, ki ima fokus (npr. pesem v sporedu).
                e.preventDefault();
                spaceHandled = true;
                releaseFocus();
                if (!e.repeat) clickById('btn-toggle');
                return;
        }

        // Tipkanje kjerkoli: znak gre v iskalno polje
        if (e.key.length === 1) {                           // samo tiskani znaki (ne Shift, F5, Tab …)
            e.preventDefault();
            var input = $('song-search');
            input.focus();
            // Če je bila pesem že izbrana (v polju je njen naslov), začni novo iskanje
            var picked = $('song-actions').style.display === 'flex';
            input.value = (picked ? '' : input.value) + e.key;
            input.dispatchEvent(new Event('input'));        // sproži obstoječe iskanje (debounce 300 ms)
        }
    }, true);   // capture: pride pred morebitnimi handlerji strani
})();