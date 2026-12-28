// Google Analytics (GA4) for the store pages. Not used in the admin.
// GA_ID is the "Measurement ID" of the web data stream (Google Analytics > Admin > Data streams).
// While it is empty nothing is loaded and nothing is sent.
// Never send a customer's name, phone or address here: Google does not allow it.
(function () {
  const GA_ID = "G-XYC3WE2SBN";
  const live = /^G-[A-Z0-9]+$/.test(GA_ID) && /(^|\.)sagargarments\.in$/.test(location.hostname);
  window.dataLayer = window.dataLayer || [];
  function gtag() { window.dataLayer.push(arguments); }

  // gaEvent("add_to_cart", [items], total, { extra }) : items are bag items or products
  window.gaEvent = function (name, items, value, extra) {
    if (!live) return;
    try {
      gtag("event", name, Object.assign({
        currency: "INR",
        value: Number(value) || 0,
        items: (items || []).map(function (i) {
          return { item_id: String(i.id), item_name: i.name, item_variant: i.variant || undefined, price: Number(i.price) || 0, quantity: Number(i.qty) || 1 };
        })
      }, extra || {}));
    } catch (e) { /* counting must never stop an order */ }
  };
  if (!live) return;

  gtag("js", new Date());
  gtag("config", GA_ID, { allow_google_signals: false, allow_ad_personalization_signals: false });
  const s = document.createElement("script");
  s.async = true;
  s.src = "https://www.googletagmanager.com/gtag/js?id=" + GA_ID;
  document.head.appendChild(s);
})();
