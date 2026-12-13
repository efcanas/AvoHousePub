-- Reconcile only the outstanding quantities of active, incompletely allocated sales.
-- A later reported purchase may support an earlier sale only if its effective date
-- is not later than the sale. Never reverse completed allocations or write to LV.
create or replace function private.avohouse_fifo_recover_shortages(
  p_receipt_number text default null,
  p_limit integer default 100
) returns jsonb
language plpgsql
security invoker
set search_path to 'pg_catalog','public'
set timezone to 'UTC'
set lock_timeout to '2s'
as $function$
declare
  v_cutoff timestamptz;
  v_receipt record;
  v_short record;
  v_layer record;
  v_remaining numeric(16,3);
  v_take numeric(16,3);
  v_missing numeric(16,3);
  v_allocated numeric(16,3);
  v_cost numeric(16,2);
  v_recovered numeric(16,3);
  v_total_recovered numeric(16,3) := 0;
  v_reviewed integer := 0;
  v_completed integer := 0;
  v_skipped integer := 0;
  v_errors integer := 0;
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'Límite de recuperación FIFO inválido';
  end if;
  select effective_date::timestamp at time zone 'America/Bogota' into v_cutoff
  from public.avohouse_inventory_fifo_config where id=1 and is_enabled;
  if v_cutoff is null then
    return jsonb_build_object('enabled',false,'units_recovered',0);
  end if;
  if not pg_try_advisory_xact_lock(hashtextextended('avohouse_fifo_recover_shortages',0)) then
    return jsonb_build_object('busy',true,'units_recovered',0);
  end if;

  for v_receipt in
    select f.receipt_number,f.source_hash,f.tracked_units,f.missing_units,r.receipt_date
    from public.avohouse_inventory_fifo_receipts f
    join public.loyverse_receipts r on r.receipt_number=f.receipt_number
    where f.status='needs_review' and f.missing_units>0
      and r.cancelled_at is null and upper(coalesce(r.receipt_type,''))='SALE'
      and r.receipt_date>=v_cutoff and r.receipt_date<=now()
      and f.receipt_date=r.receipt_date
      and f.source_hash=md5(coalesce(r.line_items::text,'')||'|'||coalesce(r.receipt_date::text,''))
      and (p_receipt_number is null or f.receipt_number=p_receipt_number)
      and exists (
        select 1
        from public.avohouse_inventory_fifo_shortages s
        join public.avohouse_inventory_fifo_layers l on l.variant_id=s.variant_id
        where s.receipt_number=f.receipt_number and s.source_hash=f.source_hash and s.reversed_at is null
          and l.quantity_remaining>0 and l.effective_at<=r.receipt_date
          and (l.source_type<>'purchase' or exists (
            select 1 from public.avohouse_inventory_purchases p
            where p.id=l.source_purchase_id and p.status='completed' and p.deleted_at is null
          ))
      )
    order by r.receipt_date,f.receipt_number
    limit p_limit
    for update of r,f skip locked
  loop
    v_reviewed := v_reviewed+1;
    v_recovered := 0;
    begin
      -- A shortage is evidence from the original recipe, not a new sale.
      -- Reject inconsistent, stale, or partially failed allocations instead of guessing.
      select coalesce(sum(s.quantity_missing),0) into v_missing
      from public.avohouse_inventory_fifo_shortages s
      where s.receipt_number=v_receipt.receipt_number and s.source_hash=v_receipt.source_hash
        and s.reversed_at is null;
      select coalesce(sum(c.quantity),0) into v_allocated
      from public.avohouse_inventory_fifo_consumptions c
      where c.receipt_number=v_receipt.receipt_number and c.source_hash=v_receipt.source_hash
        and c.reversed_at is null;
      if v_missing<>v_receipt.missing_units
        or v_allocated+v_missing<>v_receipt.tracked_units
        or exists (
          select 1 from public.avohouse_inventory_fifo_shortages s
          where s.receipt_number=v_receipt.receipt_number and s.source_hash<>v_receipt.source_hash and s.reversed_at is null
        ) or exists (
          select 1 from public.avohouse_inventory_fifo_consumptions c
          where c.receipt_number=v_receipt.receipt_number and c.source_hash<>v_receipt.source_hash and c.reversed_at is null
        ) then
        v_skipped := v_skipped+1;
        continue;
      end if;

      for v_short in
        select s.* from public.avohouse_inventory_fifo_shortages s
        where s.receipt_number=v_receipt.receipt_number and s.source_hash=v_receipt.source_hash
          and s.reversed_at is null
        order by s.variant_id,s.receipt_line_key,s.id
        for update
      loop
        v_remaining := v_short.quantity_missing;
        for v_layer in
          select l.id,l.quantity_remaining,l.unit_cost
          from public.avohouse_inventory_fifo_layers l
          where l.variant_id=v_short.variant_id and l.quantity_remaining>0
            and l.effective_at<=v_receipt.receipt_date
            and (l.source_type<>'purchase' or exists (
              select 1 from public.avohouse_inventory_purchases p
              where p.id=l.source_purchase_id and p.status='completed' and p.deleted_at is null
            ))
          order by l.effective_at,l.created_at,l.id
          for update of l
        loop
          exit when v_remaining<=0;
          v_take := least(v_remaining,v_layer.quantity_remaining);
          if v_take<=0 then continue; end if;
          insert into public.avohouse_inventory_fifo_consumptions as c
            (receipt_number,receipt_line_key,source_hash,variant_id,layer_id,quantity,unit_cost,total_cost,consumed_at)
          values
            (v_receipt.receipt_number,v_short.receipt_line_key,v_receipt.source_hash,v_short.variant_id,
             v_layer.id,v_take,v_layer.unit_cost,round(v_take*v_layer.unit_cost,2),v_receipt.receipt_date)
          on conflict(receipt_number,receipt_line_key,source_hash,variant_id,layer_id)
          do update set quantity=c.quantity+excluded.quantity,
            total_cost=round((c.quantity+excluded.quantity)*c.unit_cost,2)
          where c.reversed_at is null and c.unit_cost=excluded.unit_cost and c.consumed_at=excluded.consumed_at;
          if not found then
            raise exception 'Asignación anterior incompatible con recuperación FIFO: %',v_receipt.receipt_number;
          end if;
          update public.avohouse_inventory_fifo_layers
          set quantity_remaining=quantity_remaining-v_take
          where id=v_layer.id and quantity_remaining>=v_take;
          if not found then raise exception 'Capa FIFO modificada durante recuperación'; end if;
          v_remaining := v_remaining-v_take;
          v_recovered := v_recovered+v_take;
        end loop;

        if v_remaining=0 then
          update public.avohouse_inventory_fifo_shortages set reversed_at=now() where id=v_short.id;
        elsif v_remaining<v_short.quantity_missing then
          update public.avohouse_inventory_fifo_shortages set quantity_missing=v_remaining where id=v_short.id;
        end if;
      end loop;

      if v_recovered>0 then
        select coalesce(sum(s.quantity_missing),0) into v_missing
        from public.avohouse_inventory_fifo_shortages s
        where s.receipt_number=v_receipt.receipt_number and s.source_hash=v_receipt.source_hash and s.reversed_at is null;
        select coalesce(sum(c.quantity),0),coalesce(sum(c.total_cost),0) into v_allocated,v_cost
        from public.avohouse_inventory_fifo_consumptions c
        where c.receipt_number=v_receipt.receipt_number and c.source_hash=v_receipt.source_hash and c.reversed_at is null;
        if v_allocated+v_missing<>v_receipt.tracked_units
          or v_missing<>v_receipt.missing_units-v_recovered then
          raise exception 'Recuperación FIFO no concilia las cantidades originales';
        end if;
        update public.avohouse_inventory_fifo_receipts
        set status=case when v_missing=0 then 'processed' else 'needs_review' end,
          missing_units=v_missing,total_fifo_cost=v_cost,processed_at=now(),updated_at=now(),
          error_message=case when v_missing=0 then null else 'Una o más líneas exceden las capas FIFO disponibles.' end
        where receipt_number=v_receipt.receipt_number and source_hash=v_receipt.source_hash;
        perform private.avohouse_capture_sale_cost(v_receipt.receipt_number,false);
        v_total_recovered := v_total_recovered+v_recovered;
        if v_missing=0 then v_completed := v_completed+1; end if;
      end if;
    exception when others then
      v_errors := v_errors+1;
      raise warning 'No se pudo recuperar FIFO de %: %',v_receipt.receipt_number,left(sqlerrm,500);
    end;
  end loop;

  return jsonb_build_object('enabled',true,'reviewed',v_reviewed,'completed',v_completed,
    'units_recovered',v_total_recovered,'skipped',v_skipped,'errors',v_errors);
end;
$function$;
revoke all on function private.avohouse_fifo_recover_shortages(text,integer) from public,anon,authenticated,service_role;

