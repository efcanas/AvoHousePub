-- Create one idempotent FIFO layer for each tracked product line in a post-cutoff purchase.
-- FIFO sales consumption remains gated separately by avohouse_inventory_fifo_config.is_enabled.

create or replace function public.avohouse_inventory_fifo_add_purchase_layer(
  p_purchase_id uuid,
  p_line_number integer
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_effective_date date;
  v_purchase record;
  v_line record;
  v_source_key text;
  v_effective_at timestamptz;
  v_existing record;
  v_layer_id uuid;
begin
  if p_purchase_id is null or p_line_number is null or p_line_number <= 0 then
    raise exception 'Se requiere una compra y un número de línea válidos.';
  end if;

  select effective_date
    into v_effective_date
  from public.avohouse_inventory_fifo_config
  where id = 1;

  if not found or v_effective_date is null then
    raise exception 'La fecha de corte del inventario FIFO no está configurada.';
  end if;

  select id, purchase_number, purchase_date, purchase_type, status, deleted_at, created_by
    into v_purchase
  from public.avohouse_inventory_purchases
  where id = p_purchase_id
  for update;

  if not found or v_purchase.deleted_at is not null then
    raise exception 'La compra no existe o fue anulada.';
  end if;

  if v_purchase.status not in ('processing', 'completed', 'failed') then
    raise exception 'La compra no está en un estado válido para crear su capa FIFO.';
  end if;

  if v_purchase.purchase_type <> 'inventory' then
    return jsonb_build_object('ok', true, 'created', false, 'skipped', true, 'reason', 'purchase_type');
  end if;

  if v_purchase.purchase_date < v_effective_date then
    raise exception 'La factura es anterior a la fecha de corte; no puede generar inventario ni una capa FIFO.';
  end if;

  select
    l.purchase_id,
    l.line_number,
    l.variant_id,
    l.product_name,
    l.units_received,
    l.unit_cost,
    l.line_total,
    l.cost_only,
    i.track_stock,
    i.is_composite
  into v_line
  from public.avohouse_inventory_purchase_lines l
  join public.loyverse_item_variants v
    on v.variant_id = l.variant_id
   and v.item_id = l.item_id
   and v.deleted_at is null
  join public.loyverse_items i
    on i.id = l.item_id
   and i.deleted_at is null
  where l.purchase_id = p_purchase_id
    and l.line_number = p_line_number
  for update of l;

  if not found then
    raise exception 'No existe la línea % de la compra solicitada.', p_line_number;
  end if;

  if coalesce(v_line.cost_only, false) then
    return jsonb_build_object('ok', true, 'created', false, 'skipped', true, 'reason', 'cost_only');
  end if;

  -- La elegibilidad depende de la configuración del catálogo, no del saldo actual.
  -- Así, un producto con inventario en cero recibirá una capa cuando vuelva a comprarse.
  if not coalesce(v_line.track_stock, false) or coalesce(v_line.is_composite, false) then
    return jsonb_build_object('ok', true, 'created', false, 'skipped', true, 'reason', 'not_stock_tracked');
  end if;

  if v_line.units_received is null or v_line.units_received <= 0 then
    raise exception 'La cantidad recibida de % no es válida.', v_line.product_name;
  end if;

  if v_line.unit_cost is null or v_line.unit_cost < 0
     or v_line.line_total is null or v_line.line_total < 0 then
    raise exception 'El costo de compra de % no es válido.', v_line.product_name;
  end if;

  v_effective_at := v_purchase.purchase_date::timestamp at time zone 'America/Bogota';
  v_source_key := 'purchase:' || p_purchase_id::text || ':' ||
                  p_line_number::text || ':' || v_line.variant_id::text;

  select id, variant_id, effective_at, quantity_received, unit_cost, total_value
    into v_existing
  from public.avohouse_inventory_fifo_layers
  where source_key = v_source_key
  for update;

  if found then
    if v_existing.variant_id <> v_line.variant_id
       or v_existing.effective_at <> v_effective_at
       or v_existing.quantity_received <> v_line.units_received
       or v_existing.unit_cost <> v_line.unit_cost
       or v_existing.total_value <> v_line.line_total then
      raise exception 'La capa FIFO de la compra % ya existe con valores diferentes. Requiere conciliación antes de reintentar.',
        v_purchase.purchase_number;
    end if;

    return jsonb_build_object(
      'ok', true, 'created', false, 'skipped', false,
      'layer_id', v_existing.id, 'variant_id', v_existing.variant_id,
      'quantity', v_existing.quantity_received, 'unit_cost', v_existing.unit_cost,
      'total_value', v_existing.total_value
    );
  end if;

  insert into public.avohouse_inventory_fifo_layers (
    variant_id,source_type,source_key,source_purchase_id,source_line_number,
    effective_at,quantity_received,quantity_remaining,unit_cost,total_value,notes,created_by
  ) values (
    v_line.variant_id,'purchase',v_source_key,p_purchase_id,p_line_number,
    v_effective_at,v_line.units_received,v_line.units_received,v_line.unit_cost,
    v_line.line_total,'Compra #' || v_purchase.purchase_number::text,v_purchase.created_by
  )
  returning id into v_layer_id;

  return jsonb_build_object(
    'ok', true, 'created', true, 'skipped', false,
    'layer_id', v_layer_id, 'variant_id', v_line.variant_id,
    'quantity', v_line.units_received, 'unit_cost', v_line.unit_cost,
    'total_value', v_line.line_total
  );
end;
$function$;

revoke all on function public.avohouse_inventory_fifo_add_purchase_layer(uuid, integer) from public;
revoke all on function public.avohouse_inventory_fifo_add_purchase_layer(uuid, integer) from anon;
revoke all on function public.avohouse_inventory_fifo_add_purchase_layer(uuid, integer) from authenticated;
grant execute on function public.avohouse_inventory_fifo_add_purchase_layer(uuid, integer) to service_role;
