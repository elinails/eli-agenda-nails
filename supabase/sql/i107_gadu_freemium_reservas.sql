-- ============================================================================
-- GADU TURNOS · I107 · Freemium 1 profesional + reserva directa por salón
--
-- Objetivo:
--   · Plan Gratis: 1 profesional, turnos ilimitados y link de reserva directa.
--   · El link público de reserva NO depende del Marketplace ni de `publicado`.
--   · Un salón activo puede recibir solicitudes por su link individual.
--   · El dueño las aprueba/rechaza desde la agenda (panel de solicitudes).
--
-- No destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · Solo actualiza configuración de planes y agrega RPCs nuevas.
--   · Reversible.
--
-- Ejecutar después de i106_gadu_turnos_flags.sql.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Plan Gratis: 1 profesional + reservas directas habilitadas
-- ----------------------------------------------------------------------------
update public.planes
set limite_empleadas = 1,
    caracteristicas = coalesce(caracteristicas, '{}'::jsonb)
                      || jsonb_build_object('reservas_link', true)
where id = 'gratis';

-- ----------------------------------------------------------------------------
-- 2 · Detalle público para el link individual
--
-- Acepta slug o UUID. No exige `publicado` (el Marketplace está apagado);
-- solo exige salón activo. Devuelve únicamente datos públicos + servicios.
-- ----------------------------------------------------------------------------
create or replace function public.gadu_reserva_salon(
    p_slug     text default null,
    p_salon_id uuid default null
)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
    select jsonb_build_object(
        'salon_id',       s.id,
        'slug',           s.slug,
        'nombre',         s.nombre,
        'rubro',          s.rubro,
        'bio',            coalesce(s.bio, s.descripcion, ''),
        'logo_url',       s.logo_url,
        'foto_portada_url', s.foto_portada_url,
        'instagram',      s.instagram,
        'direccion',      s.direccion,
        'reservas_habilitadas',
            coalesce((pl.caracteristicas ->> 'reservas_link')::boolean, false),
        'servicios', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'id', v.id,
                       'nombre', v.nombre,
                       'precio', v.precio_base,
                       'duracion', v.duracion_minutos
                   ) order by v.nombre)
              from public.servicios v
             where v.salon_id = s.id
        ), '[]'::jsonb)
    )
    from public.salones s
    left join public.planes pl on pl.id = s.plan_id
    where s.activo is true
      and (
          (p_salon_id is not null and s.id = p_salon_id)
          or (p_slug is not null and s.slug = lower(btrim(p_slug)))
      )
    limit 1;
$$;

comment on function public.gadu_reserva_salon(text, uuid) is
    'GADU Turnos I107: detalle público del salón para su link individual de reserva. Solo datos públicos.';

revoke all on function public.gadu_reserva_salon(text, uuid) from public;
grant execute on function public.gadu_reserva_salon(text, uuid) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 3 · Crear solicitud desde el link individual
--
-- Misma validación/anti-spam que public_crear_solicitud, pero sin exigir
-- `publicado` y con gate de `reservas_link` sobre el plan del salón.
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
    'GADU Turnos I107: solicitud anónima desde el link individual del salón. Gate reservas_link, sin depender de publicado.';

revoke all on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) from public;
grant execute on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) to anon, authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura)
-- ============================================================================
-- 1) Plan Gratis con reservas directas y 1 profesional:
-- select id, limite_empleadas, caracteristicas
--   from public.planes where id = 'gratis';
--
-- 2) RPCs creadas:
-- select proname from pg_proc
--  where proname in ('gadu_reserva_salon','gadu_reserva_solicitud');
--
-- 3) Probar con un salón activo (reemplazar slug):
-- select public.gadu_reserva_salon('mi-salon', null);
--
-- 4) Enviar una solicitud de prueba y aprobarla desde la agenda.
-- ============================================================================
