'use strict';

/**
 * Contratos del rediseño de reserva (auditoría del video):
 *   · tornero: disponibilidad real por profesional (i117);
 *   · reserva rápida en pasos con chips y auto-selección;
 *   · textos residuales y formato local;
 *   · bump del Service Worker.
 *
 * Se ejecutan con `node --test "tests/*.test.js"`. No tocan red ni base.
 */

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync, readdirSync } = require('node:fs');
const { join } = require('node:path');

const RAIZ = join(__dirname, '..');
const leer = (ruta) => readFileSync(join(RAIZ, ruta), 'utf8');

test('i117 existe y no es más vieja que la última migración', () => {
  const archivos = readdirSync(join(RAIZ, 'supabase', 'sql'));
  const versiones = archivos
    .map((nombre) => Number((nombre.match(/^i(\d+)_/) || [])[1]))
    .filter((numero) => Number.isFinite(numero));
  assert.ok(versiones.includes(117), 'falta supabase/sql/i117_*.sql');
  assert.ok(Math.max(...versiones) >= 117);
});

test('i117 sólo cae al 09–20 si el profesional nunca cargó horarios', () => {
  const sql = leer('supabase/sql/i117_gadu_tornero_disponibilidad_real.sql');

  // El fallback queda condicionado a que no exista ninguna fila del miembro.
  assert.match(sql, /select p\.miembro_id, time '09:00', time '20:00'[\s\S]*?where not exists/);
  assert.match(sql, /from public\.profesional_horarios h2[\s\S]*?and h2\.salon_id = p_salon_id/);

  // Devuelve las claves nuevas y mantiene la firma/grants.
  assert.match(sql, /'configurado', v_configurado/);
  assert.match(sql, /'cerrado', v_cerrado/);
  assert.match(
    sql,
    /grant execute on function public\.gadu_reserva_disponibilidad\(uuid, uuid, bigint, date\) to anon, authenticated;/,
  );
  assert.match(sql, /create or replace function public\.gadu_reserva_disponibilidad\(/);
});

test('reservar.html: flujo en pasos con chips y auto-selección', () => {
  const html = leer('reservar.html');

  // Pasos 1..5 visibles.
  for (const paso of ['paso-servicio', 'paso-profesional', 'paso-dia', 'paso-hora', 'paso-datos']) {
    assert.ok(html.includes(`id="${paso}"`), `falta ${paso}`);
  }
  for (const cont of ['servicios', 'profesionales-chips', 'dias-chips', 'horas-chips']) {
    assert.ok(html.includes(`id="${cont}"`), `falta ${cont}`);
  }

  // Chips con selección y auto-elección del primer día con turnos.
  assert.match(html, /function elegirServicio\(/);
  assert.match(html, /function elegirProfesional\(/);
  assert.match(html, /function elegirDia\(/);
  assert.match(html, /function elegirHora\(/);
  assert.match(html, /async function pintarDias\(/);
  assert.match(html, /if \(libres && !elegida\) elegida = \{ fecha: fecha, chip: chip \};/);

  // Mensajes que distinguen "sin configurar" de "cerrado" y "sin turnos".
  assert.match(html, /todavía no cargó la disponibilidad/);
  assert.match(html, /no atiende\. Elegí otro día/);
  assert.match(html, /No quedan horarios libres/);

  // Ya no se dibujan las filas viejas de servicio.
  assert.doesNotMatch(html, /fila\.className = 'servicio'/);
});

test('reservar.html: teléfono local y bio residual', () => {
  const html = leer('reservar.html');
  assert.ok(html.includes('placeholder="+54 9 3547 123456"'), 'falta el placeholder de Córdoba');
  assert.doesNotMatch(html, /\+54 9 11 \.\.\./);

  // La bio "Gracias" no se muestra.
  assert.match(html, /gracias/);
  assert.match(html, /var bio = String\(datos\.bio \|\| ''\)\.trim\(\);/);
});

test('index.html: tornero con presets y textos claros', () => {
  const html = leer('index.html');
  assert.match(html, /Tornero · disponibilidad semanal/);
  assert.match(html, /data-preset="semana"/);
  assert.match(html, /data-preset="todo"/);
  assert.match(html, /data-preset="limpiar"/);
  assert.match(html, /function aplicarPresetHorarios\(/);
  assert.match(html, /#profesional-modal \[data-preset\]/);
  assert.match(html, /placeholder="\+54 9 3547 \.\.\."/);
});

test('sw.js sube la versión de caché', () => {
  const sw = leer('sw.js');
  assert.match(sw, /const CACHE = 'gadu-turnos-v25';/);
  assert.match(sw, /gadu-turnos-v25/);
});
