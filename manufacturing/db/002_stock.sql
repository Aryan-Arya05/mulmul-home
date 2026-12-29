-- Stock ledger for Manufacturing: stores, every movement of stock, and the documents that move it.
alter table public.mfg_access add column can_stock boolean not null default false;

create or replace function private.mfg_flag(flag text) returns boolean language sql stable security definer set search_path to '' as $$
  with r as (select private.mfg_role() as role)
  select coalesce(r.role = 'admin' or (r.role = 'manager' and flag <> 'delete')
    or (r.role in ('member','manager') and exists (select 1 from public.mfg_access a where a.user_id = (select auth.uid()) and (
         (flag = 'masters' and a.can_masters) or (flag = 'export' and a.can_export) or (flag = 'delete' and a.can_delete) or (flag = 'ask' and a.can_ask) or (flag = 'stock' and a.can_stock)
      or (flag = 'lots' and a.can_create && array['po','jwo','mo'])))), false)
  from r;
$$;

create table public.mfg_stores (
  id bigint generated always as identity primary key,
  name text not null unique,
  code text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
insert into public.mfg_stores (name, code) values ('Head Office', 'HO'), ('PCPL-166', '166'), ('PCPL-Chattarpur', 'CHT');
alter table public.mfg_stores enable row level security;
revoke all on public.mfg_stores from anon, public;
grant select, insert, update on public.mfg_stores to authenticated;
create policy mfg_stores_read on public.mfg_stores for select to authenticated using ((select private.mfg_is_active()));
create policy mfg_stores_ins on public.mfg_stores for insert to authenticated with check ((select private.mfg_is_admin()));
create policy mfg_stores_upd on public.mfg_stores for update to authenticated using ((select private.mfg_is_admin())) with check ((select private.mfg_is_admin()));
create function private.mfg_default_store() returns bigint language sql stable security definer set search_path to '' as $$ select s.id from public.mfg_stores s where s.active order by s.id limit 1; $$;

alter table public.mfg_orders add column store_id bigint references public.mfg_stores(id) on delete restrict, add column from_stage_id bigint references public.mfg_stages(id) on delete restrict;
alter table public.mfg_grns add column store_id bigint references public.mfg_stores(id) on delete restrict;

-- One row per movement. Stock on hand is the sum of qty. loc: in a store, with a vendor (job work), or on the floor (in-house work).
create table public.mfg_stock_moves (
  id bigint generated always as identity primary key,
  move_date date not null default current_date,
  lot_id bigint not null references public.mfg_lots(id) on delete restrict,
  stage_id bigint not null references public.mfg_stages(id) on delete restrict,   -- the form the stock is in: what came out of this stage
  style_id bigint references public.prod_styles(id) on delete set null,
  uom text not null,
  qty numeric not null check (qty <> 0),
  loc text not null check (loc in ('store','vendor','floor')),
  store_id bigint references public.mfg_stores(id) on delete restrict,
  vendor_id bigint references public.prod_vendors(id) on delete restrict,
  order_id bigint references public.mfg_orders(id) on delete restrict,
  grn_id bigint references public.mfg_grns(id) on delete restrict,
  reason text not null check (reason in ('opening','purchase','issue','issue_reversed','receive','consume','transfer','remove','adjust','return')),
  note text,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  check ((loc = 'store') = (store_id is not null))
);
create index mfg_stock_moves_lot on public.mfg_stock_moves(lot_id);
create index mfg_stock_moves_order on public.mfg_stock_moves(order_id);
alter table public.mfg_stock_moves enable row level security;
revoke all on public.mfg_stock_moves from anon, public, authenticated;
grant select on public.mfg_stock_moves to authenticated;
create policy mfg_stock_moves_read on public.mfg_stock_moves for select to authenticated using ((select private.mfg_is_active()));

create view public.mfg_stock_balance with (security_invoker = true) as
  select m.lot_id, m.stage_id, m.style_id, m.uom, m.loc, m.store_id, m.vendor_id, case when m.loc = 'store' then null else m.order_id end as order_id, sum(m.qty) as qty, max(m.move_date) as last_move
  from public.mfg_stock_moves m group by 1, 2, 3, 4, 5, 6, 7, 8 having sum(m.qty) <> 0;
revoke all on public.mfg_stock_balance from anon, public;
grant select on public.mfg_stock_balance to authenticated;

-- An approved JWO / MO moves the material it gives out from the store to the vendor or the floor. Cancelling brings it back;
-- closing writes off whatever was not turned into goods (the process loss).
create function private.mfg_order_stock() returns trigger language plpgsql security definer set search_path to '' as $$
declare src bigint; hold text; st bigint; r record;
begin
  if new.status = old.status or new.doc_type = 'po' then return new; end if;
  hold := case when new.vendor_id is null then 'floor' else 'vendor' end;
  st := coalesce(new.store_id, private.mfg_default_store());
  if old.status = 'pending' and new.status = 'approved' then
    src := coalesce(new.from_stage_id,
      (select s.id from public.mfg_stages s where s.seq < (select g.seq from public.mfg_stages g where g.id = new.stage_id)
         and exists (select 1 from public.mfg_orders x where x.lot_id = new.lot_id and x.stage_id = s.id and x.status in ('approved','closed')) order by s.seq desc limit 1),
      (select s.id from public.mfg_stages s order by s.seq limit 1));
    for r in select l.issue_uom as uom, sum(l.issue_qty) as q from public.mfg_order_lines l where l.order_id = new.id and l.issue_qty > 0 group by l.issue_uom loop
      insert into public.mfg_stock_moves (move_date, lot_id, stage_id, uom, qty, loc, store_id, order_id, reason, created_by) values (new.doc_date, new.lot_id, src, r.uom, -r.q, 'store', st, new.id, 'issue', (select auth.uid()));
      insert into public.mfg_stock_moves (move_date, lot_id, stage_id, uom, qty, loc, vendor_id, order_id, reason, created_by) values (new.doc_date, new.lot_id, src, r.uom, r.q, hold, new.vendor_id, new.id, 'issue', (select auth.uid()));
    end loop;
  elsif old.status = 'approved' and new.status in ('cancelled','closed') then
    for r in select m.stage_id, m.style_id, m.uom, m.loc, m.vendor_id, sum(m.qty) as q from public.mfg_stock_moves m where m.order_id = new.id and m.loc in ('vendor','floor') group by 1, 2, 3, 4, 5 having sum(m.qty) <> 0 loop
      insert into public.mfg_stock_moves (lot_id, stage_id, style_id, uom, qty, loc, vendor_id, order_id, reason, created_by)
        values (new.lot_id, r.stage_id, r.style_id, r.uom, -r.q, r.loc, r.vendor_id, new.id, case when new.status = 'cancelled' then 'issue_reversed' else 'consume' end, (select auth.uid()));
      if new.status = 'cancelled' then
        insert into public.mfg_stock_moves (lot_id, stage_id, style_id, uom, qty, loc, store_id, order_id, reason, created_by) values (new.lot_id, r.stage_id, r.style_id, r.uom, r.q, 'store', st, new.id, 'issue_reversed', (select auth.uid()));
      end if;
    end loop;
  end if;
  return new;
end $$;
create trigger mfg_orders_stock after update on public.mfg_orders for each row execute function private.mfg_order_stock();

-- Approving a GRN puts the accepted goods into the store. If it is the final one it also raises the debit note and closes the order.
create or replace function private.mfg_grn_approved() returns trigger language plpgsql security definer set search_path to '' as $$
declare o public.mfg_orders; ls jsonb; sg text;
begin
  if not (new.status = 'approved' and old.status <> 'approved') then return new; end if;
  select * into o from public.mfg_orders x where x.id = new.order_id;
  insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, order_id, grn_id, reason, created_by)
    select new.grn_date, o.lot_id, o.stage_id, l.style_id, l.uom, gl.received_qty - gl.rejected_qty, 'store', coalesce(new.store_id, o.store_id, private.mfg_default_store()), o.id, new.id,
           case when o.doc_type = 'po' then 'purchase' else 'receive' end, new.decided_by
    from public.mfg_grn_lines gl join public.mfg_order_lines l on l.id = gl.order_line_id where gl.grn_id = new.id and gl.received_qty - gl.rejected_qty > 0;
  if not new.is_final then return new; end if;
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

-- A closed order stays closed: its unused material has been written off.
create or replace function private.mfg_guard_order() returns trigger language plpgsql security definer set search_path to '' as $$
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
  elsif (a, b) in (('approved','cancelled'), ('approved','closed')) then
    if not private.mfg_can('approve', d) then raise exception 'You do not have the right to do this.'; end if;
    if b = 'cancelled' and exists (select 1 from public.mfg_grns g where g.order_id = old.id and g.status in ('pending','approved')) then
      raise exception 'Goods have already been received against this order, so it cannot be cancelled.'; end if;
  else raise exception 'A % document cannot be moved to %.', a, b;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Stock work done by hand. Each checks the Stock right and writes the movement rows itself.
create function public.mfg_stock_transfer(p_lot bigint, p_stage bigint, p_style bigint, p_uom text, p_from bigint, p_to bigint, p_qty numeric, p_date date, p_note text) returns void language plpgsql security definer set search_path to '' as $$
begin
  if not private.mfg_flag('stock') then raise exception 'You do not have the right to move stock.'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Enter a quantity above zero.'; end if;
  if p_from = p_to then raise exception 'Choose two different stores.'; end if;
  insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, reason, note) values (coalesce(p_date, current_date), p_lot, p_stage, p_style, p_uom, -p_qty, 'store', p_from, 'transfer', p_note);
  insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, reason, note) values (coalesce(p_date, current_date), p_lot, p_stage, p_style, p_uom, p_qty, 'store', p_to, 'transfer', p_note);
end $$;
-- p_kind: remove (write off), return (sent back to the vendor), adjust (a count found more or less: p_qty is the difference, plus or minus).
create function public.mfg_stock_adjust(p_kind text, p_lot bigint, p_stage bigint, p_style bigint, p_uom text, p_store bigint, p_qty numeric, p_date date, p_note text, p_order bigint default null) returns void language plpgsql security definer set search_path to '' as $$
declare q numeric;
begin
  if not private.mfg_flag('stock') then raise exception 'You do not have the right to change stock.'; end if;
  if p_kind not in ('remove','return','adjust') then raise exception 'Unknown stock action.'; end if;
  if p_qty is null or p_qty = 0 then raise exception 'Enter a quantity.'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Give a reason.'; end if;
  q := case when p_kind = 'adjust' then p_qty else -abs(p_qty) end;
  insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, order_id, reason, note) values (coalesce(p_date, current_date), p_lot, p_stage, p_style, p_uom, q, 'store', p_store, p_order, p_kind, p_note);
end $$;
-- Stock that was already there before this system: makes a lot for it and puts it in a store.
create function public.mfg_opening_stock(p_description text, p_color text, p_item bigint, p_qty numeric, p_uom text, p_store bigint, p_stage bigint, p_style bigint, p_date date, p_note text) returns bigint language plpgsql security definer set search_path to '' as $$
declare v_lot bigint;
begin
  if not private.mfg_flag('stock') then raise exception 'You do not have the right to add opening stock.'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Enter a quantity above zero.'; end if;
  insert into public.mfg_lots (lot_date, item_id, description, color, base_qty, uom, notes) values (coalesce(p_date, current_date), p_item, p_description, p_color, p_qty, p_uom, coalesce(p_note, 'Opening stock')) returning id into v_lot;
  insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, reason, note) values (coalesce(p_date, current_date), v_lot, p_stage, p_style, p_uom, p_qty, 'store', p_store, 'opening', p_note);
  return v_lot;
end $$;
revoke all on function public.mfg_stock_transfer(bigint,bigint,bigint,text,bigint,bigint,numeric,date,text) from public, anon;
revoke all on function public.mfg_stock_adjust(text,bigint,bigint,bigint,text,bigint,numeric,date,text,bigint) from public, anon;
revoke all on function public.mfg_opening_stock(text,text,bigint,numeric,text,bigint,bigint,bigint,date,text) from public, anon;
grant execute on function public.mfg_stock_transfer(bigint,bigint,bigint,text,bigint,bigint,numeric,date,text) to authenticated;
grant execute on function public.mfg_stock_adjust(text,bigint,bigint,bigint,text,bigint,numeric,date,text,bigint) to authenticated;
grant execute on function public.mfg_opening_stock(text,text,bigint,numeric,text,bigint,bigint,bigint,date,text) to authenticated;

create or replace function public.mfg_me() returns json language sql stable security definer set search_path to '' as $$
  select case when private.mfg_role() is null then null else (
    select json_build_object('id', p.id, 'email', p.email, 'full_name', p.full_name, 'role', private.mfg_role(), 'threads_admin', private.is_admin(),
      'can_create', coalesce(a.can_create, '{}'), 'can_approve', coalesce(a.can_approve, '{}'), 'can_masters', coalesce(a.can_masters, false), 'can_stock', coalesce(a.can_stock, false),
      'can_export', coalesce(a.can_export, false), 'can_delete', coalesce(a.can_delete, false), 'can_ask', coalesce(a.can_ask, false), 'pages', a.pages)
    from public.profiles p left join public.mfg_access a on a.user_id = p.id where p.id = (select auth.uid())) end;
$$;
drop function public.mfg_people();
create function public.mfg_people() returns table(id uuid, email text, full_name text, role text, threads_admin boolean, can_create text[], can_approve text[],
  can_masters boolean, can_stock boolean, can_export boolean, can_delete boolean, can_ask boolean, pages text[]) language sql stable security definer set search_path to '' as $$
  select p.id, p.email, p.full_name,
    case when p.role in ('founder','admin') then 'admin' else coalesce(a.role, 'viewer') end, p.role in ('founder','admin'),
    coalesce(a.can_create, '{}'), coalesce(a.can_approve, '{}'), coalesce(a.can_masters, false), coalesce(a.can_stock, false), coalesce(a.can_export, false), coalesce(a.can_delete, false), coalesce(a.can_ask, false), a.pages
  from public.profiles p left join public.mfg_access a on a.user_id = p.id
  where private.mfg_is_active() and p.active
    and (p.role in ('founder','admin') or exists (select 1 from public.dash_access d where d.user_id = p.id and d.dashboard = 'manufacturing'))
  order by p.full_name;
$$;
revoke all on function public.mfg_people() from public, anon;
grant execute on function public.mfg_people() to authenticated;

-- The other processes seen in the current software. Edit or switch off in Settings.
insert into public.mfg_stages (key, name, seq, mode, in_uom, out_uom, loss_pct, loss_label) values
  ('printing', 'Printing', 25, 'jobwork', 'mtr', 'mtr', 0, 'Loss'),
  ('adda_work', 'Adda Work', 32, 'jobwork', 'mtr', 'mtr', 0, 'Loss'),
  ('emb_lace', 'Embroidery (Lace)', 34, 'jobwork', 'mtr', 'mtr', 0, 'Loss'),
  ('washing', 'Washing / Heat press', 60, 'jobwork', 'pcs', 'pcs', 0, 'Pieces short');

create trigger mfg_audit_stores after insert or update or delete on public.mfg_stores for each row execute function private.mfg_audit();
