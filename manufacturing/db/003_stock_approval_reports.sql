insert into public.mfg_stages (key, name, seq, mode, in_uom, out_uom, loss_pct, loss_label) values
  ('bags_making', 'Bags Making', 70, 'jobwork', 'mtr', 'pcs', 0, 'Pieces short'),
  ('shoe_making', 'Shoe Making', 80, 'jobwork', 'mtr', 'pcs', 0, 'Pieces short');
insert into public.mfg_settings (key, value) values ('stock_approval', 'false') on conflict (key) do nothing;

-- Stock changes made by hand. With the "stock_approval" setting on, they wait here for an approver before any stock moves.
create table public.mfg_stock_requests (
  id bigint generated always as identity primary key,
  kind text not null check (kind in ('transfer','remove','return','adjust','opening')),
  payload jsonb not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  decided_by uuid references public.profiles(id) on delete set null,
  decided_at timestamptz,
  decision_note text
);
alter table public.mfg_stock_requests enable row level security;
revoke all on public.mfg_stock_requests from anon, public, authenticated;
grant select on public.mfg_stock_requests to authenticated;
create policy mfg_stock_requests_read on public.mfg_stock_requests for select to authenticated using ((select private.mfg_is_active()));
create trigger mfg_audit_stock_requests after insert or update or delete on public.mfg_stock_requests for each row execute function private.mfg_audit();

create function private.mfg_stock_apply(kind text, p jsonb, p_by uuid) returns void language plpgsql security definer set search_path to '' as $$
declare d date := coalesce((p ->> 'date')::date, current_date); q numeric := (p ->> 'qty')::numeric; v_lot bigint := (p ->> 'lot')::bigint;
begin
  if kind = 'opening' then
    insert into public.mfg_lots (lot_date, item_id, description, color, base_qty, uom, notes, created_by)
      values (d, (p ->> 'item')::bigint, p ->> 'description', p ->> 'color', q, p ->> 'uom', coalesce(p ->> 'note', 'Opening stock'), p_by) returning id into v_lot;
    insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, reason, note, created_by)
      values (d, v_lot, (p ->> 'stage')::bigint, (p ->> 'style')::bigint, p ->> 'uom', q, 'store', (p ->> 'store')::bigint, 'opening', p ->> 'note', p_by);
  elsif kind = 'transfer' then
    insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, reason, note, created_by)
      values (d, v_lot, (p ->> 'stage')::bigint, (p ->> 'style')::bigint, p ->> 'uom', -q, 'store', (p ->> 'from')::bigint, 'transfer', p ->> 'note', p_by),
             (d, v_lot, (p ->> 'stage')::bigint, (p ->> 'style')::bigint, p ->> 'uom', q, 'store', (p ->> 'to')::bigint, 'transfer', p ->> 'note', p_by);
  else
    insert into public.mfg_stock_moves (move_date, lot_id, stage_id, style_id, uom, qty, loc, store_id, order_id, reason, note, created_by)
      values (d, v_lot, (p ->> 'stage')::bigint, (p ->> 'style')::bigint, p ->> 'uom', case when kind = 'adjust' then q else -abs(q) end, 'store', (p ->> 'store')::bigint, (p ->> 'order')::bigint, kind, p ->> 'note', p_by);
  end if;
end $$;

-- Checks the request, then either does it now or queues it for approval. Returns 'done' or 'pending'.
create function private.mfg_stock_submit(kind text, p jsonb) returns text language plpgsql security definer set search_path to '' as $$
declare q numeric := (p ->> 'qty')::numeric;
begin
  if not private.mfg_flag('stock') then raise exception 'You do not have the right to change stock.'; end if;
  if q is null or q = 0 or (kind <> 'adjust' and q < 0) then raise exception 'Enter a quantity above zero.'; end if;
  if kind = 'transfer' and (p ->> 'from') is not distinct from (p ->> 'to') then raise exception 'Choose two different stores.'; end if;
  if kind in ('remove','return','adjust') and coalesce(trim(p ->> 'note'), '') = '' then raise exception 'Give a reason.'; end if;
  if kind = 'opening' and coalesce(trim(p ->> 'description'), '') = '' then raise exception 'Name the material.'; end if;
  if coalesce((select (s.value)::text = 'true' from public.mfg_settings s where s.key = 'stock_approval'), false) then
    insert into public.mfg_stock_requests (kind, payload) values (kind, p);
    return 'pending';
  end if;
  perform private.mfg_stock_apply(kind, p, (select auth.uid()));
  return 'done';
end $$;

drop function public.mfg_stock_transfer(bigint,bigint,bigint,text,bigint,bigint,numeric,date,text);
drop function public.mfg_stock_adjust(text,bigint,bigint,bigint,text,bigint,numeric,date,text,bigint);
drop function public.mfg_opening_stock(text,text,bigint,numeric,text,bigint,bigint,bigint,date,text);
-- One door for every stock change made by hand. p_kind: transfer | remove | return | adjust | opening.
create function public.mfg_stock_change(p_kind text, p jsonb) returns text language plpgsql security definer set search_path to '' as $$
begin
  if p_kind not in ('transfer','remove','return','adjust','opening') then raise exception 'Unknown stock action.'; end if;
  return private.mfg_stock_submit(p_kind, p);
end $$;
create function public.mfg_stock_decide(p_id bigint, p_ok boolean, p_note text) returns void language plpgsql security definer set search_path to '' as $$
declare r public.mfg_stock_requests;
begin
  if not private.mfg_can('approve', 'stock') then raise exception 'You do not have the right to approve stock changes.'; end if;
  select * into r from public.mfg_stock_requests x where x.id = p_id for update;
  if r.id is null or r.status <> 'pending' then raise exception 'This request has already been decided.'; end if;
  if p_ok and not private.mfg_self_ok(r.created_by) then raise exception 'The person who asked for a stock change cannot approve it.'; end if;
  if not p_ok and coalesce(trim(p_note), '') = '' then raise exception 'Give a reason for rejecting.'; end if;
  if p_ok then perform private.mfg_stock_apply(r.kind, r.payload, r.created_by); end if;
  update public.mfg_stock_requests set status = case when p_ok then 'approved' else 'rejected' end, decided_by = (select auth.uid()), decided_at = now(), decision_note = p_note where id = p_id;
end $$;
revoke all on function public.mfg_stock_change(text, jsonb) from public, anon;
revoke all on function public.mfg_stock_decide(bigint, boolean, text) from public, anon;
grant execute on function public.mfg_stock_change(text, jsonb) to authenticated;
grant execute on function public.mfg_stock_decide(bigint, boolean, text) to authenticated;

-- Saved reports from the report builder.
create table public.mfg_reports (
  id bigint generated always as identity primary key,
  name text not null,
  config jsonb not null,
  shared boolean not null default false,
  created_by uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.mfg_reports enable row level security;
revoke all on public.mfg_reports from anon, public;
grant select, insert, update, delete on public.mfg_reports to authenticated;
create policy mfg_reports_read on public.mfg_reports for select to authenticated using ((select private.mfg_is_active()) and (shared or created_by = (select auth.uid())));
create policy mfg_reports_ins on public.mfg_reports for insert to authenticated with check ((select private.mfg_is_active()) and created_by = (select auth.uid()));
create policy mfg_reports_upd on public.mfg_reports for update to authenticated using (created_by = (select auth.uid()) or (select private.mfg_is_admin())) with check (created_by = (select auth.uid()) or (select private.mfg_is_admin()));
create policy mfg_reports_del on public.mfg_reports for delete to authenticated using (created_by = (select auth.uid()) or (select private.mfg_is_admin()));
create trigger mfg_reports_touch before update on public.mfg_reports for each row execute function private.mfg_touch();

-- 004 (applied as mfg_no_auto_debit_note_on_po): purchases arrive in parts, so a short final receipt on a PO does not raise a
-- debit note by itself, and a closed PO can be reopened. Done by patching the two functions in place:
--   private.mfg_grn_approved(): the debit note is raised only when o.doc_type <> 'po'.
--   private.mfg_guard_order():  ('closed','approved') is allowed for doc_type 'po' only.

-- 005 (applied as mfg_colour_on_receipts_and_stock): one order line can come back in several colours. Adds color to
-- mfg_grn_lines (one row per colour, unique per receipt + line + colour), mfg_order_lines and mfg_stock_moves; the stock
-- balance view groups by colour; issues, receipts, write-offs and transfers carry it.

-- 006 (applied as mfg_gate_entry_and_po_receipt_limit): mfg_grns.gate_entry_no, and private.mfg_grn_limit(), a trigger that
-- stops receipts against a purchase order adding up to more than was ordered (checked on send for approval and on approval).
