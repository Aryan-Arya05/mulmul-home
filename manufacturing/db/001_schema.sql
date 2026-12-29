-- Mulmul Manufacturing: fabric lots moved stage by stage with PO / JWO / MO, GRN, vendor invoices and debit notes.
-- Lives in the Mulmul Threads database next to Production (prod_ tables). Styles, collections and vendors are shared with Production.

-- ---------- who can do what ----------
create table public.mfg_access (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  role text not null default 'viewer' check (role in ('viewer','member','manager','admin')),
  can_create text[] not null default '{}',     -- any of: po, jwo, mo, grn, invoice, dn
  can_approve text[] not null default '{}',    -- any of: po, jwo, mo, grn, dn
  can_masters boolean not null default false,  -- items, vendors
  can_export boolean not null default false,
  can_delete boolean not null default false,
  can_ask boolean not null default false,
  pages text[],
  updated_at timestamptz not null default now()
);

create function private.mfg_role() returns text language sql stable security definer set search_path to '' as $$
  select case
    when (select private.is_admin()) then 'admin'
    when (select private.can_view_dash('manufacturing')) then coalesce((select a.role from public.mfg_access a where a.user_id = (select auth.uid())), 'viewer')
  end;
$$;
create function private.mfg_is_active() returns boolean language sql stable security definer set search_path to '' as $$ select private.mfg_role() is not null; $$;
create function private.mfg_is_admin() returns boolean language sql stable security definer set search_path to '' as $$ select coalesce(private.mfg_role() = 'admin', false); $$;
-- act: create | approve; doc: po | jwo | mo | grn | invoice | dn
create function private.mfg_can(act text, doc text) returns boolean language sql stable security definer set search_path to '' as $$
  with r as (select private.mfg_role() as role)
  select coalesce(r.role in ('admin','manager')
    or (r.role = 'member' and exists (select 1 from public.mfg_access a where a.user_id = (select auth.uid())
         and ((act = 'create' and doc = any(a.can_create)) or (act = 'approve' and doc = any(a.can_approve))))), false)
  from r;
$$;
-- flag: masters | export | delete | lots | ask
create function private.mfg_flag(flag text) returns boolean language sql stable security definer set search_path to '' as $$
  with r as (select private.mfg_role() as role)
  select coalesce(r.role = 'admin' or (r.role = 'manager' and flag <> 'delete')
    or (r.role in ('member','manager') and exists (select 1 from public.mfg_access a where a.user_id = (select auth.uid()) and (
         (flag = 'masters' and a.can_masters) or (flag = 'export' and a.can_export) or (flag = 'delete' and a.can_delete) or (flag = 'ask' and a.can_ask)
      or (flag = 'lots' and a.can_create && array['po','jwo','mo'])))), false)
  from r;
$$;

-- ---------- settings, stages, masters ----------
create table public.mfg_settings (key text primary key, value jsonb not null);
insert into public.mfg_settings (key, value) values
  ('company', '{"name":"Shop Mulmul","legal_name":"","address":"","gstin":"","state":"","phone":"","email":""}'),
  ('prefix', '{"lot":"LOT","po":"PO","jwo":"JWO","mo":"MO","grn":"GRN","dn":"DN"}'),
  ('default_gst', '5'),
  ('po_terms', '"1. Quantity and quality as per approved sample.\n2. Short or damaged supply will be debited.\n3. Mention this order number on the challan and invoice."'),
  ('self_approval', 'true');

create table public.mfg_stages (
  id bigint generated always as identity primary key,
  key text not null unique,
  name text not null,
  seq integer not null default 0,
  mode text not null default 'inhouse' check (mode in ('purchase','jobwork','inhouse')),  -- purchase: PO, jobwork: JWO, inhouse: MO
  in_uom text not null default 'mtr',
  out_uom text not null default 'mtr',
  loss_pct numeric not null default 0 check (loss_pct >= 0 and loss_pct < 100),
  loss_label text not null default 'Loss',
  active boolean not null default true
);
insert into public.mfg_stages (key, name, seq, mode, in_uom, out_uom, loss_pct, loss_label) values
  ('fabric', 'Fabric', 10, 'purchase', 'mtr', 'mtr', 0, 'Short supply'),
  ('dyeing', 'Dyeing', 20, 'jobwork', 'mtr', 'mtr', 5, 'Shrinkage'),
  ('embroidery', 'Embroidery', 30, 'inhouse', 'mtr', 'mtr', 0, 'Loss'),
  ('cutting', 'Cutting', 40, 'inhouse', 'mtr', 'mtr', 5, 'Cutting loss'),
  ('stitching', 'Stitching', 50, 'inhouse', 'mtr', 'pcs', 0, 'Pieces short');

create table public.mfg_items (
  id bigint generated always as identity primary key,
  name text not null,
  code text,
  uom text not null default 'mtr',
  hsn text,
  gst_pct numeric not null default 5,
  rate numeric not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
-- Billing details for a vendor. The vendor itself is shared with Production (prod_vendors).
create table public.mfg_vendor_details (
  vendor_id bigint primary key references public.prod_vendors(id) on delete cascade,
  gstin text, pan text, address text, state text, email text, payment_terms text,
  updated_at timestamptz not null default now()
);

-- ---------- numbering: PREFIX/26-27/0001, restarting each financial year (April to March) ----------
create table public.mfg_counters (doc text not null, fy text not null, n integer not null default 0, primary key (doc, fy));
create function private.mfg_next_no(p_doc text, p_date date) returns text language plpgsql security definer set search_path to '' as $$
declare y int := extract(year from p_date)::int; m int := extract(month from p_date)::int; v_fy text; k int; pre text;
begin
  if m < 4 then y := y - 1; end if;
  v_fy := lpad((y % 100)::text, 2, '0') || '-' || lpad(((y + 1) % 100)::text, 2, '0');
  insert into public.mfg_counters as c (doc, fy, n) values (p_doc, v_fy, 1)
    on conflict on constraint mfg_counters_pkey do update set n = c.n + 1 returning c.n into k;
  select coalesce(nullif(s.value ->> p_doc, ''), upper(p_doc)) into pre from public.mfg_settings s where s.key = 'prefix';
  return coalesce(pre, upper(p_doc)) || '/' || v_fy || '/' || lpad(k::text, 4, '0');
end $$;

-- ---------- lots ----------
create table public.mfg_lots (
  id bigint generated always as identity primary key,
  lot_no text not null unique,
  lot_date date not null default current_date,
  item_id bigint references public.mfg_items(id) on delete set null,
  description text not null,
  color text,
  collection_id bigint references public.prod_collections(id) on delete set null,
  base_qty numeric not null default 0,
  uom text not null default 'mtr',
  status text not null default 'open' check (status in ('open','closed','cancelled')),
  notes text,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);

-- ---------- orders: PO (purchase), JWO (job work sent out), MO (made in-house or by a contractor) ----------
create table public.mfg_orders (
  id bigint generated always as identity primary key,
  doc_type text not null check (doc_type in ('po','jwo','mo')),
  doc_no text not null unique,
  doc_date date not null default current_date,
  lot_id bigint not null references public.mfg_lots(id) on delete restrict,
  stage_id bigint not null references public.mfg_stages(id) on delete restrict,
  vendor_id bigint references public.prod_vendors(id) on delete restrict,
  due_date date,
  status text not null default 'draft' check (status in ('draft','pending','approved','rejected','cancelled','closed')),
  gst_mode text not null default 'intra' check (gst_mode in ('intra','inter','none')),
  notes text,
  terms text,
  subtotal numeric not null default 0,
  tax_total numeric not null default 0,
  grand_total numeric not null default 0,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  submitted_at timestamptz,
  decided_by uuid references public.profiles(id) on delete set null,
  decided_at timestamptz,
  decision_note text,
  updated_at timestamptz not null default now(),
  check (doc_type = 'mo' or vendor_id is not null)
);
create index mfg_orders_lot on public.mfg_orders(lot_id);
create table public.mfg_order_lines (
  id bigint generated always as identity primary key,
  order_id bigint not null references public.mfg_orders(id) on delete cascade,
  style_id bigint references public.prod_styles(id) on delete set null,
  item text not null,
  hsn text,
  issue_qty numeric not null default 0 check (issue_qty >= 0),   -- material handed over for the work (nothing for a purchase)
  issue_uom text not null default 'mtr',
  plan_qty numeric not null default 0 check (plan_qty >= 0),     -- what is ordered / expected back
  uom text not null default 'mtr',
  loss_pct numeric not null default 0 check (loss_pct >= 0 and loss_pct < 100),  -- allowed loss on plan_qty
  rate numeric not null default 0 check (rate >= 0),
  gst_pct numeric not null default 0 check (gst_pct >= 0),
  amount numeric generated always as (round(plan_qty * rate, 2)) stored,
  remark text
);
create index mfg_order_lines_order on public.mfg_order_lines(order_id);

-- ---------- goods received ----------
create table public.mfg_grns (
  id bigint generated always as identity primary key,
  grn_no text not null unique,
  grn_date date not null default current_date,
  order_id bigint not null references public.mfg_orders(id) on delete restrict,
  challan_no text,
  is_final boolean not null default true,   -- last receipt against the order: anything still short is debited
  status text not null default 'draft' check (status in ('draft','pending','approved','rejected','cancelled')),
  notes text,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  submitted_at timestamptz,
  decided_by uuid references public.profiles(id) on delete set null,
  decided_at timestamptz,
  decision_note text
);
create index mfg_grns_order on public.mfg_grns(order_id);
create table public.mfg_grn_lines (
  id bigint generated always as identity primary key,
  grn_id bigint not null references public.mfg_grns(id) on delete cascade,
  order_line_id bigint not null references public.mfg_order_lines(id) on delete restrict,
  received_qty numeric not null default 0 check (received_qty >= 0),
  rejected_qty numeric not null default 0 check (rejected_qty >= 0),
  remark text,
  unique (grn_id, order_line_id),
  check (rejected_qty <= received_qty)
);

-- ---------- vendor invoices ----------
create table public.mfg_invoices (
  id bigint generated always as identity primary key,
  order_id bigint not null references public.mfg_orders(id) on delete restrict,
  invoice_no text not null,
  invoice_date date not null default current_date,
  taxable numeric not null default 0,
  tax numeric not null default 0,
  total numeric not null default 0,
  due_date date,
  status text not null default 'open' check (status in ('open','paid','cancelled')),
  notes text,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create index mfg_invoices_order on public.mfg_invoices(order_id);

-- ---------- debit notes ----------
create table public.mfg_debit_notes (
  id bigint generated always as identity primary key,
  dn_no text not null unique,
  dn_date date not null default current_date,
  order_id bigint not null references public.mfg_orders(id) on delete restrict,
  grn_id bigint references public.mfg_grns(id) on delete set null,
  vendor_id bigint not null references public.prod_vendors(id) on delete restrict,
  reason text not null,
  lines jsonb not null default '[]',   -- [{order_line_id, item, style, uom, plan_qty, allowed_min, received, short_qty, rate, amount}]
  amount numeric not null default 0,
  auto boolean not null default false,
  status text not null default 'draft' check (status in ('draft','pending','approved','rejected','revoked')),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  decided_by uuid references public.profiles(id) on delete set null,
  decided_at timestamptz,
  decision_note text,
  revoked_by uuid references public.profiles(id) on delete set null,
  revoked_at timestamptz,
  revoke_reason text
);
create index mfg_dn_order on public.mfg_debit_notes(order_id);

-- ---------- audit log ----------
create table public.mfg_audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid, user_email text, action text not null, table_name text, record_id text, label text, changes jsonb
);
create index mfg_audit_at on public.mfg_audit_log(at desc);
create function private.mfg_audit() returns trigger language plpgsql security definer set search_path to '' as $$
declare o jsonb; n jsonb; r jsonb; ch jsonb; lbl text; uid uuid; em text; t text := substr(tg_table_name, 5);
begin
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
  r := coalesce(n, o);
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(k, jsonb_build_array(o -> k, n -> k)) into ch from jsonb_object_keys(n) k
    where (o -> k) is distinct from (n -> k) and k not in ('updated_at','subtotal','tax_total','grand_total','submitted_at','decided_at','revoked_at');
    if ch is null then return new; end if;
  elsif tg_op = 'INSERT' then ch := jsonb_strip_nulls(n - 'id' - 'created_at' - 'updated_at' - 'created_by');
  else ch := jsonb_strip_nulls(o - 'created_at' - 'updated_at' - 'created_by');
  end if;
  lbl := case t
    when 'lots' then r ->> 'lot_no'
    when 'orders' then r ->> 'doc_no'
    when 'order_lines' then coalesce((select x.doc_no from public.mfg_orders x where x.id = (r ->> 'order_id')::bigint), 'Order') || ' · ' || (r ->> 'item')
    when 'grns' then r ->> 'grn_no'
    when 'grn_lines' then coalesce((select x.grn_no from public.mfg_grns x where x.id = (r ->> 'grn_id')::bigint), 'GRN') || ' · line'
    when 'invoices' then 'Invoice ' || (r ->> 'invoice_no')
    when 'debit_notes' then r ->> 'dn_no'
    when 'items' then r ->> 'name'
    when 'stages' then r ->> 'name'
    when 'vendor_details' then (select v.name from public.prod_vendors v where v.id = (r ->> 'vendor_id')::bigint)
    when 'access' then (select p.email from public.profiles p where p.id = (r ->> 'user_id')::uuid)
    when 'settings' then r ->> 'key'
    else null end;
  uid := (select auth.uid());
  if uid is not null then select p.email into em from public.profiles p where p.id = uid; end if;
  insert into public.mfg_audit_log (user_id, user_email, action, table_name, record_id, label, changes)
  values (uid, coalesce(em, case when uid is null then 'system' end), lower(tg_op), t, coalesce(r ->> 'id', r ->> 'user_id', r ->> 'vendor_id', r ->> 'key'), lbl, ch);
  return coalesce(new, old);
end $$;

-- ---------- numbering triggers ----------
create function private.mfg_number() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_table_name = 'mfg_lots' then new.lot_no := private.mfg_next_no('lot', new.lot_date);
  elsif tg_table_name = 'mfg_orders' then new.doc_no := private.mfg_next_no(new.doc_type, new.doc_date);
  elsif tg_table_name = 'mfg_grns' then new.grn_no := private.mfg_next_no('grn', new.grn_date);
  elsif tg_table_name = 'mfg_debit_notes' then new.dn_no := private.mfg_next_no('dn', new.dn_date);
  end if;
  return new;
end $$;
create trigger mfg_lots_number before insert on public.mfg_lots for each row execute function private.mfg_number();
create trigger mfg_orders_number before insert on public.mfg_orders for each row execute function private.mfg_number();
create trigger mfg_grns_number before insert on public.mfg_grns for each row execute function private.mfg_number();
create trigger mfg_dn_number before insert on public.mfg_debit_notes for each row execute function private.mfg_number();

-- ---------- order totals ----------
create function private.mfg_totals() returns trigger language plpgsql security definer set search_path to '' as $$
declare oid bigint; st numeric; tx numeric; gm text;
begin
  if tg_op = 'DELETE' then oid := old.order_id; else oid := new.order_id; end if;
  select o.gst_mode into gm from public.mfg_orders o where o.id = oid;
  if gm is null then return coalesce(new, old); end if;
  select coalesce(sum(l.amount), 0), coalesce(sum(round(l.amount * l.gst_pct / 100, 2)), 0) into st, tx from public.mfg_order_lines l where l.order_id = oid;
  if gm = 'none' then tx := 0; end if;
  perform set_config('mfg.internal', '1', true);
  update public.mfg_orders set subtotal = st, tax_total = tx, grand_total = st + tx where id = oid;
  perform set_config('mfg.internal', '', true);
  return coalesce(new, old);
end $$;
create trigger mfg_order_lines_totals after insert or update or delete on public.mfg_order_lines for each row execute function private.mfg_totals();

-- ---------- rules on status changes ----------
create function private.mfg_self_ok(creator uuid) returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce((select (s.value)::text = 'true' from public.mfg_settings s where s.key = 'self_approval'), true)
      or creator is distinct from (select auth.uid()) or (select private.mfg_is_admin());
$$;

create function private.mfg_guard_order() returns trigger language plpgsql security definer set search_path to '' as $$
declare a text := old.status; b text := new.status; d text := old.doc_type; uid uuid := (select auth.uid());
begin
  if current_setting('mfg.internal', true) = '1' then new.updated_at := now(); return new; end if;
  if new.doc_type <> old.doc_type or new.doc_no <> old.doc_no then raise exception 'The document type and number cannot be changed.'; end if;
  if a = b then
    if a not in ('draft','rejected') then raise exception '% is % and can no longer be edited.', old.doc_no, a; end if;
    if not private.mfg_can('create', d) then raise exception 'You do not have the right to edit this document.'; end if;
    if new.gst_mode is distinct from old.gst_mode then
      new.tax_total := case when new.gst_mode = 'none' then 0 else (select coalesce(sum(round(l.amount * l.gst_pct / 100, 2)), 0) from public.mfg_order_lines l where l.order_id = old.id) end;
      new.grand_total := new.subtotal + new.tax_total;
    end if;
  elsif (a, b) in (('draft','pending'), ('rejected','pending'), ('rejected','draft'), ('pending','draft'), ('draft','cancelled'), ('rejected','cancelled'), ('pending','cancelled')) then
    if not private.mfg_can('create', d) then raise exception 'You do not have the right to do this.'; end if;
    if b = 'pending' then
      if not exists (select 1 from public.mfg_order_lines l where l.order_id = old.id and l.plan_qty > 0) then raise exception 'Add at least one line with a quantity before sending for approval.'; end if;
      new.submitted_at := now(); new.decided_by := null; new.decided_at := null; new.decision_note := null;
    end if;
  elsif (a, b) in (('pending','approved'), ('pending','rejected')) then
    if not private.mfg_can('approve', d) then raise exception 'You do not have the right to approve this document.'; end if;
    if not private.mfg_self_ok(old.created_by) then raise exception 'The person who made a document cannot approve it.'; end if;
    if b = 'rejected' and coalesce(trim(new.decision_note), '') = '' then raise exception 'Give a reason for rejecting.'; end if;
    new.decided_by := uid; new.decided_at := now();
  elsif (a, b) in (('approved','cancelled'), ('approved','closed'), ('closed','approved')) then
    if not private.mfg_can('approve', d) then raise exception 'You do not have the right to do this.'; end if;
    if b = 'cancelled' and exists (select 1 from public.mfg_grns g where g.order_id = old.id and g.status in ('pending','approved')) then
      raise exception 'Goods have already been received against this order, so it cannot be cancelled.'; end if;
  else raise exception 'A % document cannot be moved to %.', a, b;
  end if;
  new.updated_at := now();
  return new;
end $$;
create trigger mfg_orders_guard before update on public.mfg_orders for each row execute function private.mfg_guard_order();

create function private.mfg_guard_grn() returns trigger language plpgsql security definer set search_path to '' as $$
declare a text; b text := new.status; uid uuid := (select auth.uid()); os text;
begin
  if tg_op = 'INSERT' then
    select o.status into os from public.mfg_orders o where o.id = new.order_id;
    if os is distinct from 'approved' then raise exception 'Goods can only be received against an approved, open order.'; end if;
    if new.status <> 'draft' then raise exception 'A new GRN starts as a draft.'; end if;
    return new;
  end if;
  a := old.status;
  if current_setting('mfg.internal', true) = '1' then return new; end if;
  if new.order_id <> old.order_id or new.grn_no <> old.grn_no then raise exception 'The order and GRN number cannot be changed.'; end if;
  if a = b then
    if a not in ('draft','rejected') then raise exception '% is % and can no longer be edited.', old.grn_no, a; end if;
    if not private.mfg_can('create', 'grn') then raise exception 'You do not have the right to edit GRNs.'; end if;
  elsif (a, b) in (('draft','pending'), ('rejected','pending'), ('rejected','draft'), ('pending','draft'), ('draft','cancelled'), ('rejected','cancelled'), ('pending','cancelled')) then
    if not private.mfg_can('create', 'grn') then raise exception 'You do not have the right to do this.'; end if;
    if b = 'pending' then
      if not exists (select 1 from public.mfg_grn_lines l where l.grn_id = old.id) then raise exception 'Enter the received quantities before sending for approval.'; end if;
      new.submitted_at := now(); new.decided_by := null; new.decided_at := null; new.decision_note := null;
    end if;
  elsif (a, b) in (('pending','approved'), ('pending','rejected')) then
    if not private.mfg_can('approve', 'grn') then raise exception 'You do not have the right to approve GRNs.'; end if;
    if not private.mfg_self_ok(old.created_by) then raise exception 'The person who made a document cannot approve it.'; end if;
    if b = 'rejected' and coalesce(trim(new.decision_note), '') = '' then raise exception 'Give a reason for rejecting.'; end if;
    if b = 'approved' then
      select o.status into os from public.mfg_orders o where o.id = old.order_id;
      if os is distinct from 'approved' then raise exception 'The order is no longer open, so this GRN cannot be approved.'; end if;
    end if;
    new.decided_by := uid; new.decided_at := now();
  else raise exception 'A % GRN cannot be moved to %.', a, b;
  end if;
  return new;
end $$;
create trigger mfg_grns_guard before insert or update on public.mfg_grns for each row execute function private.mfg_guard_grn();

-- When a final GRN is approved: work out what is short beyond the allowed loss, raise a debit note for it, and close the order.
create function private.mfg_grn_approved() returns trigger language plpgsql security definer set search_path to '' as $$
declare o public.mfg_orders; ls jsonb; sg text;
begin
  if not (new.status = 'approved' and old.status <> 'approved' and new.is_final) then return new; end if;
  select * into o from public.mfg_orders x where x.id = new.order_id;
  select s.loss_label into sg from public.mfg_stages s where s.id = o.stage_id;
  select jsonb_agg(jsonb_build_object('order_line_id', q.id, 'item', q.item, 'style', q.style, 'uom', q.uom, 'plan_qty', q.plan_qty, 'loss_pct', q.loss_pct,
           'allowed_min', q.allowed_min, 'received', q.got, 'short_qty', round(q.allowed_min - q.got, 3), 'rate', 0, 'amount', 0) order by q.id) into ls
  from (select l.id, l.item, l.uom, l.plan_qty, l.loss_pct, round(l.plan_qty * (1 - l.loss_pct / 100), 3) as allowed_min,
          (select st.style_code || coalesce(' ' || st.color, '') from public.prod_styles st where st.id = l.style_id) as style,
          coalesce((select sum(gl.received_qty - gl.rejected_qty) from public.mfg_grn_lines gl join public.mfg_grns g on g.id = gl.grn_id
                    where gl.order_line_id = l.id and g.status = 'approved'), 0) as got
        from public.mfg_order_lines l where l.order_id = o.id) q
  where q.allowed_min - q.got > 0.0005;
  if ls is not null and o.vendor_id is not null then
    insert into public.mfg_debit_notes (dn_date, order_id, grn_id, vendor_id, reason, lines, amount, auto, status, created_by)
    values (new.grn_date, o.id, new.id, o.vendor_id, coalesce(sg, 'Short receipt') || ' beyond the allowed limit on ' || o.doc_no || ' (' || new.grn_no || ')', ls, 0, true, 'pending', new.decided_by);
  end if;
  perform set_config('mfg.internal', '1', true);
  update public.mfg_orders set status = 'closed' where id = o.id and status = 'approved';
  perform set_config('mfg.internal', '', true);
  return new;
end $$;
create trigger mfg_grns_approved after update on public.mfg_grns for each row execute function private.mfg_grn_approved();

create function private.mfg_guard_dn() returns trigger language plpgsql security definer set search_path to '' as $$
declare a text := old.status; b text := new.status; uid uuid := (select auth.uid());
begin
  if new.order_id <> old.order_id or new.dn_no <> old.dn_no or new.vendor_id <> old.vendor_id then raise exception 'The order, vendor and number of a debit note cannot be changed.'; end if;
  if a = b then
    if a not in ('draft','pending','rejected') then raise exception '% is % and can no longer be edited.', old.dn_no, a; end if;
    if not (private.mfg_can('create', 'dn') or private.mfg_can('approve', 'dn')) then raise exception 'You do not have the right to edit debit notes.'; end if;
  elsif (a, b) in (('draft','pending'), ('rejected','pending'), ('rejected','draft'), ('pending','draft')) then
    if not private.mfg_can('create', 'dn') then raise exception 'You do not have the right to do this.'; end if;
    if b = 'pending' then new.decided_by := null; new.decided_at := null; new.decision_note := null; end if;
  elsif (a, b) in (('pending','approved'), ('pending','rejected')) then
    if not private.mfg_can('approve', 'dn') then raise exception 'You do not have the right to approve debit notes.'; end if;
    if not old.auto and not private.mfg_self_ok(old.created_by) then raise exception 'The person who made a document cannot approve it.'; end if;
    if b = 'rejected' and coalesce(trim(new.decision_note), '') = '' then raise exception 'Give a reason for rejecting.'; end if;
    new.decided_by := uid; new.decided_at := now();
  elsif (a, b) = ('approved','revoked') then
    if not private.mfg_can('approve', 'dn') then raise exception 'Only an approver can revoke a debit note.'; end if;
    if coalesce(trim(new.revoke_reason), '') = '' then raise exception 'Give a reason for revoking.'; end if;
    new.revoked_by := uid; new.revoked_at := now();
  else raise exception 'A % debit note cannot be moved to %.', a, b;
  end if;
  return new;
end $$;
create trigger mfg_dn_guard before update on public.mfg_debit_notes for each row execute function private.mfg_guard_dn();

create function private.mfg_touch() returns trigger language plpgsql set search_path to '' as $$ begin new.updated_at := now(); return new; end $$;
create trigger mfg_access_touch before update on public.mfg_access for each row execute function private.mfg_touch();
create trigger mfg_vendor_details_touch before update on public.mfg_vendor_details for each row execute function private.mfg_touch();

do $$ declare t text; begin
  foreach t in array array['access','settings','stages','items','vendor_details','lots','orders','order_lines','grns','grn_lines','invoices','debit_notes'] loop
    execute format('create trigger mfg_audit_%1$s after insert or update or delete on public.mfg_%1$s for each row execute function private.mfg_audit()', t);
  end loop;
end $$;

-- ---------- access rules ----------
do $$ declare t text; begin
  foreach t in array array['access','settings','stages','items','vendor_details','counters','lots','orders','order_lines','grns','grn_lines','invoices','debit_notes','audit_log'] loop
    execute format('alter table public.mfg_%1$s enable row level security', t);
    execute format('revoke all on public.mfg_%1$s from anon, public', t);
    execute format('grant select, insert, update, delete on public.mfg_%1$s to authenticated', t);
  end loop;
  foreach t in array array['settings','stages','items','vendor_details','lots','orders','order_lines','grns','grn_lines','invoices','debit_notes'] loop
    execute format('create policy mfg_%1$s_read on public.mfg_%1$s for select to authenticated using ((select private.mfg_is_active()))', t);
  end loop;
  foreach t in array array['settings','stages'] loop
    execute format('create policy mfg_%1$s_ins on public.mfg_%1$s for insert to authenticated with check ((select private.mfg_is_admin()))', t);
    execute format('create policy mfg_%1$s_upd on public.mfg_%1$s for update to authenticated using ((select private.mfg_is_admin())) with check ((select private.mfg_is_admin()))', t);
  end loop;
  foreach t in array array['items','vendor_details'] loop
    execute format('create policy mfg_%1$s_ins on public.mfg_%1$s for insert to authenticated with check ((select private.mfg_flag(''masters'')))', t);
    execute format('create policy mfg_%1$s_upd on public.mfg_%1$s for update to authenticated using ((select private.mfg_flag(''masters''))) with check ((select private.mfg_flag(''masters'')))', t);
  end loop;
end $$;
revoke all on public.mfg_counters from authenticated;

create policy mfg_access_read on public.mfg_access for select to authenticated using (user_id = (select auth.uid()) or (select private.mfg_is_admin()));
create policy mfg_access_ins on public.mfg_access for insert to authenticated with check ((select private.mfg_is_admin()));
create policy mfg_access_upd on public.mfg_access for update to authenticated using ((select private.mfg_is_admin())) with check ((select private.mfg_is_admin()));
create policy mfg_access_del on public.mfg_access for delete to authenticated using ((select private.mfg_is_admin()));

create policy mfg_audit_read on public.mfg_audit_log for select to authenticated using ((select private.mfg_is_admin()));
create policy mfg_audit_signin on public.mfg_audit_log for insert to authenticated
  with check (action in ('sign_in','export') and user_id = (select auth.uid()) and table_name is null and changes is null and (select private.mfg_is_active()));

create policy mfg_items_del on public.mfg_items for delete to authenticated using ((select private.mfg_flag('delete')));

create policy mfg_lots_ins on public.mfg_lots for insert to authenticated with check ((select private.mfg_flag('lots')));
create policy mfg_lots_upd on public.mfg_lots for update to authenticated using ((select private.mfg_flag('lots'))) with check ((select private.mfg_flag('lots')));
create policy mfg_lots_del on public.mfg_lots for delete to authenticated using ((select private.mfg_flag('delete')));

create policy mfg_orders_ins on public.mfg_orders for insert to authenticated with check (private.mfg_can('create', doc_type) and status = 'draft');
create policy mfg_orders_upd on public.mfg_orders for update to authenticated
  using (private.mfg_can('create', doc_type) or private.mfg_can('approve', doc_type)) with check (private.mfg_can('create', doc_type) or private.mfg_can('approve', doc_type));
create policy mfg_orders_del on public.mfg_orders for delete to authenticated
  using (status in ('draft','rejected','cancelled') and ((select private.mfg_flag('delete')) or (status = 'draft' and created_by = (select auth.uid()))));

create function private.mfg_line_ok(p_order bigint) returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.mfg_orders o where o.id = p_order and o.status in ('draft','rejected') and private.mfg_can('create', o.doc_type));
$$;
create policy mfg_order_lines_ins on public.mfg_order_lines for insert to authenticated with check (private.mfg_line_ok(order_id));
create policy mfg_order_lines_upd on public.mfg_order_lines for update to authenticated using (private.mfg_line_ok(order_id)) with check (private.mfg_line_ok(order_id));
create policy mfg_order_lines_del on public.mfg_order_lines for delete to authenticated using (private.mfg_line_ok(order_id));

create policy mfg_grns_ins on public.mfg_grns for insert to authenticated with check ((select private.mfg_can('create', 'grn')) and status = 'draft');
create policy mfg_grns_upd on public.mfg_grns for update to authenticated
  using ((select private.mfg_can('create', 'grn')) or (select private.mfg_can('approve', 'grn'))) with check ((select private.mfg_can('create', 'grn')) or (select private.mfg_can('approve', 'grn')));
create policy mfg_grns_del on public.mfg_grns for delete to authenticated
  using (status in ('draft','rejected','cancelled') and ((select private.mfg_flag('delete')) or (status = 'draft' and created_by = (select auth.uid()))));
create function private.mfg_grn_line_ok(p_grn bigint, p_line bigint) returns boolean language sql stable security definer set search_path to '' as $$
  select private.mfg_can('create', 'grn') and exists (select 1 from public.mfg_grns g where g.id = p_grn and g.status in ('draft','rejected')
    and (p_line is null or exists (select 1 from public.mfg_order_lines l where l.id = p_line and l.order_id = g.order_id)));
$$;
create policy mfg_grn_lines_ins on public.mfg_grn_lines for insert to authenticated with check (private.mfg_grn_line_ok(grn_id, order_line_id));
create policy mfg_grn_lines_upd on public.mfg_grn_lines for update to authenticated using (private.mfg_grn_line_ok(grn_id, null)) with check (private.mfg_grn_line_ok(grn_id, order_line_id));
create policy mfg_grn_lines_del on public.mfg_grn_lines for delete to authenticated using (private.mfg_grn_line_ok(grn_id, null));

create policy mfg_invoices_ins on public.mfg_invoices for insert to authenticated with check ((select private.mfg_can('create', 'invoice')));
create policy mfg_invoices_upd on public.mfg_invoices for update to authenticated using ((select private.mfg_can('create', 'invoice'))) with check ((select private.mfg_can('create', 'invoice')));
create policy mfg_invoices_del on public.mfg_invoices for delete to authenticated using ((select private.mfg_can('create', 'invoice')) and (select private.mfg_flag('delete')));

create policy mfg_dn_ins on public.mfg_debit_notes for insert to authenticated with check ((select private.mfg_can('create', 'dn')) and status = 'draft' and not auto);
create policy mfg_dn_upd on public.mfg_debit_notes for update to authenticated
  using ((select private.mfg_can('create', 'dn')) or (select private.mfg_can('approve', 'dn'))) with check ((select private.mfg_can('create', 'dn')) or (select private.mfg_can('approve', 'dn')));
create policy mfg_dn_del on public.mfg_debit_notes for delete to authenticated using (status = 'draft' and not auto and ((select private.mfg_flag('delete')) or created_by = (select auth.uid())));

-- Shared with Production: people with Manufacturing can read styles, collections and vendors, and those with the masters right can add and edit vendors.
create policy mfg_read_styles on public.prod_styles for select to authenticated using ((select private.mfg_is_active()));
create policy mfg_read_collections on public.prod_collections for select to authenticated using ((select private.mfg_is_active()));
create policy mfg_read_vendors on public.prod_vendors for select to authenticated using ((select private.mfg_is_active()));
create policy mfg_ins_vendors on public.prod_vendors for insert to authenticated with check ((select private.mfg_flag('masters')));
create policy mfg_upd_vendors on public.prod_vendors for update to authenticated using ((select private.mfg_flag('masters'))) with check ((select private.mfg_flag('masters')));

-- ---------- what the app asks for on opening ----------
create function public.mfg_me() returns json language sql stable security definer set search_path to '' as $$
  select case when private.mfg_role() is null then null else (
    select json_build_object('id', p.id, 'email', p.email, 'full_name', p.full_name, 'role', private.mfg_role(), 'threads_admin', private.is_admin(),
      'can_create', coalesce(a.can_create, '{}'), 'can_approve', coalesce(a.can_approve, '{}'), 'can_masters', coalesce(a.can_masters, false),
      'can_export', coalesce(a.can_export, false), 'can_delete', coalesce(a.can_delete, false), 'can_ask', coalesce(a.can_ask, false), 'pages', a.pages)
    from public.profiles p left join public.mfg_access a on a.user_id = p.id where p.id = (select auth.uid())) end;
$$;
create function public.mfg_people() returns table(id uuid, email text, full_name text, role text, threads_admin boolean, can_create text[], can_approve text[],
  can_masters boolean, can_export boolean, can_delete boolean, can_ask boolean, pages text[]) language sql stable security definer set search_path to '' as $$
  select p.id, p.email, p.full_name,
    case when p.role in ('founder','admin') then 'admin' else coalesce(a.role, 'viewer') end, p.role in ('founder','admin'),
    coalesce(a.can_create, '{}'), coalesce(a.can_approve, '{}'), coalesce(a.can_masters, false), coalesce(a.can_export, false), coalesce(a.can_delete, false), coalesce(a.can_ask, false), a.pages
  from public.profiles p left join public.mfg_access a on a.user_id = p.id
  where private.mfg_is_active() and p.active
    and (p.role in ('founder','admin') or exists (select 1 from public.dash_access d where d.user_id = p.id and d.dashboard = 'manufacturing'))
  order by p.full_name;
$$;
revoke all on function public.mfg_me() from public, anon;
revoke all on function public.mfg_people() from public, anon;
grant execute on function public.mfg_me() to authenticated;
grant execute on function public.mfg_people() to authenticated;

-- Usage tracking: count opens of the new app too.
create or replace function public.log_app_open(p_app text) returns void language plpgsql security definer set search_path to '' as $$
declare u uuid := auth.uid();
begin
  if u is null or p_app is null or p_app not in ('home', 'threads', 'ads-control', 'sales', 'production', 'attendance', 'manufacturing') then return; end if;
  if not exists (select 1 from public.profiles p where p.id = u and p.active) then return; end if;
  insert into public.app_opens(user_id, app, day) values (u, p_app, (now() at time zone 'Asia/Kolkata')::date)
  on conflict (user_id, app, day) do update set opens = public.app_opens.opens + 1, last_at = now();
end $$;
