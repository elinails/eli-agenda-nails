'use strict';

/**
 * P0 de la auditoría (GADU Turnos) — contratos de código, no de red.
 *
 *   H1 · `validar_plan_miembro()` debe calcular el cupo con el plan efectivo
 *        (incluye trial/gracia) y con `gadu_es_pro()` (Pro vigente por GADU
 *        Control), no con `salones.plan_id` crudo.
 *   H2 · `solicitud_aprobar()` no puede atribuir la ficha ni el turno al
 *        aprobador; la clienta queda con su cuenta si la tiene, o sin cuenta.
 *
 * Se ejecutan con `node --test "tests/*.test.js"` (o `npm test` si el
 * `package.json` local tiene el script; el repo lo ignora por .gitignore).
 * No tocan red ni base.
 */

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync, readdirSync } = require('node:fs');
const { join } = require('node:path');

const RAIZ = join(__dirname, '..');
const leer = (ruta) => readFileSync(join(RAIZ, ruta), 'utf8');

const SQL_P0 = 'supabase/sql/i116_gadu_p0_cupo_y_ownership.sql';

function cuerpoDeFuncion(sql, firma) {
  const inicio = sql.indexOf(firma);
  assert.notEqual(inicio, -1, `no se encontró ${firma}`);
  const fin = sql.indexOf('end $$;', inicio);
  assert.notEqual(fin, -1, `no se encontró el cierre de ${firma}`);
  return sql.slice(inicio, fin);
}

test('i116 existe y no es más vieja que la última migración', () => {
  const archivos = readdirSync(join(RAIZ, 'supabase', 'sql'));
  const versiones = archivos
    .map((nombre) => Number((nombre.match(/^i(\d+)_/) || [])[1]))
    .filter((numero) => Number.isFinite(numero));

  assert.ok(versiones.includes(116), 'falta supabase/sql/i116_*.sql');
  assert.ok(Math.max(...versiones) >= 116, 'i116 quedó por delante de la última migración');
});

test('H1 · el cupo usa plan efectivo y gadu_es_pro (Pro de Control)', () => {
  const sql = leer(SQL_P0);
  const cuerpo = cuerpoDeFuncion(
    sql,
    'create or replace function public.validar_plan_miembro()',
  );

  assert.match(cuerpo, /_saas_plan_efectivo\(new\.salon_id\)/);
  assert.match(cuerpo, /public\.gadu_es_pro\(new\.salon_id\)/);
  assert.match(cuerpo, /from public\.planes p\s+where p\.id = 'pro'/);
  assert.match(cuerpo, /limite_plan:%/);

  // Ya no se limita por el plan_id crudo.
  assert.doesNotMatch(cuerpo, /select s\.plan_id into v_plan/);
});

test('H1 · se conservan las protecciones de seguridad del trigger', () => {
  const cuerpo = cuerpoDeFuncion(
    leer(SQL_P0),
    'create or replace function public.validar_plan_miembro()',
  );

  for (const regla of [
    'owner_requerido',
    'owner_unico',
    'solo_owner',
    'miembro_inmutable',
    'es_super_admin',
    'limite_plan:%',
  ]) {
    assert.ok(cuerpo.includes(regla), `el trigger perdió la regla ${regla}`);
  }

  // El atajo "fila ya activa no revalida cupo" sigue presente.
  assert.match(cuerpo, /if old\.activo is true then\s+return new;/);
});

test('H2 · la ficha y el turno no se atribuyen al aprobador', () => {
  const cuerpo = cuerpoDeFuncion(
    leer(SQL_P0),
    'create or replace function public.solicitud_aprobar(p_id bigint)',
  );

  // Se declara y se usa la cuenta de la clienta.
  assert.match(cuerpo, /v_cliente_user\s+uuid/);
  assert.match(cuerpo, /select c\.id, c\.user_id\s+into v_cliente, v_cliente_user/);

  // Ficha nueva: sin cuenta (la clienta la vincula después por teléfono).
  assert.match(cuerpo, /values \(s\.salon_id, null, s\.cliente_nombre, s\.cliente_telefono, v_staff\)/);

  // Turno: a nombre de la clienta (o NULL), nunca del aprobador.
  assert.match(cuerpo, /\(s\.salon_id, v_cliente_user, v_cliente, s\.servicio_id/);
  assert.doesNotMatch(cuerpo, /values \(s\.salon_id, auth\.uid\(\), s\.cliente_nombre/);
  assert.doesNotMatch(cuerpo, /\(s\.salon_id, auth\.uid\(\), v_cliente/);
});

test('H2 · la aprobación conserva locks, revalidación y seña', () => {
  const cuerpo = cuerpoDeFuncion(
    leer(SQL_P0),
    'create or replace function public.solicitud_aprobar(p_id bigint)',
  );

  for (const pieza of [
    'pg_advisory_xact_lock',
    'solicitud_no_pendiente',
    'horario_ocupado',
    'sena_pendiente',
    'profesional_no_disponible',
    'plan_no_permite_profesional',
    'for update',
  ]) {
    assert.ok(cuerpo.includes(pieza), `la aprobación perdió ${pieza}`);
  }
});

test('H2 · las columnas quedan nullable y documentadas', () => {
  const sql = leer(SQL_P0);
  assert.match(sql, /alter table public\.clientes alter column user_id drop not null;/);
  assert.match(sql, /alter table public\.turnos\s+alter column user_id drop not null;/);
  assert.match(sql, /comment on column public\.clientes\.user_id/);
  assert.match(sql, /comment on column public\.turnos\.user_id/);
});

test('el script es transaccional e idempotente', () => {
  const sql = leer(SQL_P0);
  assert.match(sql, /^begin;/m);
  assert.match(sql, /^commit;/m);
  assert.match(sql, /notify pgrst, 'reload schema';/);

  // Sin operaciones destructivas (se ignoran los comentarios, que las nombran).
  const codigo = sql
    .split('\n')
    .filter((linea) => !linea.trim().startsWith('--'))
    .join('\n');
  assert.doesNotMatch(codigo, /\b(drop table|delete from|truncate)\b/i);
});

test('la UI usa el plan efectivo y un mensaje de cupo claro', () => {
  const html = leer('index.html');

  // Pre-chequeo de cupo con Pro de Control (I116).
  assert.match(html, /controlProVigente\(\) && !contexto\.esFundador/);
  assert.match(html, /const planLocal = planVigente\.plan \|\| contexto\.planId \|\| 'gratis';/);

  // Mensaje del error del servidor con el cupo real.
  assert.match(html, /limite_plan:/);
  assert.match(html, /limiteServidor/);
  assert.match(html, /incluida la dueña/);
});

test('package.json corre la suite de tests', () => {
  const pkg = JSON.parse(leer('package.json'));
  assert.match(pkg.scripts.test, /node --test/);
});
