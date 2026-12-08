// ============================================================================
// GADU TURNOS · sync-gadu-pro
//
// Se invoca UNA sola vez al iniciar sesión en index.html (sin polling).
// Consulta GADU Control por el email autenticado del dueño y, si GADU Control
// responde es_pro=true, activa Pro en salones + suscripciones (ver abajo).
//
// Seguridad:
//   · JWT del llamador validado con la publishable key.
//   · service_role SOLO en el servidor.
//   · GADU_INTERNAL_SECRET nunca se expone al frontend.
//   · Si GADU_CONTROL_PRO_CHECK_URL o GADU_INTERNAL_SECRET faltan, la función
//     devuelve 200 con saltado="no_configurado" (degradación silenciosa).
//
// Secrets requeridos:
//   GADU_CONTROL_PRO_CHECK_URL  URL interna de GADU Control para consultar Pro.
//   GADU_INTERNAL_SECRET        secreto compartido con GADU Control.
//
// Contrato con GADU Control:
//   POST GADU_CONTROL_PRO_CHECK_URL
//   header: x-gadu-secret: <GADU_INTERNAL_SECRET>
//   body:   { "email": "...", "salon_id": "..." }
//   resp:   { "es_pro": true }  (o { "data": { "es_pro": true } })
//
// Deploy:
//   supabase functions deploy sync-gadu-pro
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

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

  const { data: salon, error: salonError } = await admin
    .from("salones")
    .select("id, plan_id, es_fundador")
    .eq("dueno_user_id", user.id)
    .limit(1)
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

  // Ya es Pro/Premium: no se degrada ni se pisa nada.
  if (salon.plan_id === "pro" || salon.plan_id === "premium") {
    return json({ ok: true, pro: true, actualizado: false, saltado: "ya_pro" }, 200, origen);
  }

  const checkUrl = Deno.env.get("GADU_CONTROL_PRO_CHECK_URL") || "";
  const internalSecret = Deno.env.get("GADU_INTERNAL_SECRET") || "";

  // Sin integración configurada no hay error para la usuaria.
  if (!checkUrl || !internalSecret) {
    return json({ ok: true, pro: false, actualizado: false, saltado: "no_configurado" }, 200, origen);
  }

  let control: Record<string, unknown> | null = null;
  const controlador = new AbortController();
  const timeoutId = setTimeout(() => controlador.abort(), 7000);
  try {
    const respuesta = await fetch(checkUrl, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-gadu-secret": internalSecret,
      },
      body: JSON.stringify({
        email: user.email,
        salon_id: salon.id,
      }),
      signal: controlador.signal,
    });
    if (!respuesta.ok) throw new Error("control_http_" + respuesta.status);
    control = await respuesta.json();
  } catch (error) {
    // GADU Control caído, lento o URL mal configurada: se degrada en silencio.
    const abortado = (error as Error)?.name === "AbortError";
    return json({
      ok: false,
      pro: false,
      actualizado: false,
      saltado: abortado ? "control_timeout" : "control_no_disponible",
    }, 200, origen);
  } finally {
    clearTimeout(timeoutId);
  }

  const data: Record<string, unknown> = control ?? {};
  const anidado = (data.data && typeof data.data === "object")
    ? (data.data as Record<string, unknown>)
    : {};
  const esPro = data.es_pro === true || anidado.es_pro === true;

  if (!esPro) {
    return json({ ok: true, pro: false, actualizado: false }, 200, origen);
  }

  // Primero la suscripción: _saas_plan_efectivo() prioriza suscripciones.plan
  // sobre salones.plan_id, así que actualizar solo salones no alcanzaba.
  let suscripcion = await admin
    .from("suscripciones")
    .upsert({
      salon_id: salon.id,
      plan: "pro",
      estado: "activa",
      vence_en: null,
      actualizado_en: new Date().toISOString(),
    }, { onConflict: "salon_id" });

  // Compatibilidad con proyectos donde i104 todavía no agregó actualizado_en.
  if (suscripcion.error && /actualizado_en/i.test(suscripcion.error.message || "")) {
    suscripcion = await admin
      .from("suscripciones")
      .upsert({
        salon_id: salon.id,
        plan: "pro",
        estado: "activa",
        vence_en: null,
      }, { onConflict: "salon_id" });
  }

  if (suscripcion.error) {
    return json({
      ok: false,
      pro: true,
      actualizado: false,
      saltado: "suscripcion_fallida",
    }, 200, origen);
  }

  const { error: updateError } = await admin
    .from("salones")
    .update({ plan_id: "pro", estado_suscripcion: "active" })
    .eq("id", salon.id)
    .eq("es_fundador", false);

  if (updateError) {
    // La suscripción ya quedó activa y _saas_plan_efectivo() igualmente
    // devolverá Pro, pero dejamos el detalle para diagnóstico.
    return json({
      ok: false,
      pro: true,
      actualizado: true,
      salon_actualizado: false,
      saltado: "salon_fallido",
    }, 200, origen);
  }

  return json({
    ok: true,
    pro: true,
    actualizado: true,
    salon_actualizado: true,
    suscripcion_actualizada: true,
  }, 200, origen);
});
