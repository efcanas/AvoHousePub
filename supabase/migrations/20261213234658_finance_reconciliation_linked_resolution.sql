-- Preserve the original counted difference; link the ledger movement that resolves it.
alter table public.finance_reconciliations
  add column if not exists resolution_transaction_id uuid references public.finance_transactions(id) on delete restrict,
  add column if not exists resolution_kind text;
alter table public.finance_reconciliations
  add constraint finance_reconciliations_resolution_kind_check check (
    (resolution_transaction_id is null and resolution_kind is null)
    or (resolution_transaction_id is not null and resolution_kind in ('adjustment','explained') and status='reconciled')
  ),
  add constraint finance_reconciliations_resolution_transaction_key unique(resolution_transaction_id);

-- Date-based book balance, with the same sign conventions as the existing view.
create or replace function public.finance_reconciliation_balance_at(p_account_id uuid,p_date date)
returns numeric
language plpgsql stable security invoker
set search_path to 'pg_catalog','public'
as $$
declare a public.finance_accounts%rowtype; bal numeric; sign_factor integer;
begin
 if auth.uid() is null or not exists(select 1 from public.admin_users where user_id=auth.uid()) then
   raise exception 'Acceso no autorizado' using errcode='42501';
 end if;
 select * into strict a from public.finance_accounts where id=p_account_id;
 if p_date is null or p_date<a.opening_date or p_date>(now() at time zone 'America/Bogota')::date then
   raise exception 'Fecha de corte fuera del período de la cuenta';
 end if;
 sign_factor:=case when a.account_type in ('credit_card','loan','other_liability') then -1 else 1 end;
 select a.opening_balance + sign_factor * (
   coalesce((select sum(case when t.transaction_type in ('income','receivable_collection','adjustment_income') then t.amount else -t.amount end)
     from public.finance_transactions t where t.account_id=a.id and t.status='confirmed' and t.transaction_date<=p_date),0)
   + coalesce((select sum(case when t.to_account_id=a.id then t.amount else -t.amount end)
     from public.finance_transfers t where (t.from_account_id=a.id or t.to_account_id=a.id) and t.status='confirmed' and t.transfer_date<=p_date),0)
 ) into bal;
 return round(bal,2);
end $$;

-- Admin-only, invoker-rights RPC. The original book and counted balances are immutable
-- by this procedure. The reconciliation row lock and unique link prevent duplicate applications.
create or replace function public.finance_resolve_reconciliation(
 p_reconciliation_id uuid,p_category_id uuid,p_tag_id uuid,p_description text,p_notes text,p_explained boolean
) returns uuid
language plpgsql security invoker
set search_path to 'pg_catalog','public'
set lock_timeout to '5s'
as $$
declare r public.finance_reconciliations%rowtype; a public.finance_accounts%rowtype;
 c public.finance_categories%rowtype; actor uuid:=auth.uid(); tx uuid; v_income boolean; v_type text; v_direction text;
begin
 if actor is null or not exists(select 1 from public.admin_users where user_id=actor) then
   raise exception 'Acceso no autorizado' using errcode='42501';
 end if;
 -- Serialize reconciliation writes with other ledger changes while checking the historic balance.
 lock table public.finance_transactions,public.finance_transfers in share row exclusive mode;
 select * into strict r from public.finance_reconciliations where id=p_reconciliation_id for update;
 if r.status='reconciled' and r.resolution_transaction_id is not null then return r.resolution_transaction_id; end if;
 if r.status<>'needs_review' or r.difference=0 or r.resolution_transaction_id is not null then raise exception 'Conciliación no pendiente'; end if;
 select * into strict a from public.finance_accounts where id=r.account_id and is_active for update;
 if public.finance_reconciliation_balance_at(a.id,r.period_end)<>r.book_balance then
   raise exception 'El saldo del corte cambió. Revise los movimientos antes de conciliar; no se aplicó ningún ajuste.';
 end if;
 v_income:=case when a.account_type in ('credit_card','loan','other_liability') then r.difference<0 else r.difference>0 end;
 v_direction:=case when v_income then 'income' else 'expense' end;
 select * into strict c from public.finance_categories where id=p_category_id and is_active and direction=v_direction;
 if p_explained is null or nullif(btrim(p_description),'') is null or char_length(btrim(p_description))>240 or nullif(btrim(p_notes),'') is null or char_length(p_notes)>1500 then raise exception 'Indique concepto y justificación válidos'; end if;
 if not exists(select 1 from public.finance_tags where id=p_tag_id) then raise exception 'Seleccione el destino del movimiento'; end if;
 v_type:=case when p_explained then v_direction else 'adjustment_'||v_direction end;
 insert into public.finance_transactions(transaction_date,transaction_type,account_id,category_id,amount,currency_code,description,payment_method,reference_number,source,has_invoice,status,notes,created_by)
 values(r.period_end,v_type,a.id,c.id,abs(r.difference),a.currency_code,btrim(p_description),case when a.account_type='cash' then 'cash' else 'other' end,'CONC-'||r.id::text,case when p_explained then 'manual' else 'adjustment' end,false,'confirmed',btrim(p_notes),actor)
 returning id into tx;
 insert into public.finance_transaction_tags(transaction_id,tag_id) values(tx,p_tag_id);
 if public.finance_reconciliation_balance_at(a.id,r.period_end)<>r.statement_balance then raise exception 'No coincide el saldo conciliado'; end if;
 update public.finance_reconciliations set status='reconciled',resolution_transaction_id=tx,resolution_kind=case when p_explained then 'explained' else 'adjustment' end,confirmed_by=actor,confirmed_at=now(),updated_by=actor,notes=concat_ws(E'\n',nullif(notes,''),btrim(p_notes)) where id=r.id;
 return tx;
end $$;

revoke all on function public.finance_reconciliation_balance_at(uuid,date) from public,anon;
revoke all on function public.finance_resolve_reconciliation(uuid,uuid,uuid,text,text,boolean) from public,anon;
grant execute on function public.finance_reconciliation_balance_at(uuid,date) to authenticated;
grant execute on function public.finance_resolve_reconciliation(uuid,uuid,uuid,text,text,boolean) to authenticated;

-- Validate linked movement against the original difference; do not allow a linked
-- movement to be silently voided or altered in a way that invalidates reconciliation.
create or replace function public.finance_validate_reconciliation_link()
returns trigger language plpgsql security invoker
set search_path to 'pg_catalog','public' as $$
declare t public.finance_transactions%rowtype; liability boolean; effect numeric;
begin
 if new.resolution_transaction_id is null then
   if new.status='reconciled' and new.statement_balance<>new.book_balance then raise exception 'La diferencia requiere un movimiento vinculado'; end if;
   return new;
 end if;
 select * into strict t from public.finance_transactions where id=new.resolution_transaction_id for share;
 select account_type in ('credit_card','loan','other_liability') into strict liability from public.finance_accounts where id=new.account_id;
 effect:=case when t.transaction_type in ('income','adjustment_income','receivable_collection') then t.amount else -t.amount end * case when liability then -1 else 1 end;
 if t.status<>'confirmed' or t.account_id<>new.account_id or t.transaction_date>new.period_end or effect<>new.statement_balance-new.book_balance
 or (new.resolution_kind='adjustment' and t.transaction_type not in ('adjustment_income','adjustment_expense'))
 or (new.resolution_kind='explained' and t.transaction_type not in ('income','expense')) then
   raise exception 'Movimiento vinculado incompatible con la conciliación';
 end if;
 return new;
end $$;
create trigger finance_reconciliation_validate_link before insert or update on public.finance_reconciliations
for each row execute function public.finance_validate_reconciliation_link();

create or replace function public.finance_guard_reconciled_transaction()
returns trigger language plpgsql security invoker
set search_path to 'pg_catalog','public' as $$
begin
 if (new.status,new.account_id,new.transaction_date,new.amount,new.transaction_type) is distinct from (old.status,old.account_id,old.transaction_date,old.amount,old.transaction_type)
 and exists(select 1 from public.finance_reconciliations where resolution_transaction_id=old.id and status='reconciled') then
   raise exception 'Movimiento vinculado a una conciliación: revise la conciliación antes de modificarlo';
 end if;
 return new;
end $$;
create trigger finance_guard_reconciled_transaction before update on public.finance_transactions
for each row execute function public.finance_guard_reconciled_transaction();
revoke all on function public.finance_validate_reconciliation_link() from public,anon,authenticated;
revoke all on function public.finance_guard_reconciled_transaction() from public,anon,authenticated;

