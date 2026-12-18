const SUPABASE_URL = Deno.env.get("SUPABASE_URL");

type SupabaseAuth = { key: string; isNewSecret: boolean };

function getSupabaseAuth(): SupabaseAuth | null {
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      const key = typeof keys?.default === "string" ? keys.default.trim() : "";
      if (key) return { key, isNewSecret: key.startsWith("sb_secret_") };
    } catch {}
  }
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim() ?? "";
  return legacy ? { key: legacy, isNewSecret: false } : null;
}

const SUPABASE_AUTH = getSupabaseAuth();
const LOYVERSE_BASE_URL = "https://api.loyverse.com/v1.0";
const PAGE_SIZE = 250;
const MAX_PAGES = 100;
// Las compras nuevas actualizan Loyverse y crean su capa FIFO. El consumo por ventas
// permanece gobernado por avohouse_inventory_fifo_config.is_enabled.
const PURCHASE_INVENTORY_MOVEMENTS_ENABLED = true;

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json" },
  });
}

function cleanError(value: unknown): string {
  const message =
    value instanceof Error ? value.message :
    typeof value === "string" ? value :
    JSON.stringify(value);
  return message.slice(0, 1500);
}

function getBearer(req: Request): string | null {
  const value = req.headers.get("authorization") ?? "";
  return value.replace(/^Bearer\s+/i, "").trim() || null;
}

function getJwtSubject(token: string): string | null {
  try {
    const parts = token.split(".");
    if (parts.length < 2) return null;
    const normalized = parts[1].replace(/-/g, "+").replace(/_/g, "/");
    const padded = normalized + "=".repeat((4 - normalized.length % 4) % 4);
    const payload = JSON.parse(atob(padded));
    return typeof payload?.sub === "string" ? payload.sub : null;
  } catch {
    return null;
  }
}

async function supabaseRequest(path: string, init: RequestInit = {}) {
  if (!SUPABASE_URL || !SUPABASE_AUTH) {
    throw new Error("Faltan las credenciales internas de Supabase.");
  }
  const headers = new Headers(init.headers);
  headers.set("apikey", SUPABASE_AUTH.key);
  headers.set("Content-Type", "application/json");
  if (!SUPABASE_AUTH.isNewSecret) {
    headers.set("Authorization", "Bearer " + SUPABASE_AUTH.key);
  }
  const response = await fetch(SUPABASE_URL + path, { ...init, headers });
  const text = await response.text();
  let body: any = null;
  if (text) {
    try { body = JSON.parse(text); } catch { body = text; }
  }
  if (!response.ok) {
    throw new Error(`Supabase respondió ${response.status}: ${cleanError(body)}`);
  }
  return body;
}

async function supabaseRpc(name: string, args: Record<string, unknown>) {
  return supabaseRequest("/rest/v1/rpc/" + encodeURIComponent(name), {
    method: "POST",
    body: JSON.stringify(args),
  });
}

async function assertAdmin(req: Request) {
  const token = getBearer(req);
  const userId = token ? getJwtSubject(token) : null;
  if (!userId) throw new Error("Sesión administrativa inválida.");

  const rows = await supabaseRequest(
    "/rest/v1/admin_users?select=user_id&user_id=eq." + encodeURIComponent(userId) + "&limit=1",
    { method: "GET" },
  );
  if (!Array.isArray(rows) || !rows.length) {
    throw new Error("No tienes permisos de administración.");
  }
  return userId;
}

async function getLoyverseToken() {
  const token = await supabaseRpc("avohouse_get_loyverse_api_token", {});
  const value = typeof token === "string" ? token.trim() : "";
  if (!value) throw new Error("Falta configurar loyverse_api_token.");
  return value;
}

async function loyverseGet(token: string, path: string) {
  const response = await fetch(LOYVERSE_BASE_URL + path, {
    method: "GET",
    headers: {
      Authorization: "Bearer " + token,
      "Content-Type": "application/json",
    },
  });
  const text = await response.text();
  let body: any = null;
  if (text) {
    try { body = JSON.parse(text); } catch { body = text; }
  }
  if (!response.ok) {
    throw new Error(`Loyverse respondió ${response.status}: ${cleanError(body)}`);
  }
  return body;
}

async function loyversePost(token: string, path: string, payload: unknown) {
  const response = await fetch(LOYVERSE_BASE_URL + path, {
    method: "POST",
    headers: {
      Authorization: "Bearer " + token,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(payload),
  });
  const text = await response.text();
  let body: any = null;
  if (text) {
    try { body = JSON.parse(text); } catch { body = text; }
  }
  if (!response.ok) {
    throw new Error(`Loyverse respondió ${response.status}: ${cleanError(body)}`);
  }
  return body;
}

// Loyverse puede devolver costos con precisión de centavos, aunque el costo
// histórico/FIFO en AvoHouse conserve más decimales. No redondear ese historial.
function loyverseCostMatches(value: unknown, expected: number): boolean {
  if (value === null || value === undefined || value === "") return false;
  const actual = Number(value);
  if (!Number.isFinite(actual) || !Number.isFinite(expected)) return false;
  const equal = (n: number) => Math.abs(actual - n) < 0.000001;
  return equal(expected) ||
    equal(Math.round((expected + Number.EPSILON) * 100) / 100) ||
    equal(Math.trunc(expected * 100 + 0.0000001) / 100);
}

function costSyncCanonical(value: any): string {
  const normalize = (v: any): any => {
    if (Array.isArray(v)) return v.map(normalize);
    if (v && typeof v === "object") return Object.fromEntries(
      Object.keys(v).sort().map((key) => [key, normalize(v[key])]),
    );
    return v;
  };
  return JSON.stringify(normalize(value));
}

function costSyncItemFields(item: any): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  const keys = ["id","item_name","description","reference_id","category_id","track_stock",
    "sold_by_weight","is_composite","use_production","components","primary_supplier_id",
    "tax_ids","form","color","image_url","option1_name","option2_name","option3_name"];
  for (const key of keys) if (item[key] !== undefined) out[key] = item[key];
  // GET usa modifier_ids en algunas cuentas; POST espera modifiers_ids.
  const modifiers = item.modifiers_ids ?? item.modifier_ids;
  if (!Array.isArray(modifiers)) throw new Error("No fue posible preservar los modificadores del artículo.");
  out.modifiers_ids = modifiers;
  return out;
}

function costSyncVariantFields(variant: any): Record<string, unknown> {
  if (!variant?.variant_id || !variant?.item_id || !Array.isArray(variant.stores)) {
    throw new Error("No se pudo recuperar la configuración completa de la variante de Loyverse.");
  }
  const out: Record<string, unknown> = {
    variant_id: String(variant.variant_id),
    item_id: String(variant.item_id),
    default_pricing_type: variant.default_pricing_type,
    stores: variant.stores.map((store: any) => {
      if (!store?.store_id) throw new Error("No se pudo preservar una tienda de la variante.");
      const result: Record<string, unknown> = {};
      for (const key of ["store_id","pricing_type","price","available_for_sale","optimal_stock","low_stock"]) {
        if (store[key] !== undefined) result[key] = store[key];
      }
      return result;
    }),
  };
  for (const key of ["sku","reference_variant_id","option1_value","option2_value","option3_value","barcode","default_price"]) {
    if (variant[key] !== null && variant[key] !== undefined) out[key] = variant[key];
  }
  return out;
}

async function updateLoyverseVariantCosts(token: string, variantId: string, cost: number, purchaseCost: number) {
  if (!Number.isFinite(cost) || cost < 0 || !Number.isFinite(purchaseCost) || purchaseCost < 0) {
    throw new Error("El costo de compra no es válido.");
  }
  const liveVariant = await loyverseGet(token, "/variants/" + encodeURIComponent(variantId));
  const itemId = String(liveVariant?.item_id || "");
  if (String(liveVariant?.variant_id || "") !== variantId || !itemId || liveVariant?.deleted_at) {
    throw new Error("No se pudo verificar la variante existente de Loyverse.");
  }
  const item = await loyverseGet(token, "/items/" + encodeURIComponent(itemId));
  if (String(item?.id || "") !== itemId || item.deleted_at || typeof item.track_stock !== "boolean" ||
      !item.item_name || !Array.isArray(item.variants) || !Array.isArray(item.components) ||
      !Array.isArray(item.tax_ids)) {
    throw new Error("No se pudo recuperar la configuración completa del artículo; no se modificó.");
  }
  const variants = item.variants as any[];
  const matches = variants.filter((v: any) => String(v?.variant_id || "") === variantId);
  if (matches.length !== 1 || String(matches[0].item_id || "") !== itemId || matches[0].deleted_at) {
    throw new Error("No se pudo identificar de manera inequívoca la variante del artículo.");
  }
  const current = matches[0];
  const tracked = item.track_stock === true;
  const unchanged = loyverseCostMatches(current.cost, cost) &&
    (!tracked || loyverseCostMatches(current.purchase_cost, purchaseCost));
  if (unchanged) return current;

  const itemFields = costSyncItemFields(item);
  const variantFields = costSyncVariantFields(current);
  const payload: Record<string, unknown> = {
    ...variantFields,
    cost,
  };
  // Los insumos sin control de stock solo admiten el costo de referencia.
  // No enviar purchase_cost en ese caso ni inventar su valor en la copia local.
  if (tracked) payload.purchase_cost = purchaseCost;

  const hasOptions = [item.option1_name, item.option2_name, item.option3_name]
    .some((name) => typeof name === "string" && name.trim() !== "");
  if (!hasOptions) {
    if (variants.length !== 1) throw new Error("El artículo sin opciones no tiene una única variante; no se modificó.");
    // En artículos sin opciones, /variants interpreta incluso una variante
    // existente como una nueva. /items permite actualizarla con sus IDs y
    // preservando toda la configuración actual (probado con ambas botellas).
    await loyversePost(token, "/items", { ...itemFields, variants: [payload] });
  } else {
    // Una variante con opciones se actualiza individualmente; no tocar sus
    // variantes hermanas, ni enviar movimientos de existencias.
    await loyversePost(token, "/variants", payload);
  }

  const verifiedItem = await loyverseGet(token, "/items/" + encodeURIComponent(itemId));
  const verifiedVariants = Array.isArray(verifiedItem?.variants) ? verifiedItem.variants : [];
  const verified = verifiedVariants.find((v: any) => String(v?.variant_id || "") === variantId);
  if (!verified || !loyverseCostMatches(verified.cost, cost) ||
      (tracked && !loyverseCostMatches(verified.purchase_cost, purchaseCost))) {
    throw new Error("Loyverse no confirmó la actualización del costo de la variante " + variantId + ".");
  }
  if (costSyncCanonical(costSyncItemFields(verifiedItem)) !== costSyncCanonical(itemFields) ||
      verifiedVariants.length !== variants.length ||
      costSyncCanonical(costSyncVariantFields(verified)) !== costSyncCanonical(variantFields)) {
    throw new Error("Loyverse modificó datos del artículo distintos de los costos; requiere revisión.");
  }
  for (const previous of variants) {
    if (String(previous.variant_id) === variantId) continue;
    const sibling = verifiedVariants.find((v: any) => String(v?.variant_id || "") === String(previous.variant_id));
    if (!sibling || costSyncCanonical(costSyncVariantFields(sibling)) !== costSyncCanonical(costSyncVariantFields(previous)) ||
        sibling.cost !== previous.cost || sibling.purchase_cost !== previous.purchase_cost) {
      throw new Error("Loyverse devolvió cambios inesperados en otra variante; requiere revisión.");
    }
  }
  return verified;
}

function finiteNumber(value: unknown, field: string): number {
  const n = Number(value);
  if (!Number.isFinite(n)) throw new Error(`El campo ${field} no contiene un número válido.`);
  return n;
}

function requiredString(value: unknown, field: string, max = 200): string {
  const s = typeof value === "string" ? value.trim() : "";
  if (!s) throw new Error(`El campo ${field} es obligatorio.`);
  if (s.length > max) throw new Error(`El campo ${field} supera el límite permitido.`);
  return s;
}

async function getLiveEditData(token: string, itemId: string, variantId: string) {
  const [item, variant, inventory, stores, purchaseRows] = await Promise.all([
    loyverseGet(token, "/items/" + encodeURIComponent(itemId)),
    loyverseGet(token, "/variants/" + encodeURIComponent(variantId)),
    loyverseGet(token, "/inventory?variant_ids=" + encodeURIComponent(variantId) + "&limit=250"),
    loyverseGet(token, "/stores?limit=250"),
    supabaseRequest(
      "/rest/v1/loyverse_item_variants?select=variant_id,purchase_pack_size,purchase_presentation_cost,purchase_presentation_content_ml,purchase_cost_basis&variant_id=eq." +
        encodeURIComponent(variantId) + "&limit=1",
      { method: "GET" },
    ),
  ]);
  const purchase = Array.isArray(purchaseRows) && purchaseRows[0] ? purchaseRows[0] : {};
  return {
    item,
    variant,
    inventory_levels: Array.isArray(inventory?.inventory_levels) ? inventory.inventory_levels : [],
    stores: Array.isArray(stores?.stores) ? stores.stores : [],
    purchase_settings: {
      pack_size: purchase?.purchase_pack_size ?? null,
      presentation_cost: purchase?.purchase_presentation_cost ?? null,
      content_ml: purchase?.purchase_presentation_content_ml ?? null,
      cost_basis: purchase?.purchase_cost_basis ?? "ml",
    },
  };
}

function findStoreOverride(variant: any, storeId: string) {
  const stores = Array.isArray(variant?.stores) ? variant.stores : [];
  return stores.find((s: any) => String(s?.store_id || "") === storeId) ?? null;
}

async function mirrorEditedItem(item: any) {
  const row = {
    id: item?.id,
    handle: item?.handle ?? null,
    item_name: String(item?.item_name ?? "").trim() || "Sin nombre",
    description: item?.description ?? null,
    reference_id: item?.reference_id ?? null,
    category_id: uuidOrNull(item?.category_id),
    track_stock: Boolean(item?.track_stock),
    sold_by_weight: Boolean(item?.sold_by_weight),
    is_composite: Boolean(item?.is_composite),
    use_production: Boolean(item?.use_production),
    primary_supplier_id: uuidOrNull(item?.primary_supplier_id),
    tax_ids: Array.isArray(item?.tax_ids) ? item.tax_ids : [],
    modifiers_ids: Array.isArray(item?.modifiers_ids) ? item.modifiers_ids : [],
    form: item?.form ?? null,
    color: item?.color ?? null,
    image_url: item?.image_url ?? null,
    option1_name: item?.option1_name ?? null,
    option2_name: item?.option2_name ?? null,
    option3_name: item?.option3_name ?? null,
    components: Array.isArray(item?.components) ? item.components : [],
    created_at: parseTimestamp(item?.created_at),
    updated_at: parseTimestamp(item?.updated_at),
    deleted_at: parseTimestamp(item?.deleted_at),
    raw_item: item,
    synced_at: new Date().toISOString(),
  };
  if (uuidOrNull(row.id)) await upsert("/rest/v1/loyverse_items?on_conflict=id", [row]);
}

async function mirrorEditedVariant(variant: any) {
  const row = {
    variant_id: uuidOrNull(variant?.variant_id),
    item_id: uuidOrNull(variant?.item_id),
    sku: variant?.sku ?? null,
    reference_variant_id: variant?.reference_variant_id ?? null,
    option1_value: variant?.option1_value ?? null,
    option2_value: variant?.option2_value ?? null,
    option3_value: variant?.option3_value ?? null,
    barcode: variant?.barcode ?? null,
    cost: variant?.cost ?? null,
    purchase_cost: variant?.purchase_cost ?? null,
    default_pricing_type: variant?.default_pricing_type ?? null,
    default_price: variant?.default_price ?? null,
    stores: Array.isArray(variant?.stores) ? variant.stores : [],
    created_at: parseTimestamp(variant?.created_at),
    updated_at: parseTimestamp(variant?.updated_at),
    deleted_at: parseTimestamp(variant?.deleted_at),
    raw_variant: variant,
    synced_at: new Date().toISOString(),
  };
  if (uuidOrNull(row.variant_id) && uuidOrNull(row.item_id)) {
    await upsert("/rest/v1/loyverse_item_variants?on_conflict=variant_id", [row]);
  }
}

async function mirrorEditedInventory(levels: any[]) {
  const rows = (Array.isArray(levels) ? levels : []).map((level: any) => ({
    variant_id: uuidOrNull(level?.variant_id),
    store_id: uuidOrNull(level?.store_id),
    in_stock: Number(level?.in_stock ?? 0),
    updated_at: parseTimestamp(level?.updated_at),
    raw_inventory: level,
    synced_at: new Date().toISOString(),
  })).filter((r: any) => r.variant_id && r.store_id && Number.isFinite(r.in_stock));
  await upsert("/rest/v1/loyverse_inventory_levels?on_conflict=variant_id,store_id", rows);
}

async function createCatalogItem(token: string, payload: any) {
  const itemName = requiredString(payload?.item_name, "nombre", 64);
  const categoryId = requiredString(payload?.category_id, "categoría", 64);
  const productType = String(payload?.product_type || "regular").trim().toLowerCase();
  if (!["regular", "composite"].includes(productType)) throw new Error("Tipo de producto no válido.");

  const [storeBody, categoryBody] = await Promise.all([
    loyverseGet(token, "/stores?limit=250"),
    loyverseGet(token, "/categories?limit=250"),
  ]);
  const stores = (Array.isArray(storeBody?.stores) ? storeBody.stores : []).filter((store: any) => store?.id && !store?.deleted_at);
  if (stores.length !== 1) throw new Error(stores.length === 0 ? "No se encontró una tienda activa en Loyverse." : "AvoHouse espera una sola tienda activa en Loyverse para crear productos.");
  const storeId = String(stores[0].id);
  const category = (Array.isArray(categoryBody?.categories) ? categoryBody.categories : []).find((entry: any) => String(entry?.id || "") === categoryId);
  if (!category) throw new Error("La categoría seleccionada no existe en Loyverse.");
  const isInsumosCategory = String(category?.name || "").trim().toLowerCase() === "insumos";
  const isMezcladitasCategory = String(category?.name || "").trim().toLowerCase() === "mezcladitas";
  if (isMezcladitasCategory && productType !== "composite") {
    throw new Error("Los productos de la categoría Mezcladitas deben ser de tipo Producto compuesto.");
  }
  const isComposite = productType === "composite";
  const trackStock = isComposite || isInsumosCategory ? false : Boolean(payload?.track_stock);
  const availableForSale = isInsumosCategory ? false : payload?.available_for_sale !== false;
  const purchaseCostBasis = isInsumosCategory && String(payload?.purchase_cost_basis || "ml").trim().toLowerCase() === "unit" ? "unit" : "ml";

  let unitCost: number | null = null;
  let packSize: number | null = null;
  let presentationCost: number | null = null;
  let presentationContentMl: number | null = null;

  if (!isComposite) {
    const purchaseCost = finiteNumber(payload?.purchase_cost, "costo de compra");
    if (purchaseCost < 0 || purchaseCost > 1000000000) throw new Error("El costo de compra debe ser un número válido no negativo.");
    if (isInsumosCategory) {
      packSize = 1;
      presentationCost = purchaseCost;
      if (purchaseCostBasis === "unit") {
        presentationContentMl = null;
        unitCost = purchaseCost;
      } else {
        const contentMl = finiteNumber(payload?.purchase_content_ml, "contenido de la presentación");
        if (contentMl <= 0 || contentMl > 1000000000) throw new Error("El contenido de la presentación debe ser mayor que 0 ml.");
        presentationContentMl = contentMl;
        unitCost = purchaseCost / contentMl;
      }
    } else {
      const pack = finiteNumber(payload?.pack_size, "unidades por presentación");
      if (!Number.isInteger(pack) || pack <= 0 || pack > 100000) throw new Error("Las unidades por presentación deben ser un entero mayor que 0.");
      packSize = pack;
      presentationCost = purchaseCost;
      unitCost = purchaseCost / pack;
    }
  }

  let price = 0;
  if (!isInsumosCategory) {
    price = finiteNumber(payload?.price, "precio");
    if (price < 0 || price > 1000000000) throw new Error("El precio debe ser un número válido no negativo.");
  }

  const lowStockRaw = payload?.low_stock, optimalStockRaw = payload?.optimal_stock;
  let lowStock: number | null = null, optimalStock: number | null = null;
  if (trackStock && lowStockRaw !== undefined && String(lowStockRaw).trim() !== "") {
    lowStock = finiteNumber(lowStockRaw, "stock bajo");
    if (lowStock < 0) throw new Error("El stock bajo no puede ser negativo.");
  }
  if (trackStock && optimalStockRaw !== undefined && String(optimalStockRaw).trim() !== "") {
    optimalStock = finiteNumber(optimalStockRaw, "stock óptimo");
    if (optimalStock < 0) throw new Error("El stock óptimo no puede ser negativo.");
  }

  let initialStock = 0;
  if (trackStock) {
    const stockRaw = payload?.initial_stock === undefined || String(payload.initial_stock).trim() === "" ? 0 : finiteNumber(payload.initial_stock, "existencias iniciales");
    if (stockRaw < 0 || stockRaw > 9999999.999) throw new Error("Las existencias iniciales deben estar entre 0 y 9.999.999,999.");
    initialStock = stockRaw;
  }

  const normalizeComponents = (value: any) => (Array.isArray(value) ? value : [])
    .map((component: any) => ({variant_id:String(component?.variant_id||"").trim(),quantity:Number(component?.quantity)}))
    .filter((component: any) => component.variant_id);
  const components = normalizeComponents(payload?.components);
  if (isComposite) {
    if (!components.length) throw new Error("El producto compuesto debe tener al menos un componente.");
    if (components.length > 100) throw new Error("Un producto no puede superar 100 componentes.");
    const ids = new Set<string>();
    for (const component of components) {
      if (!Number.isFinite(component.quantity) || component.quantity <= 0 || component.quantity > 1000000) throw new Error("Cada componente debe tener una cantidad mayor que 0.");
      if (ids.has(component.variant_id)) throw new Error("No se puede repetir un mismo componente.");
      ids.add(component.variant_id);
      await loyverseGet(token, "/variants/" + encodeURIComponent(component.variant_id));
    }
  }

  const variantPayload: Record<string, unknown> = {
    cost: isComposite ? 0 : unitCost,
    default_pricing_type: "FIXED",
    default_price: price,
    stores: [{
      store_id: storeId, pricing_type: "FIXED", price,
      available_for_sale: availableForSale,
      low_stock: trackStock ? lowStock : null,
      optimal_stock: trackStock ? optimalStock : null,
    }],
  };
  // Loyverse rejects purchase_cost whenever track_stock=false. For untracked
  // Insumos, keep the purchase presentation cost and basis in Supabase while
  // retaining the unit cost on the Loyverse variant for composite recipe costing.
  if (trackStock) variantPayload.purchase_cost = isComposite ? 0 : unitCost;
  const itemPayload: Record<string, unknown> = {
    item_name: itemName, category_id: categoryId, track_stock: trackStock,
    sold_by_weight: false, is_composite: isComposite, use_production: false,
  };
  if (isComposite) itemPayload.components = components;

  const created = await loyversePost(token, "/items", {...itemPayload, variants:[variantPayload]});
  const itemId = String(created?.id || "").trim();
  if (!itemId) throw new Error("Loyverse creó el artículo pero no devolvió su identificador.");
  let liveItem = created;
  let variant = Array.isArray(created?.variants) ? created.variants[0] : null;
  if (!variant?.variant_id) {
    liveItem = await loyverseGet(token, "/items/" + encodeURIComponent(itemId));
    variant = Array.isArray(liveItem?.variants) ? liveItem.variants[0] : null;
  }
  const variantId = String(variant?.variant_id || "").trim();
  if (!variantId) throw new Error("Loyverse creó el artículo pero no devolvió una variante utilizable.");

  let inventoryLevels:any[] = [];
  if (trackStock) {
    const inventoryResponse = await loyversePost(token, "/inventory", {inventory_levels:[{variant_id:variantId,store_id:storeId,stock_after:initialStock}]});
    inventoryLevels = Array.isArray(inventoryResponse?.inventory_levels) ? inventoryResponse.inventory_levels : [];
    if (!inventoryLevels.length) inventoryLevels=[{variant_id:variantId,store_id:storeId,in_stock:initialStock}];
  }
  await mirrorEditedItem(liveItem);
  await mirrorEditedVariant(variant);
  if (!isComposite && packSize !== null && presentationCost !== null) {
    await supabaseRequest("/rest/v1/loyverse_item_variants?variant_id=eq."+encodeURIComponent(variantId),{
      method:"PATCH",headers:{Prefer:"return=minimal"},
      body:JSON.stringify({purchase_pack_size:packSize,purchase_presentation_cost:presentationCost,purchase_presentation_content_ml:presentationContentMl,purchase_cost_basis:purchaseCostBasis}),
    });
  }
  if (inventoryLevels.length) await mirrorEditedInventory(inventoryLevels);
  return {ok:true,item_id:itemId,variant_id:variantId,item_name:String(liveItem?.item_name||itemName),product_type:productType,unit_cost:unitCost,purchase_pack_size:packSize,purchase_presentation_cost:presentationCost,purchase_presentation_content_ml:presentationContentMl,purchase_cost_basis:purchaseCostBasis,initial_stock:trackStock?initialStock:null,available_for_sale:availableForSale,created_at:liveItem?.created_at??null};
}

async function updateCatalogItem(token: string, payload: any) {
  const itemId=requiredString(payload?.item_id,"item_id"),variantId=requiredString(payload?.variant_id,"variant_id");
  const live=await getLiveEditData(token,itemId,variantId),currentItem=live.item,currentVariant=live.variant;
  if(String(currentItem?.id||"")!==itemId)throw new Error("El artículo solicitado no coincide con el artículo de Loyverse.");
  if(String(currentVariant?.variant_id||"")!==variantId)throw new Error("La variante solicitada no coincide con la variante de Loyverse.");
  if(String(currentVariant?.item_id||"")!==itemId)throw new Error("La variante no pertenece al artículo seleccionado.");
  const storeOverrides=Array.isArray(currentVariant?.stores)?currentVariant.stores.filter((s:any)=>s?.store_id):[],storeOverride=storeOverrides[0]??null,storeId=String(storeOverride?.store_id||"");
  if(!storeOverride||!storeId)throw new Error("Loyverse no devolvió una tienda asociada a esta variante.");

  const itemChanges=payload?.item??{},variantChanges=payload?.variant??{},storeChanges=payload?.store??{},inventoryChanges=payload?.inventory??{},purchaseChanges=payload?.purchase??{};
  let itemChanged=false,variantChanged=false,inventoryChanged=false,purchaseSettingsChanged=false;
  const itemName=requiredString(itemChanges?.item_name??currentItem?.item_name,"nombre",64);
  const categoryId=itemChanges?.category_id?String(itemChanges.category_id).trim():null;
  const nextCategoryId=categoryId||String(currentItem?.category_id||"");
  const catBody=await loyverseGet(token,"/categories?limit=250");
  const nextCategory=(Array.isArray(catBody?.categories)?catBody.categories:[]).find((c:any)=>String(c?.id||"")===nextCategoryId);
  const isInsumosCategory=String(nextCategory?.name||"").trim().toLowerCase()==="insumos";
  const currentTrackStock=Boolean(currentItem?.track_stock);
  const requestedTrackStock=itemChanges?.track_stock===undefined?currentTrackStock:Boolean(itemChanges.track_stock);
  const purchaseCostBasis=String(live.purchase_settings?.cost_basis??"ml").trim().toLowerCase();
  const isMlBasedInsumosCategory=isInsumosCategory&&purchaseCostBasis!=="unit";
  const nextTrackStock=Boolean(currentItem?.is_composite)||isMlBasedInsumosCategory?false:requestedTrackStock;

  let nextComponents=Array.isArray(currentItem?.components)?currentItem.components:[];
  if(Boolean(currentItem?.is_composite)&&itemChanges?.components!==undefined){
    const incoming=(Array.isArray(itemChanges.components)?itemChanges.components:[]).map((component:any)=>({variant_id:String(component?.variant_id||"").trim(),quantity:Number(component?.quantity)})).filter((component:any)=>component.variant_id);
    if(!incoming.length)throw new Error("El producto compuesto debe tener al menos un componente.");
    const ids=new Set<string>();
    for(const component of incoming){
      if(!Number.isFinite(component.quantity)||component.quantity<=0||component.quantity>1000000)throw new Error("Cada componente debe tener una cantidad mayor que 0.");
      if(component.variant_id===variantId)throw new Error("Un producto compuesto no puede incluirse a sí mismo.");
      if(ids.has(component.variant_id))throw new Error("No se puede repetir un mismo componente.");
      ids.add(component.variant_id);
    }
    nextComponents=incoming;
  }

  if(itemName!==String(currentItem?.item_name??"").trim()||String(categoryId??"")!==String(currentItem?.category_id??"")||nextTrackStock!==currentTrackStock||(Boolean(currentItem?.is_composite)&&itemChanges?.components!==undefined&&JSON.stringify(nextComponents)!==JSON.stringify(currentItem?.components??[]))){
    itemChanged=true;

    let liveVariants=Array.isArray(currentItem?.variants)?currentItem.variants:[];
    if(!liveVariants.length){
      const variantBody=await loyverseGet(token,"/variants?items_ids="+encodeURIComponent(itemId)+"&limit=250");
      liveVariants=Array.isArray(variantBody?.variants)?variantBody.variants:[];
    }
    if(!liveVariants.length)throw new Error("Loyverse no devolvió la variante existente del artículo "+itemName+".");

    const hasVariantOptions=Boolean(
      String(currentItem?.option1_name??"").trim()||
      String(currentItem?.option2_name??"").trim()||
      String(currentItem?.option3_name??"").trim()
    );
    const itemPayload:Record<string,unknown>={
      id:itemId,
      item_name:itemName,
      category_id:nextCategoryId||null,
      track_stock:nextTrackStock,
      sold_by_weight:Boolean(currentItem?.sold_by_weight),
      is_composite:Boolean(currentItem?.is_composite),
      use_production:Boolean(currentItem?.use_production),
      components:Boolean(currentItem?.is_composite)?nextComponents:[],
      primary_supplier_id:currentItem?.primary_supplier_id??null,
      tax_ids:Array.isArray(currentItem?.tax_ids)?currentItem.tax_ids:[],
      modifiers_ids:Array.isArray(currentItem?.modifiers_ids)?currentItem.modifiers_ids:[],
      form:currentItem?.form??"SQUARE",
      color:currentItem?.color??"GREY",
      image_url:currentItem?.image_url??null,
      option1_name:currentItem?.option1_name??null,
      option2_name:currentItem?.option2_name??null,
      option3_name:currentItem?.option3_name??null,
    };
    if(hasVariantOptions){
      itemPayload.variants=liveVariants.map((v:any)=>({
        variant_id:v?.variant_id,
        item_id:v?.item_id??itemId,
        sku:v?.sku,
        reference_variant_id:v?.reference_variant_id??null,
        option1_value:v?.option1_value??null,
        option2_value:v?.option2_value??null,
        option3_value:v?.option3_value??null,
        barcode:v?.barcode??null,
        cost:v?.cost??null,
        purchase_cost:v?.purchase_cost??null,
        default_pricing_type:v?.default_pricing_type??"VARIABLE",
        default_price:v?.default_price??null,
        stores:Array.isArray(v?.stores)?v.stores:[],
      }));
      for(const v of itemPayload.variants as any[]){
        for(const key of ["sku","barcode"])if(v[key]===undefined)delete v[key];
      }
    }
    await loyversePost(token,"/items",itemPayload);
  }

  const nextVariant:any={...currentVariant,variant_id:variantId,item_id:itemId};
  const currentPurchaseSettings=live.purchase_settings??{};
  const hasPackInput=purchaseChanges?.pack_size!==undefined;
  const hasPresentationCostInput=purchaseChanges?.presentation_cost!==undefined;
  const hasContentInput=purchaseChanges?.presentation_content_ml!==undefined;
  let nextPackSize=currentPurchaseSettings?.pack_size==null?null:Number(currentPurchaseSettings.pack_size);
  let nextPresentationCost=currentPurchaseSettings?.presentation_cost==null?null:Number(currentPurchaseSettings.presentation_cost);
  let nextContentMl=currentPurchaseSettings?.content_ml==null?null:Number(currentPurchaseSettings.content_ml);
  if(hasContentInput){
    const contentInput=purchaseChanges?.presentation_content_ml;
    nextContentMl=contentInput===null||contentInput===""?null:Number(contentInput);
  }

  if(!isInsumosCategory&&hasContentInput)nextContentMl=null;
  if(isMlBasedInsumosCategory){
    if(!hasPresentationCostInput && (nextPresentationCost===null||!Number.isFinite(nextPresentationCost))) throw new Error("El producto de la categoría Insumos requiere un costo de compra por presentación.");
    if(!hasContentInput && (nextContentMl===null||!Number.isFinite(nextContentMl)||nextContentMl<=0)) throw new Error("El producto de la categoría Insumos requiere el contenido de la presentación en ml.");
    const contentRaw=hasContentInput?String(purchaseChanges?.presentation_content_ml??"").trim():String(nextContentMl??"").trim();
    const presentationRaw=hasPresentationCostInput?String(purchaseChanges?.presentation_cost??"").trim():String(nextPresentationCost??"").trim();
    const content=Number(contentRaw),presentation=Number(presentationRaw);
    if(contentRaw===""||!Number.isFinite(content)||content<=0||content>1000000000)throw new Error("El contenido de la presentación debe ser mayor que 0 ml.");
    if(presentationRaw===""||!Number.isFinite(presentation)||presentation<0||presentation>1000000000)throw new Error("El costo de compra debe ser un número válido no negativo.");
    nextPackSize=1;nextContentMl=content;nextPresentationCost=presentation;
    const costPerMl=presentation/content;
    nextVariant.cost=costPerMl;nextVariant.purchase_cost=costPerMl;
    storeChanges.available_for_sale=false;
  }else if(hasPackInput||hasPresentationCostInput){
    const packRaw=String(purchaseChanges?.pack_size??"").trim(),presentationRaw=String(purchaseChanges?.presentation_cost??"").trim();
    if((packRaw!==""||presentationRaw!=="")&&(packRaw===""||presentationRaw===""))throw new Error("Para calcular el costo unitario debes indicar las unidades por presentación y el costo de compra.");
    if(packRaw===""&&presentationRaw===""){nextPackSize=null;nextPresentationCost=null;}
    else{
      const pack=Number(packRaw),presentationCost=Number(presentationRaw);
      if(!Number.isInteger(pack)||pack<=0||pack>100000)throw new Error("Las unidades por presentación deben ser un entero mayor que 0.");
      if(!Number.isFinite(presentationCost)||presentationCost<0||presentationCost>1000000000)throw new Error("El costo de compra debe ser un número válido no negativo.");
      nextPackSize=pack;nextPresentationCost=presentationCost;nextVariant.cost=presentationCost/pack;nextVariant.purchase_cost=presentationCost/pack;
    }
  }

  if(variantChanges?.sku!==undefined){const sku=String(variantChanges.sku).trim();if(!sku&&String(currentVariant?.sku??"").trim())throw new Error("El SKU no puede quedar vacío al editar una variante existente.");if(sku.length>40)throw new Error("El SKU no puede superar 40 caracteres.");nextVariant.sku=sku||currentVariant?.sku||undefined;}
  if(variantChanges?.barcode!==undefined){const barcode=String(variantChanges.barcode).trim();if(barcode.length>128)throw new Error("El código de barras no puede superar 128 caracteres.");nextVariant.barcode=barcode||currentVariant?.barcode||undefined;}
  for(const field of ["cost","purchase_cost","default_price"]){if(variantChanges?.[field]!==undefined&&variantChanges[field]!==""){const n=finiteNumber(variantChanges[field],field);if(n<0)throw new Error(`El campo ${field} no puede ser negativo.`);nextVariant[field]=n;}}
  if(variantChanges?.default_pricing_type!==undefined){const pricingType=String(variantChanges.default_pricing_type);if(!["FIXED","VARIABLE"].includes(pricingType))throw new Error("Tipo de precio no válido.");nextVariant.default_pricing_type=pricingType;}

  const nextStore:any={...storeOverride,store_id:storeId};
  if(storeChanges?.price!==undefined&&storeChanges.price!==""){const price=finiteNumber(storeChanges.price,"precio");if(price<0)throw new Error("El precio no puede ser negativo.");nextStore.price=price;}
  if(storeChanges?.available_for_sale!==undefined)nextStore.available_for_sale=Boolean(storeChanges.available_for_sale);
  if(storeChanges?.low_stock!==undefined&&storeChanges.low_stock!==""){const low=finiteNumber(storeChanges.low_stock,"stock bajo");if(low<0)throw new Error("El stock bajo no puede ser negativo.");nextStore.low_stock=low;}
  if(storeChanges?.optimal_stock!==undefined&&storeChanges.optimal_stock!==""){const optimal=finiteNumber(storeChanges.optimal_stock,"stock óptimo");if(optimal<0)throw new Error("El stock óptimo no puede ser negativo.");nextStore.optimal_stock=optimal;}
  if(variantChanges?.default_price!==undefined&&variantChanges.default_price!=="")nextStore.price=Number(nextVariant.default_price);
  if(isInsumosCategory)nextStore.available_for_sale=false;

  nextVariant.stores=(Array.isArray(currentVariant?.stores)?currentVariant.stores:[]).map((store:any)=>String(store?.store_id||"")===storeId?nextStore:store);

  const changedVariantFields=String(nextVariant?.sku??"")!==String(currentVariant?.sku??"")||String(nextVariant?.barcode??"")!==String(currentVariant?.barcode??"")||Number(nextVariant?.cost??0)!==Number(currentVariant?.cost??0)||Number(nextVariant?.purchase_cost??0)!==Number(currentVariant?.purchase_cost??0)||String(nextVariant?.default_pricing_type??"")!==String(currentVariant?.default_pricing_type??"")||Number(nextVariant?.default_price??0)!==Number(currentVariant?.default_price??0)||JSON.stringify(nextVariant.stores)!==JSON.stringify(currentVariant.stores);

  if(changedVariantFields){variantChanged=true;const variantPayload:Record<string,unknown>={variant_id:variantId,item_id:itemId,reference_variant_id:currentVariant?.reference_variant_id??null,option1_value:currentVariant?.option1_value??null,option2_value:currentVariant?.option2_value??null,option3_value:currentVariant?.option3_value??null,sku:nextVariant?.sku??undefined,barcode:nextVariant?.barcode??undefined,cost:nextVariant?.cost??0,purchase_cost:nextVariant?.purchase_cost??0,default_pricing_type:nextVariant?.default_pricing_type??"VARIABLE",default_price:nextVariant?.default_price??null,stores:nextVariant.stores};
    if(variantPayload.sku===undefined)delete variantPayload.sku;if(variantPayload.barcode===undefined)delete variantPayload.barcode;
    await loyversePost(token,"/variants",variantPayload);
  }

  const currentPackComparable=currentPurchaseSettings?.pack_size==null?null:Number(currentPurchaseSettings.pack_size);
  const currentPresentationComparable=currentPurchaseSettings?.presentation_cost==null?null:Number(currentPurchaseSettings.presentation_cost);
  const currentContentComparable=currentPurchaseSettings?.content_ml==null?null:Number(currentPurchaseSettings.content_ml);
  purchaseSettingsChanged=nextPackSize!==currentPackComparable||nextPresentationCost!==currentPresentationComparable||nextContentMl!==currentContentComparable;

  if(inventoryChanges?.stock_after!==undefined&&inventoryChanges.stock_after!==""&&nextTrackStock&&!isMlBasedInsumosCategory){
    const stockAfter=finiteNumber(inventoryChanges.stock_after,"existencias");if(stockAfter<0)throw new Error("Las existencias no pueden ser negativas desde esta pantalla.");
    const currentLevel=(Array.isArray(live.inventory_levels)?live.inventory_levels:[]).find((level:any)=>String(level?.store_id||"")===storeId),currentStock=currentLevel?Number(currentLevel.in_stock??0):0;
    if(stockAfter!==currentStock){inventoryChanged=true;await loyversePost(token,"/inventory",{inventory_levels:[{variant_id:variantId,store_id:storeId,stock_after:stockAfter}]});}
  }

  const verified=await getLiveEditData(token,itemId,variantId),verifiedStore=findStoreOverride(verified.variant,storeId),verifiedLevel=(Array.isArray(verified.inventory_levels)?verified.inventory_levels:[]).find((level:any)=>String(level?.store_id||"")===storeId);
  if(itemChanged&&(String(verified.item?.item_name??"").trim()!==itemName||String(verified.item?.category_id??"")!==String(categoryId??"")||Boolean(verified.item?.track_stock)!==nextTrackStock||(Boolean(currentItem?.is_composite)&&itemChanges?.components!==undefined&&JSON.stringify(verified.item?.components??[])!==JSON.stringify(nextComponents))))throw new Error("La verificación posterior a la actualización del artículo o composición no coincidió con lo solicitado.");

  if(variantChanged){
    const expectedSku=nextVariant?.sku,expectedBarcode=nextVariant?.barcode;
    if((expectedSku!==undefined&&String(verified.variant?.sku??"")!==String(expectedSku))||(expectedBarcode!==undefined&&String(verified.variant?.barcode??"")!==String(expectedBarcode))||Number(verified.variant?.cost??0)!==Number(nextVariant?.cost??0)||Number(verified.variant?.purchase_cost??0)!==Number(nextVariant?.purchase_cost??0)||Number(verified.variant?.default_price??0)!==Number(nextVariant?.default_price??0)||String(verified.variant?.default_pricing_type??"")!==String(nextVariant?.default_pricing_type??""))throw new Error("La verificación posterior a la actualización de la variante no coincidió con lo solicitado.");
    const verifiedStoreAgain=findStoreOverride(verified.variant,storeId);
    for(const key of ["price","available_for_sale","low_stock","optimal_stock"])if(nextStore?.[key]!==undefined&&JSON.stringify(verifiedStoreAgain?.[key])!==JSON.stringify(nextStore?.[key]))throw new Error("La verificación posterior de la configuración de tienda no coincidió con lo solicitado.");
  }
  if(inventoryChanged){const verifiedStock=Number(verifiedLevel?.in_stock),expectedStock=Number(inventoryChanges.stock_after);if(!Number.isFinite(verifiedStock)||verifiedStock!==expectedStock)throw new Error("La verificación posterior al cambio de existencias no coincidió con lo solicitado.");}

  if(purchaseSettingsChanged){
    const saved=await supabaseRequest("/rest/v1/loyverse_item_variants?variant_id=eq."+encodeURIComponent(variantId),{
      method:"PATCH",headers:{Prefer:"return=representation"},
      body:JSON.stringify({purchase_pack_size:nextPackSize,purchase_presentation_cost:nextPresentationCost,purchase_presentation_content_ml:nextContentMl,synced_at:new Date().toISOString()})
    });
    const savedRow=Array.isArray(saved)?saved[0]:null;
    const savedPack=savedRow?.purchase_pack_size==null?null:Number(savedRow.purchase_pack_size),savedPresentation=savedRow?.purchase_presentation_cost==null?null:Number(savedRow.purchase_presentation_cost),savedContent=savedRow?.purchase_presentation_content_ml==null?null:Number(savedRow.purchase_presentation_content_ml);
    if(savedPack!==nextPackSize||savedPresentation!==nextPresentationCost||savedContent!==nextContentMl)throw new Error("La verificación posterior de la presentación, contenido y costo de compra no coincidió con lo solicitado.");
  }
  await mirrorEditedItem(verified.item);await mirrorEditedVariant(verified.variant);await mirrorEditedInventory(verified.inventory_levels);
  return{ok:true,item:verified.item,variant:verified.variant,inventory_levels:verified.inventory_levels,stores:verified.stores,store_id:storeId,changed:{item:itemChanged,variant:variantChanged,inventory:inventoryChanged,purchase_settings:purchaseSettingsChanged},edited_at:new Date().toISOString()};
}


function normalizeCatalogName(value: unknown): string {
  return String(value || "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").trim().toLocaleLowerCase("es");
}

async function updateCompositeRecipeComponentsSafely(token: string, itemSummary: any, components: any[]) {
  const itemId = requiredString(itemSummary?.id, "artículo compuesto");
  const currentItem = await loyverseGet(token, "/items/" + encodeURIComponent(itemId));
  if (String(currentItem?.id || "") !== itemId || !Boolean(currentItem?.is_composite)) {
    throw new Error("No se pudo verificar el producto compuesto " + String(itemSummary?.item_name || itemId) + ".");
  }
  let variants = Array.isArray(currentItem?.variants) ? currentItem.variants : [];
  if (!variants.length) {
    const body = await loyverseGet(token, "/variants?items_ids=" + encodeURIComponent(itemId) + "&limit=250");
    variants = Array.isArray(body?.variants) ? body.variants.filter((v: any) => String(v?.item_id || "") === itemId) : [];
  }
  if (!variants.length || variants.some((v: any) => !v?.variant_id)) {
    throw new Error("No pude recuperar las variantes existentes de " + String(currentItem?.item_name || itemId) + "; no modifiqué su receta.");
  }
  const variantPayloads = variants.map((v: any) => {
    const out: Record<string, unknown> = {
      variant_id: String(v.variant_id),
      item_id: String(v.item_id || itemId),
      default_pricing_type: String(v.default_pricing_type || "FIXED"),
      stores: (Array.isArray(v.stores) ? v.stores : []).map((store: any) => ({
        store_id: String(store?.store_id || ""),
        pricing_type: String(store?.pricing_type || "FIXED"),
        price: Number(store?.price ?? 0),
        available_for_sale: store?.available_for_sale !== false,
        low_stock: store?.low_stock ?? null,
        optimal_stock: store?.optimal_stock ?? null,
      })).filter((store: any) => store.store_id),
    };
    if (v.sku !== null && v.sku !== undefined && String(v.sku).trim()) out.sku = String(v.sku);
    if (v.reference_variant_id) out.reference_variant_id = String(v.reference_variant_id);
    if (v.barcode) out.barcode = String(v.barcode);
    if (v.option1_value !== null && v.option1_value !== undefined) out.option1_value = v.option1_value;
    if (v.option2_value !== null && v.option2_value !== undefined) out.option2_value = v.option2_value;
    if (v.option3_value !== null && v.option3_value !== undefined) out.option3_value = v.option3_value;
    if (v.cost !== null && v.cost !== undefined && Number.isFinite(Number(v.cost))) out.cost = Number(v.cost);
    if (Boolean(currentItem?.track_stock) && v.purchase_cost !== null && v.purchase_cost !== undefined && Number.isFinite(Number(v.purchase_cost))) out.purchase_cost = Number(v.purchase_cost);
    if (v.default_price !== null && v.default_price !== undefined && Number.isFinite(Number(v.default_price))) out.default_price = Number(v.default_price);
    return out;
  });
  const payload: Record<string, unknown> = {
    id: itemId,
    item_name: String(currentItem.item_name || itemSummary.item_name),
    category_id: currentItem.category_id ?? null,
    track_stock: Boolean(currentItem.track_stock),
    sold_by_weight: Boolean(currentItem.sold_by_weight),
    is_composite: true,
    use_production: Boolean(currentItem.use_production),
    components: components.map((c: any) => ({ variant_id: String(c.variant_id), quantity: Number(c.quantity) })),
    primary_supplier_id: currentItem.primary_supplier_id ?? null,
    tax_ids: Array.isArray(currentItem.tax_ids) ? currentItem.tax_ids : [],
    modifiers_ids: Array.isArray(currentItem.modifiers_ids) ? currentItem.modifiers_ids : [],
    form: currentItem.form || "SQUARE",
    color: currentItem.color || "GREY",
    option1_name: currentItem.option1_name ?? null,
    option2_name: currentItem.option2_name ?? null,
    option3_name: currentItem.option3_name ?? null,
    variants: variantPayloads,
  };
  if (currentItem.description !== undefined) payload.description = currentItem.description;
  if (currentItem.reference_id !== undefined) payload.reference_id = currentItem.reference_id;
  if (currentItem.image_url !== undefined) payload.image_url = currentItem.image_url;
  await loyversePost(token, "/items", payload);
  const verified = await loyverseGet(token, "/items/" + encodeURIComponent(itemId));
  const normalize = (list: any[]) => (Array.isArray(list) ? list : [])
    .map((c: any) => ({ variant_id: String(c?.variant_id || ""), quantity: Number(c?.quantity) }))
    .sort((a: any, b: any) => a.variant_id.localeCompare(b.variant_id));
  if (JSON.stringify(normalize(verified?.components)) !== JSON.stringify(normalize(payload.components))) {
    throw new Error("Loyverse no confirmó la receta actualizada de " + String(currentItem?.item_name || itemId) + ".");
  }
  await mirrorEditedItem(verified);
  const finalVariants = Array.isArray(verified?.variants) ? verified.variants : variantPayloads;
  for (const variant of finalVariants) await mirrorEditedVariant({ ...variant, item_id: itemId });
  return verified;
}

async function configureAmarilloTajin(token: string) {
  const [initialItemsBody, categoriesBody] = await Promise.all([
    loyverseGet(token, "/items?limit=250&show_deleted=false"),
    loyverseGet(token, "/categories?limit=250"),
  ]);
  const initialItems = (Array.isArray(initialItemsBody?.items) ? initialItemsBody.items : [])
    .filter((item: any) => item?.id && !item?.deleted_at);
  const categories = Array.isArray(categoriesBody?.categories) ? categoriesBody.categories : [];
  const insumosCategory = categories.find((category: any) => normalizeCatalogName(category?.name) === "insumos");
  if (!insumosCategory?.id) throw new Error("No se encontró la categoría Insumos en Loyverse.");

  const exactTajinMatches = initialItems.filter((item: any) => normalizeCatalogName(item?.item_name) === "tajin");
  if (exactTajinMatches.length > 1) throw new Error("Hay varios artículos llamados Tajín en Loyverse. No cambié las recetas para evitar elegir el insumo equivocado.");

  let tajinItemId = "";
  let tajinVariantId = "";
  if (exactTajinMatches.length === 1) {
    const existing = exactTajinMatches[0];
    if (String(existing.category_id || "") !== String(insumosCategory.id)) {
      throw new Error("Ya existe un artículo llamado Tajín fuera de Insumos. No lo moví ni modifiqué; revisa ese registro antes de continuar.");
    }
    const variants = Array.isArray(existing.variants) ? existing.variants : [];
    if (variants.length !== 1 || !variants[0]?.variant_id) {
      throw new Error("El artículo Tajín existente no tiene una única variante identificable. No cambié las recetas.");
    }
    tajinItemId = String(existing.id);
    tajinVariantId = String(variants[0].variant_id);
    const liveTajinItem = await loyverseGet(token, "/items/" + encodeURIComponent(tajinItemId));
    if (String(liveTajinItem?.category_id || "") !== String(insumosCategory.id)) {
      throw new Error("El insumo Tajín dejó de estar en la categoría Insumos; no lo moví automáticamente.");
    }
    if (liveTajinItem?.track_stock !== false) {
      throw new Error("Tajín tiene control de existencias activo. No lo desactivé para evitar que Loyverse borre existencias.");
    }
    const liveTajinVariant = await loyverseGet(token, "/variants/" + encodeURIComponent(tajinVariantId));
    if (Math.abs(Number(liveTajinVariant?.cost) - 1000) > 0.000001) {
      // Update only cost. Do not send item_id, options, stores, or purchase_cost:
      // this is an untracked Insumo and Loyverse rejects purchase_cost for it.
      await loyversePost(token, "/variants", { variant_id: tajinVariantId, cost: 1000 });
    }
    let verifiedTajinVariant = await loyverseGet(token, "/variants/" + encodeURIComponent(tajinVariantId));
    if (Math.abs(Number(verifiedTajinVariant?.cost) - 1000) > 0.000001) {
      throw new Error("Loyverse no confirmó el costo unitario de $1.000 para Tajín.");
    }
    const currentStores = Array.isArray(verifiedTajinVariant?.stores) ? verifiedTajinVariant.stores : [];
    if (currentStores.some((store: any) => store?.available_for_sale !== false || Number(store?.price) !== 0)) {
      await loyversePost(token, "/variants", {
        variant_id: tajinVariantId,
        stores: currentStores.map((store: any) => ({
          store_id: String(store?.store_id || ""),
          pricing_type: String(store?.pricing_type || "FIXED"),
          price: 0,
          available_for_sale: false,
          low_stock: store?.low_stock ?? null,
          optimal_stock: store?.optimal_stock ?? null,
        })).filter((store: any) => store.store_id),
      });
      verifiedTajinVariant = await loyverseGet(token, "/variants/" + encodeURIComponent(tajinVariantId));
      if ((Array.isArray(verifiedTajinVariant?.stores) ? verifiedTajinVariant.stores : []).some((store: any) => store?.available_for_sale !== false || Number(store?.price) !== 0)) {
        throw new Error("No se pudo confirmar que Tajín esté deshabilitado para la venta.");
      }
    }
    await supabaseRequest("/rest/v1/loyverse_item_variants?variant_id=eq." + encodeURIComponent(tajinVariantId), {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({
        purchase_cost_basis: "unit",
        purchase_pack_size: 1,
        purchase_presentation_cost: 1000,
        purchase_presentation_content_ml: null,
        synced_at: new Date().toISOString(),
      }),
    });
    await mirrorEditedItem(await loyverseGet(token, "/items/" + encodeURIComponent(tajinItemId)));
    await mirrorEditedVariant(verifiedTajinVariant);
  } else {
    const created = await createCatalogItem(token, {
      item_name: "Tajín",
      category_id: String(insumosCategory.id),
      product_type: "regular",
      purchase_cost: 1000,
      purchase_cost_basis: "unit",
      price: 0,
      track_stock: false,
      available_for_sale: false,
    });
    tajinItemId = String(created?.item_id || "");
    tajinVariantId = String(created?.variant_id || "");
    if (!tajinItemId || !tajinVariantId) throw new Error("No se pudo crear una variante independiente de Tajín.");
  }

  const refreshedBody = await loyverseGet(token, "/items?limit=250&show_deleted=false");
  const items = (Array.isArray(refreshedBody?.items) ? refreshedBody.items : [])
    .filter((item: any) => item?.id && !item?.deleted_at);
  const findItem = (name: string) => {
    const matches = items.filter((item: any) => normalizeCatalogName(item?.item_name) === normalizeCatalogName(name));
    if (matches.length !== 1) throw new Error("No se pudo identificar de forma única el artículo " + name + " en Loyverse.");
    return matches[0];
  };
  const findVariant = async (name: string, sku: string) => {
    const item = findItem(name);
    let variants = Array.isArray(item.variants) ? item.variants : [];
    if (!variants.length) {
      const fresh = await loyverseGet(token, "/items/" + encodeURIComponent(String(item.id)));
      variants = Array.isArray(fresh?.variants) ? fresh.variants : [];
    }
    const matches = variants.filter((variant: any) => String(variant?.sku || "") === sku);
    if (matches.length !== 1 || !matches[0]?.variant_id) throw new Error("No se pudo identificar la variante SKU " + sku + " de " + name + ".");
    return { item, variant: matches[0] };
  };

  const [water, fullLiquor, halfLiquor, lemon, tajin, fullComposite, halfComposite] = await Promise.all([
    findVariant("BAgua", "10010"),
    findVariant("Aguardiente amarillo", "10013"),
    findVariant("Aguardiente amarillo 1/2", "10015"),
    findVariant("Limón", "10039"),
    (async () => {
      const item = findItem("Tajín");
      const fresh = await loyverseGet(token, "/items/" + encodeURIComponent(String(item.id)));
      const variants = Array.isArray(fresh?.variants) ? fresh.variants : [];
      const found = variants.find((variant: any) => String(variant?.variant_id || "") === tajinVariantId);
      if (!found) throw new Error("No se pudo verificar la variante del insumo Tajín.");
      return { item: fresh, variant: found };
    })(),
    findVariant("CAmarillo botella", "10014"),
    findVariant("CAmarillo 1/2", "10016"),
  ]);
  if (!Boolean(fullComposite.item?.is_composite) || !Boolean(halfComposite.item?.is_composite)) {
    throw new Error("Una de las presentaciones de CAmarillo no está configurada como producto compuesto. No actualicé sus recetas.");
  }

  const makeComponents = (liquorVariantId: string) => [
    { variant_id: String(water.variant.variant_id), quantity: 1 },
    { variant_id: liquorVariantId, quantity: 1 },
    { variant_id: String(lemon.variant.variant_id), quantity: 1 },
    { variant_id: tajinVariantId, quantity: 1 },
  ];
  const targetRecipes = [
    { ...fullComposite, components: makeComponents(String(fullLiquor.variant.variant_id)) },
    { ...halfComposite, components: makeComponents(String(halfLiquor.variant.variant_id)) },
  ];

  const updatedRecipes: string[] = [];
  for (const recipe of targetRecipes) {
    const current = Array.isArray(recipe.item?.components) ? recipe.item.components : [];
    const wanted = recipe.components;
    const normalizeComponents = (components: any[]) => components
      .map((component: any) => ({ variant_id: String(component?.variant_id || ""), quantity: Number(component?.quantity) }))
      .sort((a: any, b: any) => a.variant_id.localeCompare(b.variant_id));
    if (JSON.stringify(normalizeComponents(current)) === JSON.stringify(normalizeComponents(wanted))) continue;

    await updateCompositeRecipeComponentsSafely(token, recipe.item, wanted);
    updatedRecipes.push(String(recipe.item.item_name));
  }

  return {
    ok: true,
    tajin: { item_id: tajinItemId, variant_id: tajinVariantId, name: "Tajín", purchase_cost: 1000, cost_basis: "unit", track_stock: false, available_for_sale: false },
    recipes_updated: updatedRecipes,
    recipes_verified: ["CAmarillo botella", "CAmarillo 1/2"],
    inventory_adjusted: 0,
  };
}

async function setPurchasePackSize(payload: any) {
  const variantId = requiredString(payload?.variant_id, "variant_id");
  const value = finiteNumber(payload?.pack_size, "presentación");
  if (!Number.isFinite(value) || value <= 0 || value > 100000) {
    throw new Error("La presentación debe ser un número mayor que 0.");
  }

  const rows = await supabaseRequest(
    "/rest/v1/loyverse_item_variants?select=variant_id&variant_id=eq." + encodeURIComponent(variantId) + "&limit=1",
    { method: "GET" },
  );
  if (!Array.isArray(rows) || !rows.length) {
    throw new Error("La variante no existe en el catálogo de AvoHouse.");
  }

  await supabaseRequest(
    "/rest/v1/loyverse_item_variants?variant_id=eq." + encodeURIComponent(variantId),
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({ purchase_pack_size: value, synced_at: new Date().toISOString() }),
    },
  );

  return { ok: true, variant_id: variantId, pack_size: value, saved_at: new Date().toISOString() };
}

async function createPurchaseRecord(userId: string, purchaseDate: string, notes: string | null, lines: any[], totalUnits: number, totalValue: number, purchaseType: "inventory" | "insumo" = "inventory") {
  const created = await supabaseRequest("/rest/v1/avohouse_inventory_purchases", {
    method: "POST",
    headers: { Prefer: "return=representation" },
    body: JSON.stringify({ purchase_date: purchaseDate, purchase_type: purchaseType, created_by: userId, status: "processing", line_count: lines.length, total_units: totalUnits, total_value: totalValue, notes }),
  });
  if (!Array.isArray(created) || !created[0]?.id) throw new Error("No se pudo crear el registro de la compra.");
  return created[0];
}

async function patchPurchase(purchaseId: string, data: Record<string, unknown>) {
  await supabaseRequest("/rest/v1/avohouse_inventory_purchases?id=eq." + encodeURIComponent(purchaseId), {
    method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify(data),
  });
}

async function getCostDerivations(sourceVariantIds: string[] = []) {
  let path = "/rest/v1/avohouse_inventory_cost_derivations?select=id,source_variant_id,target_variant_id,source_content_ml,fallback_unit_cost,active&active=eq.true";
  if (sourceVariantIds.length) {
    path += "&source_variant_id=in.(" + encodeURIComponent(sourceVariantIds.join(",")) + ")";
  }
  const rows = await supabaseRequest(path, { method: "GET" });
  return Array.isArray(rows) ? rows : [];
}

async function getLatestCompletedPurchaseLine(variantId: string, excludePurchaseId = "") {
  const purchases = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchases?select=id,purchase_date,created_at&status=eq.completed&deleted_at=is.null&order=purchase_date.desc,created_at.desc,id.desc&limit=1000",
    { method: "GET" },
  );
  if (!Array.isArray(purchases) || !purchases.length) return null;
  const purchaseOrder = new Map<string, number>();
  const purchaseMeta = new Map<string, any>();
  purchases.forEach((p: any, index: number) => {
    const id = String(p.id);
    purchaseOrder.set(id, index);
    purchaseMeta.set(id, p);
  });

  const lines = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchase_lines?select=purchase_id,unit_cost,purchase_total_value,presentation_quantity,pack_size,presentation_content_ml,purchase_unit,cost_only,created_at&variant_id=eq." +
      encodeURIComponent(variantId) + "&limit=1000",
    { method: "GET" },
  );
  if (!Array.isArray(lines) || !lines.length) return null;

  const candidates = lines
    .filter((line: any) => {
      const purchaseId = String(line.purchase_id);
      return purchaseOrder.has(purchaseId) &&
        purchaseId !== excludePurchaseId &&
        Number.isFinite(Number(line.unit_cost)) &&
        Number(line.unit_cost) > 0;
    })
    .sort((a: any, b: any) => {
      const pa = purchaseOrder.get(String(a.purchase_id)) ?? 999999;
      const pb = purchaseOrder.get(String(b.purchase_id)) ?? 999999;
      if (pa !== pb) return pa - pb;
      return String(b.created_at || "").localeCompare(String(a.created_at || ""));
    });

  const line = candidates[0];
  if (!line) return null;
  const purchase = purchaseMeta.get(String(line.purchase_id)) ?? {};
  return {
    ...line,
    purchase_date: purchase.purchase_date ?? null,
    purchase_created_at: purchase.created_at ?? null,
  };
}

async function getLatestCompletedSourceUnitCost(sourceVariantId: string) {
  const latest = await getLatestCompletedPurchaseLine(sourceVariantId);
  return latest ? Number(latest.unit_cost) : null;
}

async function setCurrentPurchaseCost(token: string, variantId: string) {
  const latest = await getLatestCompletedPurchaseLine(variantId);
  if (!latest) return null;

  const unitCost = Number(latest.unit_cost);
  const isCostOnly = Boolean(latest.cost_only);
  const presentationQuantity = isCostOnly ? 1 : Number(latest.presentation_quantity);
  const purchaseTotalValue = Number(latest.purchase_total_value);
  const packSizeRaw = latest.pack_size;
  const packSize = packSizeRaw === null || packSizeRaw === undefined || packSizeRaw === ""
    ? null
    : Number(packSizeRaw);
  const presentationCost = isCostOnly
    ? unitCost * Number(packSize || 1)
    : purchaseTotalValue / presentationQuantity;

  if (!Number.isFinite(unitCost) || unitCost < 0) {
    throw new Error("No se pudo determinar un costo unitario válido para " + variantId + ".");
  }
  if (!Number.isFinite(presentationCost) || presentationCost <= 0 ||
      (!isCostOnly && (!Number.isFinite(presentationQuantity) || presentationQuantity <= 0 ||
        !Number.isFinite(purchaseTotalValue) || purchaseTotalValue <= 0))) {
    throw new Error("No se pudo determinar el costo por presentación de " + variantId + ".");
  }
  if (packSize !== null && (!Number.isInteger(packSize) || packSize <= 0)) {
    throw new Error("La presentación de compra de " + variantId + " no es válida.");
  }

  const verified = await updateLoyverseVariantCosts(token, variantId, unitCost, unitCost);

  await supabaseRequest(
    "/rest/v1/loyverse_item_variants?variant_id=eq." + encodeURIComponent(variantId),
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({
        cost: Number(verified.cost),
        purchase_cost: verified.purchase_cost ?? null,
        purchase_pack_size: packSize,
        purchase_presentation_cost: presentationCost,
        ...(String(latest.purchase_unit || "").toUpperCase() === "PRESENTACIÓN" &&
          Number.isFinite(Number(latest.presentation_content_ml)) && Number(latest.presentation_content_ml) > 0
          ? { purchase_presentation_content_ml: Number(latest.presentation_content_ml) }
          : {}),
        synced_at: new Date().toISOString(),
      }),
    },
  );

  return {
    variant_id: variantId,
    unit_cost: unitCost,
    presentation_cost: presentationCost,
    pack_size: packSize,
    purchase_date: latest.purchase_date,
    purchase_id: String(latest.purchase_id),
  };
}

async function refreshCurrentPurchaseCosts(token: string, variantIds: string[]) {
  const uniqueVariants = [...new Set(variantIds.map(String).filter(Boolean))];
  const changed: any[] = [];
  for (const variantId of uniqueVariants) {
    const updated = await setCurrentPurchaseCost(token, variantId);
    if (updated) changed.push(updated);
  }
  return changed;
}

async function setDerivedInsumoCost(token: string, targetVariantId: string, unitCost: number) {
  if (!Number.isFinite(unitCost) || unitCost < 0) throw new Error("El costo derivado calculado no es válido.");
  const verified = await updateLoyverseVariantCosts(token, targetVariantId, unitCost, unitCost);
  const verifiedCost = Number(verified.cost);
  await supabaseRequest(
    "/rest/v1/loyverse_item_variants?variant_id=eq." + encodeURIComponent(targetVariantId),
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({ cost: verifiedCost, purchase_cost: verified.purchase_cost ?? null, synced_at: new Date().toISOString() }),
    },
  );
  return verifiedCost;
}

async function refreshDerivedInsumoCosts(token: string, sourceVariantIds: string[], fallbackOverrides = new Map<string, number>()) {
  const uniqueSources = [...new Set(sourceVariantIds.map(String).filter(Boolean))];
  if (!uniqueSources.length) return [];
  const derivations = await getCostDerivations(uniqueSources);
  const changed: any[] = [];
  for (const link of derivations) {
    const sourceId = String(link.source_variant_id);
    const targetId = String(link.target_variant_id);
    const latest = fallbackOverrides.has(sourceId)
      ? Number(fallbackOverrides.get(sourceId))
      : await getLatestCompletedSourceUnitCost(sourceId);
    const sourceUnitCost = latest !== null && Number.isFinite(latest)
      ? latest
      : Number(link.fallback_unit_cost);
    const contentMl = Number(link.source_content_ml);
    if (!Number.isFinite(sourceUnitCost) || sourceUnitCost < 0) {
      throw new Error("No se pudo determinar el costo de " + sourceId + " para actualizar el insumo derivado.");
    }
    if (!Number.isFinite(contentMl) || contentMl <= 0) {
      throw new Error("La relación de costo derivado del insumo no tiene un contenido en ml válido.");
    }
    const derivedCost = sourceUnitCost / contentMl;
    await setDerivedInsumoCost(token, targetId, derivedCost);
    changed.push({
      source_variant_id: sourceId,
      target_variant_id: targetId,
      source_unit_cost: sourceUnitCost,
      content_ml: contentMl,
      derived_unit_cost: derivedCost,
    });
  }
  return changed;
}

async function assertPurchaseDateOnOrAfterFifoCutoff(purchaseDate: string) {
  const rows = await supabaseRequest(
    "/rest/v1/avohouse_inventory_fifo_config?select=effective_date&id=eq.1&limit=1",
    { method: "GET" },
  );
  const cutoff = Array.isArray(rows) && rows[0] ? String(rows[0].effective_date || "") : "";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(cutoff)) {
    throw new Error("No está configurada la fecha de corte del inventario FIFO.");
  }
  if (purchaseDate < cutoff) {
    throw new Error("La factura es anterior al corte configurado (" + cutoff + "). Solo puede utilizarse como referencia histórica de costos; no se registra como compra nueva ni aumenta existencias.");
  }
  return cutoff;
}

async function createFifoPurchaseLayer(purchaseId: string, lineNumber: number) {
  const result = await supabaseRpc("avohouse_inventory_fifo_add_purchase_layer", {
    p_purchase_id: purchaseId,
    p_line_number: lineNumber,
  });
  const data = Array.isArray(result) ? result[0] : result;
  if (!data || data.ok !== true) {
    throw new Error("Supabase no confirmó la capa FIFO de la línea " + lineNumber + ".");
  }
  return data;
}

async function assertPurchaseHasNoFifoLayers(purchaseId: string) {
  const rows = await supabaseRequest(
    "/rest/v1/avohouse_inventory_fifo_layers?select=id&source_purchase_id=eq." +
      encodeURIComponent(purchaseId) + "&limit=1",
    { method: "GET" },
  );
  if (Array.isArray(rows) && rows.length) {
    throw new Error("Esta compra ya tiene capas FIFO asociadas. Para proteger los consumos y evitar alterar su costo histórico, no se puede editar ni eliminar desde el historial; requiere un ajuste de inventario conciliado.");
  }
}

async function registerPurchase(token: string, userId: string, payload: any) {
  const rawLines = Array.isArray(payload?.lines) ? payload.lines : [];
  if (!rawLines.length) throw new Error("La compra debe tener al menos un producto.");
  if (rawLines.length > 50) throw new Error("La compra no puede superar 50 productos.");
  const purchaseDate = typeof payload?.purchase_date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(payload.purchase_date) ? payload.purchase_date : new Date().toISOString().slice(0, 10);
  await assertPurchaseDateOnOrAfterFifoCutoff(purchaseDate);
  const notesRaw = typeof payload?.notes === "string" ? payload.notes.trim() : "";
  const notes = notesRaw ? notesRaw.slice(0, 1000) : null;

  const normalized = rawLines.map((line: any, index: number) => {
    const variantId = requiredString(line?.variant_id, "producto");
    const quantity = Number(line?.quantity);
    const packRaw = line?.pack_size;
    const packSize = packRaw === null || packRaw === undefined || packRaw === "" ? null : Number(packRaw);
    const contentRaw = line?.presentation_content_ml;
    const presentationContentMl = contentRaw === null || contentRaw === undefined || contentRaw === "" ? null : Number(contentRaw);
    const purchaseTotalValue = Number(line?.purchase_total_value);
    if (!Number.isInteger(quantity) || quantity <= 0 || quantity > 100000) throw new Error("La cantidad de la línea " + (index + 1) + " debe ser un entero mayor que 0.");
    if (packSize !== null && (!Number.isInteger(packSize) || packSize <= 0 || packSize > 100000)) throw new Error("La Presentación de la línea " + (index + 1) + " debe ser un entero mayor que 0.");
    if (presentationContentMl !== null && (!Number.isFinite(presentationContentMl) || presentationContentMl <= 0 || presentationContentMl > 100000000)) throw new Error("El contenido de la presentación de la línea " + (index + 1) + " debe ser mayor que 0 ml.");
    if (!Number.isFinite(purchaseTotalValue) || purchaseTotalValue <= 0 || purchaseTotalValue > 1000000000) throw new Error("El Valor total de la línea " + (index + 1) + " debe ser mayor que 0.");
    return { variant_id: variantId, quantity, pack_size: packSize, presentation_content_ml: presentationContentMl, purchase_total_value: purchaseTotalValue };
  });

  const seen = new Set<string>();
  for (const line of normalized) {
    if (seen.has(line.variant_id)) throw new Error("No repitas un mismo producto dentro de la compra.");
    seen.add(line.variant_id);
  }

  const { preparedNew } = await preparePurchaseLinesForDelta(token, normalized, []);
  const totalUnits = preparedNew.reduce((sum, line) => sum + Number(line.units_received), 0);
  const totalValue = preparedNew.reduce((sum, line) => sum + Number(line.line_total), 0);
  const purchase = await createPurchaseRecord(userId, purchaseDate, notes, preparedNew, totalUnits, totalValue, "inventory");

  try {
    const lineRows = preparedNew.map((line, index) => ({
      purchase_id: purchase.id,
      line_number: index + 1,
      variant_id: line.variant_id,
      item_id: line.item_id,
      product_name: line.product_name,
      sku: line.sku,
      pack_size: line.pack_size,
      presentation_quantity: line.presentation_quantity,
      presentation_content_ml: line.presentation_content_ml,
      purchase_unit: line.purchase_unit,
      purchase_total_value: line.purchase_total_value,
      unit_cost: line.unit_cost,
      line_total: line.line_total,
      units_received: line.units_received,
      previous_purchase_cost: line.previous_purchase_cost,
      cost_only: false,
      stock_before: line.affectsInventory ? line.stock_before : null,
      stock_after: line.affectsInventory ? line.stock_after : null,
      inventory_sync_pending: Boolean(line.affectsInventory),
    }));
    await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines", {
      method: "POST",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify(lineRows),
    });

    const inventorySync = await syncPendingPurchaseInventory(token, purchase.id, lineRows);

    await patchPurchase(purchase.id, {
      status: "completed",
      completed_at: new Date().toISOString(),
      error_message: null,
    });

    const affectedVariantIds = [...new Set(preparedNew.map((line: any) => String(line.variant_id)))];
    const sourceIds = [...new Set(preparedNew.filter((line: any) => !line.isInsumo).map((line: any) => String(line.variant_id)))];
    const warnings: string[] = [];
    let purchaseCostUpdates: any[] = [];
    let derivedUpdates: any[] = [];

    try {
      purchaseCostUpdates = await refreshCurrentPurchaseCosts(token, affectedVariantIds);
    } catch (error) {
      warnings.push("La compra quedó guardada, pero no se pudo sincronizar el costo vigente en Loyverse: " + cleanError(error));
    }
    try {
      derivedUpdates = await refreshDerivedInsumoCosts(token, sourceIds);
    } catch (error) {
      warnings.push("La compra quedó guardada, pero no se pudo recalcular uno o más costos de insumos derivados: " + cleanError(error));
    }
    if (warnings.length) {
      try { await patchPurchase(purchase.id, { error_message: warnings.join(" ").slice(0, 1500) }); } catch {}
    }

    return {
      ok: true,
      purchase_id: purchase.id,
      purchase_number: purchase.purchase_number,
      purchase_date: purchaseDate,
      purchase_type: "inventory",
      line_count: preparedNew.length,
      total_units: totalUnits,
      total_value: totalValue,
      inventory_adjusted: Number(inventorySync.applied || 0) + Number(inventorySync.alreadyApplied || 0),
      inventory_movements_enabled: PURCHASE_INVENTORY_MOVEMENTS_ENABLED,
      fifo_layers_created: Number(inventorySync.layersCreated || 0),
      fifo_layers_already_present: Number(inventorySync.layersAlreadyPresent || 0),
      inventory_skipped_nonstock: Number(inventorySync.skippedNonStock || 0),
      purchase_costs_updated: purchaseCostUpdates.length,
      derived_costs_updated: derivedUpdates.length,
      warnings,
      lines: preparedNew,
      completed_at: new Date().toISOString(),
    };
  } catch (error) {
    try { await patchPurchase(purchase.id, { status: "failed", error_message: cleanError(error) }); } catch {}
    throw error;
  }
}

async function getPurchaseForAdmin(purchaseId: string) {
  const rows = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchases?select=id,purchase_number,purchase_date,purchase_type,status,line_count,total_units,total_value,notes,created_at,completed_at,deleted_at&id=eq." + encodeURIComponent(purchaseId) + "&deleted_at=is.null&limit=1",
    { method: "GET" },
  );
  if (!Array.isArray(rows) || !rows[0]) throw new Error("No se encontró la compra.");
  return rows[0];
}

async function getPurchaseLinesForAdmin(purchaseId: string) {
  const rows = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchase_lines?select=purchase_id,line_number,variant_id,item_id,product_name,sku,pack_size,presentation_quantity,presentation_content_ml,purchase_unit,purchase_total_value,unit_cost,line_total,units_received,stock_before,stock_after,previous_purchase_cost,cost_only,inventory_sync_pending&purchase_id=eq." + encodeURIComponent(purchaseId) + "&order=line_number",
    { method: "GET" },
  );
  return Array.isArray(rows) ? rows : [];
}

async function syncPendingPurchaseInventory(token: string, purchaseId: string, lines: any[]) {
  const pending = lines.filter((line: any) => Boolean(line.inventory_sync_pending));
  if (!pending.length) {
    return { applied: 0, alreadyApplied: 0, skippedNonStock: 0, deferred: 0, layersCreated: 0, layersAlreadyPresent: 0 };
  }
  if (!PURCHASE_INVENTORY_MOVEMENTS_ENABLED) {
    throw new Error("Los movimientos de inventario de compras están deshabilitados; no se limpiarán pendientes.");
  }

  const purchaseRows = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchases?select=id,purchase_date,purchase_type,deleted_at&id=eq." + encodeURIComponent(purchaseId) + "&limit=1",
    { method: "GET" },
  );
  const purchase = Array.isArray(purchaseRows) ? purchaseRows[0] : null;
  if (!purchase || purchase.deleted_at) throw new Error("No se encontró la compra pendiente o fue anulada.");
  await assertPurchaseDateOnOrAfterFifoCutoff(String(purchase.purchase_date || ""));

  const itemIds = [...new Set(pending.map((line: any) => String(line.item_id || "")).filter(Boolean))];
  const itemRows = await supabaseRequest(
    "/rest/v1/loyverse_items?select=id,item_name,track_stock,is_composite&id=in.(" + encodeURIComponent(itemIds.join(",")) + ")",
    { method: "GET" },
  );
  const items = new Map((Array.isArray(itemRows) ? itemRows : []).map((item: any) => [String(item.id), item]));
  let applied = 0, alreadyApplied = 0, skippedNonStock = 0;
  let layersCreated = 0, layersAlreadyPresent = 0;

  for (const line of pending) {
    const lineNumber = Number(line.line_number);
    const variantId = String(line.variant_id || "");
    if (!variantId) throw new Error("Una línea pendiente no tiene variante de Loyverse.");
    if (Boolean(line.cost_only)) {
      await supabaseRequest(
        "/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq." + encodeURIComponent(purchaseId) + "&line_number=eq." + encodeURIComponent(String(lineNumber)),
        { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ inventory_sync_pending: false }) },
      );
      continue;
    }

    const item = items.get(String(line.item_id || ""));
    if (!item) throw new Error("No se encontró el producto de la línea " + lineNumber + " en el catálogo local.");
    if (!Boolean(item.track_stock) || Boolean(item.is_composite)) {
      await supabaseRequest(
        "/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq." + encodeURIComponent(purchaseId) + "&line_number=eq." + encodeURIComponent(String(lineNumber)),
        { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ inventory_sync_pending: false, stock_before: null, stock_after: null }) },
      );
      skippedNonStock++;
      continue;
    }

    const units = Number(line.units_received || 0);
    if (!Number.isFinite(units) || units <= 0) throw new Error("Cantidad no válida en la línea " + lineNumber + ".");
    const [liveVariant, inventoryBody] = await Promise.all([
      loyverseGet(token, "/variants/" + encodeURIComponent(variantId)),
      loyverseGet(token, "/inventory?variant_ids=" + encodeURIComponent(variantId) + "&limit=250"),
    ]);
    const stores = Array.isArray(liveVariant?.stores) ? liveVariant.stores : [];
    const store = stores[0] || null;
    const storeId = String(store?.store_id || "");
    if (!storeId) throw new Error(String(item.item_name || "El producto") + " no tiene una tienda configurada en Loyverse.");
    const levels = Array.isArray(inventoryBody?.inventory_levels) ? inventoryBody.inventory_levels : [];
    const level = levels.find((entry: any) => String(entry?.store_id || "") === storeId) || null;
    const currentStock = level ? Number(level.in_stock ?? 0) : 0;
    if (!Number.isFinite(currentStock)) throw new Error("No se pudo determinar el stock actual de " + String(item.item_name || variantId) + ".");

    let before = line.stock_before === null || line.stock_before === undefined ? null : Number(line.stock_before);
    let after = line.stock_after === null || line.stock_after === undefined ? null : Number(line.stock_after);
    if (before === null || after === null) {
      before = currentStock;
      after = before + units;
      await supabaseRequest(
        "/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq." + encodeURIComponent(purchaseId) + "&line_number=eq." + encodeURIComponent(String(lineNumber)),
        { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ stock_before: before, stock_after: after }) },
      );
    }

    if (Math.abs(currentStock - before) < 0.000001) {
      const deltas = new Map<string, number>([[variantId, after - before]]);
      const storeAndStock = new Map<string, any>([[variantId, { storeId, stockBefore: before, item }]]);
      await applyPurchaseInventoryDelta(token, deltas, storeAndStock);
      applied++;
    } else if (Math.abs(currentStock - after) < 0.000001) {
      alreadyApplied++;
      if (level) await mirrorEditedInventory([level]);
    } else {
      throw new Error(
        "No se aplicó dos veces el movimiento de " + String(item.item_name || variantId) +
        " porque el stock actual (" + currentStock + ") no coincide con el anterior (" + before +
        ") ni con el esperado (" + after + "). Requiere revisión manual."
      );
    }

    const fifoLayer = await createFifoPurchaseLayer(purchaseId, lineNumber);
    if (fifoLayer.created) layersCreated++;
    else if (!fifoLayer.skipped) layersAlreadyPresent++;

    await supabaseRequest(
      "/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq." + encodeURIComponent(purchaseId) + "&line_number=eq." + encodeURIComponent(String(lineNumber)),
      { method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ inventory_sync_pending: false }) },
    );
  }
  return { applied, alreadyApplied, skippedNonStock, layersCreated, layersAlreadyPresent };
}

async function syncAllPendingPurchaseInventory(token: string) {
  const purchases = await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchases?select=id,purchase_number,purchase_date,created_at,notes&status=in.(completed,failed)&deleted_at=is.null&order=purchase_date.asc,created_at.asc&limit=1000",
    { method: "GET" },
  );
  if (!Array.isArray(purchases)) throw new Error("No se pudo cargar el historial de compras para sincronizar inventario.");

  let purchasesProcessed = 0, inventoryApplied = 0, inventoryAlreadyApplied = 0, inventorySkippedNonstock = 0;
  let fifoLayersCreated = 0, fifoLayersAlreadyPresent = 0;
  const affectedVariantIds = new Set<string>();
  const sourceVariantIds = new Set<string>();
  const failures: string[] = [];

  for (const purchase of purchases) {
    const purchaseId = String(purchase.id || "");
    if (!purchaseId) continue;
    const lines = await getPurchaseLinesForAdmin(purchaseId);
    if (!lines.some((line: any) => Boolean(line.inventory_sync_pending))) continue;

    try {
      const result = await syncPendingPurchaseInventory(token, purchaseId, lines);
      purchasesProcessed++;
      inventoryApplied += Number(result.applied || 0);
      inventoryAlreadyApplied += Number(result.alreadyApplied || 0);
      inventorySkippedNonstock += Number(result.skippedNonStock || 0);
      fifoLayersCreated += Number(result.layersCreated || 0);
      fifoLayersAlreadyPresent += Number(result.layersAlreadyPresent || 0);

      for (const line of lines) {
        const variantId = String(line.variant_id || "");
        if (!variantId) continue;
        affectedVariantIds.add(variantId);
        if (!Boolean(line.cost_only) &&
            Number(line.presentation_content_ml || 0) <= 0 &&
            String(line.purchase_unit || "").toUpperCase() !== "PRESENTACIÓN") {
          sourceVariantIds.add(variantId);
        }
      }
      await patchPurchase(purchaseId, {
        status: "completed",
        error_message: null,
        updated_at: new Date().toISOString(),
      });
    } catch (error) {
      failures.push("Compra #" + String(purchase.purchase_number || purchaseId) + ": " + cleanError(error));
      if (failures.length >= 10) break;
    }
  }

  let purchaseCostUpdates: any[] = [];
  let derivedUpdates: any[] = [];
  if (affectedVariantIds.size) {
    purchaseCostUpdates = await refreshCurrentPurchaseCosts(token, [...affectedVariantIds]);
    derivedUpdates = await refreshDerivedInsumoCosts(token, [...sourceVariantIds]);
  }

  return {
    ok: failures.length === 0,
    inventory_movements_enabled: PURCHASE_INVENTORY_MOVEMENTS_ENABLED,
    purchases_processed: purchasesProcessed,
    inventory_applied: inventoryApplied,
    inventory_already_applied: inventoryAlreadyApplied,
    inventory_skipped_nonstock: inventorySkippedNonstock,
    fifo_layers_created: fifoLayersCreated,
    fifo_layers_already_present: fifoLayersAlreadyPresent,
    purchase_costs_updated: purchaseCostUpdates.length,
    derived_costs_updated: derivedUpdates.length,
    failures,
    completed_at: new Date().toISOString(),
  };
}

async function refreshPurchaseCostsForAdmin(token: string, payload: any) {
  const purchaseId = requiredString(payload?.purchase_id, "purchase_id");
  const purchase = await getPurchaseForAdmin(purchaseId);
  if (purchase.status !== "completed") throw new Error("Solo se pueden recalcular costos de compras completadas.");
  const lines = await getPurchaseLinesForAdmin(purchaseId);
  if (!lines.length) throw new Error("La compra no tiene líneas para recalcular.");

  const inventorySync = await syncPendingPurchaseInventory(token, purchaseId, lines);
  const variantIds = [...new Set(lines.map((line: any) => String(line.variant_id || "")).filter(Boolean))];
  const purchaseCostUpdates = await refreshCurrentPurchaseCosts(token, variantIds);
  const sourceIds = [...new Set(lines
    .filter((line: any) => Number(line?.presentation_content_ml || 0) <= 0 &&
      String(line?.purchase_unit || "").toUpperCase() !== "PRESENTACIÓN")
    .map((line: any) => String(line.variant_id || "")).filter(Boolean))];
  const derivedUpdates = await refreshDerivedInsumoCosts(token, sourceIds);
  await patchPurchase(purchaseId, { error_message: null, updated_at: new Date().toISOString() });
  return {
    ok: true,
    purchase_id: purchaseId,
    purchase_number: purchase.purchase_number,
    inventory_movements_enabled: PURCHASE_INVENTORY_MOVEMENTS_ENABLED,
    deferred_inventory_lines: inventorySync.deferred || 0,
    inventory_synced: inventorySync.applied,
    inventory_already_applied: inventorySync.alreadyApplied,
    inventory_skipped_nonstock: inventorySync.skippedNonStock,
    purchase_costs_updated: purchaseCostUpdates.length,
    derived_costs_updated: derivedUpdates.length,
    purchase_costs: purchaseCostUpdates,
    derived_costs: derivedUpdates,
    completed_at: new Date().toISOString(),
  };
}

async function normalizePurchaseLines(rawLines: any[]) {
  if (!Array.isArray(rawLines) || !rawLines.length) throw new Error("La compra debe tener al menos un producto.");
  if (rawLines.length > 50) throw new Error("La compra no puede superar 50 productos.");

  const normalized = rawLines.map((line: any, index: number) => {
    const variantId = requiredString(line?.variant_id, "producto");
    const quantity = Number(line?.quantity);
    const packRaw = line?.pack_size;
    const packSize = packRaw === null || packRaw === undefined || packRaw === "" ? null : Number(packRaw);
    const contentRaw = line?.presentation_content_ml;
    const presentationContentMl = contentRaw === null || contentRaw === undefined || contentRaw === "" ? null : Number(contentRaw);
    const purchaseTotalValue = Number(line?.purchase_total_value);
    if (!Number.isInteger(quantity) || quantity <= 0 || quantity > 100000) throw new Error("La cantidad de la línea " + (index + 1) + " debe ser un entero mayor que 0.");
    if (packSize !== null && (!Number.isInteger(packSize) || packSize <= 0 || packSize > 100000)) throw new Error("La Presentación de la línea " + (index + 1) + " debe ser un entero mayor que 0.");
    if (presentationContentMl !== null && (!Number.isFinite(presentationContentMl) || presentationContentMl <= 0 || presentationContentMl > 100000000)) throw new Error("El contenido de la presentación de la línea " + (index + 1) + " debe ser mayor que 0 ml.");
    if (!Number.isFinite(purchaseTotalValue) || purchaseTotalValue <= 0 || purchaseTotalValue > 1000000000) throw new Error("El Valor total de la línea " + (index + 1) + " debe ser mayor que 0.");
    return { variant_id: variantId, quantity, pack_size: packSize, presentation_content_ml: presentationContentMl, purchase_total_value: purchaseTotalValue };
  });

  const seen = new Set<string>();
  for (const line of normalized) {
    if (seen.has(line.variant_id)) throw new Error("No repitas un mismo producto dentro de la compra.");
    seen.add(line.variant_id);
  }
  return normalized;
}

async function preparePurchaseLinesForDelta(token: string, normalized: any[], oldLines: any[]) {
  const variantIds = [...new Set([
    ...normalized.map((l: any) => String(l.variant_id)),
    ...oldLines.map((l: any) => String(l.variant_id)),
  ])];

  const catalogVariants = await supabaseRequest(
    "/rest/v1/loyverse_item_variants?select=variant_id,item_id,sku,purchase_cost,purchase_presentation_content_ml,purchase_cost_basis&variant_id=in.(" + encodeURIComponent(variantIds.join(",")) + ")",
    { method: "GET" },
  );
  if (!Array.isArray(catalogVariants) || catalogVariants.length !== variantIds.length) {
    throw new Error("Uno o más productos ya no están disponibles en el catálogo sincronizado.");
  }

  const variantMap = new Map(catalogVariants.map((v: any) => [String(v.variant_id), v]));
  const itemIds = [...new Set(catalogVariants.map((v: any) => String(v.item_id)).filter(Boolean))];
  const catalogItems = await supabaseRequest(
    "/rest/v1/loyverse_items?select=id,item_name,category_id,track_stock&id=in.(" + encodeURIComponent(itemIds.join(",")) + ")",
    { method: "GET" },
  );
  const itemMap = new Map((Array.isArray(catalogItems) ? catalogItems : []).map((i: any) => [String(i.id), i]));

  const categories = await supabaseRequest(
    "/rest/v1/loyverse_categories?select=id,name&id=in.(" + encodeURIComponent([...new Set([...itemMap.values()].map((i: any) => String(i.category_id || "")).filter(Boolean))].join(",")) + ")",
    { method: "GET" },
  );
  const categoryMap = new Map((Array.isArray(categories) ? categories : []).map((c: any) => [String(c.id), String(c.name || "")]));

  const deltas = new Map<string, number>();
  for (const old of oldLines) {
    const id = String(old.variant_id);
    const isOldInsumo = Number(old?.presentation_content_ml) > 0 || String(old?.purchase_unit || "").toUpperCase() === "PRESENTACIÓN";
    const hadInventoryEffect =
      old?.stock_before !== null && old?.stock_before !== undefined &&
      old?.stock_after !== null && old?.stock_after !== undefined;
    if (isOldInsumo || !hadInventoryEffect) continue;
    const units = Number(old.units_received || 0);
    if (!Number.isFinite(units) || units < 0) throw new Error("La compra existente contiene una cantidad de inventario inválida.");
    deltas.set(id, (deltas.get(id) || 0) - units);
  }

  const preparedNew: any[] = [];
  const storeAndStock = new Map<string, any>();
  const insumoUpdates = new Map<string, any>();

  for (const line of normalized) {
    const v = variantMap.get(String(line.variant_id));
    const item = v ? itemMap.get(String(v.item_id)) : null;
    const categoryName = String(categoryMap.get(String(item?.category_id || "")) || "").trim().toLowerCase();
    const isInsumo = categoryName === "insumos" && String(v?.purchase_cost_basis || "ml").trim().toLowerCase() !== "unit";

    if (isInsumo) {
      const configuredContent = Number(v?.purchase_presentation_content_ml);
      if (!Number.isFinite(configuredContent) || configuredContent <= 0) {
        throw new Error(String(item?.item_name || "El insumo") + " no tiene configurado el contenido de la presentación.");
      }
      if (line.presentation_content_ml !== null && Math.abs(Number(line.presentation_content_ml) - configuredContent) > 0.000001) {
        throw new Error("El contenido de la presentación no coincide con el configurado para " + String(item?.item_name || "el insumo") + ".");
      }
      const content = configuredContent;
      const unitsReceived = line.quantity;
      const unitCost = line.purchase_total_value / (line.quantity * content);
      const currentCost = Number(v?.purchase_cost ?? 0);
      if (!Number.isFinite(unitCost) || unitCost <= 0) throw new Error("No se pudo calcular el costo por ml de " + String(item?.item_name || "el insumo") + ".");
      if (!Number.isFinite(currentCost) || currentCost < 0) throw new Error("El costo actual de " + String(item?.item_name || "el insumo") + " no es válido.");
      preparedNew.push({
        variant_id: String(line.variant_id),
        item_id: String(v.item_id),
        product_name: String(item?.item_name || "Sin nombre"),
        sku: v?.sku ?? null,
        pack_size: 1,
        presentation_quantity: line.quantity,
        presentation_content_ml: content,
        purchase_unit: "PRESENTACIÓN",
        purchase_total_value: line.purchase_total_value,
        unit_cost: unitCost,
        line_total: line.purchase_total_value,
        units_received: unitsReceived,
        stock_before: null,
        stock_after: null,
        previous_purchase_cost: currentCost,
        isInsumo: true,
        affectsInventory: false,
      });
      insumoUpdates.set(String(line.variant_id), { purchaseCost: unitCost });
      continue;
    }

    if (!item || !v) {
      throw new Error("No se pudo identificar el producto seleccionado en el catálogo.");
    }
    if (line.pack_size === null) throw new Error("La Presentación de " + String(item.item_name || "este producto") + " debe ser un entero mayor que 0.");

    const unitsReceived = line.quantity * line.pack_size;
    const unitCost = line.purchase_total_value / unitsReceived;
    if (!Number.isFinite(unitsReceived) || unitsReceived <= 0 ||
        !Number.isFinite(unitCost) || unitCost <= 0) {
      throw new Error("No se pudo calcular el costo unitario de " + String(item.item_name || "este producto") + ".");
    }

    if (!Boolean(item.track_stock)) {
      const currentCost = Number(v.purchase_cost ?? 0);
      if (!Number.isFinite(currentCost) || currentCost < 0) {
        throw new Error("El costo actual de " + String(item.item_name || "este producto") + " no es válido.");
      }
      preparedNew.push({
        variant_id: String(line.variant_id),
        item_id: String(v.item_id),
        product_name: String(item.item_name || "Sin nombre"),
        sku: v?.sku ?? null,
        pack_size: line.pack_size,
        presentation_quantity: line.quantity,
        presentation_content_ml: null,
        purchase_unit: "UNIDAD",
        purchase_total_value: line.purchase_total_value,
        unit_cost: unitCost,
        line_total: line.purchase_total_value,
        units_received: unitsReceived,
        stock_before: null,
        stock_after: null,
        previous_purchase_cost: currentCost,
        isInsumo: false,
        affectsInventory: false,
      });
      continue;
    }

    const [liveVariant, inventoryBody] = await Promise.all([
      loyverseGet(token, "/variants/" + encodeURIComponent(line.variant_id)),
      loyverseGet(token, "/inventory?variant_ids=" + encodeURIComponent(line.variant_id) + "&limit=250"),
    ]);
    const stores = Array.isArray(liveVariant?.stores) ? liveVariant.stores : [];
    const store = stores[0] || null;
    const storeId = String(store?.store_id || "");
    if (!storeId) throw new Error(String(item.item_name || "El producto") + " no tiene una tienda configurada en Loyverse.");
    const levels = Array.isArray(inventoryBody?.inventory_levels) ? inventoryBody.inventory_levels : [];
    const level = levels.find((x: any) => String(x?.store_id || "") === storeId) || levels[0] || null;
    const stockBefore = level ? Number(level.in_stock ?? 0) : 0;
    if (!Number.isFinite(stockBefore)) throw new Error("No se pudo determinar el stock actual de " + String(item.item_name || "este producto") + ".");
    const stockAfter = stockBefore + unitsReceived;
    deltas.set(String(line.variant_id), (deltas.get(String(line.variant_id)) || 0) + unitsReceived);
    preparedNew.push({
      variant_id: String(line.variant_id),
      item_id: String(v.item_id),
      product_name: String(item.item_name || "Sin nombre"),
      sku: v?.sku ?? null,
      pack_size: line.pack_size,
      presentation_quantity: line.quantity,
      presentation_content_ml: null,
      purchase_unit: "UNIDAD",
      purchase_total_value: line.purchase_total_value,
      unit_cost: unitCost,
      line_total: line.purchase_total_value,
      units_received: unitsReceived,
      stock_before: stockBefore,
      stock_after: stockAfter,
      previous_purchase_cost: null,
      isInsumo: false,
      affectsInventory: true,
    });
    storeAndStock.set(String(line.variant_id), { storeId, stockBefore, item });
  }

  return { deltas, preparedNew, storeAndStock, insumoUpdates };
}

async function applyPurchaseInventoryDelta(token: string, deltas: Map<string, number>, storeAndStock: Map<string, any>) {
  if (!PURCHASE_INVENTORY_MOVEMENTS_ENABLED) {
    throw new Error("Los movimientos de inventario de compras están deshabilitados.");
  }
  const changed = [...deltas.entries()].filter(([, delta]) => Number(delta) !== 0);
  if (!changed.length) return new Map<string, any>();

  const updates = changed.map(([variantId, delta]) => {
    const state = storeAndStock.get(variantId);
    if (!state) throw new Error("No se pudo preparar el stock de una variante.");
    return {
      variant_id: variantId,
      store_id: state.storeId,
      stock_before: Number(state.stockBefore),
      delta: Number(delta),
      stock_after: Number(state.stockBefore) + Number(delta),
    };
  });

  await loyversePost(token, "/inventory", {
    inventory_levels: updates.map((x) => ({
      variant_id: x.variant_id,
      store_id: x.store_id,
      stock_after: x.stock_after,
    })),
  });

  for (const x of updates) {
    const verifyBody = await loyverseGet(token, "/inventory?variant_ids=" + encodeURIComponent(x.variant_id) + "&limit=250");
    const levels = Array.isArray(verifyBody?.inventory_levels) ? verifyBody.inventory_levels : [];
    const verified = levels.find((v: any) => String(v?.store_id || "") === x.store_id) || null;
    if (!verified) {
      throw new Error("Loyverse no devolvió el nivel de inventario de la tienda para " + x.variant_id + ".");
    }
    const verifiedStock = Number(verified.in_stock);
    if (!Number.isFinite(verifiedStock) || verifiedStock !== Number(x.stock_after)) {
      throw new Error("La verificación del stock actualizado no coincidió para " + x.variant_id + ".");
    }
    await mirrorEditedInventory([verified]);
  }

  return new Map(updates.map((x) => [x.variant_id, x]));
}

async function getPreviousInsumoPurchaseCost(variantId:string,purchaseId:string,oldLine:any){
  const recorded=Number(oldLine?.previous_purchase_cost);
  if(Number.isFinite(recorded)&&recorded>=0)return recorded;
  const prior=await supabaseRequest(
    "/rest/v1/avohouse_inventory_purchase_lines?select=purchase_id,unit_cost&variant_id=eq."+encodeURIComponent(variantId)+"&purchase_id=neq."+encodeURIComponent(purchaseId)+"&order=purchase_id.desc&limit=1",
    {method:"GET"}
  );
  if(Array.isArray(prior)&&prior[0]&&Number.isFinite(Number(prior[0].unit_cost))&&Number(prior[0].unit_cost)>=0)return Number(prior[0].unit_cost);
  return null;
}

async function restoreRemovedInsumoCosts(token:string,purchaseId:string,oldLines:any[],newVariantIds:Set<string>){
  for(const old of oldLines){
    const variantId=String(old.variant_id||"");
    const isInsumo=Number(old?.presentation_content_ml)>0;
    if(!variantId||!isInsumo||newVariantIds.has(variantId))continue;
    const previous=await getPreviousInsumoPurchaseCost(variantId,purchaseId,old);
    if(previous===null)throw new Error("No se pudo determinar el costo anterior del insumo "+String(old.product_name||variantId)+" para revertir esta modificación.");
    await setInsumoPurchaseCost(token,variantId,previous);
  }
}

async function updatePurchase(token:string,userId:string,payload:any){
  const purchaseId=requiredString(payload?.purchase_id,"purchase_id");
  const purchase=await getPurchaseForAdmin(purchaseId);
  if(purchase.status!=="completed")throw new Error("Solo se pueden modificar compras completadas.");
  await assertPurchaseDateOnOrAfterFifoCutoff(String(purchase.purchase_date));
  await assertPurchaseHasNoFifoLayers(purchaseId);
  const oldLines=await getPurchaseLinesForAdmin(purchaseId);
  const normalized=await normalizePurchaseLines(payload?.lines);
  const {preparedNew,storeAndStock,deltas,insumoUpdates}=await preparePurchaseLinesForDelta(token,normalized,oldLines);
  const totalUnits=preparedNew.reduce((sum,line)=>sum+Number(line.units_received),0);
  const totalValue=preparedNew.reduce((sum,line)=>sum+Number(line.line_total),0);
  const newVariantIds=new Set(preparedNew.map(line=>String(line.variant_id)));
  const inventoryChanges=PURCHASE_INVENTORY_MOVEMENTS_ENABLED
    ? await applyPurchaseInventoryDelta(token,deltas,storeAndStock)
    : new Map<string, any>();
  try{
    await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq."+encodeURIComponent(purchaseId),{method:"DELETE"});
    const lineRows=preparedNew.map((line,index)=>{
      const delta=Number(deltas.get(line.variant_id)||0),state=storeAndStock.get(line.variant_id);
      const stockBefore=Number(state?.stockBefore??line.stock_before??0);
      return{
        purchase_id:purchaseId,line_number:index+1,variant_id:line.variant_id,item_id:line.item_id,product_name:line.product_name,sku:line.sku,
        pack_size:line.pack_size,presentation_quantity:line.presentation_quantity,presentation_content_ml:line.presentation_content_ml,
        purchase_unit:line.purchase_unit,purchase_total_value:line.purchase_total_value,unit_cost:line.unit_cost,line_total:line.line_total,
        units_received:line.units_received,stock_before:null,stock_after:null,inventory_sync_pending:false,
        previous_purchase_cost:line.previous_purchase_cost,cost_only:false
      };
    });
    await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines",{method:"POST",headers:{Prefer:"return=minimal"},body:JSON.stringify(lineRows)});
    const purchaseDate=typeof payload?.purchase_date==="string"&&/^\d{4}-\d{2}-\d{2}$/.test(payload.purchase_date)?payload.purchase_date:purchase.purchase_date;
    const notesRaw=typeof payload?.notes==="string"?payload.notes.trim():"";
    await patchPurchase(purchaseId,{purchase_date:purchaseDate,status:"completed",line_count:preparedNew.length,total_units:totalUnits,total_value:totalValue,notes:notesRaw?notesRaw.slice(0,1000):null,updated_at:new Date().toISOString(),updated_by:userId,completed_at:purchase.completed_at||new Date().toISOString(),error_message:null});
    const affectedVariantIds=[...new Set([...oldLines,...preparedNew].map((line:any)=>String(line.variant_id)).filter(Boolean))];
    await refreshCurrentPurchaseCosts(token,affectedVariantIds);
    const sourceIds=[...new Set([
      ...oldLines.filter((line:any)=>Number(line?.presentation_content_ml||0)<=0&&String(line?.purchase_unit||"").toUpperCase()!=="PRESENTACIÓN").map((line:any)=>String(line.variant_id)),
      ...preparedNew.filter((line:any)=>!line.isInsumo).map((line:any)=>String(line.variant_id))
    ])];
    await refreshDerivedInsumoCosts(token,sourceIds);
    return{ok:true,purchase_id:purchaseId,purchase_number:purchase.purchase_number,purchase_date:purchaseDate,line_count:preparedNew.length,total_units:totalUnits,total_value:totalValue,inventory_adjusted:inventoryChanges.size,inventory_movements_enabled:PURCHASE_INVENTORY_MOVEMENTS_ENABLED,updated_at:new Date().toISOString()};
  }catch(error){throw error;}
}

async function deletePurchase(token:string,userId:string,payload:any){
  const purchaseId=requiredString(payload?.purchase_id,"purchase_id");
  const purchase=await getPurchaseForAdmin(purchaseId);
  if(purchase.status!=="completed")throw new Error("La compra ya no está activa.");
  await assertPurchaseDateOnOrAfterFifoCutoff(String(purchase.purchase_date));
  await assertPurchaseHasNoFifoLayers(purchaseId);
  const oldLines=await getPurchaseLinesForAdmin(purchaseId);
  if(!oldLines.length)throw new Error("La compra no tiene líneas para revertir.");
  const {deltas,storeAndStock}=await preparePurchaseLinesForDelta(token,[],oldLines);
  const inventoryChanges=PURCHASE_INVENTORY_MOVEMENTS_ENABLED
    ? await applyPurchaseInventoryDelta(token,deltas,storeAndStock)
    : new Map<string, any>();
  try{
    // El CHECK de estados solo permite processing/completed/failed; se usa borrado lógico.
    await patchPurchase(purchaseId,{deleted_at:new Date().toISOString(),deleted_by:userId,updated_at:new Date().toISOString(),updated_by:userId,error_message:null});
    const affectedVariantIds=[...new Set(oldLines.map((line:any)=>String(line.variant_id)).filter(Boolean))];
    await refreshCurrentPurchaseCosts(token,affectedVariantIds);
    const sourceIds=[...new Set(oldLines.filter((line:any)=>Number(line?.presentation_content_ml||0)<=0&&String(line?.purchase_unit||"").toUpperCase()!=="PRESENTACIÓN").map((line:any)=>String(line.variant_id)))];
    const derivedUpdates=await refreshDerivedInsumoCosts(token,sourceIds);
    return{ok:true,purchase_id:purchaseId,purchase_number:purchase.purchase_number,status:"deleted",inventory_adjusted:inventoryChanges.size,derived_costs_updated:derivedUpdates.length,deleted_at:new Date().toISOString()};
  }catch(error){throw error;}
}


async function getInsumoProduct(token: string, variantId: string) {
  const rows = await supabaseRequest(
    "/rest/v1/loyverse_item_variants?select=variant_id,item_id,sku,purchase_cost,purchase_presentation_content_ml,stores,option1_value,option2_value,option3_value&variant_id=eq." + encodeURIComponent(variantId) + "&limit=1",
    { method: "GET" },
  );
  if (!Array.isArray(rows) || !rows[0]) throw new Error("El insumo seleccionado ya no está disponible.");
  const v = rows[0];
  const items = await supabaseRequest(
    "/rest/v1/loyverse_items?select=id,item_name,category_id,track_stock&id=eq." + encodeURIComponent(String(v.item_id)) + "&limit=1",
    { method: "GET" },
  );
  const item = Array.isArray(items) ? items[0] : null;
  if (!item || String(item.category_id) === "") throw new Error("No se pudo identificar la categoría del insumo.");
  const cats = await supabaseRequest(
    "/rest/v1/loyverse_categories?select=id,name&id=eq." + encodeURIComponent(String(item.category_id)) + "&limit=1",
    { method: "GET" },
  );
  const categoryName = Array.isArray(cats) && cats[0] ? String(cats[0].name || "") : "";
  if (categoryName !== "Insumos") throw new Error("El producto seleccionado no pertenece a la categoría Insumos.");
  if (Boolean(item.track_stock)) throw new Error(String(item.item_name || "Este insumo") + " tiene inventario activo en Loyverse y no puede registrarse con este flujo.");
  return { variant: v, item, categoryName };
}

async function setInsumoPurchaseCost(token: string, variantId: string, purchaseCost: number) {
  const live = await loyverseGet(token, "/variants/" + encodeURIComponent(variantId));
  const current = Number(live?.cost ?? live?.purchase_cost ?? 0);
  if (!Number.isFinite(purchaseCost) || purchaseCost < 0) throw new Error("El costo de compra no puede ser negativo.");

  const verified = await updateLoyverseVariantCosts(token, variantId, purchaseCost, purchaseCost);
  const verifiedCost = Number(verified.cost);
  await supabaseRequest(
    "/rest/v1/loyverse_item_variants?variant_id=eq." + encodeURIComponent(variantId),
    {
      method:"PATCH",
      headers:{Prefer:"return=minimal"},
      body:JSON.stringify({cost:verifiedCost,purchase_cost:verified.purchase_cost??null,synced_at:new Date().toISOString()}),
    },
  );
  return { previous: current, current: verifiedCost };
}

async function registerInsumoPurchase(token: string, userId: string, payload: any) {
  const rawLines = Array.isArray(payload?.lines) ? payload.lines : [];
  if (!rawLines.length) throw new Error("La compra de insumos debe tener al menos un producto.");
  if (rawLines.length > 50) throw new Error("La compra no puede superar 50 productos.");
  const purchaseDate = typeof payload?.purchase_date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(payload.purchase_date) ? payload.purchase_date : new Date().toISOString().slice(0,10);
  await assertPurchaseDateOnOrAfterFifoCutoff(purchaseDate);
  const notesRaw = typeof payload?.notes === "string" ? payload.notes.trim() : "";
  const notes = notesRaw ? notesRaw.slice(0,1000) : null;
  const normalized = rawLines.map((line:any,index:number)=>{
    const variantId=requiredString(line?.variant_id,"producto");
    const quantity=Number(line?.quantity), purchaseTotalValue=Number(line?.purchase_total_value), presentationContentMl=Number(line?.presentation_content_ml);
    if(!Number.isInteger(quantity)||quantity<=0||quantity>100000) throw new Error("La cantidad de la línea "+(index+1)+" debe ser un entero mayor que 0.");
    if(!Number.isFinite(purchaseTotalValue)||purchaseTotalValue<=0||purchaseTotalValue>1000000000) throw new Error("El Valor total de la línea "+(index+1)+" debe ser mayor que 0.");
    if(!Number.isFinite(presentationContentMl)||presentationContentMl<=0||presentationContentMl>100000000) throw new Error("El contenido de la presentación de la línea "+(index+1)+" debe ser mayor que 0 ml.");
    return {variant_id:variantId,quantity,purchase_total_value:purchaseTotalValue,presentation_content_ml:presentationContentMl};
  });
  const seen=new Set<string>(); for(const line of normalized){if(seen.has(line.variant_id))throw new Error("No repitas un mismo insumo dentro de la compra.");seen.add(line.variant_id);}
  const prepared:any[]=[];
  for(const line of normalized){
    const info=await getInsumoProduct(token,line.variant_id);
    // El contenido de la presentación de esta compra es el dato confirmado.
    // Una nueva presentación no cambia el historial ni la unidad de costo (ml).
    const presentationContent=line.presentation_content_ml;
    const live=await loyverseGet(token,"/variants/"+encodeURIComponent(line.variant_id));
    const currentCost=Number(live?.cost??live?.purchase_cost??0);
    const presentationCost=line.purchase_total_value/line.quantity;
    const costPerMl=presentationCost/presentationContent;
    prepared.push({variant_id:line.variant_id,item_id:String(info.variant.item_id),product_name:String(info.item.item_name||"Sin nombre"),sku:info.variant.sku??null,pack_size:1,presentation_quantity:line.quantity,presentation_content_ml:presentationContent,purchase_unit:"PRESENTACIÓN",purchase_total_value:line.purchase_total_value,unit_cost:costPerMl,line_total:line.purchase_total_value,units_received:line.quantity,stock_before:null,stock_after:null,previous_purchase_cost:currentCost,purchase_cost_after:costPerMl});
  }
  const totalUnits=prepared.reduce((sum,line)=>sum+Number(line.units_received),0);
  const totalValue=prepared.reduce((sum,line)=>sum+Number(line.line_total),0);
  const purchase=await createPurchaseRecord(userId,purchaseDate,notes,prepared,totalUnits,totalValue,"insumo");
  try{
    const lineRows=prepared.map((line,index)=>({purchase_id:purchase.id,line_number:index+1,variant_id:line.variant_id,item_id:line.item_id,product_name:line.product_name,sku:line.sku,pack_size:line.pack_size,presentation_quantity:line.presentation_quantity,presentation_content_ml:line.presentation_content_ml,purchase_unit:line.purchase_unit,purchase_total_value:line.purchase_total_value,unit_cost:line.unit_cost,line_total:line.line_total,units_received:line.units_received,previous_purchase_cost:line.previous_purchase_cost,stock_before:null,stock_after:null}));
    await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines",{method:"POST",headers:{Prefer:"return=minimal"},body:JSON.stringify(lineRows)});
    await patchPurchase(purchase.id,{status:"completed",completed_at:new Date().toISOString(),error_message:null});
  }catch(error){try{await patchPurchase(purchase.id,{status:"failed",error_message:cleanError(error)});}catch{}throw error;}
  // La compra ya está guardada: un fallo de LV no debe anularla ni inducir
  // un segundo registro del mismo gasto. Intentar todas las líneas.
  const warnings: string[] = [];
  const purchaseCostUpdates: any[] = [];
  for (const line of prepared) {
    try {
      const updated = await setCurrentPurchaseCost(token, String(line.variant_id));
      if (!updated) throw new Error("No se encontró el costo vigente en el historial.");
      purchaseCostUpdates.push(updated);
    } catch (error) {
      warnings.push("La compra quedó guardada, pero no se pudo sincronizar el costo vigente de " + line.product_name + " en Loyverse: " + cleanError(error));
    }
  }
  if (warnings.length) {
    try { await patchPurchase(purchase.id, { error_message: warnings.join(" ").slice(0, 1500) }); } catch {}
  }
  return {ok:true,purchase_id:purchase.id,purchase_number:purchase.purchase_number,purchase_date:purchaseDate,purchase_type:"insumo",line_count:prepared.length,total_units:totalUnits,total_value:totalValue,purchase_costs_updated:purchaseCostUpdates.length,warnings,lines:prepared.map(line=>({product_name:line.product_name,presentation_quantity:line.presentation_quantity,presentation_content_ml:line.presentation_content_ml,purchase_total_value:line.purchase_total_value,unit_cost:line.unit_cost})),completed_at:new Date().toISOString()};
}


async function updateInsumoPurchase(token: string, userId: string, payload: any, purchase: any, oldLines: any[]) {
  await assertPurchaseDateOnOrAfterFifoCutoff(String(purchase.purchase_date));

  const rawLines=Array.isArray(payload?.lines)?payload.lines:[];
  if(!rawLines.length) throw new Error("La compra de insumos debe tener al menos un producto.");
  if(rawLines.length>50) throw new Error("La compra no puede superar 50 productos.");
  const normalized=rawLines.map((line:any,index:number)=>{
    const variantId=requiredString(line?.variant_id,"producto"),quantity=Number(line?.quantity),purchaseTotalValue=Number(line?.purchase_total_value),presentationContentMl=Number(line?.presentation_content_ml);
    if(!Number.isInteger(quantity)||quantity<=0)throw new Error("La cantidad de la línea "+(index+1)+" debe ser un entero mayor que 0.");
    if(!Number.isFinite(purchaseTotalValue)||purchaseTotalValue<=0)throw new Error("El Valor total de la línea "+(index+1)+" debe ser mayor que 0.");
    if(!Number.isFinite(presentationContentMl)||presentationContentMl<=0)throw new Error("El contenido de la presentación de la línea "+(index+1)+" debe ser mayor que 0 ml.");
    return{variant_id:variantId,quantity,purchase_total_value:purchaseTotalValue,presentation_content_ml:presentationContentMl};
  });
  const oldByVariant=new Map(oldLines.map((l:any)=>[String(l.variant_id),l]));
  const seen=new Set<string>(),newPrepared:any[]=[];
  for(const line of normalized){
    if(seen.has(line.variant_id))throw new Error("No repitas un mismo insumo dentro de la compra.");seen.add(line.variant_id);
    const info=await getInsumoProduct(token,line.variant_id);
    const configuredContent=Number(info.variant?.purchase_presentation_content_ml);
    if(!Number.isFinite(configuredContent)||configuredContent<=0)throw new Error("El insumo "+String(info.item.item_name||"seleccionado")+" no tiene configurado el contenido de su presentación.");
    if(Math.abs(configuredContent-line.presentation_content_ml)>0.000001)throw new Error("El contenido de la presentación no coincide con el configurado para "+String(info.item.item_name||"el insumo")+".");
    const currentLive=await loyverseGet(token,"/variants/"+encodeURIComponent(line.variant_id));
    const previousCost=Number(currentLive?.purchase_cost??0);
    const presentationCost=line.purchase_total_value/line.quantity;
    const costPerMl=presentationCost/configuredContent;
    newPrepared.push({variant_id:line.variant_id,item_id:String(info.variant.item_id),product_name:String(info.item.item_name||"Sin nombre"),sku:info.variant.sku??null,pack_size:1,presentation_quantity:line.quantity,presentation_content_ml:configuredContent,purchase_unit:"PRESENTACIÓN",purchase_total_value:line.purchase_total_value,unit_cost:costPerMl,line_total:line.purchase_total_value,units_received:line.quantity,stock_before:null,stock_after:null,previous_purchase_cost:previousCost,was_existing_line:Boolean(oldByVariant.get(line.variant_id))});
  }
  const totalUnits=newPrepared.reduce((s,l)=>s+Number(l.units_received),0),totalValue=newPrepared.reduce((s,l)=>s+Number(l.line_total),0);
  await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines?purchase_id=eq."+encodeURIComponent(purchase.id),{method:"DELETE"});
  const lineRows=newPrepared.map((line,index)=>({purchase_id:purchase.id,line_number:index+1,variant_id:line.variant_id,item_id:line.item_id,product_name:line.product_name,sku:line.sku,pack_size:line.pack_size,presentation_quantity:line.presentation_quantity,presentation_content_ml:line.presentation_content_ml,purchase_unit:line.purchase_unit,purchase_total_value:line.purchase_total_value,unit_cost:line.unit_cost,line_total:line.line_total,units_received:line.units_received,stock_before:null,stock_after:null}));
  await supabaseRequest("/rest/v1/avohouse_inventory_purchase_lines",{method:"POST",headers:{Prefer:"return=minimal"},body:JSON.stringify(lineRows)});
  const purchaseDate=typeof payload?.purchase_date==="string"&&/^\d{4}-\d{2}-\d{2}$/.test(payload.purchase_date)?payload.purchase_date:purchase.purchase_date;
  const notesRaw=typeof payload?.notes==="string"?payload.notes.trim():"";
  await patchPurchase(purchase.id,{purchase_date:purchaseDate,status:"completed",line_count:newPrepared.length,total_units:totalUnits,total_value:totalValue,notes:notesRaw?notesRaw.slice(0,1000):null,updated_at:new Date().toISOString(),updated_by:userId,error_message:null});
  const affectedVariantIds=[...new Set([...oldLines,...newPrepared].map((line:any)=>String(line.variant_id)).filter(Boolean))];
  const purchaseCostUpdates=await refreshCurrentPurchaseCosts(token,affectedVariantIds);
  return{ok:true,purchase_id:purchase.id,purchase_number:purchase.purchase_number,purchase_type:"insumo",purchase_date:purchaseDate,line_count:newPrepared.length,total_units:totalUnits,total_value:totalValue,purchase_costs_updated:purchaseCostUpdates.length,updated_at:new Date().toISOString()};
}

async function deleteInsumoPurchase(token: string, userId: string, purchase: any, oldLines: any[]) {
  await assertPurchaseDateOnOrAfterFifoCutoff(String(purchase.purchase_date));

  if (purchase.status !== "completed") throw new Error("La compra ya no está activa.");
  if (!oldLines.length) throw new Error("La compra no tiene líneas para revertir.");

  const affectedVariantIds = [...new Set(oldLines.map((line: any) => String(line.variant_id)).filter(Boolean))];
  // Borrado lógico: los estados físicos permitidos por la tabla no incluyen "cancelled".
  await patchPurchase(purchase.id, {
    deleted_at: new Date().toISOString(),
    deleted_by: userId,
    updated_at: new Date().toISOString(),
    updated_by: userId,
    error_message: null,
  });
  const purchaseCostUpdates = await refreshCurrentPurchaseCosts(token, affectedVariantIds);
  return {
    ok: true,
    purchase_id: purchase.id,
    purchase_number: purchase.purchase_number,
    purchase_type: "insumo",
    status: "deleted",
    inventory_adjusted: 0,
    purchase_costs_updated: purchaseCostUpdates.length,
    deleted_at: new Date().toISOString(),
  };
}


async function upsert(path: string, rows: Record<string, unknown>[]) {
  if (!rows.length) return;
  await supabaseRequest(path, {
    method: "POST",
    headers: { Prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify(rows),
  });
}

function parseTimestamp(value: unknown): string | null {
  if (typeof value !== "string" || !value.trim()) return null;
  const d = new Date(value);
  return Number.isFinite(d.getTime()) ? d.toISOString() : null;
}

function uuidOrNull(value: unknown): string | null {
  const s = typeof value === "string" ? value.trim() : "";
  return s || null;
}

async function syncCategories(token: string) {
  const body = await loyverseGet(token, "/categories");
  const rows = (Array.isArray(body?.categories) ? body.categories : [])
    .map((c: any) => ({
      id: c?.id,
      name: String(c?.name ?? "").trim() || "Sin nombre",
      color: c?.color ?? null,
      created_at: parseTimestamp(c?.created_at),
      deleted_at: parseTimestamp(c?.deleted_at),
      raw_category: c,
      synced_at: new Date().toISOString(),
    }))
    .filter((r: any) => uuidOrNull(r.id));
  await upsert("/rest/v1/loyverse_categories?on_conflict=id", rows);
  return rows.length;
}

async function syncItemsAndVariants(token: string) {
  let cursor: string | null = null;
  let pages = 0;
  let items = 0;
  let variants = 0;
  let finished = false;

  while (pages < MAX_PAGES) {
    const params = new URLSearchParams({
      limit: String(PAGE_SIZE),
      show_deleted: "true",
    });
    if (cursor) params.set("cursor", cursor);

    const body = await loyverseGet(token, "/items?" + params.toString());
    const list = Array.isArray(body?.items) ? body.items : [];

    const itemRows = list.map((item: any) => ({
      id: item?.id,
      handle: item?.handle ?? null,
      item_name: String(item?.item_name ?? "").trim() || "Sin nombre",
      description: item?.description ?? null,
      reference_id: item?.reference_id ?? null,
      category_id: uuidOrNull(item?.category_id),
      track_stock: Boolean(item?.track_stock),
      sold_by_weight: Boolean(item?.sold_by_weight),
      is_composite: Boolean(item?.is_composite),
      use_production: Boolean(item?.use_production),
      primary_supplier_id: uuidOrNull(item?.primary_supplier_id),
      tax_ids: Array.isArray(item?.tax_ids) ? item.tax_ids : [],
      modifiers_ids: Array.isArray(item?.modifiers_ids) ? item.modifiers_ids : [],
      form: item?.form ?? null,
      color: item?.color ?? null,
      image_url: item?.image_url ?? null,
      option1_name: item?.option1_name ?? null,
      option2_name: item?.option2_name ?? null,
      option3_name: item?.option3_name ?? null,
      components: Array.isArray(item?.components) ? item.components : [],
      created_at: parseTimestamp(item?.created_at),
      updated_at: parseTimestamp(item?.updated_at),
      deleted_at: parseTimestamp(item?.deleted_at),
      raw_item: item,
      synced_at: new Date().toISOString(),
    })).filter((r: any) => uuidOrNull(r.id));

    await upsert("/rest/v1/loyverse_items?on_conflict=id", itemRows);
    items += itemRows.length;

    const variantRows: Record<string, unknown>[] = [];
    for (const item of list) {
      const itemId = uuidOrNull(item?.id);
      if (!itemId || !Array.isArray(item?.variants)) continue;
      for (const v of item.variants) {
        const variantId = uuidOrNull(v?.variant_id);
        if (!variantId) continue;
        variantRows.push({
          variant_id: variantId,
          item_id: itemId,
          sku: v?.sku ?? null,
          reference_variant_id: v?.reference_variant_id ?? null,
          option1_value: v?.option1_value ?? null,
          option2_value: v?.option2_value ?? null,
          option3_value: v?.option3_value ?? null,
          barcode: v?.barcode ?? null,
          cost: v?.cost ?? null,
          purchase_cost: v?.purchase_cost ?? null,
          default_pricing_type: v?.default_pricing_type ?? null,
          default_price: v?.default_price ?? null,
          stores: Array.isArray(v?.stores) ? v.stores : [],
          created_at: parseTimestamp(v?.created_at),
          updated_at: parseTimestamp(v?.updated_at),
          deleted_at: parseTimestamp(v?.deleted_at),
          raw_variant: v,
          synced_at: new Date().toISOString(),
        });
      }
    }

    await upsert("/rest/v1/loyverse_item_variants?on_conflict=variant_id", variantRows);
    variants += variantRows.length;

    pages += 1;
    const next = typeof body?.cursor === "string" ? body.cursor.trim() : "";
    if (!next) {
      finished = true;
      break;
    }
    cursor = next;
  }

  return { pages, items, variants, finished };
}

async function syncInventory(token: string) {
  let cursor: string | null = null;
  let pages = 0;
  let count = 0;
  let finished = false;

  while (pages < MAX_PAGES) {
    const params = new URLSearchParams({ limit: String(PAGE_SIZE) });
    if (cursor) params.set("cursor", cursor);

    const body = await loyverseGet(token, "/inventory?" + params.toString());
    const levels = Array.isArray(body?.inventory_levels) ? body.inventory_levels : [];

    const rows = levels.map((level: any) => ({
      variant_id: uuidOrNull(level?.variant_id),
      store_id: uuidOrNull(level?.store_id),
      in_stock: Number(level?.in_stock ?? 0),
      updated_at: parseTimestamp(level?.updated_at),
      raw_inventory: level,
      synced_at: new Date().toISOString(),
    })).filter((r: any) =>
      r.variant_id && r.store_id && Number.isFinite(r.in_stock)
    );

    await upsert(
      "/rest/v1/loyverse_inventory_levels?on_conflict=variant_id,store_id",
      rows,
    );
    count += rows.length;

    pages += 1;
    const next = typeof body?.cursor === "string" ? body.cursor.trim() : "";
    if (!next) {
      finished = true;
      break;
    }
    cursor = next;
  }

  return { pages, count, finished };
}

async function logStart() {
  await supabaseRequest(
    "/rest/v1/loyverse_catalog_sync_state?sync_key=eq.catalog",
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({
        last_started_at: new Date().toISOString(),
        last_error: null,
        updated_at: new Date().toISOString(),
      }),
    },
  );
}

async function logSuccess(data: { items:number; variants:number; categories:number; inventory:number }) {
  await supabaseRequest(
    "/rest/v1/loyverse_catalog_sync_state?sync_key=eq.catalog",
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({
        last_success_at: new Date().toISOString(),
        last_items_count: data.items,
        last_variants_count: data.variants,
        last_categories_count: data.categories,
        last_inventory_count: data.inventory,
        last_error: null,
        updated_at: new Date().toISOString(),
      }),
    },
  );
}

async function logError(message: string) {
  await supabaseRequest(
    "/rest/v1/loyverse_catalog_sync_state?sync_key=eq.catalog",
    {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({
        last_error: message.slice(0, 1500),
        updated_at: new Date().toISOString(),
      }),
    },
  );
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  try {
    await assertAdmin(req);
    const body = await req.json().catch(() => ({}));
    const action = String(body?.action || "sync").trim().toLowerCase();
    const token = await getLoyverseToken();

    if (action === "create_item") {
      return json(await createCatalogItem(token, body));
    }

    if (action === "configure_amarillo_tajin") {
      return json(await configureAmarilloTajin(token));
    }

    if (action === "get_edit") {
      const itemId = requiredString(body?.item_id, "item_id");
      const variantId = requiredString(body?.variant_id, "variant_id");
      const data = await getLiveEditData(token, itemId, variantId);
      return json({ ok: true, ...data });
    }

    if (action === "update_item") {
      return json(await updateCatalogItem(token, body));
    }

    if (action === "set_pack_size") {
      return json(await setPurchasePackSize(body));
    }

    if (action === "get_cost_derivations") {
      const rows = await getCostDerivations();
      return json({ ok: true, derivations: rows });
    }

    if (action === "register_purchase") {
      const userId = await assertAdmin(req);
      return json(await registerPurchase(token, userId, body));
    }

    if (action === "register_insumo_purchase") {
      const userId = await assertAdmin(req);
      return json(await registerInsumoPurchase(token, userId, body));
    }

    if (action === "update_purchase") {
      const userId = await assertAdmin(req);
      const purchase = await getPurchaseForAdmin(requiredString(body?.purchase_id, "purchase_id"));
      if (purchase.purchase_type === "insumo") {
        const oldLines = await getPurchaseLinesForAdmin(purchase.id);
        return json(await updateInsumoPurchase(token, userId, body, purchase, oldLines));
      }
      return json(await updatePurchase(token, userId, body));
    }

    if (action === "delete_purchase") {
      const userId = await assertAdmin(req);
      const purchase = await getPurchaseForAdmin(requiredString(body?.purchase_id, "purchase_id"));
      if (purchase.purchase_type === "insumo") {
        const oldLines = await getPurchaseLinesForAdmin(purchase.id);
        return json(await deleteInsumoPurchase(token, userId, purchase, oldLines));
      }
      return json(await deletePurchase(token, userId, body));
    }

    if (action === "refresh_purchase_costs") {
      await assertAdmin(req);
      return json(await refreshPurchaseCostsForAdmin(token, body));
    }

    if (action === "sync_all_pending_purchase_inventory") {
      await assertAdmin(req);
      return json(await syncAllPendingPurchaseInventory(token));
    }

    if (action !== "sync") return json({ ok: false, error: "Acción no reconocida." }, 400);

    await logStart();
    const categories = await syncCategories(token);
    const itemSync = await syncItemsAndVariants(token);
    const inventorySync = await syncInventory(token);

    if (!itemSync.finished || !inventorySync.finished) {
      throw new Error("La sincronización alcanzó el límite de páginas antes de completarse.");
    }

    await logSuccess({
      categories,
      items: itemSync.items,
      variants: itemSync.variants,
      inventory: inventorySync.count,
    });

    return json({
      ok: true,
      categories,
      items: itemSync.items,
      variants: itemSync.variants,
      inventory_levels: inventorySync.count,
      completed_at: new Date().toISOString(),
    });
  } catch (error) {
    const message = cleanError(error);
    try { await logError(message); } catch {}
    return json({ ok: false, error: message }, 200);
  }
});
