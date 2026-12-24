// Laptop / desktop part of the admin (1024px and wider): tables, details on the right, shortcut keys.
// On a phone deskOrders() and deskCatalog() give the list back unchanged and the keys do nothing.
const deskMedia = window.matchMedia("(min-width: 1024px)");
function isDesk() { return deskMedia.matches; }
deskMedia.addEventListener("change", function() { renderOrders(); renderCatalog(); });

// ----- list on the left, the picked one on the right -----
const deskSel = { orders: { id: "", at: 0 }, catalog: { id: "", at: 0 } };
// The picked one. When it left the list (e.g. accepted), the next one in its place is picked.
function deskPicked(kind, list) {
  const s = deskSel[kind];
  let i = list.findIndex(function(x) { return String(x.id) === s.id; });
  if (i === -1) i = Math.min(s.at, list.length - 1);
  s.at = Math.max(0, i); s.id = list.length ? String(list[i].id) : "";
  return list[i];
}
function deskTable(id, head, rows) {
  const box = document.getElementById(id);
  box.classList.toggle("hidden", !rows.length);
  box.innerHTML = rows.length ? `<table><thead><tr>${head}</tr></thead><tbody>${rows.join("")}</tbody></table>` : "";
}
// sel = coloured row, cur = the row the arrow keys are on (in Bulk many rows can be ticked)
function deskRow(id, sel, cur, cells) { return `<tr data-id="${escHtml(id)}" class="${sel ? "sel" : ""}${cur ? " cur" : ""}">${cells}</tr>`; }

function deskOrders(list) {
  if (!isDesk()) return list;
  const cur = deskPicked("orders", list);
  document.getElementById("ordSplit").classList.toggle("one", !list.length);
  deskTable("ordTable", `<th>Order</th><th>Customer</th><th class="wide">Items</th><th class="num">Amount</th><th>Status</th>`, list.map(function(o) {
    const its = orderItems(o);
    const first = its.length ? its[0].name + (its[0].variant ? " (" + its[0].variant + ")" : "") : (o.items || "");
    const pay = o.payment_method === "COD" ? "COD" : (o.payment_method === "ONLINE" ? "Online" : "UPI") + (o.payment_verified ? " • Paid" : " • Not paid");
    return deskRow(o.id, o === cur, o === cur, `<td class="nowrap"><b>${escHtml(o.id)}</b><small>${fmtDate(o.created_at)}</small></td>
      <td class="cut"><b>${escHtml(o.customer_name || "")}</b><small>${escHtml(o.city || "")}</small></td>
      <td class="wide cut"><div>${escHtml(first)}</div>${its.length > 1 ? `<small>+ ${its.length - 1} more</small>` : ""}</td>
      <td class="num"><b>₹${Number(o.total_amount || 0).toLocaleString("en-IN")}</b><small>${pay}</small></td><td class="nowrap">${statusBadge(o)}</td>`);
  }));
  return cur ? [cur] : [];
}

function deskCatalog(list) {
  if (!isDesk()) return list;
  const bulk = catalogMode === "bulk";
  const cur = deskPicked("catalog", list);
  document.getElementById("catSplit").classList.toggle("one", bulk || !list.length);
  deskTable("catTable", (bulk ? "<th></th>" : "") + `<th>Product</th><th class="wide">Category</th><th class="num">Price</th><th class="num wide">Sizes</th><th>Stock</th>`, list.map(function(p) {
    const on = bulk ? selectedProductIds.has(String(p.id)) : p === cur, vars = productVariants(p);
    return deskRow(p.id, on, p === cur, (bulk ? `<td><input type="checkbox" tabindex="-1" aria-label="Select ${escHtml(p.name)}"${on ? " checked" : ""} /></td>` : "") +
      `<td class="cut" style="width:50%"><div class="who"><img src="${escHtml(thumbUrl(p.img || ""))}" alt="" loading="lazy" /><span><b>${escHtml(p.name)}</b><small>${escHtml(p.brand || "")}</small></span></div></td>
      <td class="wide">${escHtml(p.category || "-")}</td>
      <td class="num"><b>₹${Number(p.price || 0).toLocaleString("en-IN")}</b>${Number(p.mrp) > Number(p.price) ? `<small><s>₹${Number(p.mrp).toLocaleString("en-IN")}</s></small>` : ""}</td>
      <td class="num wide">${vars.length || "-"}</td><td class="nowrap">${stockPill(p.stock)}${isClearanceId(p.id) ? " 🔥" : ""}</td>`);
  }));
  return bulk ? [] : cur ? [cur] : [];
}

function deskPick(kind, id) {
  if (kind === "catalog" && catalogMode === "bulk") { deskSel.catalog.id = String(id); toggleSelectProduct(id, !selectedProductIds.has(String(id))); renderCatalog(); return; }
  if (deskSel[kind].id !== String(id)) document.getElementById(kind === "orders" ? "ordersContainer" : "catalogList").scrollTop = 0;
  deskSel[kind].id = String(id);
  if (kind === "orders") renderOrders(); else renderCatalog();
}
function deskMove(step) {
  const kind = curTab, rows = Array.from(document.querySelectorAll(kind === "orders" ? "#ordTable tbody tr" : "#catTable tbody tr"));
  const i = rows.findIndex(function(r) { return r.classList.contains("cur"); });
  const next = rows[Math.max(0, Math.min(rows.length - 1, i + step))];
  if (!next) return;
  if (kind === "catalog" && catalogMode === "bulk") { deskSel.catalog.id = next.dataset.id; renderCatalog(); } else deskPick(kind, next.dataset.id);
  const now = document.querySelector((kind === "orders" ? "#ordTable" : "#catTable") + " tr.cur");
  if (now) now.scrollIntoView({ block: "nearest" });
}
// Left / right: the filter buttons above the list
function deskFilter(step) {
  const list = curTab === "orders" ? ORDER_PILLS.map(function(p) { return p.f; }) : Array.from(document.querySelectorAll(".sf-pill")).map(function(b) { return b.dataset.sf; });
  const i = list.indexOf(curTab === "orders" ? orderFilter : stockFilter) + step;
  if (i < 0 || i >= list.length) return;
  if (curTab === "orders") setOrderFilter(list[i]); else setStockFilter(list[i]);
}
document.addEventListener("click", function(e) {
  const row = e.target.closest && e.target.closest(".desk-table tbody tr");
  if (row) deskPick(row.closest("#ordTable") ? "orders" : "catalog", row.dataset.id);
});

// ----- left menu: pages that are inside "More" on the phone -----
const DESK_PAGES = ["customers", "returns", "indiapost", "reports", "profile"];
function deskNav(t) {
  DESK_PAGES.forEach(function(x) { document.getElementById("b" + x.charAt(0).toUpperCase() + x.slice(1)).classList.toggle("on", x === t); });
  document.getElementById("adminNav").classList.toggle("sub", DESK_PAGES.indexOf(t) !== -1);
  document.getElementById("bNew").classList.toggle("hidden", isStaff() && myRole.products !== "edit");
  // a menu button that keeps the focus would be pressed again by Enter
  const a = document.activeElement;
  if (isDesk() && a && a.closest("#adminNav")) a.blur();
}

// ----- shortcut keys -----
function openKeys() { document.getElementById("keysSheet").classList.remove("hidden"); }
// Enter presses the main button of an open box. Delete-type questions start on "Back".
function deskFocus(id) { if (isDesk()) document.getElementById(id).focus({ preventScroll: true }); }
function deskShown(el) { return !!el && el.offsetParent !== null; }
// Press a button of the page, so the same rules (staff access, order step) hold for the key and the button.
function deskPress(box, fns, none) {
  for (const fn of fns) {
    const b = Array.from(document.querySelectorAll(`#${box} [onclick*="${fn}("]`)).find(deskShown);
    if (b) return b.click();
  }
  if (none) toastMsg(none);
}
function deskSearch() {
  const map = { orders: "ordSearch", catalog: "catSearch", customers: "custSearch" };
  if (!map[curTab]) goTab("orders");
  if (curTab === "catalog" && catalogMode === "create") setCatalogMode("list");
  const box = document.getElementById(map[curTab]);
  if (deskShown(box)) { box.focus(); box.select(); }
}
const DESK_MENU = { h: "bHome", o: "bOrders", s: "bCatalog", c: "bCustomers", r: "bReturns", i: "bIndiapost", w: "bWhatsApp" };
const DESK_ORDER = {
  a: [["acceptOrder"], "This order has nothing to accept."],
  d: [["markDelivered"], "Only a shipped order can be marked delivered."],
  p: [["printIndiaPostA6"], "No label for this order."],
  b: [["printInvoice"], "No bill for this order."],
  m: [["sendWaOrder"], ""],
  enter: [["acceptOrder", "handedOver", "ipOpenShip", "openSelfShip", "markDelivered"], "Nothing left to do for this order."]
};
const DESK_PRODUCT = { e: [["openSingleEditModal"], ""], enter: [["openSingleEditModal"], ""], p: [["print25x50Barcodes"], ""] };

document.addEventListener("keydown", function(e) {
  if (!isDesk() || e.isComposing || document.getElementById("adminApp").classList.contains("hidden")) return;
  const el = document.activeElement, typing = deskShown(el) && (/^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName) || el.isContentEditable);
  // a key held down must not press buttons again and again
  if (e.repeat && e.key === "Enter" && !typing) { e.preventDefault(); return; }
  const open = navLayers.filter(function(l) { return !document.getElementById(l.id).classList.contains("hidden"); });

  if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "s") {
    const edit = open.length === 1 && open[0].id === "singleEditModal", add = !open.length && curTab === "catalog" && catalogMode === "create";
    if (!edit && !add) return;
    e.preventDefault();
    if (e.repeat) return;
    if (el && el !== document.body) el.blur(); // the box being typed in keeps its value first
    if (edit) saveSingleEditModal(); else document.getElementById("publishBtn").click();
    return;
  }
  if (e.ctrlKey || e.metaKey || e.altKey) return;

  if (e.key === "Escape") {
    if (open.length) {
      const z = function(l) { return Number(getComputedStyle(document.getElementById(l.id)).zIndex) || 0; };
      open.sort(function(a, b) { return z(b) - z(a); })[0].close();
      e.preventDefault();
    } else if (typing) {
      if (el.type === "search" && el.value) { el.value = ""; el.dispatchEvent(new Event("input", { bubbles: true })); }
      el.blur();
    }
    return;
  }
  if (open.length) return;
  if (typing) {
    if ((el.id === "ordSearch" || el.id === "catSearch") && (e.key === "ArrowDown" || e.key === "Enter")) { e.preventDefault(); el.blur(); }
    return;
  }
  // On a Kannada keyboard the letter is Kannada, so use the place of the key
  let k = e.key.toLowerCase();
  if (k.length === 1 && k.charCodeAt(0) > 127 && /^Key[A-Z]$/.test(e.code)) k = e.code.slice(3).toLowerCase();
  const isList = curTab === "orders" || (curTab === "catalog" && catalogMode !== "create");
  if (isList && (k === "arrowdown" || k === "arrowup")) { e.preventDefault(); deskMove(k === "arrowdown" ? 1 : -1); return; }
  if (e.repeat) return;
  if (isList && (k === "arrowright" || k === "arrowleft")) { e.preventDefault(); deskFilter(k === "arrowright" ? 1 : -1); return; }
  if (k === " " && curTab === "catalog" && catalogMode === "bulk" && deskSel.catalog.id && !(el && deskShown(el) && /^(BUTTON|A|SUMMARY)$/.test(el.tagName))) { e.preventDefault(); deskPick("catalog", deskSel.catalog.id); return; }
  if (k === "?") { e.preventDefault(); openKeys(); return; }
  if (k === "/") { e.preventDefault(); deskSearch(); return; }
  if (k === "n") { const b = document.getElementById("bNew"); if (deskShown(b)) { e.preventDefault(); b.click(); } return; }
  if (DESK_MENU[k]) { const b = document.getElementById(DESK_MENU[k]); if (deskShown(b)) { e.preventDefault(); b.click(); } return; }
  if (k === "enter" && el && /^(BUTTON|A|SUMMARY)$/.test(el.tagName) && deskShown(el)) return; // Enter on a focused button is that button
  const act = curTab === "orders" ? DESK_ORDER[k] : curTab === "catalog" && catalogMode === "list" ? DESK_PRODUCT[k] : null;
  if (act) { e.preventDefault(); deskPress(curTab === "orders" ? "ordersContainer" : "catalogList", act[0], act[1]); }
});
