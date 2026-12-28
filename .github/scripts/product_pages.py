#!/usr/bin/env python3
"""Make one page per product (https://sagargarments.in/p/<ID>), a page that lists them all
(https://sagargarments.in/p/), sitemap.xml and google-products.xml.

WhatsApp and Google need the product's own name, price and photo in the file
itself; a "?p=ID" link is the same store file for every product, so WhatsApp
shows the general shop preview and Google drops the products as copies of the
home page. Each page made here is used in two ways:
  /p/<ID>?c=<colour> or ?s=1  shared link: goes straight to the product in the store
  /p/<ID>                     the page Google lists: photo, price, sizes, details, Order button
  /p/<ID>?colour=&size=       the same page with that colour's photo and price (links in google-products.xml)

google-products.xml is the product file for Google Merchant Center (free listings in the Shopping tab
and in Search): one item for every colour and size. Google fetches it from the site once a day.

Run by .github/workflows/product-pages.yml. Reads only public product data.
"""
import html, io, json, os, re, sys, urllib.parse, urllib.request

SITE = "https://sagargarments.in"
REST = "https://gfvyasgyceysfprvxysj.supabase.co/rest/v1/"
API = REST + "sg_products?select=*&order=id"
SETTINGS_API = REST + "sg_settings?select=design_json&limit=1"
KEY = "sb_publishable_lIsXaKvZIyGmqApK1M7qgA_7hcX7vZU"  # public read key (same as the store)
OUT = sys.argv[1] if len(sys.argv) > 1 else "p"
SITEMAP = sys.argv[2] if len(sys.argv) > 2 else "sitemap.xml"
FEED = sys.argv[3] if len(sys.argv) > 3 else "google-products.xml"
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


def real_brand(p):
    """The maker's name, or "" when the brand box only repeats the category ("Winter Jacket")."""
    def key(x):
        return re.sub(r"[^a-z0-9]", "", str(x or "").lower()).rstrip("s")
    brand = str(p.get("brand") or "").strip()
    return "" if key(brand) in ("", "sagar", "sagargarment", key(p.get("category"))) else brand


def model_code(name):
    """The maker's model number in the name, such as OR229 or PM86."""
    m = re.search(r"\b[A-Z]{1,3}-?\d{2,4}\b", name)
    return m.group(0) if m else ""


def audience(p):
    """(gender, age group) for Google. The shop sells men's wear unless the product says otherwise."""
    text = (clean_name(p) + " " + str(p.get("category") or "")).lower()
    kids = re.search(r"\b(kids?|boys?|girls?|child(ren)?)\b", text)
    if re.search(r"\b(unisex)\b", text):
        gender = "unisex"
    else:
        gender = "female" if re.search(r"\b(wom[ae]n('?s)?|lad(y|ies)|girls?)\b", text) else "male"
    return gender, "kids" if kids else "adult"


def google_colour(c):
    """Google wants "Grey/Orange": main colour first, at most three."""
    parts = [re.sub(r"\s+", " ", x).strip() for x in re.split(r"[&,/+]|\band\b", c)]
    return "/".join([x for x in parts if x][:3])


def photos_of(row):
    return uniq([row.get("img")] + (row["imgs"] if isinstance(row.get("imgs"), list) else []))


def items_of(p, vs, photo):
    """One entry for every colour and size. Used for the page, its Google data and google-products.xml."""
    out, seen = [], set()
    for n, r in enumerate(vs, 1):
        colour, size = str(r.get("color") or "").strip(), str(r.get("size") or "").strip()
        price = num(r.get("price")) or num(p.get("price"))
        if price <= 0 or (colour, size) in seen:
            continue
        seen.add((colour, size))
        sku = str(r.get("sku") or "").strip()
        if not sku or len(sku) > 50 or sku in [x["sku"] for x in out]:
            sku = p["id"] + "-" + str(n)
        query = urllib.parse.urlencode([(k, v) for k, v in (("colour", colour), ("size", size)) if v], quote_via=urllib.parse.quote)
        out.append({"sku": sku, "colour": colour, "size": size, "price": price, "mrp": num(r.get("mrp")) or num(p.get("mrp")),
                    "stock": num(r.get("stock")) > 0, "photos": photos_of(r) or ([photo] if photo else []),
                    "url": SITE + "/p/" + p["id"] + ("?" + query if query else "")})
    return out


def google_data(p, items, name, text, photo, design):
    """The schema.org data of a product page: a ProductGroup with every colour and size, or one Product."""
    pid, brand = p["id"], real_brand(p)
    gender, age = audience(p)
    page_url = SITE + "/p/" + pid
    shipping = {  # same days as shipping.html and index.html
        "@type": "OfferShippingDetails", "@id": "#shipping",
        "shippingRate": {"@type": "MonetaryAmount", "value": 0, "currency": "INR"},
        "shippingDestination": {"@type": "DefinedRegion", "addressCountry": "IN"},
        "deliveryTime": {
            "@type": "ShippingDeliveryTime",
            "handlingTime": {"@type": "QuantitativeValue", "minValue": 2, "maxValue": 5, "unitCode": "DAY"},
            "transitTime": {"@type": "QuantitativeValue", "minValue": 3, "maxValue": 10, "unitCode": "DAY"}}}
    returns = dict(return_policy(pid, design), **{"@id": "#returns"})

    def offer(url, price, in_stock):
        return {"@type": "Offer", "priceCurrency": "INR", "price": money(price), "url": url,
                "availability": "https://schema.org/" + ("InStock" if in_stock else "OutOfStock"),
                "itemCondition": "https://schema.org/NewCondition",
                "seller": {"@type": "ClothingStore", "@id": SITE + "/#store", "name": "Sagar Garments"},
                "shippingDetails": {"@id": "#shipping"}, "hasMerchantReturnPolicy": {"@id": "#returns"}}

    common = {"name": name, "description": text, "category": p.get("category") or "Menswear",
              "audience": {"@type": "PeopleAudience", "suggestedGender": gender, "suggestedMinAge": 13 if age == "adult" else 5}}
    if brand:
        common["brand"] = {"@type": "Brand", "name": brand}
    if len(items) > 1:
        varies = [k for k, f in (("https://schema.org/color", "colour"), ("https://schema.org/size", "size"))
                  if len(uniq(i[f] for i in items)) > 1]
        main = dict({"@type": "ProductGroup", "@id": "#product", "productGroupID": pid, "url": page_url, "variesBy": varies}, **common)
        main["hasVariant"] = [
            dict({"@type": "Product", "sku": i["sku"], "name": variant_name(name, i), "image": i["photos"],
                  "offers": offer(i["url"], i["price"], i["stock"])},
                 **{k: v for k, v in (("color", i["colour"]), ("size", i["size"])) if v}) for i in items]
    else:
        main = dict({"@type": "Product", "sku": items[0]["sku"] if items else pid, "url": page_url, "image": [photo],
                     "offers": offer(page_url, p.get("price"), num(p.get("stock")) > 0)}, **common)
    return [dict({"@context": "https://schema.org"}, **x) for x in (main, shipping, returns)]


def variant_name(name, item):
    extra = ", ".join(x for x in (item["colour"], item["size"]) if x)
    return name + (" – " + extra if extra else "")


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
    sizes = uniq(r.get("size") for r in vs if num(r.get("stock")) > 0) or uniq(str(p.get("sizes") or "").split(","))
    brand = real_brand(p)
    # For Google the product's own words come first; the WhatsApp preview keeps the short price line.
    meta = (name + " at ₹" + price + ". Cash on Delivery, delivery across India. " + ". ".join(lines))[:160].strip()
    photo = first_photo(p, vs) or img_url
    items = items_of(p, vs, photo)
    data = google_data(p, items, name, (" ".join(lines) or name)[:5000], photo, design)
    ld = json.dumps(data, ensure_ascii=False).replace("<", "\\u003c")
    # What the page shows when one colour is picked (?colour=).
    looks = {}
    for i in items:
        look = looks.setdefault(i["colour"], {"img": i["photos"][0] if i["photos"] else photo, "price": money(i["price"]),
                                              "mrp": money(i["mrp"]) if i["mrp"] > i["price"] else "", "sizes": []})
        if i["stock"]:
            look["sizes"].append(i["size"])
    looks_js = json.dumps(looks, ensure_ascii=False).replace("<", "\\u003c")
    e = html.escape
    colour_links = "".join(
        f'<a href="?colour={e(urllib.parse.quote(c))}" data-colour="{e(c)}">{e(c)}</a>' for c in looks if c)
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
<meta name="twitter:card" content="summary_large_image">
<link rel="icon" href="/icons/store-apple-180.png">
<script src="/ga.js"></script>
<script type="application/ld+json">{ld}</script>
<style>
body{{margin:0;background:#f7f4ef;color:#171717;font:15px/1.5 system-ui,sans-serif}}
main{{max-width:480px;margin:auto;padding:16px}}
header{{text-align:center;padding:12px;font-weight:800;background:#fff}}
a{{color:inherit}} header a{{text-decoration:none}}
img{{display:block;width:100%;height:auto;border-radius:12px;background:#fff}}
h1{{font-size:20px;line-height:1.3;margin:16px 0 4px}} h2{{font-size:16px;margin:24px 0 4px}}
.price{{font-size:24px;font-weight:800;margin:0}} .price s{{font-size:15px;font-weight:400;color:#666}}
.colours{{display:flex;flex-wrap:wrap;gap:8px;margin:12px 0}} .colours a{{border:1px solid #bbb;border-radius:999px;padding:6px 14px;text-decoration:none;background:#fff}}
.colours a.on{{border-color:#171717;background:#171717;color:#fff}}
.buy{{display:block;text-align:center;background:#171717;color:#fff;text-decoration:none;font-weight:800;padding:14px;border-radius:999px;margin:16px 0}}
p{{margin:4px 0}} li{{margin:8px 0}} footer{{font-size:13px;color:#555;margin-top:24px}}
</style>
</head>
<body>
<header><a href="/">SAGAR GARMENTS</a></header>
<main>
<a data-order href="/?p={e(pid)}"><img id="photo" src="{e(photo)}" alt="{e(name)}" width="600" height="800"></a>
<h1>{e(name)}</h1>
<p class="price" id="price">₹{e(price)}{f" <s>₹{e(mrp)}</s>" if mrp else ""}</p>
{"".join(f"<p>{e(b)}</p>" for b in offer_bits)}
{f'<div class="colours">{colour_links}</div>' if len(looks) > 1 else ""}
<p><span id="stock">{"In stock" if in_stock else "Out of stock"}</span> • Cash on Delivery • Delivery across India</p>
<a class="buy" data-order href="/?p={e(pid)}">{"Choose size and order" if in_stock else "See in the store"}</a>
{facts_html}
{"<h2>Details</h2>" + desc_html if desc_html else ""}
{"<h2>More from the shop</h2><ul>" + others_html + '<li><a href="/p/">All products</a></li></ul>' if others_html else ""}
<footer><a href="/shipping.html">Shipping</a> • <a href="/refund.html">Return and exchange</a> • <a href="/contact.html">Contact</a></footer>
</main>
<script>
// ?colour= and ?size= (links from Google): show that colour's photo, price and stock.
(function () {{
  var looks = {looks_js}, q = new URLSearchParams(location.search), c = q.get("colour"), size = q.get("size");
  var look = c !== null && Object.prototype.hasOwnProperty.call(looks, c) ? looks[c] : null;
  if (!look) return;
  document.getElementById("photo").src = look.img;
  var price = document.getElementById("price");
  price.textContent = "₹" + look.price;
  if (look.mrp) {{ var s = document.createElement("s"); s.textContent = "₹" + look.mrp; price.append(" ", s); }}
  var there = size ? look.sizes.indexOf(size) !== -1 : look.sizes.length > 0;
  document.getElementById("stock").textContent = c + (size ? ", size " + size : "") + ": " + (there ? "In stock" : "Out of stock");
  document.querySelectorAll("[data-order]").forEach(function (a) {{ a.href = "/?p={pid}&c=" + encodeURIComponent(c); }});
  document.querySelectorAll("[data-colour]").forEach(function (a) {{ a.classList.toggle("on", a.dataset.colour === c); }});
}})();
</script>
</body></html>
"""


def list_page(products):
    """/p/ : every product as a normal link, grouped by category, so Google can reach each product page."""
    e = html.escape
    groups = {}
    for p in products:
        groups.setdefault(str(p.get("category") or "Menswear"), []).append(p)
    body = ""
    for cat, rows in groups.items():
        cards = "".join(
            f'<a href="/p/{e(p["id"])}"><img src="{e(first_photo(p, variants_of(p)))}" alt="{e(clean_name(p))}" width="300" height="400" loading="lazy">'
            f'<span>{e(clean_name(p))}</span><b>₹{e(money(p.get("price")))}</b></a>' for p in rows)
        body += f"<h2>{e(cat)}</h2><div class=\"grid\">{cards}</div>"
    cats = ", ".join(groups)
    title = "Men's Wear Online: All Products and Prices | Sagar Garments, Belagavi"
    desc = f"All products of Sagar Garments, Belagavi, with prices: {cats}. Cash on Delivery, delivery across India."[:160]
    return f"""<!DOCTYPE html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{e(title)}</title>
<meta name="description" content="{e(desc)}">
<link rel="canonical" href="{SITE}/p/">
<link rel="icon" href="/icons/store-apple-180.png">
<script src="/ga.js"></script>
<style>
body{{margin:0;background:#f7f4ef;color:#171717;font:15px/1.5 system-ui,sans-serif}}
main{{max-width:960px;margin:auto;padding:16px}}
header{{text-align:center;padding:12px;font-weight:800;background:#fff}}
a{{color:inherit;text-decoration:none}} h1{{font-size:22px;line-height:1.3}} h2{{font-size:17px;margin:24px 0 8px}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:12px}}
.grid a{{background:#fff;border-radius:12px;overflow:hidden;display:flex;flex-direction:column}}
.grid img{{width:100%;height:auto;aspect-ratio:3/4;object-fit:cover}} .grid span{{padding:8px 10px 0;flex:1}} .grid b{{padding:2px 10px 10px}}
</style>
</head>
<body>
<header><a href="/">SAGAR GARMENTS</a></header>
<main>
<h1>All products</h1>
<p>Cash on Delivery • Delivery across India</p>
{body}
</main>
</body></html>
"""


def feed(rows):
    """google-products.xml: the product file Google Merchant Center reads."""
    e = html.escape
    out = []
    for p, items in rows:
        name, brand = clean_name(p), real_brand(p)
        gender, age = audience(p)
        text = "\n".join(ln.strip() for ln in str(p.get("description") or "").splitlines() if ln.strip()) or name
        for i in items:
            if not i["photos"]:
                continue
            f = [("id", i["sku"]), ("item_group_id", p["id"]), ("title", variant_name(name, i)[:150]), ("description", text[:5000]),
                 ("link", i["url"]), ("canonical_link", SITE + "/p/" + p["id"]), ("image_link", i["photos"][0])]
            f += [("additional_image_link", x) for x in i["photos"][1:11]]
            f += [("availability", "in_stock" if i["stock"] else "out_of_stock"), ("price", money(i["price"]) + " INR")]
            if i["mrp"] > i["price"]:
                f.append(("maximum_retail_price", money(i["mrp"]) + " INR"))  # India only: the MRP
            f += [("condition", "new"), ("gender", gender), ("age_group", age),
                  ("color", google_colour(i["colour"])), ("size", i["size"]), ("product_type", str(p.get("category") or ""))]
            if brand:
                f += [("brand", brand), ("mpn", model_code(name))]
            else:
                f.append(("identifier_exists", "no"))
            out.append("<item>" + "".join(f"<g:{k}>{e(str(v))}</g:{k}>" for k, v in f if v)
                       + "<g:shipping><g:country>IN</g:country><g:price>0 INR</g:price></g:shipping></item>\n")
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<rss version="2.0" xmlns:g="http://base.google.com/ns/1.0"><channel>\n'
            f"<title>Sagar Garments</title><link>{SITE}/</link><description>Products of Sagar Garments, Belagavi</description>\n"
            + "".join(out) + "</channel></rss>\n")


def sitemap(ids):
    rows = [(SITE + "/", "daily", "1.0")]
    rows += [(SITE + "/" + f, "monthly", "0.3") for f in FIXED_PAGES]
    rows += [(SITE + "/p/", "daily", "0.8")]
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
    keep, listed, feed_rows = {"index.html"}, [], []
    for p in products:
        pid = str(p.get("id") or "")
        if not re.fullmatch(ID_RE, pid):
            continue
        vs = variants_of(p)
        photo = first_photo(p, vs)
        listed.append(p)
        feed_rows.append((p, items_of(p, vs, photo)))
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
    with open(os.path.join(OUT, "index.html"), "w", encoding="utf-8") as f:
        f.write(list_page(listed))
    # Remove pages of deleted products (their links then open the shop home).
    for name in os.listdir(OUT):
        if name not in keep:
            os.remove(os.path.join(OUT, name))
    with open(SITEMAP, "w", encoding="utf-8") as f:
        f.write(sitemap([i for i, _ in names]))
    with open(FEED, "w", encoding="utf-8") as f:
        f.write(feed(feed_rows))
    print("Product pages:", len(listed), "Google items:", sum(len(i) for _, i in feed_rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
