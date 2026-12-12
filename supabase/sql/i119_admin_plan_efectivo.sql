-- ============================================================================
-- GADU TURNOS · I119 · Plan efectivo por salón para el panel SuperAdmin
--
-- Problema: `admin.html` mostraba `salones.plan_id` crudo. Un salón con Pro
-- vigente SOLO por GADU Control aparecía como "Gratis" (y contaba como gratis
-- en los KPIs), porque la caché del entitlement vive en `entitlement_control`
-- y no cambia `salones.plan_id`.
--
-- Esta RPC es de SOLO LECTURA y devuelve, por salón:
--   · plan local (`salones.plan_id`) y `es_fundador`;
--   · el entitlement vigente (`entitlement_control`) normalizado a
--     `plan_efectivo` (founder | pro | freemium), `source`
--     (founder | paid | control | freemium) y `pro` booleano.
--
-- NO escribe nada: no toca `salones.plan_id`, `suscripciones` ni `gadu_es_pro`.
-- Solo responde a superadmin (`es_super_admin()`); al resto le devuelve conjunto
-- vacío, así el panel de cada salón no puede leer datos de otros.
--
-- Idempotente: `create or replace`, sin DROP/DELETE/TRUNCATE.
-- Ejecutar a mano en el SQL Editor después de i118.
-- ============================================================================

begin;

create or replace function public.admin_salones_plan_efectivo()
returns table (
    salon_id uuid,
    plan_local text,
    es_fundador boolean,
    entitlement_plan text,
    entitlement_pro boolean,
    entitlement_valid_until timestamptz,
    entitlement_consultado_en timestamptz,
    source text,
    plan_efectivo text,
    pro boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
    if not public.es_super_admin() then
        return;
    end if;

    return query
    select s.id,
           s.plan_id,
           coalesce(s.es_fundador, false),
           e.plan,
           case
               when coalesce(e.pro, false)
                    and (e.valid_until is null or e.valid_until > now())
               then true else false
           end,
           e.valid_until,
           e.consultado_en,
           case
               when coalesce(s.es_fundador, false) then 'founder'
               when s.plan_id in ('pro', 'premium') then 'paid'
               when coalesce(e.pro, false)
                    and (e.valid_until is null or e.valid_until > now()) then 'control'
               else 'freemium'
           end,
           case
               when coalesce(s.es_fundador, false) then 'founder'
               when s.plan_id in ('pro', 'premium') then 'pro'
               when coalesce(e.pro, false)
                    and (e.valid_until is null or e.valid_until > now()) then 'pro'
               else 'freemium'
           end,
           case
               when coalesce(s.es_fundador, false) then true
               when s.plan_id in ('pro', 'premium') then true
               when coalesce(e.pro, false)
                    and (e.valid_until is null or e.valid_until > now()) then true
               else false
           end
      from public.salones s
      left join public.entitlement_control e on e.salon_id = s.id
     order by s.creado_en, s.id;
end $$;

comment on function public.admin_salones_plan_efectivo() is
    'GADU Turnos I119: plan efectivo por salón (local + Pro de Control) para el panel SuperAdmin. Solo lectura.';

revoke all on function public.admin_salones_plan_efectivo() from public, anon;
grant execute on function public.admin_salones_plan_efectivo() to authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura, después del commit)
-- ============================================================================
-- 1) La función existe y es de solo lectura:
-- select p.proname, p.prosecdef, p.provolatile,
--        position('insert' in lower(p.prosrc)) as tiene_insert,
--        position('update' in lower(p.prosrc)) as tiene_update,
--        position('delete' in lower(p.prosrc)) as tiene_delete
--   from pg_proc p
--  where p.pronamespace = 'public'::regnamespace
--    and p.proname = 'admin_salones_plan_efectivo';
-- esperado: security_definer = true, volatile = 's', sin insert/update/delete.
--
-- 2) Grants:
-- select coalesce(array_to_string(p.proacl, ' | '), '(default)')
--   from pg_proc p
--  where p.pronamespace = 'public'::regnamespace
--    and p.proname = 'admin_salones_plan_efectivo';
-- esperado: authenticated=... (sin anon).
--
-- 3) Como superadmin:
-- select * from public.admin_salones_plan_efectivo() limit 5;
-- esperado: `plan_local` (gratis/pro), `plan_efectivo` y `source`
-- ('control' cuando el Pro viene de GADU Control y el plan local es gratis).
--
-- 4) Como cuenta sin rol superadmin: la función devuelve 0 filas.
-- ============================================================================
