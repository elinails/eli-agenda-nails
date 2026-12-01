-- ============================================================================
-- ELIMA HUB · I103 · PLAN PRO "FUNDADOR"
-- (sin vencimiento, revocable y auditable desde el panel SuperAdmin)
-- ----------------------------------------------------------------------------
-- MODELO
--   Fundador = salones.es_fundador = true
--              + salones.plan_id = 'pro'
--              + salones.estado_suscripcion = 'active'
--              + suscripciones(plan = 'pro', estado = 'activa', vence_en = NULL)
--
--   Con vence_en = NULL, _saas_plan_efectivo() devuelve:
--       plan_efectivo = 'pro' · estado = 'active' · dias_restantes = NULL
--   Es decir: Pro permanente, sin vencimiento por fecha.
--
-- DECISIONES APLICADAS
--   1) Revocar → 'gratis' por defecto (o 'premium' si se pide explícitamente).
--   2) Masivo → solo salones con activo = true (el individual acepta cualquiera).
--   3) El fundador conserva las reglas del plan Pro (límite de personas).
--   4) Sin vencimiento automático: solo se revoca a mano.
--   5) Auditoría: fila semántica 'fundador_*' + la genérica del trigger.
--      Los fundadores NO cuentan como MRR (eso se resuelve en admin.html).
--
-- SEGURIDAD
--   · Todas las RPC validan es_super_admin().
--   · _fundador_aplicar() es interna: sin EXECUTE para nadie.
--   · proteger_salones() bloquea que un dueño toque el flag ('solo_admin').
--   · SECURITY DEFINER: necesario porque suscripciones no tiene policies.
--
-- IDEMPOTENTE. No borra datos. No cambia políticas de lectura.
-- REQUISITOS: i48 (suscripciones/auditoría), i50 (proteger_salones), i55 (saas).
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 0 · PRE-CHECK
-- ----------------------------------------------------------------------------
do $i103_pre$
begin
    if to_regclass('public.salones') is null
       or to_regclass('public.suscripciones') is null
       or to_regclass('public.auditoria_admin') is null then
        raise exception 'I103: faltan salones / suscripciones / auditoria_admin (aplicar i48 e i55)';
    end if;
    if to_regprocedure('public.saas_normalizar_plan(text)') is null then
        raise exception 'I103: falta saas_normalizar_plan (aplicar i55_saas.sql)';
    end if;
    if to_regprocedure('public.es_super_admin()') is null then
        raise exception 'I103: falta es_super_admin (aplicar i48_god_mode.sql)';
    end if;
end
$i103_pre$;


-- ----------------------------------------------------------------------------
-- 1 · COLUMNAS
-- ----------------------------------------------------------------------------
alter table public.salones
    add column if not exists es_fundador    boolean not null default false,
    add column if not exists fundador_desde timestamptz,
    add column if not exists fundador_nota  text;

alter table public.salones drop constraint if exists salones_fundador_nota_check;
alter table public.salones add constraint salones_fundador_nota_check
    check (fundador_nota is null or char_length(btrim(fundador_nota)) <= 200);

create index if not exists salones_fundador_idx
    on public.salones (es_fundador)
    where es_fundador;

comment on column public.salones.es_fundador is
    'I103: plan Pro sin vencimiento otorgado por SuperAdmin (Fundador).';
comment on column public.salones.fundador_desde is
    'I103: cuándo se otorgó la condición de Fundador.';
comment on column public.salones.fundador_nota is
    'I103: motivo/nota del otorgamiento (máx. 200 caracteres).';


-- ----------------------------------------------------------------------------
-- 2 · PROTECCIÓN: solo SuperAdmin toca plan/estado/activo/fundador
--     (reemplaza la versión de i50 agregando los 3 campos nuevos)
-- ----------------------------------------------------------------------------
create or replace function public.proteger_salones()
returns trigger
language plpgsql
security definer
set search_path = public
as $i103_proteger$
begin
    if auth.uid() is null or public.es_super_admin() then
        return new;
    end if;

    if new.plan_id is distinct from old.plan_id
       or new.estado_suscripcion is distinct from old.estado_suscripcion
       or new.trial_hasta is distinct from old.trial_hasta
       or new.suscripcion_desde is distinct from old.suscripcion_desde
       or new.activo is distinct from old.activo
       or new.dueno_user_id is distinct from old.dueno_user_id
       -- I103
       or new.es_fundador is distinct from old.es_fundador
       or new.fundador_desde is distinct from old.fundador_desde
       or new.fundador_nota is distinct from old.fundador_nota then
        raise exception 'solo_admin';
    end if;

    return new;
end
$i103_proteger$;

comment on function public.proteger_salones() is
    'I50 + I103: nadie salvo SuperAdmin cambia plan, estado, activo, dueño ni Fundador.';


-- ----------------------------------------------------------------------------
-- 3 · NÚCLEO INTERNO (no expuesto a nadie)
--     Escribe SIEMPRE las dos tablas para que el plan sea coherente:
--     _saas_plan_efectivo() prioriza suscripciones.plan sobre salones.plan_id.
-- ----------------------------------------------------------------------------
create or replace function public._fundador_aplicar(
    p_salon        uuid,
    p_activo       boolean,
    p_nota         text,
    p_plan_revocar text
)
returns void
language plpgsql
security definer
set search_path = public
as $i103_aplicar$
declare
    v_plan_ant     text;
    v_estado_ant   text;
    v_plan_nuevo   text;
    v_estado_nuevo text;
    v_nota         text := nullif(btrim(coalesce(p_nota, '')), '');
begin
    select s.plan_id, s.estado_suscripcion
      into v_plan_ant, v_estado_ant
      from public.salones s
     where s.id = p_salon
       for update;

    if not found then
        raise exception 'salon_no_existe';
    end if;

    if p_activo then
        v_plan_nuevo   := 'pro';
        v_estado_nuevo := 'active';

        update public.salones s
           set plan_id            = 'pro',
               estado_suscripcion = 'active',
               suscripcion_desde  = coalesce(s.suscripcion_desde, now()),
               es_fundador        = true,
               fundador_desde     = coalesce(s.fundador_desde, now()),
               fundador_nota      = v_nota
         where s.id = p_salon;

        insert into public.suscripciones (salon_id, plan, estado, vence_en, actualizado_en)
        values (p_salon, 'pro', 'activa', null, now())
        on conflict (salon_id) do update
            set plan           = 'pro',
                estado         = 'activa',
                vence_en       = null,
                actualizado_en = now();
    else
        v_plan_nuevo   := public.saas_normalizar_plan(p_plan_revocar);
        v_estado_nuevo := 'active';

        update public.salones s
           set plan_id            = v_plan_nuevo,
               estado_suscripcion = 'active',
               suscripcion_desde  = coalesce(s.suscripcion_desde, now()),
               es_fundador        = false,
               fundador_desde     = null
         where s.id = p_salon;

        insert into public.suscripciones (salon_id, plan, estado, vence_en, actualizado_en)
        values (p_salon, v_plan_nuevo, 'activa', null, now())
        on conflict (salon_id) do update
            set plan           = excluded.plan,
                estado         = 'activa',
                vence_en       = null,
                actualizado_en = now();
    end if;

    insert into public.auditoria_admin (admin_id, salon_id, accion, detalle)
    values (
        auth.uid(),
        p_salon,
        case when p_activo then 'fundador_otorgado' else 'fundador_revocado' end,
        jsonb_build_object(
            'nota',            v_nota,
            'plan_anterior',   v_plan_ant,
            'plan_nuevo',      v_plan_nuevo,
            'estado_anterior', v_estado_ant,
            'estado_nuevo',    v_estado_nuevo
        )
    );
end
$i103_aplicar$;

revoke all on function public._fundador_aplicar(uuid, boolean, text, text)
    from public, anon, authenticated;


-- ----------------------------------------------------------------------------
-- 4 · RPC INDIVIDUAL
-- ----------------------------------------------------------------------------
create or replace function public.admin_set_fundador(
    p_salon        uuid,
    p_activo       boolean,
    p_nota         text default null,
    p_plan_revocar text default 'gratis'
)
returns table (
    salon_id           uuid,
    es_fundador        boolean,
    plan_id            text,
    estado_suscripcion text,
    vence_en           date
)
language plpgsql
security definer
set search_path = public
as $i103_uno$
declare
    v_plan text := public.saas_normalizar_plan(p_plan_revocar);
begin
    if not public.es_super_admin() then
        raise exception 'sin_permisos';
    end if;

    if p_salon is null or p_activo is null then
        raise exception 'parametro_invalido';
    end if;

    -- Revocar solo permite volver a un plan sin costo o a un pago manual (premium).
    if not p_activo and v_plan not in ('gratis', 'premium') then
        raise exception 'plan_revocar_invalido';
    end if;

    perform public._fundador_aplicar(p_salon, p_activo, p_nota, v_plan);

    return query
        select s.id, s.es_fundador, s.plan_id, s.estado_suscripcion, su.vence_en
          from public.salones s
          left join public.suscripciones su on su.salon_id = s.id
         where s.id = p_salon;
end
$i103_uno$;

revoke all on function public.admin_set_fundador(uuid, boolean, text, text) from public, anon;
grant execute on function public.admin_set_fundador(uuid, boolean, text, text) to authenticated;

comment on function public.admin_set_fundador(uuid, boolean, text, text) is
    'I103: otorga o revoca el Pro Fundador de un salón. Escribe salones + suscripciones y audita.';


-- ----------------------------------------------------------------------------
-- 5 · RPC MASIVO (solo salones activos por defecto)
-- ----------------------------------------------------------------------------
create or replace function public.admin_fundadores_masivo(
    p_activo       boolean,
    p_solo_activos boolean default true,
    p_nota         text default null
)
returns integer
language plpgsql
security definer
set search_path = public
as $i103_masivo$
declare
    v_ids   uuid[];
    v_id    uuid;
    v_total integer := 0;
begin
    if not public.es_super_admin() then
        raise exception 'sin_permisos';
    end if;

    if p_activo is null then
        raise exception 'parametro_invalido';
    end if;

    select array_agg(s.id) into v_ids
      from public.salones s
     where s.es_fundador is distinct from p_activo
       and (not coalesce(p_solo_activos, true) or s.activo = true);

    if v_ids is null then
        return 0;
    end if;

    foreach v_id in array v_ids loop
        perform public._fundador_aplicar(v_id, p_activo, p_nota, 'gratis');
        v_total := v_total + 1;
    end loop;

    return v_total;
end
$i103_masivo$;

revoke all on function public.admin_fundadores_masivo(boolean, boolean, text) from public, anon;
grant execute on function public.admin_fundadores_masivo(boolean, boolean, text) to authenticated;

comment on function public.admin_fundadores_masivo(boolean, boolean, text) is
    'I103: aplica o revoca Fundador en bloque. Devuelve cuántos salones cambió.';


-- ----------------------------------------------------------------------------
-- 6 · LECTURA PARA EL PANEL
-- ----------------------------------------------------------------------------
create or replace function public.admin_fundadores()
returns table (
    salon_id       uuid,
    nombre         text,
    dueno_email    text,
    activo         boolean,
    es_fundador    boolean,
    fundador_desde timestamptz,
    fundador_nota  text,
    plan_id        text,
    estado         text,
    vence_en       date
)
language plpgsql
security definer
set search_path = public
as $i103_lista$
begin
    if not public.es_super_admin() then
        raise exception 'sin_permisos';
    end if;

    return query
        select s.id,
               s.nombre,
               (select m.email from public.miembros_salon m
                 where m.salon_id = s.id and m.rol = 'owner' limit 1),
               s.activo,
               s.es_fundador,
               s.fundador_desde,
               s.fundador_nota,
               s.plan_id,
               s.estado_suscripcion,
               su.vence_en
          from public.salones s
          left join public.suscripciones su on su.salon_id = s.id
         order by s.es_fundador desc, s.nombre;
end
$i103_lista$;

revoke all on function public.admin_fundadores() from public, anon;
grant execute on function public.admin_fundadores() to authenticated;

notify pgrst, 'reload schema';

commit;


-- ============================================================================
-- VERIFICACIÓN · correr después del COMMIT
-- ============================================================================

-- V1 · columnas creadas (esperado: 3 filas: es_fundador, fundador_desde, fundador_nota)
select column_name, data_type, column_default, is_nullable
  from information_schema.columns
 where table_schema = 'public'
   and table_name   = 'salones'
   and column_name in ('es_fundador', 'fundador_desde', 'fundador_nota')
 order by column_name;

-- V1b · índice parcial (esperado: 1 fila)
select indexname from pg_indexes
 where schemaname = 'public' and indexname = 'salones_fundador_idx';

-- V2 · funciones creadas (esperado: 4 filas)
select proname
  from pg_proc
 where pronamespace = 'public'::regnamespace
   and proname in ('admin_set_fundador', 'admin_fundadores_masivo',
                   'admin_fundadores', '_fundador_aplicar')
 order by proname;

-- V2b · _fundador_aplicar NO debe ser ejecutable por nadie (esperado: 0 filas)
select grantee, privilege_type
  from information_schema.routine_privileges
 where routine_schema = 'public'
   and routine_name   = '_fundador_aplicar';

-- V3 · estado inicial (esperado: 0 fundadores)
select count(*) as fundadores_actuales
  from public.salones
 where es_fundador;

-- V4 · prueba individual (reemplazar el UUID por uno real)
-- select * from public.admin_set_fundador('<UUID>', true, 'Lanzamiento 2026');
-- Esperado: es_fundador = true · plan_id = pro · estado = active · vence_en = NULL
--
-- select s.nombre, s.es_fundador, s.fundador_desde, s.fundador_nota,
--        s.plan_id, s.estado_suscripcion, su.plan, su.estado, su.vence_en
--   from public.salones s
--   left join public.suscripciones su on su.salon_id = s.id
--  where s.id = '<UUID>';

-- V5 · plan efectivo (esperado: pro · active · NULL días)
-- select plan_efectivo, estado, motivo, dias_restantes, vence_en
--   from public._saas_plan_efectivo('<UUID>');

-- V6 · auditoría (esperado: una fila 'fundador_otorgado')
-- select accion, detalle, creado_en
--   from public.auditoria_admin
--  where salon_id = '<UUID>'
--  order by creado_en desc
--  limit 5;

-- V7 · revocar (esperado: es_fundador = false · plan_id = gratis · vence_en = NULL)
-- select * from public.admin_set_fundador('<UUID>', false);
--
-- y el plan efectivo vuelve a gratis:
-- select plan_efectivo, estado from public._saas_plan_efectivo('<UUID>');

-- V8 · masivo (contar antes, aplicar, contar después)
-- select count(*) from public.salones where activo and not es_fundador;
-- select public.admin_fundadores_masivo(true, true, 'Fundadores 2026');
-- select count(*) from public.salones where activo and es_fundador;

-- V9 · el flag está protegido para las dueñas (probar con una sesión NO admin):
-- update public.salones set es_fundador = true where id = '<UUID>';
-- Esperado: ERROR 'solo_admin'

-- ============================================================================
-- ROLLBACK (solo si hubiera que revertir todo)
-- ----------------------------------------------------------------------------
-- begin;
-- drop function if exists public.admin_fundadores();
-- drop function if exists public.admin_fundadores_masivo(boolean, boolean, text);
-- drop function if exists public.admin_set_fundador(uuid, boolean, text, text);
-- drop function if exists public._fundador_aplicar(uuid, boolean, text, text);
-- drop index if exists public.salones_fundador_idx;
-- alter table public.salones
--     drop constraint if exists salones_fundador_nota_check,
--     drop column if exists es_fundador,
--     drop column if exists fundador_desde,
--     drop column if exists fundador_nota;
-- -- restaurar proteger_salones() desde i50_seguridad.sql
-- commit;
-- ============================================================================
