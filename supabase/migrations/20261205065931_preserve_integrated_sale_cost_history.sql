
-- Histórico de costos integrales: no modifica compras, capas, consumos ni comprobantes.
create table public.avohouse_inventory_sale_cost_snapshots (
  receipt_number text not null,
  revision integer not null check (revision > 0),
  input_fingerprint text not null,
  fifo_source_hash text,
  receipt_date timestamptz not null,
  receipt_cancelled_at timestamptz,
  captured_at timestamptz not null default now(),
  capture_mode text not null check (capture_mode in ('historical_reconstruction','automatic')),
  status text not null check (status in ('complete','needs_review','cancelled')),
  fifo_status text,
  receipt_amount numeric(20,2),
  sales_amount numeric(20,2),
  fifo_cost numeric(20,2) not null default 0,
  reference_cost numeric(20,2),
  total_cost numeric(20,2),
  gross_profit numeric(20,2),
  gross_margin_pct numeric(12,4),
  loyverse_reported_cost numeric(20,2),
  details jsonb not null default '[]'::jsonb check (jsonb_typeof(details)='array'),
  review_reasons jsonb not null default '[]'::jsonb check (jsonb_typeof(review_reasons)='array'),
  reference_warnings jsonb not null default '[]'::jsonb check (jsonb_typeof(reference_warnings)='array'),
  primary key (receipt_number, revision),
  check (status = 'needs_review' or (sales_amount is not null and reference_cost is not null and total_cost is not null and gross_profit is not null)),
  check (status <> 'needs_review' or (total_cost is null and gross_profit is null and gross_margin_pct is null))
);
comment on table public.avohouse_inventory_sale_cost_snapshots is 'Historial de solo anexado de costos FIFO y costos de referencia por venta, con revisiones ante cambios del comprobante. No ajusta existencias.';
comment on column public.avohouse_inventory_sale_cost_snapshots.capture_mode is 'historical_reconstruction: receta y referencias configuradas al reconstruir, no una captura contemporánea; automatic: capturado cuando llega o cambia el comprobante.';
comment on column public.avohouse_inventory_sale_cost_snapshots.details is 'Por línea de venta: producto, cantidad, precio, receta expandida, costos unitarios congelados y asignaciones FIFO con identificador de capa.';
alter table public.avohouse_inventory_sale_cost_snapshots enable row level security;
revoke all on public.avohouse_inventory_sale_cost_snapshots from public, anon, authenticated, service_role;
grant select on public.avohouse_inventory_sale_cost_snapshots to authenticated, service_role;
create policy avohouse_sale_cost_snapshots_admin_read
on public.avohouse_inventory_sale_cost_snapshots for select to authenticated
using (exists (select 1 from public.admin_users a where a.user_id=(select auth.uid())));

create view public.avohouse_inventory_sale_cost_current with (security_invoker=true) as
select distinct on (receipt_number) *
from public.avohouse_inventory_sale_cost_snapshots
order by receipt_number, revision desc;
revoke all on public.avohouse_inventory_sale_cost_current from public, anon, authenticated, service_role;
grant select on public.avohouse_inventory_sale_cost_current to authenticated, service_role;
comment on view public.avohouse_inventory_sale_cost_current is 'Última revisión por comprobante. Excluir cancelados y separar needs_review al calcular rentabilidad.';

create function private.avohouse_capture_sale_cost(p_receipt_number text, p_historical boolean default false)
returns void
language plpgsql
set search_path = pg_catalog, public
as $fn$
declare
  r public.loyverse_receipts%rowtype;
  f public.avohouse_inventory_fifo_receipts%rowtype;
  prev public.avohouse_inventory_sale_cost_snapshots%rowtype;
  prior public.avohouse_inventory_sale_cost_snapshots%rowtype;
  v_cutoff timestamptz;
  v_fingerprint text;
  v_revision integer;
  v_status text := 'complete';
  v_details jsonb := '[]'::jsonb;
  v_errors jsonb := '[]'::jsonb;
  v_warnings jsonb := '[]'::jsonb;
  v_sales numeric;
  v_fifo numeric := 0;
  v_reference numeric := 0;
  v_total numeric;
  v_profit numeric;
  v_margin numeric;
  v_lv_cost numeric;
  v_actual_rows bigint := 0;
  v_all_active_rows bigint := 0;
  v_seen_rows bigint := 0;
  v_seen_fifo numeric := 0;
  v_line record;
  v_line_key text;
  v_root uuid;
  v_sold_qty numeric;
  v_root_count integer;
  v_prior_line jsonb;
  v_prior_component jsonb;
  v_leaves jsonb;
  v_bad_nodes bigint;
  v_recipe_valid boolean;
  v_components jsonb;
  v_leaf jsonb;
  v_component_id uuid;
  v_component_qty numeric;
  v_component_name text;
  v_component_tracked boolean;
  v_component_unit numeric;
  v_component_total numeric;
  v_component_source text;
  v_historical jsonb;
  v_conflict boolean;
  v_reused_revision integer;
  v_catalog record;
  v_allocations jsonb;
  v_allocated_qty numeric;
  v_allocated_cost numeric;
  v_allocated_rows bigint;
  v_line_fifo numeric;
  v_line_reference numeric;
  v_seen_keys text[] := array[]::text[];
begin
  if p_receipt_number is null then return; end if;
  select effective_date::timestamp at time zone 'America/Bogota' into v_cutoff
    from public.avohouse_inventory_fifo_config where id=1;
  select * into r from public.loyverse_receipts where receipt_number=p_receipt_number;
  if not found or v_cutoff is null or r.receipt_date is null or r.receipt_date<v_cutoff
    or upper(coalesce(r.receipt_type,''))<>'SALE' then return; end if;

  perform pg_advisory_xact_lock(hashtextextended('avohouse_sale_cost:'||p_receipt_number,0));
  select * into f from public.avohouse_inventory_fifo_receipts where receipt_number=p_receipt_number;
  select * into prev from public.avohouse_inventory_sale_cost_snapshots
    where receipt_number=p_receipt_number order by revision desc limit 1;

  select coalesce(sum(total_cost),0),count(*) into v_fifo,v_actual_rows
  from public.avohouse_inventory_fifo_consumptions
  where receipt_number=p_receipt_number and source_hash=f.source_hash and reversed_at is null;
  select count(*) into v_all_active_rows
  from public.avohouse_inventory_fifo_consumptions
  where receipt_number=p_receipt_number and reversed_at is null;

  v_fingerprint := md5(jsonb_build_object(
    'type',r.receipt_type,'date_epoch',extract(epoch from r.receipt_date),
    'cancel_epoch',extract(epoch from r.cancelled_at),'receipt_amount',r.total_money,
    'lines',r.line_items,'fifo_hash',f.source_hash,'fifo_status',f.status,
    'fifo_cost',v_fifo,'fifo_rows',v_actual_rows,'all_active_rows',v_all_active_rows,
    'missing',f.missing_units
  )::text);
  if prev.revision is not null and prev.input_fingerprint=v_fingerprint then return; end if;
  v_revision := coalesce(prev.revision,0)+1;

  select * into prior from public.avohouse_inventory_sale_cost_snapshots
    where receipt_number=p_receipt_number and status<>'cancelled'
    order by revision desc limit 1;
  v_sales := r.total_money;
  begin
    select case when count(*)=count(nullif(x->>'cost_total','')) then
      coalesce(sum(nullif(x->>'cost_total','')::numeric),0) else null end
    into v_lv_cost from jsonb_array_elements(r.line_items) x;

    if r.cancelled_at is not null then
      v_sales := 0;
      v_reference := 0;
      if v_all_active_rows=0 and f.status='cancelled' then
        v_status := 'cancelled';
        v_fifo := 0;
        v_total := 0;
        v_profit := 0;
      else
        v_errors := v_errors || jsonb_build_array('Anulación sin confirmación completa de reversión FIFO.');
      end if;
    else
      if f.status is distinct from 'processed' or coalesce(f.missing_units,0)<>0 then
        v_errors := v_errors || jsonb_build_array('FIFO no está completamente procesado: '||coalesce(f.status,'sin registro'));
      end if;
      if v_actual_rows<>v_all_active_rows or f.total_fifo_cost is distinct from v_fifo then
        v_errors := v_errors || jsonb_build_array('El costo o las asignaciones activas no coinciden con el estado FIFO.');
      end if;
      if v_sales is null or v_sales<0 then
        v_errors := v_errors || jsonb_build_array('Valor de venta ausente o inválido.');
      end if;
      if jsonb_typeof(r.line_items) is distinct from 'array' or jsonb_array_length(r.line_items)=0 then
        v_errors := v_errors || jsonb_build_array('Comprobante sin líneas válidas.');
      end if;

      for v_line in select e.value,e.ordinality from jsonb_array_elements(r.line_items) with ordinality e(value,ordinality)
      loop
        v_line_key := coalesce(nullif(v_line.value->>'id',''),nullif(v_line.value->>'line_item_id',''),'line-'||v_line.ordinality::text);
        if v_line_key=any(v_seen_keys) then
          v_errors := v_errors || jsonb_build_array('Identificador de línea repetido: '||v_line_key);
          continue;
        end if;
        v_seen_keys := v_seen_keys||v_line_key;
        v_root := nullif(v_line.value->>'variant_id','')::uuid;
        if v_root is null then
          select count(*),min(v.variant_id::text)::uuid into v_root_count,v_root
          from public.loyverse_item_variants v where v.item_id=nullif(v_line.value->>'item_id','')::uuid and v.deleted_at is null;
          if v_root_count<>1 then v_root := null; end if;
        end if;
        v_sold_qty := coalesce(nullif(v_line.value->>'quantity','')::numeric,0);
        v_line_fifo := 0; v_line_reference := 0; v_components := '[]'::jsonb;
        v_recipe_valid := true;
        v_prior_line := null;
        if v_root is null or v_sold_qty<=0 then
          v_errors := v_errors || jsonb_build_array('Variante o cantidad inválida: '||v_line_key);
          v_leaves := '[]'::jsonb;
          v_recipe_valid := false;
        else
          select l into v_prior_line from jsonb_array_elements(coalesce(prior.details,'[]'::jsonb)) l
          where l->>'line_key'=v_line_key and l->>'variant_id'=v_root::text
            and l->>'recipe_valid'='true' and (l->>'quantity')::numeric>0 limit 1;
          if found then
            -- Misma línea: conservar receta histórica y escalar únicamente la cantidad.
            select coalesce(jsonb_agg(jsonb_build_object('variant_id',c->>'variant_id',
              'item_name',c->>'item_name','quantity',round((c->>'quantity')::numeric*v_sold_qty/(v_prior_line->>'quantity')::numeric,9),
              'track_stock',c->>'cost_kind'='fifo') order by c->>'variant_id'),'[]'::jsonb)
            into v_leaves from jsonb_array_elements(v_prior_line->'components') c;
          else
            with recursive walk(variant_id,qty,path,depth,item_name,track_stock,is_composite,components,valid) as (
              select v_root,v_sold_qty,array[v_root],0,i.item_name,i.track_stock,i.is_composite,i.components,
                     (v.variant_id is not null and i.id is not null)
              from (select 1) seed
              left join public.loyverse_item_variants v on v.variant_id=v_root and v.deleted_at is null
              left join public.loyverse_items i on i.id=v.item_id and i.deleted_at is null
              union all
              select cv.variant_id,w.qty*coalesce(nullif(c.value->>'quantity','')::numeric,0),
                     w.path||cv.variant_id,w.depth+1,ci.item_name,ci.track_stock,ci.is_composite,ci.components,
                     (cv.variant_id is not null and ci.id is not null
                       and not coalesce(cv.variant_id=any(w.path),false)
                       and coalesce(nullif(c.value->>'quantity','')::numeric,0)>0)
              from walk w
              cross join lateral jsonb_array_elements(case when jsonb_typeof(w.components)='array' then w.components else '[]'::jsonb end) c(value)
              left join public.loyverse_item_variants cv on cv.variant_id=case when coalesce(c.value->>'variant_id','') ~ '^[0-9a-fA-F-]{36}$' then (c.value->>'variant_id')::uuid else null end and cv.deleted_at is null
              left join public.loyverse_items ci on ci.id=cv.item_id and ci.deleted_at is null
              where w.valid and w.is_composite and w.depth<12
            ), leaves as (
              select variant_id,item_name,track_stock,sum(qty) quantity
              from walk where valid and is_composite=false group by variant_id,item_name,track_stock
            )
            select (select coalesce(jsonb_agg(to_jsonb(leaves) order by variant_id),'[]'::jsonb) from leaves),
                   (select count(*) from walk where not valid or (is_composite and
                    (depth>=12 or case when jsonb_typeof(components)='array' then jsonb_array_length(components)=0 else true end)))
            into v_leaves,v_bad_nodes;
            if v_bad_nodes>0 or jsonb_array_length(v_leaves)=0 then
              v_recipe_valid := false;
              v_errors := v_errors || jsonb_build_array('Receta incompleta, circular o con componentes inválidos: '||v_line_key);
            end if;
          end if;
        end if;

        for v_leaf in select value from jsonb_array_elements(v_leaves)
        loop
          v_component_id := (v_leaf->>'variant_id')::uuid;
          v_component_qty := (v_leaf->>'quantity')::numeric;
          v_component_name := v_leaf->>'item_name';
          v_component_tracked := coalesce((v_leaf->>'track_stock')::boolean,false);
          if v_component_tracked then
            select coalesce(jsonb_agg(jsonb_build_object(
              'consumption_id',c.id,'layer_id',c.layer_id,'quantity',c.quantity,
              'unit_cost',c.unit_cost,'total_cost',c.total_cost,'layer_source',l.source_type,
              'layer_effective_at',l.effective_at,'layer_source_key',l.source_key
            ) order by l.effective_at,l.created_at,c.id),'[]'::jsonb),coalesce(sum(c.quantity),0),coalesce(sum(c.total_cost),0),count(*)
            into v_allocations,v_allocated_qty,v_allocated_cost,v_allocated_rows
            from public.avohouse_inventory_fifo_consumptions c
            join public.avohouse_inventory_fifo_layers l on l.id=c.layer_id
            where c.receipt_number=p_receipt_number and c.receipt_line_key=v_line_key
              and c.source_hash=f.source_hash and c.variant_id=v_component_id and c.reversed_at is null;
            v_seen_rows := v_seen_rows+v_allocated_rows;
            v_seen_fifo := v_seen_fifo+v_allocated_cost;
            v_line_fifo := v_line_fifo+v_allocated_cost;
            if v_allocated_qty<>round(v_component_qty,3) then
              v_errors := v_errors || jsonb_build_array('Cantidad FIFO distinta de receta: '||coalesce(v_component_name,v_component_id::text)||' / '||v_line_key);
            end if;
            v_components := v_components || jsonb_build_array(jsonb_build_object(
              'variant_id',v_component_id,'item_name',v_component_name,'quantity',v_component_qty,
              'cost_kind','fifo','allocated_quantity',v_allocated_qty,'total_cost',v_allocated_cost,'allocations',v_allocations));
          else
            v_component_unit := null; v_component_total := null; v_component_source := null;
            v_historical := null; v_conflict := false; v_reused_revision := null;
            v_prior_component := null;
            -- Referencias ya congeladas en esta venta no se recalculan por cambios de catálogo.
            select c into v_prior_component
            from jsonb_array_elements(coalesce(prior.details,'[]'::jsonb)) l
            cross join lateral jsonb_array_elements(l->'components') c
            where c->>'variant_id'=v_component_id::text and c->>'cost_kind'='reference' and c->>'unit_cost' is not null
            limit 1;
            if found then
              v_component_unit := (v_prior_component->>'unit_cost')::numeric;
              v_component_source := v_prior_component->>'cost_source';
              v_historical := v_prior_component->'historical_purchase_reference';
              v_conflict := coalesce((v_prior_component->>'reference_conflict')::boolean,false);
              v_reused_revision := prior.revision;
            else
              select v.cost,v.purchase_cost,v.purchase_cost_basis,v.purchase_presentation_cost,v.purchase_presentation_content_ml,
                     v.purchase_pack_size,v.synced_at
                into v_catalog from public.loyverse_item_variants v where v.variant_id=v_component_id;
              if v_catalog.purchase_cost_basis='ml' and v_catalog.purchase_presentation_content_ml>0
                and v_catalog.purchase_presentation_cost>0 then
                v_component_unit := v_catalog.purchase_presentation_cost/v_catalog.purchase_presentation_content_ml;
                v_component_source := 'catalog_presentation_reference';
              elsif v_catalog.cost>0 then
                v_component_unit := v_catalog.cost;
                v_component_source := 'catalog_unit_reference';
              elsif v_catalog.purchase_cost>0 then
                v_component_unit := v_catalog.purchase_cost;
                v_component_source := 'catalog_purchase_reference';
              end if;
              -- La referencia histórica de factura se conserva como evidencia adicional;
              -- no sustituye automáticamente la referencia configurada en el catálogo.
              v_historical := public.avohouse_get_unit_cost_as_of(v_component_id,(r.receipt_date at time zone 'America/Bogota')::date);
              if v_component_unit is not null and v_historical->>'unit_cost' is not null then
                v_conflict := abs(v_component_unit-(v_historical->>'unit_cost')::numeric)>greatest(0.01,abs(v_component_unit)*0.01);
              end if;
            end if;
            if v_component_unit is null or v_component_unit<0 then
              v_errors := v_errors || jsonb_build_array('Insumo sin costo de referencia válido: '||coalesce(v_component_name,v_component_id::text));
            else
              v_component_total := round(v_component_qty*v_component_unit,2);
              v_line_reference := v_line_reference+v_component_total;
              if v_conflict then
                v_warnings := v_warnings || jsonb_build_array(jsonb_build_object('variant_id',v_component_id,
                  'item_name',v_component_name,'reason','catalog_and_purchase_reference_differ',
                  'used_unit_cost',v_component_unit,'historical_purchase_reference',v_historical));
              end if;
            end if;
            v_components := v_components || jsonb_build_array(jsonb_build_object(
              'variant_id',v_component_id,'item_name',v_component_name,'quantity',v_component_qty,
              'cost_kind','reference','unit_cost',v_component_unit,'total_cost',v_component_total,
              'cost_source',v_component_source,'historical_purchase_reference',v_historical,
              'reference_conflict',v_conflict,'reused_from_revision',v_reused_revision,
              'catalog_evidence',case when v_reused_revision is not null then v_prior_component->'catalog_evidence'
                else jsonb_build_object('cost',v_catalog.cost,'purchase_cost',v_catalog.purchase_cost,
                  'basis',v_catalog.purchase_cost_basis,'presentation_cost',v_catalog.purchase_presentation_cost,
                  'presentation_content_ml',v_catalog.purchase_presentation_content_ml,'pack_size',v_catalog.purchase_pack_size,
                  'synced_at',v_catalog.synced_at) end));
          end if;
        end loop;

        v_reference := v_reference+v_line_reference;
        v_details := v_details || jsonb_build_array(jsonb_build_object(
          'line_key',v_line_key,'line_number',v_line.ordinality,'variant_id',v_root,
          'item_name',v_line.value->>'item_name','variant_name',v_line.value->>'variant_name',
          'quantity',v_sold_qty,'sale_amount',nullif(v_line.value->>'total_money','')::numeric,
          'loyverse_reported_cost',nullif(v_line.value->>'cost_total','')::numeric,
          'recipe_valid',v_recipe_valid,'recipe_from_revision',case when v_prior_line is not null then prior.revision else null end,
          'fifo_cost',v_line_fifo,'known_reference_cost',v_line_reference,'components',v_components));
      end loop;

      if v_seen_rows<>v_actual_rows or v_seen_fifo<>v_fifo then
        v_errors := v_errors || jsonb_build_array('Existen asignaciones FIFO no conciliadas con las líneas de la venta.');
      end if;
      if jsonb_array_length(v_errors)=0 then
        v_reference := round(v_reference,2);
        v_total := round(v_fifo+v_reference,2);
        v_profit := round(v_sales-v_total,2);
        v_margin := case when v_sales>0 then round(100*v_profit/v_sales,4) else null end;
      end if;
    end if;
  exception when others then
    v_errors := v_errors || jsonb_build_array('Error al consolidar: '||left(sqlerrm,1200));
  end;

  if jsonb_array_length(v_errors)>0 then
    v_status := 'needs_review';
    v_reference := null; v_total := null; v_profit := null; v_margin := null;
  end if;
  insert into public.avohouse_inventory_sale_cost_snapshots (
    receipt_number,revision,input_fingerprint,fifo_source_hash,receipt_date,receipt_cancelled_at,
    capture_mode,status,fifo_status,receipt_amount,sales_amount,fifo_cost,reference_cost,total_cost,
    gross_profit,gross_margin_pct,loyverse_reported_cost,details,review_reasons,reference_warnings
  ) values (
    p_receipt_number,v_revision,v_fingerprint,f.source_hash,r.receipt_date,r.cancelled_at,
    case when p_historical then 'historical_reconstruction' else 'automatic' end,
    v_status,f.status,r.total_money,v_sales,v_fifo,v_reference,v_total,v_profit,v_margin,v_lv_cost,
    v_details,v_errors,v_warnings
  );
end;
$fn$;
revoke all on function private.avohouse_capture_sale_cost(text,boolean) from public, anon, authenticated, service_role;

create function private.avohouse_sale_cost_after_receipt()
returns trigger language plpgsql security definer set search_path=pg_catalog,public
as $fn$
begin
  perform private.avohouse_capture_sale_cost(new.receipt_number,false);
  return new;
exception when others then
  -- Una falla de captura de rentabilidad nunca debe revertir la recepción ni el FIFO.
  raise warning 'No se pudo conservar el costo integral del comprobante %: %',new.receipt_number,left(sqlerrm,1000);
  return new;
end;
$fn$;
revoke all on function private.avohouse_sale_cost_after_receipt() from public, anon, authenticated, service_role;

-- PostgreSQL ejecuta disparadores del mismo tipo en orden alfabético;
-- este nombre garantiza que se lea el resultado del disparador FIFO existente.
create trigger zz_trg_avohouse_sale_cost_after_receipt
after insert or update of line_items,receipt_type,receipt_date,cancelled_at,total_money
on public.loyverse_receipts for each row
execute function private.avohouse_sale_cost_after_receipt();

-- Reconstruir las ventas posteriores al corte sin reprocesar comprobantes ni consumir capas.
do $backfill$
declare
  v_receipt record;
  v_cutoff timestamptz;
  v_count_before bigint;
  v_quantity_before numeric;
  v_consumption_before bigint;
begin
  select effective_date::timestamp at time zone 'America/Bogota' into v_cutoff
    from public.avohouse_inventory_fifo_config where id=1;
  select count(*),coalesce(sum(quantity_remaining),0) into v_count_before,v_quantity_before from public.avohouse_inventory_fifo_layers;
  select count(*) into v_consumption_before from public.avohouse_inventory_fifo_consumptions;
  for v_receipt in select receipt_number from public.loyverse_receipts
    where receipt_date>=v_cutoff and upper(receipt_type)='SALE' order by receipt_date,receipt_number
  loop
    perform private.avohouse_capture_sale_cost(v_receipt.receipt_number,true);
  end loop;
  if exists (select 1 from public.loyverse_receipts r where r.receipt_date>=v_cutoff and upper(r.receipt_type)='SALE'
      and not exists (select 1 from public.avohouse_inventory_sale_cost_snapshots s where s.receipt_number=r.receipt_number)) then
    raise exception 'La reconstrucción no cubrió todos los comprobantes elegibles.';
  end if;
  if (select count(*) from public.avohouse_inventory_fifo_layers)<>v_count_before
     or (select coalesce(sum(quantity_remaining),0) from public.avohouse_inventory_fifo_layers)<>v_quantity_before
     or (select count(*) from public.avohouse_inventory_fifo_consumptions)<>v_consumption_before then
    raise exception 'La reconstrucción modificó indebidamente el inventario FIFO.';
  end if;
end;
$backfill$;
