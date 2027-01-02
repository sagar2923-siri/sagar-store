// sg-catalog: public product feed for Meta Commerce Manager (WhatsApp / Facebook / Instagram catalog)
//
//   GET <supabase>/functions/v1/sg-catalog          -> CSV feed (one row per size/colour variant)
//   GET <supabase>/functions/v1/sg-catalog?check=1  -> JSON summary (rows, skipped images) for testing
//
// Data comes live from public.sg_products, so prices and stock are always the website's.
// Meta accepts only JPEG/PNG photos: WebP photos are converted once to JPEG and stored in
// sg-media/catalog/... (the feed then links to the stored copy).
// Deploy with verify_jwt = false (Meta's feed fetcher sends no login).

import { createClient } from "npm:@supabase/supabase-js@2";
import decodeWebp from "npm:@jsquash/webp@1.5.0/decode.js";
import encodeJpeg from "npm:@jsquash/jpeg@1.6.0/encode.js";

const SITE = "https://sagargarments.in";
const BUCKET = "sg-media";
const MAX_CONVERT_PER_RUN = 12;          // keep each run short; the rest convert on the next fetch

type Variant = { sku?: string; size?: string; color?: string; price?: number; mrp?: number; stock?: number; img?: string; imgs?: string[] };
type Product = {
  id: string; name: string; brand: string | null; category: string | null; price: number | string; mrp: number | string | null;
  sizes: string | null; stock: number | null; variants_json: string | null; img: string | null; description: string | null;
};

export const COLUMNS = ["id", "item_group_id", "title", "description", "availability", "condition", "price", "sale_price",
  "link", "image_link", "additional_image_link", "brand", "size", "color", "product_type"];

function num(v: unknown): number { const n = Number(v); return Number.isFinite(n) ? n : 0; }
function money(n: number): string { return n.toFixed(2) + " INR"; }
function clean(s: unknown, max: number): string {
  return String(s ?? "").replace(/<[^>]*>/g, " ").replace(/https?:\/\/\S+/g, "").replace(/\s+/g, " ").trim().slice(0, max);
}
function parseVariants(p: Product): Variant[] {
  try { const v = JSON.parse(p.variants_json || "[]"); return Array.isArray(v) ? v : []; } catch { return []; }
}
function colour(c: unknown): string { return clean(c, 60).replace(/\b\w/g, (m) => m.toUpperCase()); }

function description(p: Product, sizes: string[]): string {
  const own = String(p.description || "").split(/\n+/).map((l) => clean(l, 300)).filter((l) => l.length >= 12 && /[aeiou]/i.test(l) && /\s/.test(l));
  const base = own.length ? own.join(". ") : "";
  const facts = [`${clean(p.name, 100)}${p.brand ? " by " + clean(p.brand, 60) : ""}`,
    p.category ? `Category: ${clean(p.category, 60)}` : "", sizes.length ? `Sizes: ${sizes.join(", ")}` : "",
    "Sold by Sagar Garments & Footwear, Shahapur, Belagavi. Cash on Delivery and India Post delivery available."].filter(Boolean).join(". ");
  return clean(base ? base + ". " + facts : facts, 5000);
}

// Build feed rows. imageFor() maps a photo URL to a Meta-safe (JPEG/PNG) URL, or "" if not ready.
export async function buildRows(products: Product[], imageFor: (u: string) => Promise<string>) {
  const rows: Record<string, string>[] = [];
  const skipped: string[] = [];
  for (const p of products) {
    let vars = parseVariants(p);
    if (!vars.length) {
      const sizes = String(p.sizes || "").split(",").map((s) => s.trim()).filter(Boolean);
      vars = (sizes.length ? sizes : [""]).map((s) => ({ size: s, stock: sizes.length > 1 ? undefined : num(p.stock), img: p.img || "" }));
    }
    const sizes = [...new Set(vars.map((v) => clean(v.size, 20)).filter(Boolean))];
    const desc = description(p, sizes);
    for (const v of vars) {
      const price = num(v.price) || num(p.price);
      const mrp = num(v.mrp) || num(p.mrp);
      if (price <= 0) { skipped.push(`${p.id}: no price`); continue; }
      const photos = [v.img, ...(v.imgs || []), p.img].filter((u): u is string => !!u && /^https:\/\//.test(u));
      const uniq = [...new Set(photos)];
      const safe: string[] = [];
      for (const u of uniq) { const s = await imageFor(u); if (s) safe.push(s); if (safe.length >= 10) break; }
      if (!safe.length) { skipped.push(`${p.id} ${v.size || ""}: photo not ready`); continue; }
      const size = clean(v.size, 20);
      const col = colour(v.color);
      const stock = v.stock === undefined ? num(p.stock) : num(v.stock);
      const id = clean(v.sku, 90) || [p.id, size, col].filter(Boolean).join("-").replace(/\s+/g, "_");
      rows.push({
        id, item_group_id: p.id,
        title: clean([p.brand, p.name].filter(Boolean).join(" ") + (size ? ` - ${size}` : "") + (col ? ` - ${col}` : ""), 150),
        description: desc,
        availability: stock > 0 ? "in stock" : "out of stock",
        condition: "new",
        price: money(mrp > price ? mrp : price),
        sale_price: mrp > price ? money(price) : "",
        link: `${SITE}/p/${encodeURIComponent(p.id)}` + (col ? `?c=${encodeURIComponent(String(v.color || "").trim())}` : ""),
        image_link: safe[0],
        additional_image_link: safe.slice(1).join(","),
        brand: clean(p.brand || "Sagar Garments", 90),
        size, color: col, product_type: clean(p.category || "", 200),
      });
    }
  }
  return { rows, skipped };
}

export function toCsv(rows: Record<string, string>[]): string {
  const q = (s: string) => /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  return [COLUMNS.join(","), ...rows.map((r) => COLUMNS.map((c) => q(r[c] ?? "")).join(","))].join("\n") + "\n";
}

// ---- WebP -> JPEG copies in storage ----
function storagePath(url: string): string | null {
  const m = url.match(/\/storage\/v1\/object\/public\/sg-media\/(.+)$/);
  return m ? decodeURIComponent(m[1].split("?")[0]) : null;
}

if (import.meta.main) {
  Deno.serve(async (req) => {
    const url = new URL(req.url);
    const check = url.searchParams.get("check") === "1";
    const supaUrl = Deno.env.get("SUPABASE_URL")!;
    const sb = createClient(supaUrl, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

    const { data, error } = await sb.from("sg_products")
      .select("id,name,brand,category,price,mrp,sizes,stock,variants_json,img,description").order("created_at", { ascending: false });
    if (error) return new Response("feed error", { status: 500 });

    // existing JPEG copies
    const { data: have } = await sb.storage.from(BUCKET).list("catalog", { limit: 1000 });
    const existing = new Set((have || []).map((f) => f.name));
    let converted = 0;
    const errors: string[] = [];
    const publicUrl = (path: string) => `${supaUrl}/storage/v1/object/public/${BUCKET}/${path.split("/").map(encodeURIComponent).join("/")}`;

    const imageFor = async (u: string): Promise<string> => {
      const clean = u.split("?")[0];
      if (/\.(jpe?g|png)$/i.test(clean)) return clean;
      const path = storagePath(clean);
      if (!path || !/\.webp$/i.test(path)) return "";
      const name = path.replace(/[\/]/g, "__").replace(/\.webp$/i, ".jpg");
      if (existing.has(name)) return publicUrl("catalog/" + name);
      if (converted >= MAX_CONVERT_PER_RUN) return "";
      try {
        const r = await fetch(clean);
        if (!r.ok) throw new Error("download " + r.status);
        const img = await decodeWebp(await r.arrayBuffer());
        if (img.width < 500 || img.height < 500) throw new Error(`too small ${img.width}x${img.height}`);
        const jpg = await encodeJpeg(img, { quality: 88 });
        const up = await sb.storage.from(BUCKET).upload("catalog/" + name, new Uint8Array(jpg), { contentType: "image/jpeg", upsert: true });
        if (up.error) throw up.error;
        existing.add(name); converted++;
        return publicUrl("catalog/" + name);
      } catch (e) {
        errors.push(`${path}: ${(e as Error).message}`);
        return "";
      }
    };

    const { rows, skipped } = await buildRows((data || []) as Product[], imageFor);
    if (check) {
      return Response.json({ rows: rows.length, products: (data || []).length, converted_now: converted, skipped, errors, sample: rows.slice(0, 3) });
    }
    return new Response(toCsv(rows), { headers: {
      "Content-Type": "text/csv; charset=utf-8",
      "Content-Disposition": 'inline; filename="sagar-garments-catalog.csv"',
      "Cache-Control": "public, max-age=300",
    } });
  });
}
