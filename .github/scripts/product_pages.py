#!/usr/bin/env python3
"""Make one page per product (https://sagargarments.in/p/<ID>) and sitemap.xml.

WhatsApp and Google need the product's own name, price and photo in the file
itself; a "?p=ID" link is the same store file for every product, so WhatsApp
shows the general shop preview and Google drops the products as copies of the
home page. Each page made here is used in two ways:
  /p/<ID>?c=<colour> or ?s=1  shared link: goes straight to the product in the store
  /p/<ID>                     the page Google lists: photo, price, sizes, details, Order button

Run by .github/workflows/product-pages.yml. Reads only public product data.
"""
import html, io, json, os, re, sys, urllib.request

SITE = "https://sagargarments.in"
REST = "https://gfvyasgyceysfprvxysj.supabase.co/rest/v1/"
API = REST + "sg_products?select=*&order=id"
SETTINGS_API = REST + "sg_settings?select=design_json&limit=1"
KEY = "sb_publishable_lIsXaKvZIyGmqApK1M7qgA_7hcX7vZU"  # public read key (same as the store)
OUT = sys.argv[1] if len(sys.argv) > 1 else "p"
SITEMAP = sys.argv[2] if len(sys.argv) > 2 else "sitemap.xml"
ID_RE = r"[A-Za-z0-9_-]{1,64}"
FIXED_PAGES = ["shipping.html", "refund.html", "terms.html", "privacy.html", "contact.html"]
UA = "sagar-store-pages/1.0"


def get(url, headers=None):
    req = urllib.request.Request(url, headers=dict({"User-Agent": UA}, **(headers or {})))
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read()


def variants_of(p):
    v = p.get("variants_json")
    if isinstance(v, str):
        try:
            v = json.loads(v or "[]")
        except ValueError:
            v = []
    return v if isinstance(v, list) else []


def first_photo(p, vs):
    # Prefer a colour that is in stock, like the store does when the product opens.
    for row in sorted(vs, key=lambda r: 0 if num(r.get("stock")) > 0 else 1):
        if row.get("img"):
            return row["img"]
        if isinstance(row.get("imgs"), list) and row["imgs"]:
            return row["imgs"][0]
    return p.get("img") or ""


def num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return 0.0


def money(x):
    n = num(x)
    return ("%d" % n) if n == int(n) else ("%.2f" % n)


def make_jpeg(url, dest):
    """WhatsApp shows JPEG previews most reliably: save a small 600px JPEG copy."""
    from PIL import Image
    data = get(url)
    im = Image.open(io.BytesIO(data))
    im = im.convert("RGB")
    im.thumbnail((600, 800))
    im.save(dest, "JPEG", quality=80, optimize=True, progressive=True)


def return_policy(pid, design):
    """The same rule as returnPolicyLd() in index.html: keep the two in step."""
    cfg = design.get("returns") if isinstance(design.get("returns"), dict) else {}
    offer = pid in [str(x) for x in (design.get("clearance") or []) + (design.get("exchange_only") or [])]
    out = {"@type": "MerchantReturnPolicy", "applicableCountry": "IN", "merchantReturnLink": SITE + "/refund.html"}
    if not cfg.get("ret_on") or offer:
        out["returnPolicyCategory"] = "https://schema.org/MerchantReturnNotPermitted"
    else:
        out.update({"returnPolicyCategory": "https://schema.org/MerchantReturnFiniteReturnWindow",
                    "merchantReturnDays": min(30, max(1, int(num(cfg.get("ret_days"))) or 7)),
                    "returnMethod": "https://schema.org/ReturnByMail",
                    "returnFees": "https://schema.org/ReturnFeesCustomerResponsibility"})
    return out


def uniq(values):
    out = []
    for v in values:
        v = str(v or "").strip()
        if v and v not in out:
            out.append(v)
    return out


def clean_name(p):
    return re.sub(r"\s+", " ", str(p.get("name") or "Product")).strip()


def page(p, vs, img_url, design, others):
    pid = p["id"]
    name = clean_name(p)
    price = money(p.get("price"))
    mrps = [num(r.get("mrp")) for r in vs if num(r.get("mrp")) > num(p.get("price"))]
    mrp = money(max(mrps)) if mrps else ""
    colours = uniq(r.get("color") for r in vs)
    bits = ["₹" + price + (" (MRP ₹" + mrp + ")" if mrp else "")]
    # Offer on one colour only (the admin keeps the normal price in "reg").
    offers = {}
    for r in vs:
        c = str(r.get("color") or "").strip()
        if c and num(r.get("reg")) > num(r.get("price")) > 0 and num(r.get("stock")) > 0:
            offers[c] = money(r.get("price"))
    offer_bits = ["🔥 " + c + " offer ₹" + pr for c, pr in offers.items()]
    bits += offer_bits
    if len(colours) > 1:
        bits.append(str(len(colours)) + " colours")
    bits.append("Cash on Delivery • Delivery across India")
    desc = " • ".join(bits)
    title = name + " – ₹" + price
    page_url = SITE + "/p/" + pid
    lines = [ln.strip() for ln in str(p.get("description") or "").splitlines() if ln.strip()]
    in_stock = num(p.get("stock")) > 0
    avail = "in stock" if in_stock else "out of stock"
    sizes = uniq(r.get("size") for r in vs if num(r.get("stock")) > 0) or uniq(str(p.get("sizes") or "").split(","))
    brand = str(p.get("brand") or "").strip()
    # For Google the product's own words come first; the WhatsApp preview keeps the short price line.
    meta = (name + " at ₹" + price + ". Cash on Delivery, delivery across India. " + ". ".join(lines))[:160].strip()
    ld = json.dumps({
        "@context": "https://schema.org", "@type": "Product", "name": name, "sku": pid, "image": [img_url],
        "brand": {"@type": "Brand", "name": brand or "Sagar Garments"}, "category": p.get("category") or "Menswear",
        "description": (" ".join(lines) or name)[:300], "url": page_url,
        "offers": {
            "@type": "Offer", "priceCurrency": "INR", "price": price, "url": page_url,
            "availability": "https://schema.org/" + ("InStock" if in_stock else "OutOfStock"),
            "itemCondition": "https://schema.org/NewCondition",
            "seller": {"@type": "ClothingStore", "@id": SITE + "/#store", "name": "Sagar Garments"},
            "shippingDetails": {  # same days as shipping.html and index.html
                "@type": "OfferShippingDetails",
                "shippingRate": {"@type": "MonetaryAmount", "value": 0, "currency": "INR"},
                "shippingDestination": {"@type": "DefinedRegion", "addressCountry": "IN"},
                "deliveryTime": {
                    "@type": "ShippingDeliveryTime",
                    "handlingTime": {"@type": "QuantitativeValue", "minValue": 2, "maxValue": 5, "unitCode": "DAY"},
                    "transitTime": {"@type": "QuantitativeValue", "minValue": 3, "maxValue": 10, "unitCode": "DAY"}}},
            "hasMerchantReturnPolicy": return_policy(pid, design)},
    }, ensure_ascii=False).replace("<", "\\u003c")
    e = html.escape
    facts = [("Brand", brand), ("Type", str(p.get("category") or "")), ("Colours", ", ".join(colours)),
             ("Sizes", ", ".join(sizes) if in_stock else "")]
    facts_html = "".join(f"<p><b>{k}:</b> {e(v)}</p>" for k, v in facts if v)
    desc_html = "".join(f"<p>{e(ln)}</p>" for ln in lines)
    others_html = "".join(f'<li><a href="/p/{e(i)}">{e(n)}</a></li>' for i, n in others)
    return f"""<!DOCTYPE html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<script>
// A shared link (?c=colour or ?s=1) opens the product in the store at once.
(function () {{
  var q = new URLSearchParams(location.search), c = q.get("c");
  if (c || q.has("s")) location.replace("/?p={pid}" + (c ? "&c=" + encodeURIComponent(c) : ""));
}})();
</script>
<title>{e(title)} | Sagar Garments</title>
<meta name="description" content="{e(meta)}">
<meta name="robots" content="index,follow,max-image-preview:large">
<link rel="canonical" href="{e(page_url)}">
<meta property="og:type" content="product">
<meta property="og:site_name" content="Sagar Garments &amp; Footwear">
<meta property="og:url" content="{e(page_url)}">
<meta property="og:title" content="{e(title)}">
<meta property="og:description" content="{e(desc)}">
<meta property="og:image" content="{e(img_url)}">
<meta property="og:image:secure_url" content="{e(img_url)}">
<meta property="og:image:type" content="image/jpeg">
<meta property="og:image:alt" content="{e(name)}">
<meta property="product:price:amount" content="{e(price)}">
<meta property="product:price:currency" content="INR">
<meta property="product:availability" content="{avail}">
<meta property="product:condition" content="new">
<meta property="product:brand" content="{e(brand or 'Sagar Garments')}">
<meta property="product:retailer_item_id" content="{e(pid)}">
<meta name="twitter:card" content="summary_large_image">
<link rel="icon" href="/icons/store-apple-180.png">
<script src="/ga.js"></script>
<script type="application/ld+json">{ld}</script>
<style>
body{{margin:0;background:#f7f4ef;color:#171717;font:15px/1.5 system-ui,sans-serif}}
main{{max-width:480px;margin:auto;padding:16px}}
header{{text-align:center;padding:12px;font-weight:800;background:#fff}}
a{{color:inherit}} header a{{text-decoration:none}}
img{{display:block;width:100%;border-radius:12px;background:#fff}}
h1{{font-size:20px;line-height:1.3;margin:16px 0 4px}} h2{{font-size:16px;margin:24px 0 4px}}
.price{{font-size:24px;font-weight:800;margin:0}} .price s{{font-size:15px;font-weight:400;color:#666}}
.buy{{display:block;text-align:center;background:#171717;color:#fff;text-decoration:none;font-weight:800;padding:14px;border-radius:999px;margin:16px 0}}
p{{margin:4px 0}} li{{margin:8px 0}} footer{{font-size:13px;color:#555;margin-top:24px}}
</style>
</head>
<body>
<header><a href="/">SAGAR GARMENTS</a></header>
<main>
<a href="/?p={e(pid)}"><img src="{e(img_url)}" alt="{e(name)}"></a>
<h1>{e(name)}</h1>
<p class="price">₹{e(price)}{f" <s>₹{e(mrp)}</s>" if mrp else ""}</p>
{"".join(f"<p>{e(b)}</p>" for b in offer_bits)}
<p>{"In stock" if in_stock else "Out of stock"} • Cash on Delivery • Delivery across India</p>
<a class="buy" href="/?p={e(pid)}">{"Choose size and order" if in_stock else "See in the store"}</a>
{facts_html}
{"<h2>Details</h2>" + desc_html if desc_html else ""}
{"<h2>More from the shop</h2><ul>" + others_html + "</ul>" if others_html else ""}
<footer><a href="/shipping.html">Shipping</a> • <a href="/refund.html">Return and exchange</a> • <a href="/contact.html">Contact</a></footer>
</main>
</body></html>
"""


def sitemap(ids):
    rows = [(SITE + "/", "daily", "1.0")]
    rows += [(SITE + "/" + f, "monthly", "0.3") for f in FIXED_PAGES]
    rows += [(SITE + "/p/" + i, "weekly", "0.8") for i in ids]
    body = "".join(f"  <url><loc>{u}</loc><changefreq>{c}</changefreq><priority>{n}</priority></url>\n" for u, c, n in rows)
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
            + body + "</urlset>\n")


def main():
    os.makedirs(OUT, exist_ok=True)
    try:
        auth = {"apikey": KEY, "Authorization": "Bearer " + KEY}
        products = json.loads(get(API, auth))
        rows = json.loads(get(SETTINGS_API, auth))
    except Exception as err:  # keep old pages if the database cannot be read
        print("Could not read products:", err)
        return 0
    if not isinstance(products, list) or not products:
        print("No products in the answer, keeping old pages")
        return 0
    design = (rows[0].get("design_json") if isinstance(rows, list) and rows else None) or {}
    if isinstance(design, str):
        design = json.loads(design)
    names = [(str(p.get("id")), clean_name(p)) for p in products if re.fullmatch(ID_RE, str(p.get("id") or ""))]
    keep = set()
    for p in products:
        pid = str(p.get("id") or "")
        if not re.fullmatch(ID_RE, pid):
            continue
        vs = variants_of(p)
        photo = first_photo(p, vs)
        jpg = os.path.join(OUT, pid + ".jpg")
        img_url = SITE + "/p/" + pid + ".jpg"
        # Photo name changes whenever the shop changes the photo, so remember which one we copied.
        mark = os.path.join(OUT, "." + pid + ".src")
        old = open(mark).read() if os.path.exists(mark) else ""
        if photo and (old != photo or not os.path.exists(jpg)):
            try:
                make_jpeg(photo, jpg)
                open(mark, "w").write(photo)
            except Exception as err:
                print("Photo failed for", pid, err)
        if not os.path.exists(jpg):
            img_url = photo or SITE + "/icons/store-512.png"
        with open(os.path.join(OUT, pid + ".html"), "w", encoding="utf-8") as f:
            at = [i for i, _ in names].index(pid)
            f.write(page(p, vs, img_url, design, (names[at + 1:] + names[:at])[:4]))
        keep |= {pid + ".html", pid + ".jpg", "." + pid + ".src"}
    # Remove pages of deleted products (their links then open the shop home).
    for name in os.listdir(OUT):
        if name not in keep:
            os.remove(os.path.join(OUT, name))
    with open(SITEMAP, "w", encoding="utf-8") as f:
        f.write(sitemap([i for i, _ in names]))
    print("Product pages:", len([k for k in keep if k.endswith(".html")]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
