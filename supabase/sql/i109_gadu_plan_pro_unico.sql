-- ============================================================================
-- GADU TURNOS · I109 · Plan Pro único
--
-- Objetivo:
--   · Dejar activos únicamente los planes Gratis y Pro.
--   · Desactivar Premium sin borrar la fila.
--   · Migrar salones y suscripciones Premium a Pro.
--   · Mantener es_fundador como Pro sin vencimiento.
--
-- No destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · No se toca descuento_puntos, turnos_liberados ni historial.
--   · Reversible reactivando Premium si hiciera falta.
--
-- Ejecutar después de i103, i106 e i107.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Premium queda inactivo, pero conserva la fila y sus datos.
-- ----------------------------------------------------------------------------
update public.planes
set activo = false
where id = 'premium';

-- ----------------------------------------------------------------------------
-- 2 · Los salones Premium pasan a Pro.
--
-- No se modifica es_fundador ni estado_suscripcion: un Fundador sigue siendo
-- Pro sin vencimiento.
-- ----------------------------------------------------------------------------
update public.salones
set plan_id = 'pro'
where plan_id = 'premium';

-- ----------------------------------------------------------------------------
-- 3 · La suscripción también pasa a Pro para que _saas_plan_efectivo()
--     no siga priorizando un plan Premium viejo.
-- ----------------------------------------------------------------------------
update public.suscripciones
set plan = 'pro'
where plan = 'premium';

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura)
-- ============================================================================
-- 1) Planes activos: solo gratis y pro.
-- select id, nombre, precio, limite_empleadas, activo
--   from public.planes
--  order by precio;
--
-- 2) No deben quedar salones Premium.
-- select count(*) as salones_premium
--   from public.salones
--  where plan_id = 'premium';
--
-- 3) No deben quedar suscripciones Premium.
-- select count(*) as suscripciones_premium
--   from public.suscripciones
--  where plan = 'premium';
--
-- 4) Un Fundador debe seguir en Pro y con es_fundador = true.
-- select id, nombre, plan_id, estado_suscripcion, es_fundador
--   from public.salones
--  where es_fundador is true;
-- ============================================================================
