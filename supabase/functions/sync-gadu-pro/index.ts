// ============================================================================
// GADU TURNOS · sync-gadu-pro (v2 · Etapa 2 del Plan Pro compartido)
//
// Se invoca UNA sola vez al iniciar sesión en index.html (sin polling).
// Pregunta a GADU Control por el email ya validado del dueño y guarda el
// entitlement en `public.entitlement_control` (caché con TTL de 10 minutos).
//
// Qué cambió respecto de la v1:
//   · Consume el contrato v1 completo (plan, pro, trial, source, valid_until,
//     trial_hasta, features.turnos_pro), no solo un booleano `es_pro`.
//   · NO escribe `salones.plan_id` ni `suscripciones`: así una revocación de
//     Control vence sola y el Pro local sigue intacto (nunca se degrada).
//   · Respeta el feature flag `control_entitlement_habilitado` de
//     `configuracion_global`: si está en false no llama a Control.
//   · Respeta el TTL: con caché fresca no gasta una request.
//   · Canal firmado: `x-gadu-secret` + `x-gadu-timestamp` + `x-gadu-signature`
//     (HMAC-SHA256 de "<timestamp>.<cuerpo crudo>").
//
// Seguridad:
//   · JWT del llamador validado con la publishable key.
//   · service_role SOLO en el servidor.
//   · GADU_INTERNAL_SECRET nunca se expone al frontend.
//   · Si falta configuración o Control no responde: 200 con `saltado` y la
//     caché previa intacta (degradación silenciosa, nunca un freemium falso).
//
// Secrets:
//   GADU_CONTROL_ENTITLEMENT_URL  URL del endpoint de Control.
//                                 (se acepta el nombre viejo
//                                  GADU_CONTROL_PRO_CHECK_URL)
//   GADU_INTERNAL_SECRET          secreto compartido (>= 24 caracteres).
//
// Deploy:
//   supabase functions deploy sync-gadu-pro
// ============================================================================

import { createClient, type SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

const ORIGENES = [
  "https://gaduturnos.vercel.app",
  "https://eli-agenda-nails.vercel.app",
  "http://localhost:5500",
  "http://127.0.0.1:5500",
  "http://localhost:8080",
  "http://127.0.0.1:8080",
  "http://localhost:3080",
  "http://127.0.0.1:3080",
];

/** TTL de la caché: 10 minutos, igual que `mi_entitlement_control()`. */
const TTL_MS = 10 * 60 * 1000;

/** Timeout de la llamada a Control. */
const TIMEOUT_MS = 7000;

const PLANES = ["founder", "premium", "pro", "freemium"];
const FUENTES = ["paid", "trial", "founder", "manual", "freemium"];

function cors(origen: string | null): Record<string, string> {
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Vary": "Origin",
  };
  if (origen && ORIGENES.includes(origen)) {
    headers["Access-Control-Allow-Origin"] = origen;
  }
  return headers;
}

function json(cuerpo: unknown, estado: number, origen: string | null) {
  return new Response(JSON.stringify(cuerpo), {
    status: estado,
    headers: {
      ...cors(origen),
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

// ── Caché ───────────────────────────────────────────────────────────────────

interface FilaEntitlement {
  version: number;
  plan: string | null;
  pro: boolean;
  trial: boolean;
  source: string | null;
  subject: string | null;
  valid_until: string | null;
  trial_hasta: string | null;
}

interface FilaCache extends FilaEntitlement {
  consultado_en: string | null;
}

const UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function texto(valor: unknown): string | null {
  return typeof valor === "string" && valor.trim() ? valor.trim() : null;
}

function fechaIso(valor: unknown): string | null | undefined {
  if (valor === null || valor === undefined || valor === "") return null;
  if (typeof valor !== "string") return undefined;
  const interpretada = new Date(valor);
  return Number.isNaN(interpretada.getTime()) ? undefined : interpretada.toISOString();
}

function esUuid(valor: string | null): boolean {
  return valor !== null && UUID.test(valor);
}

/**
 * Saneo defensivo del contrato: solo campos conocidos y con tipos válidos.
 * Devuelve `null` si el contrato es inválido (no se cachea basura).
 */
function sanearContrato(datos: Record<string, unknown>): FilaEntitlement | null {
  const version = Number(datos.version ?? 0);
  if (version !== 1) return null;

  const plan = texto(datos.plan);
  if (!plan || !PLANES.includes(plan)) return null;

  const source = texto(datos.source);
  if (source !== null && !FUENTES.includes(source)) return null;

  const pro = datos.pro === true;
  const trial = datos.trial === true;

  const validUntil = fechaIso(datos.valid_until ?? datos.validUntil);
  if (validUntil === undefined) return null;

  const trialHasta = fechaIso(datos.trial_hasta ?? datos.trialHasta);
  if (trialHasta === undefined) return null;

  const subjectCrudo = texto(datos.subject);
  const subject = subjectCrudo && esUuid(subjectCrudo) ? subjectCrudo.toLowerCase() : null;

  return {
    version,
    plan,
    pro,
    trial,
    source,
    subject,
    valid_until: validUntil,
    trial_hasta: trialHasta,
  };
}

/** Pro vigente AHORA según la fila (misma regla que `_gadu_entitlement_pro`). */
function proVigente(fila: FilaEntitlement, ahora: number = Date.now()): boolean {
  if (!fila.pro) return false;
  if (!fila.valid_until) return true;
  const fin = new Date(fila.valid_until).getTime();
  return Number.isFinite(fin) && fin > ahora;
}

async function leerFlag(admin: SupabaseClient): Promise<boolean | null> {
  try {
    const { data, error } = await admin
      .from("configuracion_global")
      .select("valor_boolean")
      .eq("clave", "control_entitlement_habilitado")
      .maybeSingle();
    if (error) return null;
    return data ? data.valor_boolean === true : false;
  } catch {
    return null;
  }
}

async function leerCache(
  admin: SupabaseClient,
  salonId: string,
): Promise<FilaCache | null> {
  try {
    const { data, error } = await admin
      .from("entitlement_control")
      .select("version, plan, pro, trial, source, subject, valid_until, trial_hasta, consultado_en")
      .eq("salon_id", salonId)
      .maybeSingle();
    if (error || !data) return null;
    return data as FilaCache;
  } catch {
    return null;
  }
}

async function escribirCache(
  admin: SupabaseClient,
  salonId: string,
  fila: FilaEntitlement | null,
  estado: { vinculacion: string; error: string | null },
): Promise<boolean> {
  const ahora = new Date().toISOString();
  const cuerpo = fila
    ? {
        salon_id: salonId,
        version: fila.version,
        plan: fila.plan,
        pro: fila.pro,
        trial: fila.trial,
        source: fila.source,
        subject: fila.subject,
        valid_until: fila.valid_until,
        trial_hasta: fila.trial_hasta,
        vinculacion: estado.vinculacion,
        error: estado.error,
        consultado_en: ahora,
        actualizado_en: ahora,
      }
    : {
        salon_id: salonId,
        version: 1,
        plan: null,
        pro: false,
        trial: false,
        source: null,
        subject: null,
        valid_until: null,
        trial_hasta: null,
        vinculacion: estado.vinculacion,
        error: estado.error,
        consultado_en: ahora,
        actualizado_en: ahora,
      };

  try {
    const { error } = await admin
      .from("entitlement_control")
      .upsert(cuerpo, { onConflict: "salon_id" });
    return !error;
  } catch {
    return false;
  }
}

// ── Canal firmado ───────────────────────────────────────────────────────────

function aHex(bytes: ArrayBuffer): string {
  return Array.from(new Uint8Array(bytes))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function firmar(
  secreto: string,
  timestamp: string,
  cuerpo: string,
): Promise<string> {
  const clave = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secreto),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const firma = await crypto.subtle.sign(
    "HMAC",
    clave,
    new TextEncoder().encode(`${timestamp}.${cuerpo}`),
  );
  return aHex(firma);
}

/** Devuelve `{ ok:true, datos }` o `{ ok:false, saltado }`. */
async function pedirEntitlement(opciones: {
  url: string;
  secreto: string;
  email: string;
  salonId: string;
}): Promise<{ ok: true; datos: Record<string, unknown> } | { ok: false; saltado: string }> {
  const cuerpo = JSON.stringify({
    email: opciones.email,
    salon_id: opciones.salonId,
    origen: "turnos",
  });
  const timestamp = String(Math.floor(Date.now() / 1000));

  let firma = "";
  try {
    firma = await firmar(opciones.secreto, timestamp, cuerpo);
  } catch {
    return { ok: false, saltado: "firma_fallida" };
  }

  const controlador = new AbortController();
  const timeoutId = setTimeout(() => controlador.abort(), TIMEOUT_MS);
  try {
    const respuesta = await fetch(opciones.url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-gadu-secret": opciones.secreto,
        "x-gadu-timestamp": timestamp,
        "x-gadu-signature": firma,
      },
      body: cuerpo,
      signal: controlador.signal,
    });

    if (respuesta.status === 503) {
      return { ok: false, saltado: "control_sin_sql" };
    }
    if (!respuesta.ok) {
      return { ok: false, saltado: `control_http_${respuesta.status}` };
    }

    const datos = await respuesta.json();
    if (typeof datos !== "object" || datos === null) {
      return { ok: false, saltado: "control_respuesta_invalida" };
    }
    return { ok: true, datos: datos as Record<string, unknown> };
  } catch (error) {
    const abortado = (error as Error)?.name === "AbortError";
    return { ok: false, saltado: abortado ? "control_timeout" : "control_no_disponible" };
  } finally {
    clearTimeout(timeoutId);
  }
}

// ── Handler ─────────────────────────────────────────────────────────────────

Deno.serve(async (req) => {
  const origen = req.headers.get("origin");

  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: cors(origen) });
  }
  if (req.method !== "POST") {
    return json({ error: "metodo_no_permitido" }, 405, origen);
  }

  const auth = req.headers.get("Authorization") || "";
  if (!auth.startsWith("Bearer ")) {
    return json({ error: "falta_token" }, 401, origen);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const anonKey =
    Deno.env.get("SUPABASE_ANON_KEY") ||
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ||
    "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";

  if (!supabaseUrl || !anonKey || !serviceKey) {
    // No rompemos el login si falta configuración del proyecto.
    return json({ ok: false, pro: false, saltado: "config_supabase" }, 200, origen);
  }

  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: auth } },
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: userData, error: userError } = await userClient.auth.getUser();
  const user = userData && userData.user;
  if (userError || !user || !user.email) {
    return json({ error: "token_invalido" }, 401, origen);
  }

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // 1 · Feature flag. Sin flag o sin tabla: no se toca nada.
  const flag = await leerFlag(admin);
  if (flag === null) {
    return json({ ok: true, pro: false, actualizado: false, saltado: "sin_sql" }, 200, origen);
  }
  if (!flag) {
    return json({ ok: true, pro: false, actualizado: false, saltado: "flag_off" }, 200, origen);
  }

  // 2 · Salón del usuario. Mismo criterio que `index.html` y
  // `mi_entitlement_control()`: membresías activas, owner activa primero y, a
  // igualdad de rol, la más antigua (`creado_en` ascendente). Antes se resolvía
  // por el dueño del salón con `limit(1)` sin orden: en cuentas con varios
  // salones la caché podía escribirse en uno y la app leerla en otro, y una
  // empleada o manager nunca sincronizaba.
  const { data: membresias, error: membresiasError } = await admin
    .from("miembros_salon")
    .select("salon_id, rol, activo, creado_en")
    .eq("user_id", user.id)
    .order("creado_en", { ascending: true });

  if (membresiasError) {
    return json({ ok: false, pro: false, saltado: "sin_membresia" }, 200, origen);
  }

  const activas = (Array.isArray(membresias) ? membresias : []).filter(
    (m: Record<string, unknown>) =>
      Boolean(m) && m.activo !== false && typeof m.salon_id === "string",
  );

  if (activas.length === 0) {
    return json({ ok: true, pro: false, actualizado: false, saltado: "sin_salon" }, 200, origen);
  }

  // Owner activa primero; si no hay, la membresía activa más antigua (staff/manager).
  const elegida =
    activas.find((m: Record<string, unknown>) => m.rol === "owner") || activas[0];

  const { data: salon, error: salonError } = await admin
    .from("salones")
    .select("id, plan_id, es_fundador")
    .eq("id", elegida.salon_id as string)
    .maybeSingle();

  if (salonError) {
    return json({ ok: false, pro: false, saltado: "sin_salon" }, 200, origen);
  }
  if (!salon) {
    return json({ ok: true, pro: false, actualizado: false, saltado: "sin_salon" }, 200, origen);
  }

  // Un Fundador ya tiene Pro sin vencimiento: no se toca.
  if (salon.es_fundador === true) {
    return json({ ok: true, pro: true, actualizado: false, saltado: "fundador" }, 200, origen);
  }

  // La identidad con GADU Control se resuelve por email: el plan del salón es el
  // de la DUEÑA. Un staff/manager puede tener otra cuenta (o ninguna) en Control,
  // así que no se consulta ni se escribe la caché con su email: eso podría pisar
  // el Pro de la dueña. Se devuelve la caché existente y se deja que
  // `mi_entitlement_control()` la lea como cualquier miembro.
  if (elegida.rol !== "owner") {
    const cacheMiembro = await leerCache(admin, elegida.salon_id as string);
    return json({
      ok: true,
      pro: cacheMiembro ? proVigente(cacheMiembro as FilaEntitlement) : false,
      es_pro: cacheMiembro ? proVigente(cacheMiembro as FilaEntitlement) : false,
      plan: cacheMiembro?.plan ?? null,
      trial: cacheMiembro?.trial === true,
      source: cacheMiembro?.source ?? null,
      valid_until: cacheMiembro?.valid_until ?? null,
      actualizado: false,
      saltado: "sin_owner",
    }, 200, origen);
  }

  // 3 · Caché fresca: no se gasta una request (salvo `forzar` explícito).
  let forzar = false;
  try {
    const cuerpoPeticion = await req.clone().json();
    forzar = cuerpoPeticion && cuerpoPeticion.forzar === true;
  } catch {
    forzar = false;
  }

  const cache = await leerCache(admin, salon.id);
  const cacheFresca = Boolean(
    cache &&
      cache.consultado_en &&
      Date.now() - new Date(cache.consultado_en).getTime() < TTL_MS,
  );

  if (cacheFresca && !forzar) {
    return json({
      ok: true,
      pro: cache ? proVigente(cache as FilaEntitlement) : false,
      es_pro: cache ? proVigente(cache as FilaEntitlement) : false,
      plan: cache?.plan ?? null,
      trial: cache?.trial === true,
      source: cache?.source ?? null,
      valid_until: cache?.valid_until ?? null,
      actualizado: false,
      saltado: "cache_fresca",
    }, 200, origen);
  }

  // 4 · Configuración del puente.
  const url = (
    Deno.env.get("GADU_CONTROL_ENTITLEMENT_URL") ||
    Deno.env.get("GADU_CONTROL_PRO_CHECK_URL") ||
    ""
  ).trim();
  const secreto = Deno.env.get("GADU_INTERNAL_SECRET") || "";

  if (!url || secreto.length < 24) {
    // Sin integración configurada no hay error para la usuaria.
    return json({ ok: true, pro: false, actualizado: false, saltado: "no_configurado" }, 200, origen);
  }

  // 5 · Control.
  const respuesta = await pedirEntitlement({
    url,
    secreto,
    email: user.email,
    salonId: salon.id,
  });

  if (!respuesta.ok) {
    // Control caído, lento o sin SQL: caché intacta, sin degradar.
    return json({
      ok: false,
      pro: cache ? proVigente(cache as FilaEntitlement) : false,
      actualizado: false,
      saltado: respuesta.saltado,
    }, 200, origen);
  }

  // 6 · Control respondió ok:false (sin negocio / sin vinculación).
  if (respuesta.datos.ok === false) {
    const detalle = texto(respuesta.datos.error);
    const motivo = texto(respuesta.datos.motivo);
    const vinculacion = detalle === "sin_vinculacion" ? "sin_vinculacion" : "error";
    const escrito = await escribirCache(
      admin,
      salon.id,
      null,
      { vinculacion, error: motivo ?? "sin_beneficio" },
    );
    return json({
      ok: true,
      pro: false,
      es_pro: false,
      plan: null,
      trial: false,
      source: null,
      valid_until: null,
      actualizado: escrito,
      saltado: vinculacion,
    }, 200, origen);
  }

  // 7 · Control respondió ok:true.
  const fila = sanearContrato(respuesta.datos);
  if (!fila) {
    return json({
      ok: false,
      pro: cache ? proVigente(cache as FilaEntitlement) : false,
      actualizado: false,
      saltado: "contrato_invalido",
    }, 200, origen);
  }

  const escrito = await escribirCache(
    admin,
    salon.id,
    fila,
    { vinculacion: "ok", error: null },
  );

  const vigente = proVigente(fila);

  return json({
    ok: true,
    pro: vigente,
    es_pro: vigente,
    plan: fila.plan,
    trial: fila.trial && vigente,
    source: fila.source,
    valid_until: fila.valid_until,
    actualizado: escrito,
    cache: escrito ? "ok" : "error",
    saltado: escrito ? null : "sin_sql",
  }, 200, origen);
});
