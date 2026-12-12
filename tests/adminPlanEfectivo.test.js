'use strict';

/**
 * Tramo T4 · Plan efectivo / Pro de Control en `admin.html`.
 *
 * Refleja el Pro de GADU Control sin tocar el plan local:
 *   · usa la RPC de solo lectura `admin_salones_plan_efectivo` (i119);
 *   · si la RPC no está aplicada, el panel sigue con `salones.plan_id`;
 *   · el badge "Pro Control" no cambia `plan_id` ni suma MRR;
 *   · "Gratis" deja de contar salones que tienen Pro por Control.
 *
 * Se ejecuta con `node --test "tests/*.test.js"`. No toca red ni base.
 */

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

const RAIZ = join(__dirname, '..');
const admin = readFileSync(join(RAIZ, 'admin.html'), 'utf8');
const sql = readFileSync(
  join(RAIZ, 'supabase', 'sql', 'i119_admin_plan_efectivo.sql'),
  'utf8',
);

function bloqueT4() {
  const inicio = admin.indexOf('// ── I119 · plan efectivo en el panel');
  const fin = admin.indexOf('// ── fin I119');
  assert.ok(inicio > 0, 'falta el bloque I119 en admin.html');
  assert.ok(fin > inicio, 'falta el cierre del bloque I119');
  return admin.slice(inicio, fin);
}

const T4 = bloqueT4();
const T4_CODIGO = T4.split('\n')
  .filter((linea) => !linea.trim().startsWith('//'))
  .join('\n');

const SQL_CODIGO = sql
  .split('\n')
  .filter((linea) => !linea.trim().startsWith('--'))
  .join('\n');

test('T4 · admin lee el plan efectivo por RPC y degrada si falta', () => {
  assert.match(admin, /supabase\.rpc\('admin_salones_plan_efectivo'\)/);
  assert.match(T4, /planEfectivoDisponible = false;/);
  assert.match(T4, /planEfectivoDisponible = true;/);
  assert.match(T4, /catch \(error\)/);
  assert.match(T4, /console\.info\('I119/);
});

test('T4 · Pro de Control se detecta por source=control y no pisa el plan', () => {
  assert.match(T4, /fila\.pro === true && fila\.source === 'control'/);
  assert.match(T4, /s\.pro_control = /);
  assert.match(T4, /s\.plan_efectivo = /);
  assert.match(T4, /planesEfectivos\[String\(fila\.salon_id\)\] = fila;/);
});

test('T4 · el badge Pro Control se muestra junto al plan local', () => {
  assert.match(admin, /planPill\(s\.plan_id\)/);
  assert.match(admin, /if \(s\.pro_control\) tdPlanFila\.appendChild\(chipProControl\(s\)\);/);
  assert.match(T4, /function chipProControl\(s\)/);
  assert.match(T4, /'Pro Control'/);
});

test('T4 · el Pro de Control no suma MRR y no cuenta como Gratis', () => {
  assert.match(admin, /mrr \+= precioPlan\(s\.plan_id\);/);
  assert.doesNotMatch(admin, /precioPlan\('control'\)/);
  assert.match(admin, /if \(s\.plan_id === 'gratis' && !s\.pro_control\) gratis\+\+;/);
  assert.match(admin, /if \(s\.pro_control\) proControl\+\+;/);
});

test('T4 · el bloque no escribe plan ni toca el servidor', () => {
  assert.doesNotMatch(T4_CODIGO, /\.update\(/);
  assert.doesNotMatch(T4_CODIGO, /\.insert\(/);
  assert.doesNotMatch(T4_CODIGO, /\.delete\(/);
  assert.doesNotMatch(T4_CODIGO, /plan_id\s*=/);
  assert.doesNotMatch(T4_CODIGO, /gadu_es_pro/);
  assert.doesNotMatch(T4_CODIGO, /from\(['"]salones['"]\)/);
});

test('T4 · la RPC i119 es de solo lectura y solo para superadmin', () => {
  assert.match(sql, /create or replace function public\.admin_salones_plan_efectivo\(\)/);
  assert.match(sql, /if not public\.es_super_admin\(\) then/);
  assert.match(sql, /left join public\.entitlement_control e on e\.salon_id = s\.id/);
  assert.match(sql, /'control'/);
  assert.match(sql, /revoke all on function public\.admin_salones_plan_efectivo\(\) from public, anon;/);
  assert.match(sql, /grant execute on function public\.admin_salones_plan_efectivo\(\) to authenticated;/);

  assert.doesNotMatch(SQL_CODIGO, /\binsert into\b/i);
  assert.doesNotMatch(SQL_CODIGO, /\bupdate\s+public\./i);
  assert.doesNotMatch(SQL_CODIGO, /\bdelete from\b/i);
  assert.doesNotMatch(SQL_CODIGO, /\bupdate\s+.*plan_id/i);
});
