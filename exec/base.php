<?php
/*
 * Look and feel. DirectAdmin's Evolution skin shows a plugin page in an iframe on the panel's own origin (no sandbox),
 * so the page can borrow the panel's stylesheets instead of loading a framework from a CDN: the script below copies
 * the panel's <link rel=stylesheet> and <style> elements into this page and mirrors the attributes on <html> that the
 * skin's CSS keys on (the theme colours as CSS variables in its style attribute, data-mode for light/dark, data-root).
 * The markup then uses the skin's own classes (see EVO_UI in functions.php), so tables, buttons and notices look and
 * behave like the panel's own pages, follow the reseller's colours and switch with dark mode. Opened outside the
 * panel, the page falls back to a plain readable style.
 */
?>
<style>
/* plugin.html centres an inline-block container; take the full width instead, like a panel page. */
#plugin-host { display: block !important; }
#iframe-container { display: block !important; width: 100%; }
/* The skin clips overflow on <body> (its own app scrolls an inner container); in this frame the page itself must scroll. */
html { overflow-y: auto !important; }
body#plugin-host, body { overflow: visible !important; }
/* Hidden until the panel's stylesheets are in, so the page does not flash unstyled. */
html.evo-loading body { visibility: hidden; }

/* What the skin has no class for. Colours come from the skin's variables, so they follow the theme and dark mode. */
.evo-page { padding: 1.6rem 1.6rem 3.2rem; }
@media (min-width: 640px) { .evo-page { padding: 1.6rem 3.2rem 3.2rem; } }
.evo-page code {
    font-size: 1.1rem; padding: .1rem .4rem; border-radius: 2px; word-break: break-all;
    background: var(--surface-high); border: 1px solid var(--border);
}
.evo-page a:not(.tw-button) { color: rgb(var(--ui-primary-700)); text-decoration: none; }
.evo-page a:not(.tw-button):hover { text-decoration: underline; }
:root[data-mode=dark] .evo-page a:not(.tw-button) { color: rgb(var(--ui-primary-400)); }
/* The skin sets appearance: none on every checkbox and radio button and draws the tick with its own component, so a
   plain one would stay an empty box when checked: use the browser's own, in the theme colour. */
.evo-page input[type=checkbox], .evo-page input[type=radio] {
    -webkit-appearance: auto !important; -moz-appearance: auto !important; appearance: auto !important;
    width: 1.6rem; height: 1.6rem; padding: 0; line-height: normal; margin: .2rem 0 0; flex-shrink: 0; cursor: pointer;
    accent-color: rgb(var(--ui-primary-600));
}
.evo-page input[type=checkbox]:disabled, .evo-page input[type=radio]:disabled { cursor: not-allowed; }
.evo-label { display: block; margin-bottom: .4rem; }
.evo-page :is(input[type=text], input[type=password], input[type=search], input[type=date], select) { max-width: 100%; }
.evo-grow { flex: 1 1 16rem; min-width: 0; }
.evo-input-group { display: flex; }
.evo-input-group > input { flex: 1 1 auto; min-width: 0; border-top-right-radius: 0; border-bottom-right-radius: 0; }
.evo-input-group > button { border-top-left-radius: 0; border-bottom-left-radius: 0; min-height: 3.5rem; outline-offset: -1px; }
.evo-log { margin: 0; max-height: 60rem; overflow-y: auto; white-space: pre-wrap; word-break: break-all; font-size: 1.1rem;
    line-height: 1.6; padding: 1.2rem 1.6rem; border: 1px solid var(--border); border-radius: 4px; background: var(--surface-normal); }
.evo-break { word-break: break-word; overflow-wrap: anywhere; }
/* Cards side by side (the registrars on the Credentials page), as many per row as fit, the buttons level at the bottom. */
.evo-cards { display: grid; gap: 1.6rem; grid-template-columns: repeat(auto-fit, minmax(28rem, 1fr)); }
.evo-cards > fieldset { display: flex; flex-direction: column; min-width: 0; }
.evo-cards > fieldset > form:not([hidden]) { display: flex; flex-direction: column; flex: 1 1 auto; }
.evo-cards .evo-card-actions { margin-top: auto; }
.evo-nowrap { white-space: nowrap; }
.evo-notice-warning { background-color: rgb(var(--ui-warning-100) / .5); color: rgb(var(--ui-warning-700));
    --tw-ring-color: rgb(var(--ui-warning-500)); }
:root[data-mode=dark] .evo-notice-warning { background-color: rgb(var(--ui-warning-900) / .25); color: rgb(var(--ui-warning-200)); }
.evo-badge-warning { background-color: rgb(var(--ui-warning-100)); color: rgb(var(--ui-warning-800)); }
:root[data-mode=dark] .evo-badge-warning { background-color: rgb(var(--ui-warning-900) / .25); color: rgb(var(--ui-warning-200)); }

/* Outside the panel: no skin stylesheets, keep it readable. */
html.evo-standalone body { font: 14px/1.5 system-ui, sans-serif; color: #222; margin: 0; }
html.evo-standalone table { border-collapse: collapse; }
html.evo-standalone th, html.evo-standalone td { padding: 4px 10px; border-bottom: 1px solid #ddd; text-align: left; }
html.evo-standalone nav a, html.evo-standalone .tw-button { margin-right: 12px; }
</style>
<script>
(function () {
    var doc = document, root = doc.documentElement, parentDoc = null;
    try {
        if (window.parent !== window && window.parent.document.documentElement.classList.contains('vue-app')) {
            parentDoc = window.parent.document;
        }
    } catch (e) { /* not the panel, or another origin */ }

    if (!parentDoc) {
        root.classList.add('evo-standalone');
        return;
    }
    root.classList.add('evo-loading');

    var proot = parentDoc.documentElement, pbody = parentDoc.body;
    function mirror(from, to, names) {
        names.forEach(function (n) {
            var v = from.getAttribute(n);
            if (v === null) { to.removeAttribute(n); } else { to.setAttribute(n, v); }
        });
    }
    function sync() {
        var loading = root.classList.contains('evo-loading');
        mirror(proot, root, ['style', 'data-mode', 'data-root', 'data-layout', 'dir']);
        root.className = proot.className;
        if (loading) { root.classList.add('evo-loading'); }
        if (doc.body) {
            mirror(pbody, doc.body, ['data-mode', 'data-root']);
            doc.body.classList.add('bg-white', 'dark:bg-zinc-800');
        }
    }
    sync();
    var mo = new MutationObserver(sync);
    mo.observe(proot, { attributes: true });
    mo.observe(pbody, { attributes: true });

    var pending = 0, shown = false;
    function show() { if (!shown) { shown = true; root.classList.remove('evo-loading'); } }
    parentDoc.querySelectorAll('link[rel~="stylesheet"], style').forEach(function (n) {
        var c = n.cloneNode(true);
        if (c.tagName === 'LINK') {
            c.href = n.href;   // absolute, in case the panel used a relative path
            pending++;
            c.addEventListener('load', function () { if (--pending === 0) { show(); } });
            c.addEventListener('error', function () { if (--pending === 0) { show(); } });
        }
        doc.head.appendChild(c);
    });
    if (pending === 0) { show(); }
    setTimeout(show, 2000);
})();

/* The scroll position: a page that comes back within a minute of being left (a form on it, which reloads it through
   its save page, or a page that refreshes itself) opens where it was. The page scrolls inside the panel's frame. */
(function () {
    var key = 'da_dnssec_sync_manager:scroll:' + location.pathname.replace(/\/(index\.html)?$/, ''), y = 0;
    try {
        var saved = JSON.parse(sessionStorage.getItem(key) || 'null');
        sessionStorage.removeItem(key);
        if (saved && Date.now() - saved.t < 60000) { y = saved.y; }
    } catch (e) { /* no storage */ }
    window.addEventListener('pagehide', function () {
        try { sessionStorage.setItem(key, JSON.stringify({ y: window.scrollY, t: Date.now() })); } catch (e) { /* no storage */ }
    });
    if (y > 0) {
        // Once the layout is final: the panel's stylesheets are in by the load event (they are added before it)
        window.addEventListener('load', function () {
            window.scrollTo(0, y);
            requestAnimationFrame(function () { if (window.scrollY < y - 1) { window.scrollTo(0, y); } });
        });
    }
})();

/* Sortable tables: <table data-evo-sort>, <th data-nosort>, <th data-sort-default>, per-cell value in data-sort.
   Uses the skin's own sort markers (th[data-sortable], data-sorted, data-sort-order). */
document.addEventListener('DOMContentLoaded', function () {
    function value(row, i) {
        var c = row.cells[i];
        return c ? (c.hasAttribute('data-sort') ? c.getAttribute('data-sort') : c.textContent.trim()) : '';
    }
    function sort(table, th, order) {
        var i = th.cellIndex, body = table.tBodies[0];
        if (!order) { order = th.getAttribute('data-sort-order') === 'DESC' ? 'ASC' : 'DESC'; }
        Array.prototype.forEach.call(table.tHead.rows[0].cells, function (h) {
            h.removeAttribute('data-sorted'); h.removeAttribute('data-sort-order'); h.removeAttribute('aria-sort');
        });
        th.setAttribute('data-sorted', '');
        th.setAttribute('data-sort-order', order);
        th.setAttribute('aria-sort', order === 'ASC' ? 'ascending' : 'descending');
        var rows = Array.prototype.slice.call(body.rows), dir = order === 'ASC' ? 1 : -1;
        rows.sort(function (a, b) {
            var x = value(a, i), y = value(b, i), nx = Number(x), ny = Number(y);
            var r = (x !== '' && y !== '' && !isNaN(nx) && !isNaN(ny)) ? nx - ny : x.localeCompare(y, undefined, { numeric: true });
            return r * dir;
        });
        rows.forEach(function (r) { body.appendChild(r); });
    }
    document.querySelectorAll('table[data-evo-sort]').forEach(function (table) {
        Array.prototype.forEach.call(table.tHead.rows[0].cells, function (th) {
            if (th.hasAttribute('data-nosort')) { return; }
            th.setAttribute('data-sortable', '');
            th.tabIndex = 0;
            th.addEventListener('click', function () { sort(table, th); });
            th.addEventListener('keydown', function (e) {
                if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); sort(table, th); }
            });
        });
        var d = table.querySelector('th[data-sort-default]');
        if (d) { sort(table, d, 'DESC'); }
    });
});
</script>
