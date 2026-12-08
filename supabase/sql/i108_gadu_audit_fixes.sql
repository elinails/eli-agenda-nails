-- ============================================================================
-- GADU TURNOS · I108 · Correcciones de auditoría para reservas directas
--
-- Objetivo:
--   · Rechazar solicitudes para una hora que ya pasó hoy en Argentina.
--   · Aprobar solicitudes usando la fecha/hora de Argentina, no la zona de la DB.
--   · Bloquear solapamientos por rango completo [hora, hora + duración),
--     contemplando el profesional que aprueba.
--
-- No destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · Solo CREATE OR REPLACE de dos funciones existentes.
--   · Reversible ejecutando i107 + i69 si hiciera falta.
--
-- Ejecutar después de i106 e i107.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Crear solicitud desde el link individual
--
-- Igual que i107, pero con doble validación de fecha/hora:
--   · la fecha no puede ser anterior a hoy en Argentina;
--   · si es hoy, la hora debe ser posterior a la hora actual de Argentina.
-- ----------------------------------------------------------------------------
create or replace function public.gadu_reserva_solicitud(
    p_salon_id          uuid,
    p_cliente_nombre    text,
    p_cliente_telefono  text,
    p_fecha             date,
    p_hora              time,
    p_servicio_id       bigint
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_nombre   text := btrim(coalesce(p_cliente_nombre, ''));
    v_tel      text := regexp_replace(coalesce(p_cliente_telefono, ''), '\D', '', 'g');
    v_hoy      date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    v_ahora    time := (now() at time zone 'America/Argentina/Buenos_Aires')::time;
    v_habilitado boolean;
    v_servicio record;
    v_cantidad integer;
    v_id       bigint;
begin
    if v_nombre = '' or char_length(v_nombre) > 80 then
        raise exception 'nombre_invalido';
    end if;
    if char_length(v_tel) < 6 or char_length(v_tel) > 20 then
        raise exception 'telefono_invalido';
    end if;
    if p_fecha is null then
        raise exception 'fecha_invalida';
    end if;
    if p_hora is null then
        raise exception 'hora_invalida';
    end if;
    if p_fecha < v_hoy then
        raise exception 'fecha_invalida';
    end if;
    if p_fecha = v_hoy and p_hora <= v_ahora then
        raise exception 'hora_invalida';
    end if;

    select coalesce((pl.caracteristicas ->> 'reservas_link')::boolean, false)
      into v_habilitado
      from public.salones s
      join public.planes pl on pl.id = s.plan_id
     where s.id = p_salon_id
       and s.activo is true;

    if not found then
        raise exception 'salon_no_disponible';
    end if;
    if coalesce(v_habilitado, false) is not true then
        raise exception 'reservas_no_habilitadas';
    end if;

    select v.id, v.nombre, v.precio_base, v.duracion_minutos
      into v_servicio
      from public.servicios v
     where v.id = p_servicio_id
       and v.salon_id = p_salon_id;

    if not found then
        raise exception 'servicio_invalido';
    end if;

    -- Mismo teléfono + salón + fecha + hora pendiente: no duplicar.
    select count(*)
      into v_cantidad
      from public.solicitudes_reserva sr
     where sr.salon_id = p_salon_id
       and sr.cliente_telefono = v_tel
       and sr.fecha = p_fecha
       and sr.hora = p_hora
       and sr.estado = 'pendiente';

    if v_cantidad > 0 then
        raise exception 'solicitud_duplicada';
    end if;

    -- Anti-spam: 3 solicitudes PENDIENTES por teléfono + salón en 24 h.
    select count(*)
      into v_cantidad
      from public.solicitudes_reserva sr
     where sr.salon_id = p_salon_id
       and sr.cliente_telefono = v_tel
       and sr.estado = 'pendiente'
       and sr.creado_en > now() - interval '24 hours';

    if v_cantidad >= 3 then
        raise exception 'demasiadas_solicitudes';
    end if;

    insert into public.solicitudes_reserva
        (salon_id, cliente_nombre, cliente_telefono, fecha, hora,
         servicio_id, servicio_nombre, servicio_precio, servicio_duracion, estado)
    values
        (p_salon_id, v_nombre, v_tel, p_fecha, p_hora,
         v_servicio.id, v_servicio.nombre, v_servicio.precio_base,
         v_servicio.duracion_minutos, 'pendiente')
    returning id into v_id;

    return jsonb_build_object('id', v_id, 'estado', 'pendiente');
end $$;

comment on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) is
    'GADU Turnos I108: solicitud anónima del link individual. Valida fecha/hora de Argentina, gate reservas_link y anti-spam.';

revoke all on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) from public;
grant execute on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 2 · Aprobar solicitud
--
-- Cambios sobre i69:
--   · current_date/localtime se reemplazan por fecha/hora de Argentina.
--   · El control de choque deja de comparar solo la hora exacta: ahora
--     compara rangos completos y contempla la duración del servicio.
--   · Si aprueba la dueña, controla sus propios turnos (staff_user_id nulo
--     o su uuid). Si aprueba una empleada, controla los de esa empleada.
-- ----------------------------------------------------------------------------
create or replace function public.solicitud_aprobar(p_id bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
    s           record;
    v_cliente   bigint;
    v_turno     bigint;
    v_staff     uuid;
    v_hoy       date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    v_ahora     time := (now() at time zone 'America/Argentina/Buenos_Aires')::time;
    v_duracion  integer;
    v_inicio    integer;
    v_fin       integer;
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
    if s.fecha < v_hoy
       or (s.fecha = v_hoy and s.hora <= v_ahora) then
        raise exception 'solicitud_vencida';
    end if;

    v_staff := case
        when public.es_owner(s.salon_id) then null
        else auth.uid()
    end;

    -- Duración del turno solicitado; si el dato viejo viniera vacío, 60 min.
    v_duracion := coalesce(nullif(s.servicio_duracion, 0), 60);
    if v_duracion < 1 then v_duracion := 60; end if;

    v_inicio := (extract(epoch from s.hora)::integer / 60);
    v_fin    := v_inicio + v_duracion;

    -- Solapamiento real por rango, con el profesional que va a quedar asignado.
    if exists (
        select 1
          from public.turnos t
          left join public.servicios v on v.id = t.servicio_id
         where t.salon_id = s.salon_id
           and t.appointment_date = s.fecha
           and t.status not in ('cancelled', 'cancelado')
           and (
                (v_staff is null and (t.staff_user_id is null or t.staff_user_id = auth.uid()))
                or (v_staff is not null and t.staff_user_id = v_staff)
           )
           and (
                v_inicio
                < ((extract(epoch from t.appointment_time)::integer / 60)
                   + greatest(coalesce(nullif(v.duracion_minutos, 0), 60), 1))
           )
           and (
                ((extract(epoch from t.appointment_time)::integer / 60)
                 < v_fin)
           )
    ) then
        raise exception 'horario_ocupado';
    end if;

    -- CRM: buscar por teléfono normalizado dentro del salón.
    select c.id into v_cliente
      from public.clientes c
     where c.salon_id = s.salon_id
       and regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g') = s.cliente_telefono
     limit 1;

    if v_cliente is null then
        insert into public.clientes (salon_id, user_id, nombre, telefono, staff_user_id)
        values (s.salon_id, auth.uid(), s.cliente_nombre, s.cliente_telefono, v_staff)
        returning id into v_cliente;
    end if;

    insert into public.turnos
        (salon_id, user_id, cliente_id, servicio_id, client_name, service_type,
         appointment_date, appointment_time, price, notes, status, staff_user_id)
    values
        (s.salon_id, auth.uid(), v_cliente, s.servicio_id, s.cliente_nombre,
         coalesce(s.servicio_nombre, ''), s.fecha, s.hora,
         coalesce(s.servicio_precio, 0),
         'Solicitud online · ' || s.cliente_telefono, 'confirmed', v_staff)
    returning id into v_turno;

    update public.solicitudes_reserva
       set estado = 'aprobada',
           turno_id = v_turno,
           actualizado_en = now()
     where id = p_id;

    return v_turno;
end $$;

comment on function public.solicitud_aprobar(bigint) is
    'GADU Turnos I108: aprueba una solicitud validando fecha/hora de Argentina y solapamiento por rango y profesional.';

revoke all on function public.solicitud_aprobar(bigint) from public;
grant execute on function public.solicitud_aprobar(bigint) to authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura)
-- ============================================================================
-- 1) Ambas funciones existen:
-- select proname, pg_get_function_identity_arguments(oid)
--   from pg_proc
--  where proname in ('gadu_reserva_solicitud', 'solicitud_aprobar');
--
-- 2) La función de creación usa hora de Argentina:
-- select pg_get_functiondef('public.gadu_reserva_solicitud(uuid,text,text,date,time,bigint)'::regprocedure);
--
-- 3) Probar una reserva de hoy con hora pasada: debe devolver hora_invalida.
--    (No ejecutar con datos reales; usar una hora de prueba.)
--
-- 4) Aprobar dos solicitudes superpuestas: la segunda debe devolver horario_ocupado.
-- ============================================================================
