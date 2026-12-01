-- ============================================================================
-- ELIMA HUB · I104 · FIX DE SUSCRIPCIONES (Fundador + admin_set_suscripcion)
--
-- PROBLEMA QUE RESUELVE
--   Al otorgar/revocar Pro Fundador, la RPC admin_set_fundador falla con:
--       column "actualizado_en" of relation "suscripciones" does not exist
--
--   Causa: i48_god_mode.sql declara suscripciones CON actualizado_en, pero usa
--   "create table if not exists". En producción la tabla ya existía con otra
--   forma (id, salon_id, plan, estado, vence_en, creado_en), así que el create
--   fue un no-op y la columna nunca se agregó. No existía ninguna migración
--   que la agregara.
--
--   Además faltaba la RPC admin_set_suscripcion (usada por "Registrar pago" en
--   admin.html), así que ese flujo también fallaba con 404.
--
-- NO reescribe i48 ni i103: solo corrige el esquema real y crea lo faltante.
-- IDEMPOTENTE: se puede correr varias veces sin efectos secundarios.
--
-- REQUISITOS: i48 (tabla suscripciones), i103 (admin_set_fundador),
--             i55 (interpreta suscripciones.estado = 'activa').
-- ============================================================================

begin;


-- ============================================================================
-- 1 · PRE-CHECK: duplicados en salon_id
-- ============================================================================
-- ON CONFLICT (salon_id) necesita un índice único. Si hubiera más de una fila
-- por salón, el índice no se puede crear y seguiríamos con el bug.
-- En ese caso se aborta TODO (atómico) con un mensaje accionable, en vez de
-- dejar el esquema a medio aplicar.

do $$
declare
    v_dups integer;
begin
    select count(*) into v_dups
      from (
            select salon_id
              from public.suscripciones
             group by salon_id
            having count(*) > 1
           ) d;

    if v_dups > 0 then
        raise exception
            'I104 ABORTADO: hay % salon_id duplicados en public.suscripciones y no se puede crear el índice único.', v_dups
            using hint = 'Revisá con: select salon_id, count(*) from public.suscripciones group by 1 having count(*) > 1; '
                         'Dejá una sola fila por salón (la más reciente por creado_en) y volvé a correr este script.';
    end if;
end $$;


-- ============================================================================
-- 2 · COLUMNAS FALTANTES
-- ============================================================================
-- actualizado_en: la escriben _fundador_aplicar() (i103) y admin_set_suscripcion.
-- creado_en: en la tabla real existe; se deja por idempotencia.

alter table public.suscripciones
    add column if not exists actualizado_en timestamptz not null default now();

alter table public.suscripciones
    add column if not exists creado_en timestamptz not null default now();

comment on column public.suscripciones.actualizado_en is
    'I104: última vez que se escribió la fila (la usan las RPCs de Fundador y de pago).';


-- ============================================================================
-- 3 · ÍNDICE ÚNICO EN salon_id (requisito de ON CONFLICT)
-- ============================================================================
-- Se crea solo si no existe ya un único índice/PK de una sola columna sobre
-- salon_id. Si existe, no hace nada.

do $$
begin
    if not exists (
        select 1
          from pg_index i
          join pg_class t      on t.oid = i.indrelid
          join pg_namespace n  on n.oid = t.relnamespace
         where n.nspname = 'public'
           and t.relname = 'suscripciones'
           and i.indisunique
           and i.indnatts = 1
           and (
                select a.attname
                  from pg_attribute a
                 where a.attrelid = t.oid
                   and a.attnum = i.indkey[0]
               ) = 'salon_id'
    ) then
        create unique index suscripciones_salon_id_uniq
            on public.suscripciones (salon_id);
    end if;
end $$;


-- ============================================================================
-- 4 · RPC admin_set_suscripcion
-- ============================================================================
-- Firma alineada con admin.html:6633, que envía
--   { p_salon, p_plan, p_estado, p_vence }
--
-- p_vence_en existe como ALIAS opcional (default null) para quien llame con el
-- nombre "largo". Se usa coalesce(p_vence, p_vence_en).
--
-- NORMALIZACIÓN DE ESTADO (importante):
--   i55_saas.sql:140 considera habilitada la suscripción SOLO si
--   suscripciones.estado = 'activa'. admin.html manda 'active' (inglés), así
--   que si se guardara literal, registrar un pago DEGRADARÍA el salón
--   (v_su_anulada = true -> plan efectivo gratis). Por eso 'active' -> 'activa'.

create or replace function public.admin_set_suscripcion(
    p_salon    uuid,
    p_plan     text,
    p_estado   text,
    p_vence    date default null,
    p_vence_en date default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_plan   text;
    v_estado text;
    v_vence  date;
begin
    if not public.es_super_admin() then
        raise exception 'sin_permisos';
    end if;

    if p_salon is null then
        raise exception 'salon_requerido';
    end if;

    v_plan := lower(btrim(coalesce(p_plan, 'gratis')));
    if v_plan not in ('gratis', 'free', 'basico', 'pro', 'premium') then
        raise exception 'plan_invalido';
    end if;

    v_estado := lower(btrim(coalesce(p_estado, 'activa')));
    if v_estado in ('active', 'activa', 'vigente', 'al_dia') then
        v_estado := 'activa';
    end if;

    v_vence := coalesce(p_vence, p_vence_en);

    insert into public.suscripciones (salon_id, plan, estado, vence_en, actualizado_en)
    values (p_salon, v_plan, v_estado, v_vence, now())
    on conflict (salon_id) do update
        set plan           = excluded.plan,
            estado         = excluded.estado,
            vence_en       = excluded.vence_en,
            actualizado_en = now();
end $$;

comment on function public.admin_set_suscripcion(uuid, text, text, date, date) is
    'I104: crea/actualiza la suscripción de un salón (SuperAdmin). Normaliza estado active->activa porque i55 solo habilita "activa".';

revoke all on function public.admin_set_suscripcion(uuid, text, text, date, date) from public, anon;
grant execute on function public.admin_set_suscripcion(uuid, text, text, date, date) to authenticated;


commit;


-- ============================================================================
-- 5 · Recargar cache de esquema de PostgREST
-- ============================================================================

notify pgrst, 'reload schema';


-- ============================================================================
-- 6 · VERIFICACIÓN (correr a mano, todo lectura salvo el bloque de ROLLBACK)
-- ============================================================================
--
-- -- 6.1 Columnas de suscripciones (debe aparecer actualizado_en):
-- select column_name, data_type, is_nullable, column_default
--   from information_schema.columns
--  where table_schema = 'public' and table_name = 'suscripciones'
--  order by ordinal_position;
--
-- -- 6.2 Índice único sobre salon_id (debe devolver 1 fila):
-- select indexname, indexdef
--   from pg_indexes
--  where schemaname = 'public' and tablename = 'suscripciones'
--    and indexdef ilike '%unique%' and indexdef ilike '%(salon_id)%';
--
-- -- 6.3 La RPC existe con la firma esperada:
-- select p.proname,
--        pg_get_function_identity_arguments(p.oid) as argumentos
--   from pg_proc p
--   join pg_namespace n on n.oid = p.pronamespace
--  where n.nspname = 'public' and p.proname = 'admin_set_suscripcion';
--
-- -- 6.4 Prueba controlada SIN dejar rastro (reemplazá el slug):
-- begin;
--   select public.admin_set_suscripcion(
--       (select id from public.salones where slug = 'eli-m-nails'),
--       'pro', 'active', current_date + 30
--   );
--   select salon_id, plan, estado, vence_en, actualizado_en
--     from public.suscripciones
--    where salon_id = (select id from public.salones where slug = 'eli-m-nails');
-- rollback;
--
-- -- 6.5 Fundador de punta a punta (reemplazá el id; también con rollback):
-- begin;
--   select * from public.admin_set_fundador(
--       (select id from public.salones where slug = 'eli-m-nails'),
--       true, 'prueba I104', 'gratis'
--   );
-- rollback;
-- ============================================================================
