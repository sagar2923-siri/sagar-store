#!/usr/bin/env python3
"""Make one small share page per product: https://sagargarments.in/p/<ID>

WhatsApp and other apps cannot run the store's JavaScript, so a plain
"?p=ID" link always shows the general shop preview. Each page made here
holds the product's own name, price and photo (for the WhatsApp preview)
and then sends the customer straight to that product in the store.

Run by .github/workflows/product-pages.yml. Reads only public product data.
"""
import html, io, json, os, re, sys, urllib.request

SITE = "https://sagargarments.in"
API = "https://gfvyasgyceysfprvxysj.supabase.co/rest/v1/sg_products?select=*&order=id"
KEY = "sb_publishable_lIsXaKvZIyGmqApK1M7qgA_7hcX7vZU"  # public read key (same as the store)
OUT = sys.argv[1] if len(sys.argv) > 1 else "p"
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


def page(p, vs, img_url):
    pid = p["id"]
    name = re.sub(r"\s+", " ", str(p.get("name") or "Product")).strip()
    price = money(p.get("price"))
    mrps = [num(r.get("mrp")) for r in vs if num(r.get("mrp")) > num(p.get("price"))]
    mrp = money(max(mrps)) if mrps else ""
    colours = []
    for r in vs:
        c = str(r.get("color") or "").strip()
        if c and c not in colours:
            colours.append(c)
    bits = ["₹" + price + (" (MRP ₹" + mrp + ")" if mrp else "")]
    # Offer on one colour only (the admin keeps the normal price in "reg").
    offers = {}
    for r in vs:
        c = str(r.get("color") or "").strip()
        if c and num(r.get("reg")) > num(r.get("price")) > 0 and num(r.get("stock")) > 0:
            offers[c] = money(r.get("price"))
    bits += ["🔥 " + c + " offer ₹" + pr for c, pr in offers.items()]
    if len(colours) > 1:
        bits.append(str(len(colours)) + " colours")
    bits.append("Cash on Delivery • Delivery across India")
    desc = " • ".join(bits)
    title = name + " – ₹" + price
    in_stock = any(num(r.get("stock")) > 0 for r in vs) if vs else num(p.get("stock")) > 0
    avail = "in stock" if in_stock else "out of stock"
    brand = re.sub(r"\s+", " ", str(p.get("brand") or "Sagar Garments")).strip()
    # Product facts for Meta (Instagram/Facebook) and Google, in their standard format.
    ld = json.dumps({
        "@context": "https://schema.org", "@type": "Product", "name": name, "sku": pid,
        "image": [img_url], "description": desc, "brand": {"@type": "Brand", "name": brand},
        "offers": {"@type": "Offer", "url": SITE + "/p/" + pid, "priceCurrency": "INR", "price": price,
                   "availability": "https://schema.org/" + ("InStock" if in_stock else "OutOfStock"),
                   "itemCondition": "https://schema.org/NewCondition",
                   "seller": {"@type": "Organization", "name": "Sagar Garments & Footwear"}},
    }, ensure_ascii=False).replace("</", "<\\/")
    store_url = SITE + "/?p=" + pid
    share_url = SITE + "/p/" + pid
    e = html.escape
    return f"""<!DOCTYPE html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{e(title)} | Sagar Garments</title>
<meta name="description" content="{e(desc)}">
<meta name="robots" content="noindex,follow">
<link rel="canonical" href="{e(store_url)}">
<meta property="og:type" content="product">
<meta property="og:site_name" content="Sagar Garments &amp; Footwear">
<meta property="og:url" content="{e(share_url)}">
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
<meta property="product:brand" content="{e(brand)}">
<meta property="product:retailer_item_id" content="{e(pid)}">
<script type="application/ld+json">{ld}</script>
<meta name="twitter:card" content="summary_large_image">
<meta http-equiv="refresh" content="0; url=/?p={e(pid)}">
<script>
(function () {{
  var c = new URLSearchParams(location.search).get("c");
  location.replace("/?p={pid}" + (c ? "&c=" + encodeURIComponent(c) : ""));
}})();
</script>
</head>
<body style="font-family:system-ui,sans-serif;text-align:center;padding:40px">
<p>Opening <a href="/?p={e(pid)}">{e(name)}</a> at Sagar Garments…</p>
</body></html>
"""


def main():
    os.makedirs(OUT, exist_ok=True)
    try:
        products = json.loads(get(API, {"apikey": KEY, "Authorization": "Bearer " + KEY}))
    except Exception as err:  # keep old pages if the database cannot be read
        print("Could not read products:", err)
        return 0
    if not isinstance(products, list) or not products:
        print("No products in the answer, keeping old pages")
        return 0
    keep = set()
    for p in products:
        pid = str(p.get("id") or "")
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", pid):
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
            f.write(page(p, vs, img_url))
        keep |= {pid + ".html", pid + ".jpg", "." + pid + ".src"}
    # Remove pages of deleted products (their links then open the shop home).
    for name in os.listdir(OUT):
        if name not in keep:
            os.remove(os.path.join(OUT, name))
    print("Product pages:", len([k for k in keep if k.endswith(".html")]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
