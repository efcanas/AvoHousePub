
-- Recordatorios de gastos recurrentes; no crean ni liquidan movimientos financieros.
create table private.finance_recurring_reminder_log (
  rule_id uuid not null references public.finance_recurring_rules(id) on delete cascade,
  due_date date not null,
  days_before smallint not null check (days_before in (0,1)),
  queued_at timestamptz not null default now(),
  request_id bigint,
  http_status integer,
  dispatch_state text not null default 'queued' check (dispatch_state in ('queued','accepted','failed','unknown')),
  checked_at timestamptz,
  primary key(rule_id,due_date,days_before)
);
alter table private.finance_recurring_reminder_log enable row level security;
revoke all on private.finance_recurring_reminder_log from public,anon,authenticated,service_role;

create function private.finance_recurring_reminder_candidates(p_today date)
returns table(rule_id uuid,due_date date,days_before smallint,title text)
language sql stable set search_path=pg_catalog,public
as $fn$
  select r.id,r.next_date,(r.next_date-p_today)::smallint,r.title
  from public.finance_recurring_rules r
  where r.is_active and r.transaction_type='expense' and r.next_date is not null
    and r.next_date>=r.start_date and (r.end_date is null or r.next_date<=r.end_date)
    and r.next_date-p_today in (0,1)
    and not exists (
      select 1 from private.finance_recurring_reminder_log l
      where l.rule_id=r.id and l.due_date=r.next_date and l.days_before=r.next_date-p_today
    );
$fn$;
revoke all on function private.finance_recurring_reminder_candidates(date) from public,anon,authenticated,service_role;

create function private.finance_dispatch_recurring_reminders()
returns integer
language plpgsql set search_path=pg_catalog,public
as $fn$
declare
  v_local timestamp := clock_timestamp() at time zone 'America/Bogota';
  v_url text;
  v_secret text;
  v_candidate record;
  v_request bigint;
  v_queued integer := 0;
begin
  if not pg_try_advisory_xact_lock(hashtextextended('finance_dispatch_recurring_reminders',0)) then return 0; end if;
  -- Persistir respuesta HTTP antes de que pg_net purgue su historial temporal.
  update private.finance_recurring_reminder_log l
  set http_status=h.status_code,
      dispatch_state=case when not coalesce(h.timed_out,false) and h.error_msg is null
                            and h.status_code between 200 and 299 then 'accepted'
                          else 'failed' end,
      checked_at=clock_timestamp()
  from net._http_response h where h.id=l.request_id and l.dispatch_state='queued';
  update private.finance_recurring_reminder_log
  set dispatch_state='unknown',checked_at=clock_timestamp()
  where dispatch_state='queued' and queued_at<clock_timestamp()-interval '6 hours';

  if v_local::time < time '08:00' then return 0; end if;
  if not exists(select 1 from private.finance_recurring_reminder_candidates(v_local::date)) then return 0; end if;
  if not exists(select 1 from public.ah_admin_push_subscriptions) then return 0; end if;
  select decrypted_secret into v_url from vault.decrypted_secrets where name='ah_push_project_url' limit 1;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name='ah_push_webhook_secret' limit 1;
  if nullif(v_url,'') is null or nullif(v_secret,'') is null then
    raise exception 'Configuración privada de notificaciones no disponible.';
  end if;
  for v_candidate in select * from private.finance_recurring_reminder_candidates(v_local::date)
  loop
    -- El bloqueo de la fila evita encolar si se atendió o desactivó en paralelo.
    perform 1 from public.finance_recurring_rules r
    where r.id=v_candidate.rule_id and r.is_active and r.transaction_type='expense'
      and r.next_date=v_candidate.due_date and r.next_date>=r.start_date
      and (r.end_date is null or r.next_date<=r.end_date)
    for update;
    if not found then continue; end if;
    insert into private.finance_recurring_reminder_log(rule_id,due_date,days_before)
    values(v_candidate.rule_id,v_candidate.due_date,v_candidate.days_before)
    on conflict do nothing;
    if not found then continue; end if;
    select net.http_post(
      url := rtrim(v_url,'/')||'/functions/v1/admin-push',
      headers := jsonb_build_object('Content-Type','application/json','x-ah-push-secret',v_secret),
      body := jsonb_build_object(
        'action','dispatch','event_type','finance_recurring_due',
        'title',case when v_candidate.days_before=1 then 'AH · Pago previsto mañana' else 'AH · Pago previsto hoy' end,
        'body',left(v_candidate.title,160)||' · '||to_char(v_candidate.due_date,'DD/MM/YYYY')||'. Revisa Finanzas.',
        'url','/cuenta/finanzas/index.html#dashboardObligations',
        'tag','ah-fin-'||v_candidate.rule_id::text||'-'||v_candidate.due_date::text||'-'||v_candidate.days_before::text
      ),
      timeout_milliseconds := 10000
    ) into v_request;
    update private.finance_recurring_reminder_log set request_id=v_request
    where rule_id=v_candidate.rule_id and due_date=v_candidate.due_date and days_before=v_candidate.days_before;
    v_queued := v_queued+1;
  end loop;
  return v_queued;
end;
$fn$;
revoke all on function private.finance_dispatch_recurring_reminders() from public,anon,authenticated,service_role;

-- Cada 15 minutos; solo encola a partir de las 08:00 de Colombia.
select cron.schedule('avohouse_finance_recurring_reminders','*/15 * * * *',
  'select private.finance_dispatch_recurring_reminders();');
