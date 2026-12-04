-- Finanzas AvoHouse: ledger independiente, cuentas, obligaciones y conciliacion.
-- No se crean saldos ni movimientos iniciales; las cuentas y los indicadores parten de cero.

create table public.finance_accounts (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 100),
  account_type text not null check (account_type in ('cash','bank','savings','digital_wallet','credit_card','loan','other_asset','other_liability')),
  institution text,
  currency_code text not null default 'COP' check (currency_code ~ '^[A-Z]{3}$'),
  opening_balance numeric(16,2) not null default 0 check (opening_balance >= 0),
  opening_date date,
  credit_limit numeric(16,2) not null default 0 check (credit_limit >= 0),
  statement_close_day smallint check (statement_close_day between 1 and 31),
  payment_due_day smallint check (payment_due_day between 1 and 31),
  account_reference text,
  notes text,
  is_active boolean not null default true,
  display_order integer not null default 0,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.finance_categories (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 100),
  direction text not null check (direction in ('income','expense')),
  parent_id uuid references public.finance_categories(id) on delete restrict,
  icon text,
  color text,
  notes text,
  is_active boolean not null default true,
  display_order integer not null default 0,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (direction, name, parent_id)
);

create table public.finance_parties (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 160),
  party_type text not null default 'other' check (party_type in ('supplier','customer','employee','service_provider','lender','other')),
  document_type text,
  document_number text,
  email text,
  phone text,
  address text,
  notes text,
  is_active boolean not null default true,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index finance_parties_name_idx on public.finance_parties (lower(name));

create table public.finance_payables (
  id uuid primary key default gen_random_uuid(),
  party_id uuid references public.finance_parties(id) on delete restrict,
  party_name text not null check (char_length(btrim(party_name)) between 1 and 160),
  category_id uuid references public.finance_categories(id) on delete restrict,
  invoice_number text,
  issue_date date not null default (now() at time zone 'America/Bogota')::date,
  due_date date,
  amount numeric(16,2) not null check (amount > 0),
  currency_code text not null default 'COP' check (currency_code ~ '^[A-Z]{3}$'),
  description text not null check (char_length(btrim(description)) between 1 and 240),
  source text not null default 'manual' check (source in ('manual','email_invoice','informal','opening_balance')),
  document_path text,
  notes text,
  status text not null default 'open' check (status in ('open','cancelled')),
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index finance_payables_due_idx on public.finance_payables (due_date) where status='open';
create index finance_payables_party_idx on public.finance_payables (party_id);

create table public.finance_receivables (
  id uuid primary key default gen_random_uuid(),
  party_id uuid references public.finance_parties(id) on delete restrict,
  party_name text not null check (char_length(btrim(party_name)) between 1 and 160),
  category_id uuid references public.finance_categories(id) on delete restrict,
  reference_number text,
  issue_date date not null default (now() at time zone 'America/Bogota')::date,
  due_date date,
  amount numeric(16,2) not null check (amount > 0),
  currency_code text not null default 'COP' check (currency_code ~ '^[A-Z]{3}$'),
  description text not null check (char_length(btrim(description)) between 1 and 240),
  source text not null default 'manual' check (source in ('manual','email_invoice','informal','opening_balance')),
  document_path text,
  notes text,
  status text not null default 'open' check (status in ('open','cancelled')),
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index finance_receivables_due_idx on public.finance_receivables (due_date) where status='open';
create index finance_receivables_party_idx on public.finance_receivables (party_id);

create table public.finance_transactions (
  id uuid primary key default gen_random_uuid(),
  transaction_date date not null default (now() at time zone 'America/Bogota')::date,
  transaction_type text not null check (transaction_type in ('income','expense','payable_payment','receivable_collection','adjustment_income','adjustment_expense')),
  account_id uuid not null references public.finance_accounts(id) on delete restrict,
  category_id uuid references public.finance_categories(id) on delete restrict,
  party_id uuid references public.finance_parties(id) on delete restrict,
  payable_id uuid references public.finance_payables(id) on delete restrict,
  receivable_id uuid references public.finance_receivables(id) on delete restrict,
  amount numeric(16,2) not null check (amount > 0),
  currency_code text not null default 'COP' check (currency_code ~ '^[A-Z]{3}$'),
  description text not null check (char_length(btrim(description)) between 1 and 240),
  payment_method text check (payment_method in ('cash','transfer','debit_card','credit_card','digital_wallet','other')),
  reference_number text,
  source text not null default 'manual' check (source in ('manual','informal','email_invoice','bank_statement','opening_balance','adjustment')),
  has_invoice boolean not null default false,
  document_path text,
  notes text,
  status text not null default 'confirmed' check (status in ('confirmed','voided')),
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint finance_transaction_links_check check (
    (transaction_type in ('income','expense','adjustment_income','adjustment_expense') and category_id is not null and payable_id is null and receivable_id is null)
    or (transaction_type='payable_payment' and category_id is null and payable_id is not null and receivable_id is null)
    or (transaction_type='receivable_collection' and category_id is null and payable_id is null and receivable_id is not null)
  )
);
create index finance_transactions_date_idx on public.finance_transactions (transaction_date desc);
create index finance_transactions_account_idx on public.finance_transactions (account_id, transaction_date desc);
create index finance_transactions_category_idx on public.finance_transactions (category_id, transaction_date desc);
create index finance_transactions_payable_idx on public.finance_transactions (payable_id) where payable_id is not null;
create index finance_transactions_receivable_idx on public.finance_transactions (receivable_id) where receivable_id is not null;

create table public.finance_transfers (
  id uuid primary key default gen_random_uuid(),
  transfer_date date not null default (now() at time zone 'America/Bogota')::date,
  from_account_id uuid not null references public.finance_accounts(id) on delete restrict,
  to_account_id uuid not null references public.finance_accounts(id) on delete restrict,
  amount numeric(16,2) not null check (amount > 0),
  reference_number text,
  description text not null default 'Transferencia entre cuentas' check (char_length(btrim(description)) between 1 and 240),
  source text not null default 'manual' check (source in ('manual','bank_statement','adjustment')),
  status text not null default 'confirmed' check (status in ('confirmed','voided')),
  notes text,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint finance_transfer_distinct_accounts check (from_account_id <> to_account_id)
);
create index finance_transfers_date_idx on public.finance_transfers (transfer_date desc);

create table public.finance_reconciliations (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.finance_accounts(id) on delete restrict,
  period_start date,
  period_end date not null,
  book_balance numeric(16,2) not null default 0,
  statement_balance numeric(16,2) not null default 0,
  difference numeric(16,2) generated always as (statement_balance - book_balance) stored,
  status text not null default 'draft' check (status in ('draft','reconciled','needs_review')),
  notes text,
  confirmed_by uuid references auth.users(id) on delete set null,
  confirmed_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint finance_reconciliation_period check (period_start is null or period_start <= period_end)
);
create index finance_reconciliations_account_idx on public.finance_reconciliations (account_id, period_end desc);

create table public.finance_budgets (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 120),
  period_type text not null default 'monthly' check (period_type in ('monthly','quarterly','annual','custom')),
  start_date date not null,
  end_date date not null,
  amount numeric(16,2) not null default 0 check (amount >= 0),
  notes text,
  is_active boolean not null default true,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint finance_budget_period check (start_date <= end_date)
);
create table public.finance_budget_lines (
  id uuid primary key default gen_random_uuid(),
  budget_id uuid not null references public.finance_budgets(id) on delete cascade,
  category_id uuid not null references public.finance_categories(id) on delete restrict,
  amount numeric(16,2) not null default 0 check (amount >= 0),
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (budget_id, category_id)
);

create table public.finance_recurring_rules (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(btrim(title)) between 1 and 160),
  transaction_type text not null check (transaction_type in ('income','expense','transfer')),
  amount numeric(16,2) not null default 0 check (amount >= 0),
  frequency text not null check (frequency in ('weekly','monthly','quarterly','annual')),
  start_date date not null,
  next_date date,
  end_date date,
  account_id uuid references public.finance_accounts(id) on delete restrict,
  category_id uuid references public.finance_categories(id) on delete restrict,
  party_id uuid references public.finance_parties(id) on delete restrict,
  notes text,
  is_active boolean not null default false,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint finance_recurring_dates check (end_date is null or end_date >= start_date)
);

create table public.finance_documents (
  id uuid primary key default gen_random_uuid(),
  record_type text not null check (record_type in ('transaction','payable','receivable','reconciliation','other')),
  record_id uuid,
  storage_path text not null unique,
  file_name text not null,
  content_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  document_date date,
  notes text,
  uploaded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.finance_tags (
  id uuid primary key default gen_random_uuid(),
  name text not null unique check (char_length(btrim(name)) between 1 and 60),
  color text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table public.finance_transaction_tags (
  transaction_id uuid not null references public.finance_transactions(id) on delete cascade,
  tag_id uuid not null references public.finance_tags(id) on delete restrict,
  created_at timestamptz not null default now(),
  primary key (transaction_id, tag_id)
);

create table public.finance_audit_log (
  id bigint generated always as identity primary key,
  table_name text not null,
  record_id uuid,
  action text not null check (action in ('INSERT','UPDATE','DELETE')),
  old_data jsonb,
  new_data jsonb,
  changed_by uuid references auth.users(id) on delete set null,
  changed_at timestamptz not null default now()
);
create index finance_audit_log_record_idx on public.finance_audit_log (table_name, record_id, changed_at desc);

create or replace function public.finance_touch_updated_at()
returns trigger language plpgsql set search_path = pg_catalog, public
as $$ begin new.updated_at := now(); return new; end; $$;

create or replace function public.finance_audit_row()
returns trigger language plpgsql security definer set search_path = pg_catalog, public
as $$
declare v_old jsonb; v_new jsonb; v_id uuid;
begin
  if tg_op <> 'INSERT' then v_old := to_jsonb(old); v_id := nullif(v_old->>'id','')::uuid; end if;
  if tg_op <> 'DELETE' then v_new := to_jsonb(new); v_id := nullif(v_new->>'id','')::uuid; end if;
  insert into public.finance_audit_log(table_name,record_id,action,old_data,new_data,changed_by)
  values (tg_table_name,v_id,tg_op,v_old,v_new,auth.uid());
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.finance_audit_row() from public, anon, authenticated;

create or replace function public.finance_validate_transaction()
returns trigger language plpgsql set search_path = pg_catalog, public
as $$
declare v_direction text; v_account_type text; v_obligation_amount numeric(16,2); v_paid numeric(16,2);
begin
  select direction into v_direction from public.finance_categories where id=new.category_id;
  if new.transaction_type in ('income','adjustment_income') and v_direction is distinct from 'income' then raise exception 'Selecciona una categoría de ingresos.'; end if;
  if new.transaction_type in ('expense','adjustment_expense') and v_direction is distinct from 'expense' then raise exception 'Selecciona una categoría de gastos.'; end if;
  select account_type into v_account_type from public.finance_accounts where id=new.account_id;
  if v_account_type is null then raise exception 'La cuenta financiera seleccionada no existe.'; end if;
  if new.transaction_type='payable_payment' then
    select amount into v_obligation_amount from public.finance_payables where id=new.payable_id and status='open' for update;
    if v_obligation_amount is null then raise exception 'La cuenta por pagar no existe o está cancelada.'; end if;
    select coalesce(sum(amount),0) into v_paid from public.finance_transactions
    where payable_id=new.payable_id and transaction_type='payable_payment' and status='confirmed' and id is distinct from new.id;
    if new.status='confirmed' and v_paid+new.amount>v_obligation_amount+0.01 then raise exception 'El pago supera el saldo pendiente de la obligación.'; end if;
  elsif new.transaction_type='receivable_collection' then
    select amount into v_obligation_amount from public.finance_receivables where id=new.receivable_id and status='open' for update;
    if v_obligation_amount is null then raise exception 'La cuenta por cobrar no existe o está cancelada.'; end if;
    select coalesce(sum(amount),0) into v_paid from public.finance_transactions
    where receivable_id=new.receivable_id and transaction_type='receivable_collection' and status='confirmed' and id is distinct from new.id;
    if new.status='confirmed' and v_paid+new.amount>v_obligation_amount+0.01 then raise exception 'El recaudo supera el saldo pendiente de la cuenta por cobrar.'; end if;
  end if;
  return new;
end;
$$;

create or replace function public.finance_validate_obligation_category()
returns trigger language plpgsql set search_path = pg_catalog, public
as $$
declare v_direction text;
begin
  if new.category_id is not null then
    select direction into v_direction from public.finance_categories where id=new.category_id;
    if tg_table_name='finance_payables' and v_direction is distinct from 'expense' then raise exception 'La categoría de una cuenta por pagar debe ser de gastos.'; end if;
    if tg_table_name='finance_receivables' and v_direction is distinct from 'income' then raise exception 'La categoría de una cuenta por cobrar debe ser de ingresos.'; end if;
  end if;
  return new;
end;
$$;

create trigger finance_transactions_validate before insert or update on public.finance_transactions for each row execute function public.finance_validate_transaction();
create trigger finance_payables_validate_category before insert or update on public.finance_payables for each row execute function public.finance_validate_obligation_category();
create trigger finance_receivables_validate_category before insert or update on public.finance_receivables for each row execute function public.finance_validate_obligation_category();

do $$
declare t text;
begin
  foreach t in array array['finance_accounts','finance_categories','finance_parties','finance_payables','finance_receivables','finance_transactions','finance_transfers','finance_reconciliations','finance_budgets','finance_budget_lines','finance_recurring_rules','finance_tags'] loop
    execute format('create trigger %I before update on public.%I for each row execute function public.finance_touch_updated_at()',t||'_touch',t);
    execute format('create trigger %I after insert or update on public.%I for each row execute function public.finance_audit_row()',t||'_audit',t);
  end loop;
end $$;

create or replace view public.finance_account_balances with (security_invoker = true) as
select a.id,a.name,a.account_type,a.currency_code,a.opening_balance,a.opening_date,a.credit_limit,a.is_active,a.display_order,a.created_at,a.updated_at,
 (a.account_type in ('credit_card','loan','other_liability')) as is_liability,
 (a.opening_balance+coalesce(tx.net_amount,0)+coalesce(tr.net_amount,0))::numeric(16,2) as current_balance
from public.finance_accounts a
left join lateral (
 select sum(case
  when a.account_type in ('credit_card','loan','other_liability') then
   case when t.transaction_type in ('expense','payable_payment','adjustment_expense') then t.amount when t.transaction_type in ('income','receivable_collection','adjustment_income') then -t.amount else 0 end
  else
   case when t.transaction_type in ('income','receivable_collection','adjustment_income') then t.amount when t.transaction_type in ('expense','payable_payment','adjustment_expense') then -t.amount else 0 end
 end) as net_amount
 from public.finance_transactions t where t.account_id=a.id and t.status='confirmed'
) tx on true
left join lateral (
 select sum(case
  when a.account_type in ('credit_card','loan','other_liability') then case when f.to_account_id=a.id then -f.amount when f.from_account_id=a.id then f.amount else 0 end
  else case when f.to_account_id=a.id then f.amount when f.from_account_id=a.id then -f.amount else 0 end
 end) as net_amount
 from public.finance_transfers f where (f.from_account_id=a.id or f.to_account_id=a.id) and f.status='confirmed'
) tr on true;

create or replace view public.finance_payables_status with (security_invoker = true) as
select p.*,coalesce(x.paid_amount,0)::numeric(16,2) as paid_amount,
 greatest(p.amount-coalesce(x.paid_amount,0),0)::numeric(16,2) as outstanding_amount,
 case when p.status='cancelled' then 'cancelled' when p.amount-coalesce(x.paid_amount,0)<=0.01 then 'paid'
 when coalesce(x.paid_amount,0)>0 then 'partially_paid'
 when p.due_date is not null and p.due_date<(now() at time zone 'America/Bogota')::date then 'overdue' else 'open' end as payment_status
from public.finance_payables p
left join lateral (select sum(t.amount) as paid_amount from public.finance_transactions t where t.payable_id=p.id and t.transaction_type='payable_payment' and t.status='confirmed') x on true;

create or replace view public.finance_receivables_status with (security_invoker = true) as
select r.*,coalesce(x.collected_amount,0)::numeric(16,2) as collected_amount,
 greatest(r.amount-coalesce(x.collected_amount,0),0)::numeric(16,2) as outstanding_amount,
 case when r.status='cancelled' then 'cancelled' when r.amount-coalesce(x.collected_amount,0)<=0.01 then 'collected'
 when coalesce(x.collected_amount,0)>0 then 'partially_collected'
 when r.due_date is not null and r.due_date<(now() at time zone 'America/Bogota')::date then 'overdue' else 'open' end as collection_status
from public.finance_receivables r
left join lateral (select sum(t.amount) as collected_amount from public.finance_transactions t where t.receivable_id=r.id and t.transaction_type='receivable_collection' and t.status='confirmed') x on true;

do $$
declare t text;
begin
  foreach t in array array['finance_accounts','finance_categories','finance_parties','finance_payables','finance_receivables','finance_transactions','finance_transfers','finance_reconciliations','finance_budgets','finance_budget_lines','finance_recurring_rules','finance_documents','finance_tags','finance_transaction_tags','finance_audit_log'] loop
    execute format('alter table public.%I enable row level security',t);
    if t <> 'finance_audit_log' then
      execute format('grant select, insert, update on public.%I to authenticated',t);
      execute format('create policy %I on public.%I for all to authenticated using (exists (select 1 from public.admin_users a where a.user_id=(select auth.uid()))) with check (exists (select 1 from public.admin_users a where a.user_id=(select auth.uid())))',t||'_admin_access',t);
    else
      execute 'grant select on public.finance_audit_log to authenticated';
      execute 'create policy finance_audit_log_admin_read on public.finance_audit_log for select to authenticated using (exists (select 1 from public.admin_users a where a.user_id=(select auth.uid())))';
    end if;
  end loop;
end $$;

grant select on public.finance_account_balances to authenticated;
grant select on public.finance_payables_status to authenticated;
grant select on public.finance_receivables_status to authenticated;

insert into storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
values ('finance-documents','finance-documents',false,15728640,array['application/pdf','image/jpeg','image/png','image/webp','text/xml','application/xml','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','text/plain'])
on conflict (id) do nothing;

create policy finance_documents_storage_admin_access on storage.objects for all to authenticated
using (bucket_id='finance-documents' and exists (select 1 from public.admin_users a where a.user_id=(select auth.uid())))
with check (bucket_id='finance-documents' and exists (select 1 from public.admin_users a where a.user_id=(select auth.uid())));
