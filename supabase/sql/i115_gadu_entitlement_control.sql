-- ============================================================================
-- GADU TURNOS · I115 · ENTITLEMENT DE GADU CONTROL (CACHÉ + FEATURE FLAG)
--
-- Objetivo (Etapa 2 del Plan Pro compartido):
--   · Guardar en Turnos el entitlement que emite GADU Control, con TTL.
--   · Que el Plan Pro de Control sume Pro en Turnos sin tocar `salones.plan_id`
--     ni `suscripciones` (así una revocación vence sola).
--   · Que todo quede detrás de `control_entitlement_habilitado = false`.
--
-- No destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · Reemplaza `gadu_es_pro()` (mismo contrato: boolean por salón).
--   · Si el flag está en false, el comportamiento es EXACTAMENTE el de hoy.
--
-- Orden:
--   1 · Tabla de caché `entitlement_control` + RLS.
--   2 · Flag `control_entitlement_habilitado` (false).
--   3 · Helpers internos (`_gadu_control_habilitado`, `_gadu_entitlement_pro`).
--   4 · `gadu_es_pro()` = Pro local OR Pro de Control vigente.
--   5 · RPC de lectura `mi_entitlement_control()`.
--
-- La escritura la hace SOLO el edge function `sync-gadu-pro` con service_role.
-- Ejecutar completo en Supabase SQL Editor. Idempotente.
--
-- PENDIENTE CONOCIDO (no se toca en esta etapa):
--   El trigger de cupo de `miembros_salon` (i50_seguridad.sql) lee
--   `salones.plan_id` crudo y `planes.limite_empleadas`. Un salón que es Pro
--   SOLO por GADU Control sigue con el tope de Gratis (1 persona) al agregar
--   staff: la UI muestra Pro pero la base responde `limite_plan:1`.
--   El ajuste propuesto (Etapa 3) es que ese trigger consulte
--   `public.gadu_es_pro(new.salon_id)` y, si es true, use el límite del plan
--   Pro. No se incluye acá para no cambiar una invariante de seguridad junto
--   con la caché.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Caché del entitlement (una fila por salón)
--
-- `pro` es lo que dijo Control; la vigencia real se evalúa con `valid_until`
-- (un Pro sin `valid_until` es Founder o pago sin fecha: se respeta).
-- ----------------------------------------------------------------------------
create table if not exists public.entitlement_control (
    salon_id       uuid primary key references public.salones(id) on delete cascade,
    version        integer not null default 1,
    plan           text,
    pro            boolean not null default false,
    trial          boolean not null default false,
    source         text,
    subject        uuid,
    valid_until    timestamptz,
    trial_hasta    timestamptz,
    vinculacion    text not null default 'ok',
    error          text,
    consultado_en  timestamptz not null default now(),
    actualizado_en timestamptz not null default now()
);

comment on table public.entitlement_control is
    'GADU Turnos I115: caché del entitlement de GADU Control (TTL 10 min). '
    'La escribe solo sync-gadu-pro con service_role. No contiene precios, '
    'cupos, CBU, pagos ni clientes.';

comment on column public.entitlement_control.vinculacion is
    'ok | sin_vinculacion | error. Sin vinculación no se habilita Pro.';
comment on column public.entitlement_control.consultado_en is
    'Momento en que Control respondió. La app considera stale a los 10 minutos.';

alter table public.entitlement_control enable row level security;

-- Lectura: solo miembros activos del salón. Escritura: nadie por RLS
-- (service_role la saltea desde el edge function).
do $pol$
begin
    if not exists (
        select 1 from pg_policies
         where schemaname = 'public'
           and tablename = 'entitlement_control'
           and policyname = 'entitlement_control_lectura'
    ) then
        create policy entitlement_control_lectura
            on public.entitlement_control
            for select
            to authenticated
            using (
                exists (
                    select 1
                      from public.miembros_salon m
                     where m.salon_id = entitlement_control.salon_id
                       and m.user_id = auth.uid()
                       and coalesce(m.activo, true)
                )
            );
    end if;
end
$pol$;

revoke all on table public.entitlement_control from anon;
grant select on table public.entitlement_control to authenticated;

-- ----------------------------------------------------------------------------
-- 2 · Feature flag (apagado por defecto)
--
-- `do nothing`: si ya existe, no se pisa el valor elegido a mano.
-- ----------------------------------------------------------------------------
insert into public.configuracion_global (clave, valor_boolean, descripcion)
values (
    'control_entitlement_habilitado',
    false,
    'GADU Turnos: acepta el Plan Pro de GADU Control (caché entitlement_control). false = comportamiento previo.'
)
on conflict (clave) do nothing;

-- ----------------------------------------------------------------------------
-- 3 · Helpers internos
-- ----------------------------------------------------------------------------
create or replace function public._gadu_control_habilitado()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
    select coalesce((
        select c.valor_boolean
          from public.configuracion_global c
         where c.clave = 'control_entitlement_habilitado'
    ), false);
$$;

comment on function public._gadu_control_habilitado() is
    'GADU Turnos I115: lee el flag control_entitlement_habilitado (false si falta).';

revoke all on function public._gadu_control_habilitado() from public, anon, authenticated;

-- ¿El salón tiene Pro vigente otorgado por Control?
-- Exige flag encendido + fila de caché + `valid_until` no vencido.
create or replace function public._gadu_entitlement_pro(p_salon uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
    select coalesce((
        select true
          from public.entitlement_control ec
         where ec.salon_id = p_salon
           and ec.pro
           and (ec.valid_until is null or ec.valid_until > now())
           and public._gadu_control_habilitado()
    ), false);
$$;

comment on function public._gadu_entitlement_pro(uuid) is
    'GADU Turnos I115: Pro vigente según la caché de Control, solo con el flag encendido.';

revoke all on function public._gadu_entitlement_pro(uuid) from public, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4 · gadu_es_pro: Pro local OR Pro de Control
--
-- Se mantiene el contrato (boolean por salón) y el "nunca degradar": si el
-- plan local ya es Pro, sigue siéndolo aunque Control diga freemium.
-- ----------------------------------------------------------------------------
create or replace function public.gadu_es_pro(p_salon uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
    v_local boolean := false;
begin
    select coalesce(e.plan_efectivo <> 'gratis', false)
      into v_local
      from public._saas_plan_efectivo(p_salon) e;

    if coalesce(v_local, false) then
        return true;
    end if;

    return public._gadu_entitlement_pro(p_salon);
end;
$$;

comment on function public.gadu_es_pro(uuid) is
    'GADU Turnos I113/I115: Pro del plan efectivo local o del entitlement vigente de GADU Control.';

revoke all on function public.gadu_es_pro(uuid) from public, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 5 · RPC de lectura para la app (una fila del salón del que llama)
--
-- Devuelve jsonb para no atarse a una forma `returns table` que después no se
-- puede ampliar sin DROP.
-- ----------------------------------------------------------------------------
create or replace function public.mi_entitlement_control()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
    v_salon      uuid;
    v_habilitado boolean;
    v_fila       public.entitlement_control%rowtype;
    v_vigente    boolean := false;
    v_dias       integer;
begin
    if auth.uid() is null then
        return jsonb_build_object('ok', false, 'motivo', 'sin_sesion');
    end if;

    -- Misma prioridad que mi_plan_efectivo(): owner activa primero.
    select m.salon_id
      into v_salon
      from public.miembros_salon m
     where m.user_id = auth.uid()
       and coalesce(m.activo, true)
     order by (m.rol = 'owner') desc, m.creado_en asc
     limit 1;

    if v_salon is null then
        return jsonb_build_object('ok', false, 'motivo', 'sin_salon');
    end if;

    v_habilitado := public._gadu_control_habilitado();

    select * into v_fila
      from public.entitlement_control ec
     where ec.salon_id = v_salon;

    if not found then
        return jsonb_build_object(
            'ok', true,
            'habilitado', v_habilitado,
            'vinculado', false,
            'pro', false,
            'pro_efectivo', false,
            'plan', null,
            'trial', false,
            'source', null,
            'valid_until', null,
            'trial_hasta', null,
            'dias_restantes', null,
            'vinculacion', 'sin_datos',
            'error', null,
            'consultado_en', null,
            'stale', true,
            'ttl_segundos', 600
        );
    end if;

    v_vigente := coalesce(v_fila.pro, false)
        and (v_fila.valid_until is null or v_fila.valid_until > now())
        and v_habilitado;

    if v_fila.valid_until is null then
        v_dias := null;
    else
        v_dias := greatest(
            0,
            ceil(extract(epoch from (v_fila.valid_until - now())) / 86400.0)::integer
        );
    end if;

    return jsonb_build_object(
        'ok', true,
        'habilitado', v_habilitado,
        'vinculado', v_fila.vinculacion = 'ok',
        'pro', coalesce(v_fila.pro, false),
        'pro_efectivo', v_vigente,
        'plan', v_fila.plan,
        'trial', (coalesce(v_fila.trial, false) and v_vigente),
        'source', v_fila.source,
        'valid_until', v_fila.valid_until,
        'trial_hasta', v_fila.trial_hasta,
        'dias_restantes', v_dias,
        'vinculacion', v_fila.vinculacion,
        'error', v_fila.error,
        'consultado_en', v_fila.consultado_en,
        'stale', v_fila.consultado_en < (now() - interval '10 minutes'),
        'ttl_segundos', 600
    );
end;
$$;

comment on function public.mi_entitlement_control() is
    'GADU Turnos I115: entitlement de Control cacheado para el salón del que llama. '
    'Read-only; no expone precios, cupos, CBU, pagos ni clientes.';

revoke all on function public.mi_entitlement_control() from public, anon;
grant execute on function public.mi_entitlement_control() to authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura, ejecutar después del commit)
-- ============================================================================
-- 1) La tabla y el flag quedaron creados:
-- select to_regclass('public.entitlement_control') as tabla,
--        (select valor_boolean from public.configuracion_global
--          where clave = 'control_entitlement_habilitado') as flag;
--    Esperado: tabla + flag = false.
--
-- 2) Con el flag apagado, el comportamiento no cambió (Pro local):
-- select public.gadu_es_pro('<salon_pro_local>');   -- true (por plan local)
-- select public.gadu_es_pro('<salon_gratis>');      -- false
--
-- 3) Con el flag apagado, la caché no cuenta:
-- select public._gadu_entitlement_pro('<salon_gratis>');   -- false
--
-- 4) Encendido de prueba (solo para un salón QA):
-- update public.configuracion_global set valor_boolean = true
--  where clave = 'control_entitlement_habilitado';
-- -- Con una fila en entitlement_control (pro=true, valid_until futuro):
-- select public._gadu_entitlement_pro('<salon_qa>');   -- true
-- -- Apagar de nuevo al terminar:
-- update public.configuracion_global set valor_boolean = false
--  where clave = 'control_entitlement_habilitado';
--
-- 5) La RPC con sesión de dueña:
-- select public.mi_entitlement_control();
--    Esperado: ok=true, habilitado=<flag>, stale=<según consultado_en>.
--
-- 6) Grants:
-- select p.proname, coalesce(array_to_string(p.proacl, ' | '), '(default)')
--   from pg_proc p
--  where p.pronamespace = 'public'::regnamespace
--    and p.proname in ('gadu_es_pro', 'mi_entitlement_control',
--                      '_gadu_control_habilitado', '_gadu_entitlement_pro');
-- ============================================================================
