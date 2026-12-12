-- ============================================================================
-- GADU TURNOS · I116 · P0 de auditoría: cupo de staff con plan efectivo (H1)
--                              + ownership de la solicitud aprobada (H2)
--
-- Contexto
--   Con el puente de GADU Control (i115) un salón puede ser Pro sin que
--   `salones.plan_id` cambie. Dos consecuencias detectadas en la auditoría:
--
--   H1 · El trigger de cupo leía `salones.plan_id` crudo, así que un Pro
--        vigente SOLO por GADU Control seguía limitado a 1 persona y el alta
--        de staff fallaba con `limite_plan:1`.
--
--   H2 · `solicitud_aprobar` guardaba `clientes.user_id` y `turnos.user_id`
--        con `auth.uid()` del APROBADOR (la dueña), no de la clienta. La ficha
--        de la clienta quedaba "propiedad" de la cuenta de la dueña y el turno
--        no aparecía en el portal de la clienta.
--
-- Cambios de esquema (los únicos, y son de relajación)
--   · `clientes.user_id` y `turnos.user_id` pasan a nullable. El DEFAULT
--     `auth.uid()` se mantiene para los inserts que no mandan el campo.
--     Motivo: una solicitud anónima no tiene cuenta de clienta; asignarle la
--     cuenta de la dueña es peor que dejarla sin cuenta (la clienta la vincula
--     después con `vincular_mi_cuenta` por teléfono).
--
-- No destructivo: no hay DROP TABLE/COLUMN, DELETE ni TRUNCATE. Solo se
-- reemplazan dos funciones y se relajan dos NOT NULL. Reversible (rollback al
-- final del archivo).
--
-- Orden: aplicar después de i115 (necesita `gadu_es_pro` con entitlement).
-- Ejecutar completo en el SQL Editor. Idempotente.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Esquema: permitir fichas/turnos sin cuenta asociada
-- ----------------------------------------------------------------------------
alter table public.clientes alter column user_id drop not null;
alter table public.turnos  alter column user_id drop not null;

comment on column public.clientes.user_id is
    'Cuenta del cliente si la tiene. NULL = ficha creada por una reserva anónima; se vincula con vincular_mi_cuenta().';
comment on column public.turnos.user_id is
    'Cuenta de quien reservó (cliente) o NULL si la reserva fue anónima. No es el aprobador.';

-- ----------------------------------------------------------------------------
-- 2 · H1 · Cupo de miembros por PLAN EFECTIVO (+ Pro vigente de GADU Control)
--
-- Se conserva TODO el resto de la función original (i50): protección de la
-- dueña, salón inmutable, owner único, bootstrap del primer owner, y el atajo
-- "si la fila ya estaba activa no se revalida el cupo".
--
-- Nuevo cálculo del límite:
--   · `_saas_plan_efectivo()` trae el plan real (incluye trial y gracia).
--   · Si el plan efectivo es Gratis pero `gadu_es_pro()` dice Pro (por la
--     caché de GADU Control, i115), se usa el límite del plan Pro.
--   · `limite_empleadas` NULL = sin tope.
-- ----------------------------------------------------------------------------
create or replace function public.validar_plan_miembro()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
    v_limite  integer;
    v_activos integer;
    v_plan    text;
begin
    -- DELETE: no permitir quedarse sin dueña
    if tg_op = 'DELETE' then
        if auth.uid() is not null
           and not public.es_super_admin()
           and old.rol = 'owner'
           and not exists (
               select 1 from public.miembros_salon m
                where m.salon_id = old.salon_id and m.rol = 'owner'
                  and m.id is distinct from old.id
           ) then
            raise exception 'owner_requerido';
        end if;
        return old;
    end if;

    -- Service role / SQL editor / SuperAdmin: sin restricciones
    if auth.uid() is null or public.es_super_admin() then
        return new;
    end if;

    -- No mover un miembro de salón ni cambiarle el user_id.
    if tg_op = 'UPDATE' then
        if new.salon_id is distinct from old.salon_id
           or new.user_id is distinct from old.user_id then
            raise exception 'miembro_inmutable';
        end if;
    end if;

    -- Solo la dueña del salón invita/edita (defensa en profundidad)
    if not exists (
        select 1 from public.miembros_salon m
         where m.salon_id = new.salon_id and m.user_id = auth.uid()
           and m.rol = 'owner' and m.activo
    ) then
        -- bootstrap: primer owner creado por crear_salon_inicial
        if not (
            tg_op = 'INSERT'
            and not exists (select 1 from public.miembros_salon m where m.salon_id = new.salon_id)
            and new.user_id = auth.uid()
            and new.rol = 'owner'
        ) then
            raise exception 'solo_owner';
        end if;
    end if;

    -- Sin co-dueñas
    if new.rol = 'owner' and exists (
        select 1 from public.miembros_salon m
         where m.salon_id = new.salon_id and m.rol = 'owner'
           and m.id is distinct from new.id
    ) then
        raise exception 'owner_unico';
    end if;

    -- No degradar a la última dueña
    if tg_op = 'UPDATE' then
        if old.rol = 'owner' and new.rol <> 'owner'
           and not exists (
               select 1 from public.miembros_salon m
                where m.salon_id = old.salon_id and m.rol = 'owner'
                  and m.id is distinct from old.id
           ) then
            raise exception 'owner_requerido';
        end if;
    end if;

    if new.activo is false then
        return new;
    end if;

    -- Si la fila ya estaba activa, el cupo no cambia: permitir editar
    -- email/rol sin bloquear a salones en gracia por downgrade.
    if tg_op = 'UPDATE' then
        if old.activo is true then
            return new;
        end if;
    end if;

    -- I116 · Límite por plan efectivo (no `salones.plan_id` crudo).
    select e.plan_efectivo, e.limite_empleadas
      into v_plan, v_limite
      from public._saas_plan_efectivo(new.salon_id) e;

    -- Pro vigente otorgado por GADU Control: la caché no toca salones.plan_id.
    if coalesce(v_plan, 'gratis') = 'gratis'
       and public.gadu_es_pro(new.salon_id) then
        select p.limite_empleadas
          into v_limite
          from public.planes p
         where p.id = 'pro';
    end if;

    if v_limite is null then
        return new;
    end if;

    select count(*) into v_activos
      from public.miembros_salon m
     where m.salon_id = new.salon_id and m.activo
       and m.id is distinct from new.id;

    if v_activos >= v_limite then
        raise exception 'limite_plan:%', v_limite using errcode = 'P0002';
    end if;

    return new;
end $$;

comment on function public.validar_plan_miembro() is
    'GADU Turnos I116: cupo de miembros por plan efectivo; incluye Pro vigente de GADU Control.';

-- ----------------------------------------------------------------------------
-- 3 · H2 · `solicitud_aprobar` sin atribuir la clienta al aprobador
--
-- Idéntica a la i113, con tres cambios:
--   · declara `v_cliente_user`;
--   · al buscar la ficha por teléfono trae también su `user_id`;
--   · crea la ficha con `user_id = NULL` y el turno con el `user_id` de la
--     clienta (NULL si la reserva fue anónima).
--
-- Todo lo demás se mantiene: locks, revalidación post-lock, bloqueos,
-- solapamiento con duración real, seña y actualización de la solicitud.
-- ----------------------------------------------------------------------------
create or replace function public.solicitud_aprobar(p_id bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
    s             record;
    v_prof        record;
    v_cliente     bigint;
    v_cliente_user uuid;
    v_turno       bigint;
    v_staff       uuid;
    v_es_owner    boolean;
    v_hoy         date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    v_ahora       time := (now() at time zone 'America/Argentina/Buenos_Aires')::time;
    v_duracion    integer;
    v_inicio      integer;
    v_fin         integer;
    v_sena        integer := 0;
    v_plan_pro    boolean := false;
begin
    select * into s
      from public.solicitudes_reserva
     where id = p_id
     for update;

    if not found then
        raise exception 'solicitud_no_existe';
    end if;
    if not public.es_miembro(s.salon_id) then
        raise exception 'sin_permisos';
    end if;
    if s.estado <> 'pendiente' then
        raise exception 'solicitud_no_pendiente';
    end if;
    if s.fecha < v_hoy or (s.fecha = v_hoy and s.hora <= v_ahora) then
        raise exception 'solicitud_vencida';
    end if;
    if coalesce(s.requiere_sena, false) and coalesce(s.sena_estado, 'no_requiere') = 'pendiente' then
        raise exception 'sena_pendiente';
    end if;

    v_es_owner := public.es_owner(s.salon_id);
    v_plan_pro := public.gadu_es_pro(s.salon_id);

    if s.profesional_id is not null then
        select m.id, m.user_id, m.rol
          into v_prof
          from public.miembros_salon m
         where m.id = s.profesional_id
           and m.salon_id = s.salon_id
           and m.activo
           and m.user_id is not null;

        if not found then
            raise exception 'profesional_no_disponible';
        end if;
        if not v_plan_pro and v_prof.rol <> 'owner' then
            raise exception 'plan_no_permite_profesional';
        end if;

        v_staff := v_prof.user_id;
    else
        select m.user_id into v_staff
          from public.miembros_salon m
         where m.salon_id = s.salon_id
           and m.rol = 'owner'
           and m.activo
           and m.user_id is not null
         limit 1;

        if v_staff is null then
            v_staff := auth.uid();
        end if;
    end if;

    if not v_es_owner and v_staff is distinct from auth.uid() then
        raise exception 'sin_permisos';
    end if;

    perform pg_advisory_xact_lock(
        hashtextextended(
            s.salon_id::text || ':' || coalesce(v_staff::text, 'owner') || ':' || s.fecha::text,
            0
        )
    );

    -- Revalidar después del lock: la solicitud pudo cambiar.
    if not exists (
        select 1 from public.solicitudes_reserva sr
         where sr.id = p_id and sr.estado = 'pendiente'
    ) then
        raise exception 'solicitud_no_pendiente';
    end if;

    v_duracion := coalesce(nullif(s.servicio_duracion, 0), 60);
    if v_duracion < 1 then v_duracion := 60; end if;
    v_inicio := (extract(epoch from s.hora)::integer / 60);
    v_fin := v_inicio + v_duracion;

    if s.profesional_id is not null and exists (
        select 1
          from public.profesional_bloqueos bl
         where bl.miembro_id = s.profesional_id
           and bl.salon_id = s.salon_id
           and bl.activo
           and bl.fecha = s.fecha
           and v_inicio < (extract(epoch from bl.hora_fin)::integer / 60)
           and (extract(epoch from bl.hora_inicio)::integer / 60) < v_fin
    ) then
        raise exception 'horario_ocupado';
    end if;

    if exists (
        select 1
          from public.turnos t
          left join public.servicios v on v.id = t.servicio_id
         where t.salon_id = s.salon_id
           and t.appointment_date = s.fecha
           and t.status not in ('cancelled', 'cancelado')
           and (
                t.staff_user_id = v_staff
                or (v_es_owner and t.staff_user_id is null)
           )
           and (
                v_inicio < ((extract(epoch from t.appointment_time)::integer / 60)
                   + greatest(coalesce(nullif(v.duracion_minutos, 0), 60), 1))
           )
           and (
                ((extract(epoch from t.appointment_time)::integer / 60) < v_fin)
           )
    ) then
        raise exception 'horario_ocupado';
    end if;

    -- I116 · la ficha puede no tener cuenta (reserva anónima).
    select c.id, c.user_id
      into v_cliente, v_cliente_user
      from public.clientes c
     where c.salon_id = s.salon_id
       and regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g')
           = regexp_replace(coalesce(s.cliente_telefono, ''), '\D', '', 'g')
     limit 1;

    if v_cliente is null then
        insert into public.clientes (salon_id, user_id, nombre, telefono, staff_user_id)
        values (s.salon_id, null, s.cliente_nombre, s.cliente_telefono, v_staff)
        returning id into v_cliente;
        v_cliente_user := null;
    end if;

    if coalesce(s.sena_estado, 'no_requiere') = 'recibida' then
        v_sena := coalesce(s.sena_monto, 0);
    end if;

    insert into public.turnos
        (salon_id, user_id, cliente_id, servicio_id, client_name, service_type,
         appointment_date, appointment_time, price, sena, notes, status, staff_user_id)
    values
        (s.salon_id, v_cliente_user, v_cliente, s.servicio_id, s.cliente_nombre,
         coalesce(s.servicio_nombre, ''), s.fecha, s.hora,
         coalesce(s.servicio_precio, 0), v_sena,
         'Solicitud online · ' || s.cliente_telefono, 'confirmed', v_staff)
    returning id into v_turno;

    update public.solicitudes_reserva
       set estado = 'aprobada',
           turno_id = v_turno,
           staff_user_id = v_staff,
           actualizado_en = now()
     where id = p_id;

    return v_turno;
end $$;

comment on function public.solicitud_aprobar(bigint) is
    'GADU Turnos I111/I116: aprueba la solicitud; la ficha y el turno quedan a nombre de la clienta (o sin cuenta), nunca del aprobador.';

revoke all on function public.solicitud_aprobar(bigint) from public;
grant execute on function public.solicitud_aprobar(bigint) to authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura, ejecutar después del commit)
-- ============================================================================
-- 1) El trigger quedó con el cálculo nuevo:
-- select prosrc from pg_proc
--  where proname = 'validar_plan_miembro'
--    and pronamespace = 'public'::regnamespace;
--    Debe contener `_saas_plan_efectivo` y `gadu_es_pro`.
--
-- 2) La aprobación quedó sin `auth.uid()` en las dos inserciones:
-- select prosrc from pg_proc
--  where proname = 'solicitud_aprobar'
--    and pronamespace = 'public'::regnamespace;
--    No debe contener `s.salon_id, auth.uid(), s.cliente_nombre` ni
--    `s.salon_id, auth.uid(), v_cliente`.
--
-- 3) Columnas relajadas:
-- select table_name, column_name, is_nullable
--   from information_schema.columns
--  where table_schema = 'public'
--    and ((table_name = 'clientes' and column_name = 'user_id')
--      or (table_name = 'turnos'  and column_name = 'user_id'));
--    is_nullable = YES en ambas.
--
-- 4) Prueba funcional en una transacción (NO la dejes abierta):
-- begin;
--   -- salón QA con Pro SOLO por Control (plan_id = 'gratis' + caché pro)
--   -- y un miembro activo: el alta del segundo debe funcionar.
--   insert into public.miembros_salon (salon_id, user_id, email, rol, activo)
--   values ('<salon_qa>', '<uuid_empleada>', 'qa@ejemplo.com', 'staff', true);
--   -- aprobar una solicitud de prueba y revisar la ficha/turno:
--   select public.solicitud_aprobar(<id_solicitud_qa>);
--   select c.user_id as cuenta_ficha, t.user_id as cuenta_turno
--     from public.turnos t join public.clientes c on c.id = t.cliente_id
--    where t.id = <turno_devuelto>;
--     Esperado: NULL (reserva anónima) y nunca el auth.uid() de la dueña.
-- rollback;
-- ============================================================================
-- ROLLBACK (si hiciera falta)
-- ----------------------------------------------------------------------------
--   · Restaurar la función de i50:
--       re-ejecutar la definición de `validar_plan_miembro()` de i50.
--   · Restaurar la de i113:
--       re-ejecutar la definición de `solicitud_aprobar()` de i113.
--   · Volver a NOT NULL SOLO si no quedan NULL:
--       alter table public.clientes alter column user_id set not null;
--       alter table public.turnos  alter column user_id set not null;
-- ============================================================================
