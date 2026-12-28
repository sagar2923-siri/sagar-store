// Phone Back button for the store and the admin.
// Every page and every open box gets its own step in the browser history, so Back closes the box
// or returns to the page before it. It leaves the site only from the first page.
//   view()          -> the page shown now, as a small plain object
//   apply(v)        -> show that page again
//   layers          -> [{ id, close, open? }] boxes that Back closes (open: own test for "is it showing")
function sgNav(cfg) {
  const key = function(v) { return JSON.stringify(v); };
  const st = function() { return (history.state && history.state.sgv) ? history.state : null; };
  const isOpen = function(l) { return l.open ? l.open() : !document.getElementById(l.id).classList.contains("hidden"); };
  let stack = [];      // boxes open now, oldest first
  let cur = null;      // page shown now
  let queued = false, applying = false, started = false;
  let depth = 0;       // how deep the last step we saw was

  function readStack() {
    const now = cfg.layers.filter(function(l) { return document.getElementById(l.id) && isOpen(l); });
    stack = stack.filter(function(l) { return now.indexOf(l) !== -1; });
    now.forEach(function(l) { if (stack.indexOf(l) === -1) stack.push(l); });
  }
  // Compare what is on the screen with the history step we are on, and add steps when something new opened.
  function sync() {
    queued = false;
    if (!started || applying) return;
    const v = cfg.view();
    readStack();
    const s = st() || { sgv: cur, n: 0, d: 0 };
    let n = s.n || 0, d = s.d || 0;
    if (key(v) !== key(cur)) {
      cur = v;
      // a step left over from a box that was closed by its own button is used again
      if (n > 0) history.replaceState({ sgv: v, n: 0, d: d }, "");
      else history.pushState({ sgv: v, n: 0, d: ++d }, "");
      n = 0;
    }
    while (n < stack.length) history.pushState({ sgv: cur, n: ++n, d: ++d }, "");
    depth = d;
  }
  function changed() { if (!queued) { queued = true; Promise.resolve().then(sync); } }

  window.addEventListener("popstate", function(e) {
    const s = e.state && e.state.sgv ? e.state : null;
    if (!started || !s) return;
    if (cfg.active && !cfg.active()) { history.back(); return; }
    readStack();
    const before = stack.length, wentBack = (s.d || 0) < depth;
    depth = s.d || 0;
    applying = true;
    try {
      while (stack.length > (s.n || 0)) { const l = stack.pop(); l.close(); }
      if (key(s.sgv) !== key(cur)) { cur = s.sgv; cfg.apply(s.sgv); cur = cfg.view(); }
      // Nothing closed: a step left over from a box closed by its own button. Go one more.
      // (Razorpay's own Back lands on the step we are already on: wentBack is false, so our payment screen stays.)
      else if (stack.length === before && wentBack) history.back();
    } finally { applying = false; }
  });

  return {
    changed: changed,
    now: function() { if (started) sync(); }, // same, at once (before the address bar is changed)
    // Call when the first page is on the screen.
    start: function() {
      cur = cfg.view(); stack = [];
      const s = st();
      depth = s ? s.d || 0 : 0;
      history.replaceState({ sgv: cur, n: 0, d: depth }, "");
      if (started) return;
      started = true;
      const mo = new MutationObserver(changed);
      cfg.layers.forEach(function(l) { const el = document.getElementById(l.id); if (el && !l.open) mo.observe(el, { attributes: true, attributeFilter: ["class"] }); });
      (cfg.watch || []).forEach(function(id) { mo.observe(document.getElementById(id), { attributes: true, attributeFilter: ["class"] }); });
      sync();
    },
    saved: function() { const s = st(); return s ? s.sgv : null; },
    // on-screen "‹ Back": the page before this one, or the given page when there is none
    back: function(fallback) { const s = st(); if (s && s.d > 0) history.back(); else fallback(); }
  };
}
