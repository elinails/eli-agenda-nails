'use strict';

/**
 * Tramo T2 · Resolución unificada del salón en `sync-gadu-pro` (Edge Function).
 *
 * Antes la función buscaba el salón por `dueno_user_id` con `limit(1)` y sin
 * orden: con varios salones podía escribir la caché en uno y la app leerla en
 * otro, y una empleada/manager nunca sincronizaba.
 *
 * Ahora usa el mismo criterio que `index.html` y `mi_entitlement_control()`:
 * membresías activas del usuario, owner activa primero y, a igualdad de rol,
 * la más antigua (`creado_en` ascendente). Sigue sin escribir el plan.
 *
 * Se ejecuta con `node --test "tests/*.test.js"`. No toca red ni base.
 */

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

const RAIZ = join(__dirname, '..');
const edge = readFileSync(
  join(RAIZ, 'supabase', 'functions', 'sync-gadu-pro', 'index.ts'),
  'utf8',
);

// Para las reglas de "no escribe" se ignoran las líneas de comentario.
const edgeCodigo = edge
  .split('\n')
  .filter((linea) => {
    const limpia = linea.trim();
    return !limpia.startsWith('//') && !limpia.startsWith('*') && !limpia.startsWith('/*');
  })
  .join('\n');

test('T2 · resuelve por membresías activas, no por dueño del salón', () => {
  assert.doesNotMatch(edgeCodigo, /dueno_user_id/);
  assert.match(edge, /from\("miembros_salon"\)/);
  assert.match(edge, /\.eq\("user_id", user\.id\)/);
  assert.match(edge, /\.order\("creado_en", \{ ascending: true \}\)/);
  assert.match(edge, /\.select\("salon_id, rol, activo, creado_en"\)/);
});

test('T2 · prioriza owner activa y desempata por la más antigua', () => {
  assert.match(edge, /m\.activo !== false/);
  assert.match(edge, /m\.rol === "owner"/);
  assert.match(edge, /activas\.find\(/);
  assert.match(edge, /\|\| activas\[0\]/);
});

test('T2 · contempla staff/manager (cualquier rol activo)', () => {
  // No se filtra por rol en la consulta: el rol se usa solo para priorizar.
  assert.doesNotMatch(edge, /\.eq\("rol",\s*"owner"\)/);
  assert.match(edge, /activas\.length === 0/);
  assert.match(edge, /saltado: "sin_salon"/);
});

test('T2 · staff/manager leen caché y no pisan el Pro de la dueña', () => {
  assert.match(edge, /elegida\.rol !== "owner"/);
  assert.match(edge, /saltado: "sin_owner"/);
  assert.match(edge, /leerCache\(admin, elegida\.salon_id as string\)/);

  // La guarda de rol tiene que ejecutarse antes de consultar Control.
  const guarda = edge.indexOf('elegida.rol !== "owner"');
  const control = edge.indexOf('await pedirEntitlement(');
  assert.ok(guarda > 0, 'falta la guarda de rol');
  assert.ok(control > guarda, 'la guarda de rol debe ir antes de llamar a Control');
});

test('T2 · carga el salón elegido por id y respeta al Fundador', () => {
  assert.match(edge, /\.eq\("id", elegida\.salon_id as string\)/);
  assert.match(edge, /\.select\("id, plan_id, es_fundador"\)/);
  assert.match(edge, /salon\.es_fundador === true/);
  assert.match(edge, /saltado: "fundador"/);
});

test('T2 · conserva flag, TTL y degradación silenciosa', () => {
  assert.match(edge, /leerFlag\(admin\)/);
  assert.match(edge, /saltado: "flag_off"/);
  assert.match(edge, /saltado: "sin_sql"/);
  assert.match(edge, /const TTL_MS = 10 \* 60 \* 1000/);
  assert.match(edge, /saltado: "cache_fresca"/);
  assert.match(edge, /saltado: "no_configurado"/);
  assert.match(edge, /control_timeout/);
  assert.match(edge, /saltado: "sin_membresia"/);
});

test('T2 · no-downgrade: no escribe plan ni suscripciones', () => {
  assert.doesNotMatch(edgeCodigo, /\.update\(/);
  assert.doesNotMatch(edgeCodigo, /from\("suscripciones"\)/);
  assert.doesNotMatch(edgeCodigo, /plan_id:\s*"pro"/);
  assert.doesNotMatch(edgeCodigo, /salones\.plan_id/);
});

test('T2 · conserva la caché en entitlement_control con upsert por salón', () => {
  assert.match(edge, /from\("entitlement_control"\)/);
  assert.match(edge, /onConflict: "salon_id"/);
  assert.match(edge, /escribirCache\(/);
});
