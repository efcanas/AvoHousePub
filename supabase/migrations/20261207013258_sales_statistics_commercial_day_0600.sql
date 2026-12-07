CREATE OR REPLACE FUNCTION public.avohouse_get_sales_statistics(p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_today date := ((now() at time zone 'America/Bogota') - interval '6 hours')::date;
  v_cutover_start date := DATE '2026-10-01';
  v_current_start date := date_trunc('month',((now() at time zone 'America/Bogota') - interval '6 hours'))::date;
  v_previous_start date := (date_trunc('month',((now() at time zone 'America/Bogota') - interval '6 hours')) - interval '1 month')::date;
  v_previous_end date := (date_trunc('month',((now() at time zone 'America/Bogota') - interval '6 hours')) - interval '1 day')::date;
  v_start date;
  v_end date;
  v_result jsonb;
begin
  if auth.uid() is null
     or not exists (
       select 1
       from public.admin_users
       where user_id = auth.uid()
     )
  then
    raise exception 'No autorizado';
  end if;

  select
    coalesce(
      p_start_date,
      least(
        coalesce((select min(period_start) from public.avohouse_sales_history_months), DATE '9999-12-31'),
        coalesce((select min(((receipt_date at time zone 'America/Bogota') - interval '6 hours')::date)
                  from public.avohouse_sales_receipts
                  where ((receipt_date at time zone 'America/Bogota') - interval '6 hours')::date >= v_cutover_start),
                 DATE '9999-12-31')
      )
    ),
    coalesce(p_end_date, v_today)
  into v_start, v_end;

  if v_start = DATE '9999-12-31' then
    v_start := v_today;
  end if;

  if v_start > v_end then
    raise exception 'Rango de fechas inválido';
  end if;

  v_result := (
    with
    history_cost_by_month as (
      select
        p.period_start as month,
        coalesce(sum(p.cost) filter (
          where p.included_in_total and p.included_in_accounting
            and p.units <> 0 and p.cost is not null
        ),0) as known_cost,
        coalesce(sum(p.net_sales) filter (
          where p.included_in_total and p.included_in_accounting
            and p.units <> 0 and p.cost is not null
        ),0) as costed_sales,
        count(*) filter (
          where p.included_in_total and p.included_in_accounting
            and p.units <> 0 and p.cost is not null
        ) as costed_product_rows,
        count(*) filter (
          where p.included_in_total and p.included_in_accounting
            and p.units <> 0 and p.cost is null
        ) as uncosted_product_rows,
        (
          count(*) filter (
            where p.included_in_total and p.included_in_accounting and p.units <> 0
          ) > 0
          and
          count(*) filter (
            where p.included_in_total and p.included_in_accounting
              and p.units <> 0 and p.cost is null
          ) = 0
        ) as full_cost_available
      from public.avohouse_sales_history_products p
      group by p.period_start
    ),
    history_months as (
      select
        h.period_start as month,
        h.period_end,
        h.receipts,
        h.net_sales,
        h.accounted_units,
        h.accounted_net_sales,
        coalesce(hc.known_cost,0) as known_cost,
        coalesce(hc.costed_sales,0) as costed_sales,
        coalesce(hc.costed_product_rows,0) as costed_product_rows,
        coalesce(hc.uncosted_product_rows,0) as uncosted_product_rows,
        coalesce(hc.full_cost_available,false) as full_cost_available
      from public.avohouse_sales_history_months h
      left join history_cost_by_month hc on hc.month=h.period_start
      where h.period_start < v_cutover_start
        and h.period_start >= date_trunc('month', v_start)::date
        and h.period_end <= v_end
    ),
    live_receipts as (
      select
        r.receipt_number,
        r.receipt_type,
        r.cancelled_at,
        ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date as business_date,
        (r.receipt_date at time zone 'America/Bogota')::date as cost_date,
        coalesce(r.total_money,0) as receipt_total,
        r.line_items,
        r.payments
      from public.avohouse_sales_receipts r
      where ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date >= v_cutover_start
        and ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date between v_start and v_end
    ),
    live_base as (
      select
        r.receipt_number,
        r.receipt_type,
        r.cancelled_at,
        r.business_date,
        coalesce(nullif(li->>'item_name',''),'Producto sin nombre') as product,
        coalesce(nullif(li->>'category_name',''),'Sin categoría') as category,
        coalesce((li->>'quantity')::numeric,0) as qty_raw,
        coalesce((li->>'total_money')::numeric,0) as value_raw,
        (public.avohouse_get_unit_cost_as_of(
          case
            when coalesce(li->>'variant_id','') ~ '^[0-9a-fA-F-]{36}$'
            then (li->>'variant_id')::uuid
            else null
          end,
          r.cost_date,
          array[]::uuid[]
        )->>'unit_cost')::numeric * coalesce((li->>'quantity')::numeric,0) as cost_raw
      from live_receipts r
      cross join lateral jsonb_array_elements(coalesce(r.line_items,'[]'::jsonb)) li
    ),
    live_signed as (
      select *,
        case
          when cancelled_at is not null then 0
          when receipt_type='SALE' then 1
          when receipt_type='REFUND' then -1
          else 0
        end as sign
      from live_base
    ),
    live_summary as (
      select
        count(distinct receipt_number) filter(where sign=1) as tickets,
        coalesce(sum(qty_raw*sign),0) as units,
        coalesce(sum(value_raw) filter(where sign=1),0) as gross_sales,
        coalesce(sum(value_raw) filter(where sign=-1),0) as refunds,
        coalesce(sum(value_raw*sign),0) as net_sales,
        case when count(*) filter(where sign<>0 and cost_raw is null)>0 then null
             else coalesce(sum(cost_raw*sign),0) end as cost,
        coalesce(sum(value_raw*sign) filter(where sign<>0 and cost_raw is not null),0) as costed_sales,
        coalesce(sum(cost_raw*sign) filter(where sign<>0 and cost_raw is not null),0) as known_cost,
        count(*) filter(where sign<>0 and cost_raw is null) as uncosted_lines,
        count(*) filter(where sign<>0 and cost_raw is null)=0 as full_cost_available
      from live_signed
    ),
    history_units as (
      select
        c.period_start as month,
        coalesce(sum(c.units),0) as units
      from public.avohouse_sales_history_categories c
      join history_months h on h.month=c.period_start
      group by c.period_start
    ),
    hist_summary as (
      select
        coalesce(sum(h.receipts),0) as tickets,
        coalesce(sum(u.units),0) as units,
        coalesce(sum(h.net_sales),0) as net_sales,
        coalesce(sum(h.accounted_net_sales),0) as profit_sales,
        coalesce(sum(h.costed_sales),0) as costed_sales,
        coalesce(sum(h.known_cost),0) as known_cost,
        coalesce(sum(h.uncosted_product_rows),0) as uncosted_lines,
        count(h.month)>0 and bool_and(h.full_cost_available) as full_cost_available
      from history_months h
      left join history_units u on u.month=h.month
    ),
    range_flags as (
      select
        exists(select 1 from history_months) as has_history,
        exists(select 1 from live_receipts) as has_live,
        exists(
          select 1
          from public.avohouse_sales_history_months h
          where h.period_start < v_cutover_start
            and h.period_end >= v_start
            and h.period_start <= v_end
            and not (h.period_start >= date_trunc('month', v_start)::date and h.period_end <= v_end)
        ) as has_partial_history_month
    ),
    summary as (
      select
        (hs.tickets + ls.tickets) as tickets,
        (hs.units + coalesce(ls.units,0)) as units,
        (hs.net_sales + coalesce(ls.net_sales,0)) as net_sales,
        (coalesce(hs.profit_sales,0) + coalesce(ls.net_sales,0)) as profit_sales,
        (coalesce(hs.costed_sales,0) + coalesce(ls.costed_sales,0)) as costed_sales,
        (coalesce(hs.known_cost,0) + coalesce(ls.known_cost,0)) as known_cost,
        (coalesce(hs.uncosted_lines,0) + coalesce(ls.uncosted_lines,0)) as uncosted_lines,
        case when rf.has_history then null else ls.gross_sales end as gross_sales,
        case when rf.has_history then null else ls.refunds end as refunds,
        case
          when (not rf.has_history or coalesce(hs.full_cost_available,false))
           and (not rf.has_live or coalesce(ls.full_cost_available,false))
          then coalesce(hs.known_cost,0)+coalesce(ls.known_cost,0)
          else null
        end as cost
      from hist_summary hs
      cross join live_summary ls
      cross join range_flags rf
    ),
    month_source as (
      select
        h.month,
        h.receipts as tickets,
        h.net_sales,
        case when h.full_cost_available then h.known_cost else null end as cost
      from history_months h
      union all
      select
        date_trunc('month', l.business_date)::date as month,
        count(distinct l.receipt_number) filter(where l.sign=1) as tickets,
        coalesce(sum(l.value_raw*l.sign),0) as net_sales,
        case when count(*) filter(where l.sign<>0 and l.cost_raw is null)>0 then null
             else coalesce(sum(l.cost_raw*l.sign),0) end as cost
      from live_signed l
      group by 1
    ),
    monthly as (
      select
        m.month,
        sum(m.tickets)::integer as tickets,
        sum(m.net_sales) as net_sales,
        case when bool_or(m.cost is null) then null else sum(m.cost) end as cost
      from month_source m
      group by m.month
    ),
    hist_categories as (
      select
        c.category_name as category,
        sum(c.units) as units,
        sum(c.net_sales) as net_sales
      from public.avohouse_sales_history_categories c
      join history_months h on h.month = c.period_start
      group by c.category_name
    ),
    live_categories as (
      select
        l.category,
        sum(l.qty_raw*l.sign) as units,
        sum(l.value_raw*l.sign) as net_sales,
        case when count(*) filter(where l.sign<>0 and l.cost_raw is null)>0 then null
             else coalesce(sum(l.cost_raw*l.sign),0) end as cost
      from live_signed l
      group by l.category
    ),
    category_rollup as (
      select
        category,
        sum(units) as units,
        sum(net_sales) as net_sales,
        null::numeric as cost,
        true as has_history
      from hist_categories
      group by category
      union all
      select
        category,
        sum(units),
        sum(net_sales),
        sum(cost),
        false
      from live_categories
      group by category
    ),
    categories as (
      select
        c.category,
        sum(c.units) as units,
        sum(c.net_sales) as net_sales,
        case
          when bool_or(c.has_history) then null
          else sum(c.cost)
        end as cost
      from category_rollup c
      group by c.category
    ),
    hist_products as (
      select
        p.product_name as product,
        coalesce(p.category_name,'Sin categoría') as category,
        sum(p.units) as units,
        sum(p.net_sales) as net_sales,
        case
          when bool_or(not coalesce(p.included_in_accounting,true)) then null
          when count(*) filter(where p.included_in_accounting and p.units<>0 and p.cost is null)>0 then null
          else coalesce(sum(p.cost) filter(where p.included_in_accounting),0)
        end as cost
      from public.avohouse_sales_history_products p
      join history_months h on h.month = p.period_start
      where coalesce(p.included_in_total,true)
      group by p.product_name, coalesce(p.category_name,'Sin categoría')
    ),
    live_products as (
      select
        l.product,
        l.category,
        sum(l.qty_raw*l.sign) as units,
        sum(l.value_raw*l.sign) as net_sales,
        case when count(*) filter(where l.sign<>0 and l.cost_raw is null)>0 then null
             else coalesce(sum(l.cost_raw*l.sign),0) end as cost
      from live_signed l
      group by l.product, l.category
    ),
    product_rollup as (
      select product, category, units, net_sales, cost, true as has_history
      from hist_products
      union all
      select product, category, units, net_sales, cost, false
      from live_products
    ),
    products as (
      select
        p.product,
        p.category,
        sum(p.units) as units,
        sum(p.net_sales) as net_sales,
        case when bool_or(p.cost is null) then null else sum(p.cost) end as cost
      from product_rollup p
      group by p.product, p.category
    ),
    daily as (
      select
        l.business_date as day,
        coalesce(sum(l.value_raw*l.sign),0) as net_sales,
        case when count(*) filter(where l.sign<>0 and l.cost_raw is null)>0 then null
             else coalesce(sum(l.cost_raw*l.sign),0) end as cost
      from live_signed l
      group by l.business_date
    ),
    payments as (
      select
        coalesce(nullif(p->>'name',''),'Sin especificar') as payment_method,
        sum(
          case
            when r.cancelled_at is not null then 0
            when r.receipt_type='SALE' then coalesce((p->>'money_amount')::numeric,0)
            when r.receipt_type='REFUND' then -coalesce((p->>'money_amount')::numeric,0)
            else 0
          end
        ) as net_amount
      from live_receipts r
      cross join lateral jsonb_array_elements(coalesce(r.payments,'[]'::jsonb)) p
      group by 1
    ),
    comparison_receipts as (
      select
        r.receipt_number,r.receipt_type,r.cancelled_at,
        ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date as business_date,
        (r.receipt_date at time zone 'America/Bogota')::date as cost_date,
        r.line_items
      from public.avohouse_sales_receipts r
      where ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date >= v_cutover_start
        and ((r.receipt_date at time zone 'America/Bogota') - interval '6 hours')::date between v_previous_start and v_today
    ),
    comparison_base as (
      select
        r.receipt_number,r.receipt_type,r.cancelled_at,r.business_date,
        coalesce(nullif(li->>'item_name',''),'Producto sin nombre') as product,
        coalesce(nullif(li->>'category_name',''),'Sin categoría') as category,
        coalesce((li->>'quantity')::numeric,0) as qty_raw,
        coalesce((li->>'total_money')::numeric,0) as value_raw,
        (public.avohouse_get_unit_cost_as_of(
          case
            when coalesce(li->>'variant_id','') ~ '^[0-9a-fA-F-]{36}$'
            then (li->>'variant_id')::uuid else null end,
          r.cost_date,
          array[]::uuid[]
        )->>'unit_cost')::numeric * coalesce((li->>'quantity')::numeric,0) as cost_raw
      from comparison_receipts r
      cross join lateral jsonb_array_elements(coalesce(r.line_items,'[]'::jsonb)) li
    ),
    comparison_signed as (
      select *,
        case when cancelled_at is not null then 0
             when receipt_type='SALE' then 1
             when receipt_type='REFUND' then -1
             else 0 end as sign
      from comparison_base
    ),
    previous_month_data as (
      select
        coalesce(sum(x.net_sales),0) as net_sales,
        coalesce(sum(x.profit_sales),0) as profit_sales,
        coalesce(sum(x.costed_sales),0) as costed_sales,
        coalesce(sum(x.known_cost),0) as known_cost,
        coalesce(sum(x.uncosted_lines),0) as uncosted_lines,
        case when coalesce(sum(x.uncosted_lines),0)=0 and coalesce(bool_and(x.full_cost_available),true)
             then coalesce(sum(x.known_cost),0) else null end as cost
      from (
        select h.net_sales,h.accounted_net_sales as profit_sales,
               coalesce(hc.costed_sales,0) as costed_sales,
               coalesce(hc.known_cost,0) as known_cost,
               coalesce(hc.uncosted_product_rows,0) as uncosted_lines,
               coalesce(hc.full_cost_available,false) as full_cost_available
        from public.avohouse_sales_history_months h
        left join history_cost_by_month hc on hc.month=h.period_start
        where h.period_start=v_previous_start and h.period_start<v_cutover_start
        union all
        select coalesce(sum(l.value_raw*l.sign),0),coalesce(sum(l.value_raw*l.sign),0),
               coalesce(sum(l.value_raw*l.sign) filter(where l.sign<>0 and l.cost_raw is not null),0),
               coalesce(sum(l.cost_raw*l.sign) filter(where l.sign<>0 and l.cost_raw is not null),0),
               count(*) filter(where l.sign<>0 and l.cost_raw is null),
               count(*) filter(where l.sign<>0 and l.cost_raw is null)=0
        from comparison_signed l where l.business_date between v_previous_start and v_previous_end
      ) x
    ),
    current_month_data as (
      select
        coalesce(sum(x.net_sales),0) as net_sales,
        coalesce(sum(x.profit_sales),0) as profit_sales,
        coalesce(sum(x.costed_sales),0) as costed_sales,
        coalesce(sum(x.known_cost),0) as known_cost,
        coalesce(sum(x.uncosted_lines),0) as uncosted_lines,
        case when coalesce(sum(x.uncosted_lines),0)=0 and coalesce(bool_and(x.full_cost_available),true)
             then coalesce(sum(x.known_cost),0) else null end as cost
      from (
        select h.net_sales,h.accounted_net_sales as profit_sales,
               coalesce(hc.costed_sales,0) as costed_sales,
               coalesce(hc.known_cost,0) as known_cost,
               coalesce(hc.uncosted_product_rows,0) as uncosted_lines,
               coalesce(hc.full_cost_available,false) as full_cost_available
        from public.avohouse_sales_history_months h
        left join history_cost_by_month hc on hc.month=h.period_start
        where h.period_start=v_current_start and h.period_start<v_cutover_start
        union all
        select coalesce(sum(l.value_raw*l.sign),0),coalesce(sum(l.value_raw*l.sign),0),
               coalesce(sum(l.value_raw*l.sign) filter(where l.sign<>0 and l.cost_raw is not null),0),
               coalesce(sum(l.cost_raw*l.sign) filter(where l.sign<>0 and l.cost_raw is not null),0),
               count(*) filter(where l.sign<>0 and l.cost_raw is null),
               count(*) filter(where l.sign<>0 and l.cost_raw is null)=0
        from comparison_signed l where l.business_date between v_current_start and v_today
      ) x
    )
    select jsonb_build_object(
      'range', jsonb_build_object('start',v_start,'end',v_end),
      'summary', (
        select jsonb_build_object(
          'tickets',tickets,
          'units',units,
          'gross_sales',gross_sales,
          'refunds',refunds,
          'net_sales',net_sales,
          'cost',cost,
          'profit_sales',profit_sales,
          'costed_sales',costed_sales,
          'known_cost',known_cost,
          'uncosted_lines',uncosted_lines,
          'cost_coverage_percent',case when profit_sales=0 then null else round(costed_sales/profit_sales*100,2) end,
          'partial_gross_profit',case when costed_sales=0 then null else costed_sales-known_cost end,
          'partial_margin_percent',case when costed_sales=0 then null else round(((costed_sales-known_cost)/costed_sales)*100,2) end,
          'gross_profit',case when cost is null then null else profit_sales-cost end,
          'margin_percent',case when cost is null or profit_sales=0 then null else round(((profit_sales-cost)/profit_sales)*100,2) end
        )
        from summary
      ),
      'previous_month', (
        select jsonb_build_object(
          'start',v_previous_start,
          'end',v_previous_end,
          'net_sales',net_sales,
          'cost',cost,
          'profit_sales',profit_sales,
          'costed_sales',costed_sales,
          'known_cost',known_cost,
          'uncosted_lines',uncosted_lines,
          'cost_coverage_percent',case when profit_sales=0 then null else round(costed_sales/profit_sales*100,2) end,
          'partial_gross_profit',case when costed_sales=0 then null else costed_sales-known_cost end,
          'partial_margin_percent',case when costed_sales=0 then null else round(((costed_sales-known_cost)/costed_sales)*100,2) end,
          'gross_profit',case when cost is null then null else profit_sales-cost end,
          'margin_percent',case when cost is null or profit_sales=0 then null else round(((profit_sales-cost)/profit_sales)*100,2) end
        )
        from previous_month_data
      ),
      'current_month', (
        select jsonb_build_object(
          'start',v_current_start,
          'end',v_today,
          'net_sales',net_sales,
          'cost',cost,
          'profit_sales',profit_sales,
          'costed_sales',costed_sales,
          'known_cost',known_cost,
          'uncosted_lines',uncosted_lines,
          'cost_coverage_percent',case when profit_sales=0 then null else round(costed_sales/profit_sales*100,2) end,
          'partial_gross_profit',case when costed_sales=0 then null else costed_sales-known_cost end,
          'partial_margin_percent',case when costed_sales=0 then null else round(((costed_sales-known_cost)/costed_sales)*100,2) end,
          'gross_profit',case when cost is null then null else profit_sales-cost end,
          'margin_percent',case when cost is null or profit_sales=0 then null else round(((profit_sales-cost)/profit_sales)*100,2) end
        )
        from current_month_data
      ),
      'daily', coalesce(
        (select jsonb_agg(to_jsonb(d) order by d.day) from daily d),
        '[]'::jsonb
      ),
      'monthly', coalesce(
        (select jsonb_agg(
          jsonb_build_object(
            'month',m.month,
            'tickets',m.tickets,
            'net_sales',m.net_sales,
            'cost',m.cost
          )
          order by m.month
        ) from monthly m),
        '[]'::jsonb
      ),
      'categories', coalesce(
        (select jsonb_agg(to_jsonb(c) order by c.net_sales desc) from categories c),
        '[]'::jsonb
      ),
      'products', coalesce(
        (select jsonb_agg(to_jsonb(p) order by p.net_sales desc) from products p),
        '[]'::jsonb
      ),
      'payments', coalesce(
        (select jsonb_agg(to_jsonb(p) order by p.net_amount desc) from payments p),
        '[]'::jsonb
      ),
      'data_quality', jsonb_build_object(
        'historical_cutover','2026-09-30',
        'live_cutover','2026-10-01',
        'historical_granularity','month',
        'payments_from','2026-10-01',
        'daily_from','2026-10-01',
        'cost_from','historical_invoices_and_live_invoice_costs',
        'historical_cost_rule','Los meses anteriores al 01/10/2026 usan el último costo de factura completada con fecha de compra no posterior al cierre del mes de venta. Los productos compuestos requieren costo documentado de todos los componentes; es una estimación retrospectiva, no costo FIFO.',
        'live_cost_rule','Desde 2026-10-01 cada venta usa el último costo de factura completada con fecha de compra no posterior a receipt_date local (sin desplazar la fecha usada para los costos). La agrupación estadística usa la jornada comercial de 06:00 a 06:00. No se usa el costo manual de Loyverse ni el inventario.',
        'has_partial_historical_month',(select has_partial_history_month from range_flags),
        'history_used',(select has_history from range_flags),
        'live_used',(select has_live from range_flags),
        'sale_date_rule','Jornada comercial de 06:00 a 05:59:59 del día siguiente en America/Bogota, según receipt_date; payments.paid_at no desplaza la venta. La fecha real de adquisición de costos no cambia.'
      )
    )
  );
  return v_result;
end;
$function$
