import { createClient } from "jsr:@supabase/supabase-js@2";
// Ask, for Mulmul Manufacturing. Checks the caller's sign-in itself (so verify_jwt is off), then reads the
// manufacturing data through a client that carries the caller's own sign-in, so the database access rules apply:
// the assistant can only see what that person can see. It never writes anything.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const SB_URL = Deno.env.get("SUPABASE_URL")!;
const PUB = Deno.env.get("SUPABASE_ANON_KEY") ?? "sb_publishable_FWivcWTl1QYFEXl5A6akMA_V2hbQcSD";
const MODEL = Deno.env.get("ANTHROPIC_MODEL") ?? "claude-sonnet-5-5";
const admin = createClient(SB_URL, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false, autoRefreshToken: false } });
const j = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...cors, "Content-Type": "application/json" } });
const n = (v: unknown) => Math.round((+(v as number) || 0) * 1000) / 1000;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u, error: ue } = await admin.auth.getUser(token);
    if (ue || !u?.user) return j({ error: "Sign in again to ask a question." }, 401);
    const sb = createClient(SB_URL, PUB, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false, autoRefreshToken: false } });
    const { data: me } = await sb.rpc("mfg_me");
    if (!me) return j({ error: "Manufacturing has not been shared with you." }, 403);
    if (!(me.role === "admin" || me.role === "manager" || me.can_ask)) return j({ error: "Ask has not been switched on for you. Ask an admin to tick it in Settings." }, 403);
    const body = await req.json().catch(() => ({}));
    if (body.op === "whoami") return j({ ok: true });
    const question = String(body.question ?? "").trim().slice(0, 2000);
    if (!question) return j({ error: "Type a question." }, 400);
    const KEY = Deno.env.get("ANTHROPIC_API_KEY");
    if (!KEY) return j({ error: "Ask is not set up yet: the ANTHROPIC_API_KEY secret is missing in Supabase." }, 503);

    const [stages, lots, orders, lines, grns, glines, dns, invs, vendors, styles] = await Promise.all([
      sb.from("mfg_stages").select("id,name,mode,loss_pct,loss_label,seq").order("seq"),
      sb.from("mfg_lots").select("id,lot_no,lot_date,description,color,base_qty,uom,status").order("id", { ascending: false }).limit(300),
      sb.from("mfg_orders").select("id,doc_type,doc_no,doc_date,lot_id,stage_id,vendor_id,due_date,status,grand_total").order("id", { ascending: false }).limit(600),
      sb.from("mfg_order_lines").select("id,order_id,style_id,item,issue_qty,issue_uom,plan_qty,uom,loss_pct,rate").order("id", { ascending: false }).limit(2500),
      sb.from("mfg_grns").select("id,grn_no,grn_date,order_id,is_final,status").order("id", { ascending: false }).limit(1000),
      sb.from("mfg_grn_lines").select("grn_id,order_line_id,received_qty,rejected_qty").order("id", { ascending: false }).limit(4000),
      sb.from("mfg_debit_notes").select("dn_no,dn_date,order_id,vendor_id,reason,lines,amount,status,auto,revoke_reason").order("id", { ascending: false }).limit(400),
      sb.from("mfg_invoices").select("order_id,invoice_no,invoice_date,total,due_date,status").order("id", { ascending: false }).limit(600),
      sb.from("prod_vendors").select("id,name,kind"),
      sb.from("prod_styles").select("id,style_code,color"),
    ]);
    const err = [stages, lots, orders, lines, grns, glines, dns, invs].find((r) => r.error);
    if (err?.error) return j({ error: "Could not read the data: " + err.error.message }, 500);
    const V = new Map((vendors.data ?? []).map((v) => [v.id, v.name]));
    const St = new Map((styles.data ?? []).map((s) => [s.id, s.style_code + (s.color ? " " + s.color : "")]));
    const Sg = new Map((stages.data ?? []).map((s) => [s.id, s.name]));
    const L = new Map((lots.data ?? []).map((l) => [l.id, l.lot_no]));
    const okGrn = new Map((grns.data ?? []).filter((g) => g.status === "approved").map((g) => [g.id, g]));
    const got = new Map<number, number>();
    for (const gl of glines.data ?? []) if (okGrn.has(gl.grn_id)) got.set(gl.order_line_id, (got.get(gl.order_line_id) ?? 0) + (+gl.received_qty - +gl.rejected_qty));
    const byOrder = new Map<number, unknown[]>();
    for (const l of lines.data ?? []) {
      const a = byOrder.get(l.order_id) ?? []; byOrder.set(l.order_id, a);
      a.push({ item: l.item, style: l.style_id ? St.get(l.style_id) : undefined, issued: n(l.issue_qty) ? n(l.issue_qty) + " " + l.issue_uom : undefined, planned: n(l.plan_qty) + " " + l.uom,
        allowed_loss_pct: n(l.loss_pct), received_ok: n(got.get(l.id) ?? 0), rate: n(l.rate) });
    }
    const O = new Map((orders.data ?? []).map((o) => [o.id, o.doc_no]));
    const data = {
      today: new Date(Date.now() + 5.5 * 3600e3).toISOString().slice(0, 10),
      stages: (stages.data ?? []).map((s) => ({ name: s.name, how: s.mode === "purchase" ? "bought on a PO" : s.mode === "jobwork" ? "sent out on a JWO" : "made on an MO", allowed_loss_pct: n(s.loss_pct) })),
      lots: (lots.data ?? []).map((l) => ({ lot: l.lot_no, date: l.lot_date, what: l.description + (l.color ? ", " + l.color : ""), qty: n(l.base_qty) + " " + l.uom, status: l.status })),
      orders: (orders.data ?? []).map((o) => ({ no: o.doc_no, type: o.doc_type.toUpperCase(), date: o.doc_date, lot: L.get(o.lot_id), stage: Sg.get(o.stage_id), vendor: o.vendor_id ? V.get(o.vendor_id) : "in-house",
        due: o.due_date ?? undefined, status: o.status, total_inr: n(o.grand_total), lines: byOrder.get(o.id) ?? [] })),
      grns: (grns.data ?? []).map((g) => ({ no: g.grn_no, date: g.grn_date, order: O.get(g.order_id), final: g.is_final, status: g.status })),
      debit_notes: (dns.data ?? []).map((d) => ({ no: d.dn_no, date: d.dn_date, order: O.get(d.order_id), vendor: V.get(d.vendor_id), reason: d.reason, amount_inr: n(d.amount), status: d.status, raised_automatically: d.auto,
        revoke_reason: d.revoke_reason ?? undefined, short: (d.lines ?? []).map((x: Record<string, unknown>) => ({ item: x.item, style: x.style ?? undefined, short_qty: x.short_qty, uom: x.uom })) })),
      invoices: (invs.data ?? []).map((i) => ({ no: i.invoice_no, date: i.invoice_date, order: O.get(i.order_id), total_inr: n(i.total), due: i.due_date ?? undefined, status: i.status })),
    };
    const system = `You are Ask Mulmul, the assistant inside Mulmul Manufacturing, the tool Shop Mulmul's factory team uses to move fabric lots through stages (fabric, dyeing, embroidery, cutting, stitching) with purchase orders (PO), job work orders (JWO), manufacturing orders (MO), goods received notes (GRN), vendor invoices and debit notes.
Answer only from the data below, which is everything ${me.full_name || me.email} is allowed to see, newest first. If the data does not hold the answer, say so plainly. Never invent numbers.
How to read it: an order line's "planned" is what was ordered or expected back and "received_ok" is what approved GRNs accepted so far. The least acceptable receipt is planned x (1 - allowed_loss_pct / 100). Anything below that is a shortfall, and when the final GRN is approved a debit note is raised on the vendor for it. Status "pending" means waiting for an approver. A "closed" order has had its final GRN. Amounts are in Indian rupees.
Write short, plain answers for a factory or accounts person: lead with the answer, use a short bullet list for several items, quote document numbers exactly, and use Indian number formatting. No headings, no tables, no preamble.

DATA
${JSON.stringify(data)}`;
    const hist = Array.isArray(body.history) ? body.history.slice(-4).filter((m: { role?: string; content?: string }) => (m.role === "user" || m.role === "assistant") && typeof m.content === "string").map((m: { role: string; content: string }) => ({ role: m.role, content: m.content.slice(0, 4000) })) : [];
    const r = await fetch("https://api.anthropic.com/v1/messages", { method: "POST",
      headers: { "x-api-key": KEY, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({ model: MODEL, max_tokens: 1200, system, messages: [...hist, { role: "user", content: question }] }) });
    const out = await r.json();
    if (!r.ok) return j({ error: "The assistant could not answer just now. Try again in a minute." , detail: out?.error?.message }, 502);
    const answer = (out.content ?? []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("\n").trim();
    return j({ answer: answer || "I could not find an answer in the data." });
  } catch (e) {
    return j({ error: (e as Error).message || "Something went wrong." }, 500);
  }
});
