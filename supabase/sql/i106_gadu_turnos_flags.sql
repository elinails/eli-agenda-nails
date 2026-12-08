-- ============================================================================
-- GADU TURNOS · I106 · Apagado controlado de Puntos y Marketplace
--
-- Objetivo:
--   · Marketplace y Sistema de Puntos retirados de la UI.
--   · La base conserva TODAS las tablas, columnas y datos históricos.
--   · Los triggers existentes se mantienen.
--   · Los puntos nuevos dejan de acreditarse mientras puntos_habilitado=false.
--   · El reverso de puntos y la devolución al cancelar siguen funcionando.
--   · Un salón ya publicado puede editar nombre/logo mientras el Marketplace
--     está apagado, sin que lo frene perfil_incompleto.
--
-- NO destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · No se desactivan triggers con ALTER TABLE ... DISABLE TRIGGER.
--   · Reversible: alcanza con volver los flags a true y, si se desea,
--     re-ejecutar las definiciones originales de i66/i99.
--
-- Ejecutar completo en Supabase SQL Editor.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Tabla de flags (idempotente; ya existe en el esquema real)
-- ----------------------------------------------------------------------------
create table if not exists public.configuracion_global (
    clave         text primary key,
    valor_boolean boolean not null default true,
    descripcion   text
);

alter table public.configuracion_global enable row level security;

-- La función de validación de perfil es SECURITY INVOKER y necesita leer el
-- flag. El policy config_lectura ya permite SELECT a authenticated; esto
-- refuerza el grant por si el esquema real no lo tenía.
grant select on public.configuracion_global to authenticated;

-- ----------------------------------------------------------------------------
-- 2 · Flags de apagado
--    puntos_habilitado=false       → no se acreditan puntos nuevos
--    marketplace_habilitado=false  → no se valida perfil público
-- ----------------------------------------------------------------------------
insert into public.configuracion_global (clave, valor_boolean, descripcion)
values
    ('puntos_habilitado', false,
     'GADU Turnos: Sistema de Puntos retirado de la experiencia. false = no acreditar puntos nuevos.'),
    ('marketplace_habilitado', false,
     'GADU Turnos: Marketplace retirado de la experiencia. false = no validar perfil público al editar el salón.')
on conflict (clave) do update
set valor_boolean = excluded.valor_boolean,
    descripcion   = excluded.descripcion;

-- ----------------------------------------------------------------------------
-- 3 · Acreditación de puntos
--
-- Se reemplaza SOLO la función del trigger. El trigger trg_puntos_turno
-- (creado en i66) sigue existiendo y sigue apuntando a esta función.
--
-- Importante:
--   · La rama de ACREDITACIÓN (pendiente/confirmado → realizado) se saltea
--     cuando puntos_habilitado=false.
--   · La rama de REVERSO (realizado → otro estado) se mantiene activa para
--     no romper la consistencia de turnos históricos.
--   · trg_devolver_puntos_turno NO se toca: sigue devolviendo puntos y
--     restaurando el precio al cancelar un turno con canje histórico.
-- ----------------------------------------------------------------------------
create or replace function public.trg_puntos_turno()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
    c_tipos_realizado constant text[] := array['completed', 'realizado'];
    v_antes  boolean;
    v_ahora  boolean;
    v_puntos_on boolean;
begin
    v_antes := lower(coalesce(old.status, '')) = any (c_tipos_realizado);
    v_ahora := lower(coalesce(new.status, '')) = any (c_tipos_realizado);

    if v_ahora and not v_antes then
        -- Acreditación nueva: solo si el sistema está habilitado.
        select coalesce(c.valor_boolean, true)
          into v_puntos_on
          from public.configuracion_global c
         where c.clave = 'puntos_habilitado';

        if coalesce(v_puntos_on, true) then
            -- errores de puntos NUNCA bloquean el cambio de estado del turno
            begin
                perform public.procesar_puntos_turno(new.id);
            exception when others then
                raise warning 'GADU · no se pudieron otorgar puntos al turno %: %', new.id, sqlerrm;
            end;
        end if;

    elsif v_antes and not v_ahora then
        -- Reverso: se mantiene aunque el sistema esté apagado, para no dejar
        -- movimientos huérfanos de turnos que ya habían sido realizados.
        begin
            perform public.revertir_puntos_turno(new.id);
        exception when others then
            raise warning 'GADU · no se pudieron revertir puntos del turno %: %', new.id, sqlerrm;
        end;
    end if;

    return null;
end $$;

comment on function public.trg_puntos_turno() is
    'GADU Turnos I106: acredita puntos solo si puntos_habilitado=true; '
    'el reverso de puntos históricos sigue activo.';

-- ----------------------------------------------------------------------------
-- 4 · Validación de perfil público
--
-- Se reemplaza SOLO la función. El trigger trg_salones_perfil_publicado
-- (creado en i99) sigue existiendo.
--
-- Mientras marketplace_habilitado=false, la validación no bloquea:
-- así un salón publicado puede cambiar nombre o logo_url sin perfil_incompleto.
-- Al volver el flag a true, la validación original se reanuda sin tocar datos.
-- ----------------------------------------------------------------------------
create or replace function public.salones_validar_perfil_publicado()
returns trigger
language plpgsql
set search_path = public
as $$
declare
    v_faltantes text[] := '{}';
    v_revisar   boolean := false;
    v_marketplace_on boolean;
begin
    select coalesce(c.valor_boolean, true)
      into v_marketplace_on
      from public.configuracion_global c
     where c.clave = 'marketplace_habilitado';

    if coalesce(v_marketplace_on, true) is not true then
        return new;
    end if;

    -- Borrador: nunca se frena.
    if coalesce(new.publicado, false) is not true then
        return new;
    end if;

    if tg_op = 'INSERT' then
        v_revisar := true;
    else
        -- Se está publicando ahora.
        if coalesce(old.publicado, false) is not true then
            v_revisar := true;
        -- O se está editando el perfil de un salón que ya estaba publicado.
        -- I99: foto_portada_url sale de esta lista: cambiarla (o no tenerla)
        -- ya no dispara una revalidación del resto del perfil.
        elsif new.nombre    is distinct from old.nombre
           or new.rubro     is distinct from old.rubro
           or new.bio       is distinct from old.bio
           or new.slug      is distinct from old.slug
           or new.direccion is distinct from old.direccion
           or new.logo_url  is distinct from old.logo_url then
            v_revisar := true;
        end if;
    end if;

    -- Cambios que no tocan el perfil (plan, activo, portada, etc.): pasan.
    if not v_revisar then
        return new;
    end if;

    if nullif(btrim(coalesce(new.nombre, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'nombre');
    end if;
    if nullif(btrim(coalesce(new.rubro, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'rubro');
    end if;
    if nullif(btrim(coalesce(new.bio, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'bio');
    end if;
    if nullif(btrim(coalesce(new.slug, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'slug');
    end if;
    if nullif(btrim(coalesce(new.direccion, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'direccion');
    end if;
    -- I99: la foto de portada ya NO se valida.
    if nullif(btrim(coalesce(new.logo_url, '')), '') is null then
        v_faltantes := array_append(v_faltantes, 'logo_url');
    end if;

    if array_length(v_faltantes, 1) is not null then
        raise exception 'perfil_incompleto: Faltan datos obligatorios para publicar'
            using errcode = 'check_violation',
                  detail  = 'Salón ' ||
                            coalesce(
                                nullif(btrim(coalesce(new.nombre, '')), ''),
                                nullif(btrim(coalesce(new.slug, '')), ''),
                                new.id::text
                            ) ||
                            ' — campos faltantes: ' || array_to_string(v_faltantes, ', '),
                  hint    = 'Completá todos los datos en Ajustes → Mi Salón antes de publicar.';
    end if;

    return new;
end $$;

comment on function public.salones_validar_perfil_publicado() is
    'GADU Turnos I106: valida perfil solo si marketplace_habilitado=true. '
    'Con Marketplace apagado no bloquea la edición de nombre/logo.';

-- ----------------------------------------------------------------------------
-- 5 · Refrescar el esquema en PostgREST
-- ----------------------------------------------------------------------------
notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura, ejecutar después del commit)
-- ============================================================================
-- 1) Flags:
-- select clave, valor_boolean, descripcion
--   from public.configuracion_global
--  where clave in ('puntos_habilitado','marketplace_habilitado');
--
-- 2) Triggers activos:
-- select tgname, pg_get_triggerdef(oid)
--   from pg_trigger
--  where tgrelid in ('public.turnos'::regclass, 'public.salones'::regclass)
--    and not tgisinternal
--  order by tgname;
--
-- 3) Funciones reemplazadas:
-- select proname, prosrc
--   from pg_proc
--  where proname in ('trg_puntos_turno','salones_validar_perfil_publicado');
--
-- 4) Prueba de acreditación apagada (en QA, dentro de una transacción):
-- begin;
--   -- reemplazar <turno_id> por un turno QA pendiente con clienta y salón Pro
--   update public.turnos set status = 'completed' where id = <turno_id>;
--   select * from public.movimientos_puntos where turno_id = <turno_id>;
--   -- Esperado: sin movimiento nuevo 'ganado' (o solo el que ya existía).
-- rollback;
--
-- 5) Reversible:
-- update public.configuracion_global set valor_boolean = true
--  where clave in ('puntos_habilitado','marketplace_habilitado');
-- ============================================================================
