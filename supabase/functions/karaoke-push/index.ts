import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import * as webPush from "jsr:@negrel/webpush@0.5.0";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? "";

const ORIGINS = new Set([
  "https://avohousepub.com",
  "https://www.avohousepub.com",
  "https://efcanas.github.io"
]);

const TARGET = "/ahtv/index.html";

function headersFor(req: Request) {
  const origin = req.headers.get("origin") ?? "";
  return {
    "Access-Control-Allow-Origin": ORIGINS.has(origin) ? origin : "https://avohousepub.com",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-ah-push-secret",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store"
  };
}

function respond(req: Request, data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: headersFor(req) });
}

function cleanString(value: unknown, max = 500): string {
  return typeof value === "string" ? value.trim().slice(0, max) : "";
}

function decodeBase64Url(value: string): Uint8Array {
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - normalized.length % 4) % 4);
  const binary = atob(padded);
  return Uint8Array.from(binary, (char) => char.charCodeAt(0));
}

function encodeBase64Url(value: Uint8Array): string {
  let binary = "";
  for (const byte of value) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

function rawVapidKeysToJwk(publicKeyBase64Url: string, privateKeyBase64Url: string) {
  const publicBytes = decodeBase64Url(publicKeyBase64Url);
  const privateBytes = decodeBase64Url(privateKeyBase64Url);

  if (publicBytes.length !== 65 || publicBytes[0] !== 4 || privateBytes.length !== 32) {
    throw new Error("Las claves VAPID no tienen el formato P-256 esperado.");
  }

  const x = encodeBase64Url(publicBytes.slice(1, 33));
  const y = encodeBase64Url(publicBytes.slice(33, 65));
  const d = encodeBase64Url(privateBytes);

  return {
    publicKey: {
      kty: "EC",
      crv: "P-256",
      alg: "ES256",
      x,
      y,
      key_ops: ["verify"],
      ext: true
    },
    privateKey: {
      kty: "EC",
      crv: "P-256",
      alg: "ES256",
      x,
      y,
      d,
      key_ops: ["sign"],
      ext: true
    }
  };
}

let cachedApplicationServer: InstanceType<typeof webPush.ApplicationServer> | null = null;
let cachedVapidPair = "";

async function getApplicationServer(config: Record<string, string>) {
  const pairId = config.ah_push_vapid_public_key + "." + config.ah_push_vapid_private_key;
  if (cachedApplicationServer && cachedVapidPair === pairId) return cachedApplicationServer;

  const exportedKeys = rawVapidKeysToJwk(
    config.ah_push_vapid_public_key,
    config.ah_push_vapid_private_key
  );
  const vapidKeys = await webPush.importVapidKeys(exportedKeys, { extractable: false });

  cachedApplicationServer = await webPush.ApplicationServer.new({
    contactInformation: config.ah_push_vapid_subject,
    vapidKeys
  });
  cachedVapidPair = pairId;
  return cachedApplicationServer;
}

const service = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false }
});

const publicClient = createClient(SUPABASE_URL, ANON_KEY, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false }
});

async function loadConfig() {
  const { data, error } = await service.rpc("get_ah_push_config");
  if (error || !data) throw new Error("No fue posible cargar la configuración privada de notificaciones.");
  return data as Record<string, string>;
}


const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function validEndpoint(endpoint: string) {
  try {
    const u = new URL(endpoint);
    const h = u.hostname.toLowerCase();
    return u.protocol === "https:" && !u.username && !u.password && !u.port && !u.hash &&
      (h === "fcm.googleapis.com" || h === "updates.push.services.mozilla.com" ||
       h === "web.push.apple.com" || h.endsWith(".push.apple.com") ||
       h === "notify.windows.com" || h.endsWith(".notify.windows.com") ||
       h === "push.services.mozilla.com" || h.endsWith(".push.services.mozilla.com"));
  } catch { return false; }
}

function parseSubscription(value: unknown) {
  if (!value || typeof value !== "object") return null;
  const item = value as Record<string, unknown>;
  const keys = item.keys as Record<string, unknown> | undefined;
  const endpoint = cleanString(item.endpoint, 2048);
  const p256dh = cleanString(keys?.p256dh, 256);
  const auth = cleanString(keys?.auth, 128);
  if (!validEndpoint(endpoint) || !/^[A-Za-z0-9_-]+$/.test(p256dh) || !/^[A-Za-z0-9_-]+$/.test(auth)) return null;
  try {
    const bytes = decodeBase64Url(p256dh);
    if (bytes.length !== 65 || bytes[0] !== 4 || decodeBase64Url(auth).length !== 16) return null;
  } catch { return null; }
  return {endpoint,p256dh,auth};
}

async function authorizeClient(req: Request) {
  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i,"").trim();
  if (!token) return null;
  const {data,error} = await publicClient.auth.getUser(token);
  if (error || !data?.user) return null;
  try {
    const claims = JSON.parse(new TextDecoder().decode(decodeBase64Url(token.split(".")[1])));
    if (!uuid.test(claims.session_id) || claims.sub !== data.user.id) return null;
    const {data:active,error:sessionError} = await service.rpc("ahtv_karaoke_push_session_valid", {
      p_user_id:data.user.id,p_session_id:claims.session_id
    });
    if (sessionError || active !== true) return null;
    return {user_id:data.user.id,session_id:String(claims.session_id)};
  } catch { return null; }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", {headers:headersFor(req)});
  if (req.method !== "POST") return respond(req,{ok:false},405);
  let body: Record<string,unknown>;
  try {
    body=await req.json();
    if (!body || typeof body !== "object" || Array.isArray(body)) throw new Error();
  } catch { return respond(req,{ok:false},400); }
  const action=cleanString(body.action,40);
  try {
    if (action === "dispatch") {
      const config=await loadConfig();
      if (!config.ah_push_webhook_secret || req.headers.get("x-ah-push-secret") !== config.ah_push_webhook_secret)
        return respond(req,{ok:false},401);
      const id=cleanString(body.request_id,36);
      if (!uuid.test(id)) return respond(req,{ok:false},400);
      // The recipient, title, status and expiry are derived from the committed request.
      const {data:rows,error}=await service.rpc("ahtv_karaoke_push_targets",{p_request_id:id});
      if (error) throw new Error("Target lookup failed");
      if (!Array.isArray(rows) || !rows.length) return respond(req,{ok:true,devices:0,sent:0});
      const app=await getApplicationServer(config);
      const results=await Promise.allSettled(rows.map(async (row)=>{
        const ttl=Math.floor((Date.parse(row.expires_at)-Date.now())/1000);
        if (!validEndpoint(row.endpoint) || ttl<=0) return "skipped";
        const subscriber=app.subscribe({endpoint:row.endpoint,keys:{p256dh:row.p256dh,auth:row.auth}});
        const payload={
          title:"¡Tu turno de karaoke está cerca!",
          body:("Tu solicitud para cantar "+row.title+" de "+row.artist+" fue aprobada. Confirma en AHtv.").slice(0,260),
          icon:"/LogoPrincipal.png",badge:"/LogoPrincipal.png",url:TARGET+"?karaoke="+id,
          tag:"ah-karaoke-"+id,eventType:"karaoke_authorized",
          expiresAt:row.expires_at,requireInteraction:false,renotify:false
        };
        try {
          await subscriber.pushTextMessage(JSON.stringify(payload),{ttl:Math.min(60,ttl),urgency:webPush.Urgency.High});
          return "sent";
        } catch (e) {
          const err=e as {statusCode?:number,response?:Response};
          if ([404,410].includes(Number(err.statusCode||err.response?.status||0))) {
            await service.from("ahtv_karaoke_push_subscriptions").delete().eq("endpoint",row.endpoint).eq("session_id",row.session_id);
          }
          return "failed";
        }
      }));
      return respond(req,{ok:true,devices:rows.length,sent:results.filter(x=>x.status==="fulfilled"&&x.value==="sent").length,
        failed:results.filter(x=>x.status==="rejected"||(x.status==="fulfilled"&&x.value==="failed")).length});
    }
    const identity=await authorizeClient(req);
    if (!identity) return respond(req,{ok:false,message:"Inicia sesión nuevamente."},401);
    if (action==="get_public_key") {
      const config=await loadConfig();
      return respond(req,{ok:true,publicKey:config.ah_push_vapid_public_key});
    }
    const endpoint=cleanString(body.endpoint,2048);
    if (action==="status") {
      if (!endpoint) return respond(req,{ok:true,enabled:false});
      const {data,error}=await service.from("ahtv_karaoke_push_subscriptions").select("endpoint")
        .eq("endpoint",endpoint).eq("user_id",identity.user_id).eq("session_id",identity.session_id).maybeSingle();
      if (error) throw new Error("Status lookup failed");
      return respond(req,{ok:true,enabled:!!data});
    }
    if (action==="subscribe") {
      const subscription=parseSubscription(body.subscription);
      if (!subscription) return respond(req,{ok:false,message:"Suscripción no compatible."},400);
      const {error}=await service.from("ahtv_karaoke_push_subscriptions").upsert({
        ...subscription,...identity,updated_at:new Date().toISOString()
      },{onConflict:"endpoint"});
      if (error) throw new Error("Subscription write failed");
      return respond(req,{ok:true,enabled:true});
    }
    if (action==="unsubscribe") {
      if (!validEndpoint(endpoint)) return respond(req,{ok:false},400);
      const {error}=await service.from("ahtv_karaoke_push_subscriptions").delete()
        .eq("endpoint",endpoint).eq("user_id",identity.user_id);
      if (error) throw new Error("Unsubscribe failed");
      return respond(req,{ok:true,enabled:false});
    }
    return respond(req,{ok:false},400);
  } catch {
    // Never log endpoints, tokens or push encryption keys.
    console.error("[karaoke-push] Operation failed:",action);
    return respond(req,{ok:false,message:"No fue posible actualizar las notificaciones."},500);
  }
});
