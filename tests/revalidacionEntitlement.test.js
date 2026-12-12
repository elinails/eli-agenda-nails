'use strict';

/**
 * Tramo T1 · Revalidación del entitlement por TTL + foco.
 *
 * Cubre el contrato del bloque I119 de `index.html`:
 *   · listeners de `visibilitychange` (solo al volver) y `focus`, sin polling;
 *   · TTL de 10 min y throttle de 60 s;
 *   · respeto del flag apagado y de `modo-soporte`;
 *   · refresco de UI solo si cambió el estado;
 *   · no-downgrade: no escribe plan, no toca `salones` ni `gadu_es_pro`.
 *
 * Se ejecuta con `node --test "tests/*.test.js"`. No toca red ni base.
 */

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

const RAIZ = join(__dirname, '..');
const html = readFileSync(join(RAIZ, 'index.html'), 'utf8');

function bloqueT1() {
  const inicio = html.indexOf('// ── I119 · TTL + foco');
  const fin = html.indexOf('// ── fin I119');
  assert.ok(inicio > 0, 'falta el bloque I119 en index.html');
  assert.ok(fin > inicio, 'falta el cierre del bloque I119');
  return html.slice(inicio, fin);
}

const T1 = bloqueT1();
// Para las reglas de "no escribe", se ignoran los comentarios del bloque.
const T1_CODIGO = T1.split('\n')
  .filter((linea) => !linea.trim().startsWith('//'))
  .join('\n');

test('T1 · cablea foco y visibilitychange sin polling', () => {
  assert.match(T1, /document\.addEventListener\('visibilitychange'/);
  assert.match(T1, /if \(!document\.hidden\)/);
  assert.match(T1, /window\.addEventListener\('focus'/);
  assert.match(T1, /async function revalidarEntitlementSiVence\(/);
  assert.doesNotMatch(T1, /setInterval|requestAnimationFrame/);
});

test('T1 · TTL de 10 minutos y throttle de 60 segundos', () => {
  assert.match(T1, /TTL_ENTITLEMENT_MS = 10 \* 60 \* 1000/);
  assert.match(T1, /REVALIDACION_FOCO_MS = 60 \* 1000/);
  assert.match(T1, /REVALIDACION_CONTROL_MS = 10 \* 60 \* 1000/);
  assert.match(T1, /ultimaRevalidacionFoco/);
  assert.match(T1, /ahora - ultimaRevalidacionFoco < REVALIDACION_FOCO_MS/);
});

test('T1 · detecta la caché vencida', () => {
  assert.match(T1, /function entitlementVencido\(control\)/);
  assert.match(T1, /control\.stale === true/);
  assert.match(T1, /if \(!control\.consultadoEn\) return true;/);
  assert.match(T1, /Date\.now\(\) - consultado\) > TTL_ENTITLEMENT_MS/);
});

test('T1 · respeta el flag apagado y el modo soporte', () => {
  assert.match(T1, /control\.disponible === true && control\.habilitado === false/);
  assert.match(T1, /classList\.contains\('modo-soporte'\)/);
});

test('T1 · refresca la UI solo si cambió el estado', () => {
  const chequeo = T1.indexOf('if (!cambioEntitlementVisible(antes)) return;');
  const refresco = T1.indexOf('await cargarPlanEfectivo(true)');
  assert.ok(chequeo > 0, 'falta el guard de cambio visible');
  assert.ok(refresco > chequeo, 'el refresco debe ir después del guard');
  assert.match(T1, /await cargarEntitlementControl\(true\)/);
  assert.match(T1, /await pintarMiPlan\(\)/);
  assert.match(T1, /actualizarBloqueosPro\(\)/);
});

test('T1 · no-downgrade: no escribe plan ni toca el servidor', () => {
  assert.doesNotMatch(T1_CODIGO, /from\(['"]salones['"]\)/);
  assert.doesNotMatch(T1_CODIGO, /\.update\(/);
  assert.doesNotMatch(T1_CODIGO, /salones\.plan_id/);
  assert.doesNotMatch(T1_CODIGO, /plan_id\s*[:=]/);
  assert.doesNotMatch(T1_CODIGO, /gadu_es_pro/);
  // No se pisa el estado de Control ante un fallo.
  assert.doesNotMatch(T1_CODIGO, /control\.(pro|proEfectivo|habilitado)\s*=\s*(false|null)/);
});

test('T1 · el sync forzado es de la dueña y está acotado por TTL', () => {
  assert.match(T1, /contexto\.rol !== 'owner'/);
  assert.match(T1, /ultimoSyncForzado/);
  assert.match(T1, /ahora - ultimoSyncForzado < REVALIDACION_CONTROL_MS/);
  assert.match(T1, /await sincronizarGaduPro\(true\)/);
});

test('T1 · ante error conserva el estado previo', () => {
  assert.match(T1, /\.catch\(function \(\) \{ \/\* se conserva el estado previo \*\/ \}\)/);
});

test('T1 · el resto del puente sigue intacto', () => {
  assert.match(html, /supabase\.rpc\('mi_entitlement_control'\)/);
  assert.match(html, /function controlProVigente\(\)/);
  assert.match(html, /async function sincronizarGaduPro\(forzar\)/);
  assert.match(html, /if \(controlProVigente\(\)\) return false;/);
});
