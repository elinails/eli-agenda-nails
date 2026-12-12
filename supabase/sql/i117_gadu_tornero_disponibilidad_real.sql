-- ============================================================================
-- GADU TURNOS · I117 · Tornero: disponibilidad real por profesional
--
-- Problema (auditoría del video):
--   `gadu_reserva_disponibilidad` caía a 09:00–20:00 cuando el profesional no
--   tenía filas *para ese día*. Consecuencias:
--     · un salón que configura solo lunes a viernes seguía ofreciendo sábados
--       y domingos de 9 a 20;
--     · la clienta veía una grilla "libre" aunque nadie hubiera cargado nada.
--
-- Esta versión:
--   · Si el profesional NUNCA cargó horarios (ninguna fila), se mantiene el
--     fallback 09:00–20:00 para no romper salones históricos.
--   · Si cargó horarios y ese día no atiende, el día queda CERRADO (sin slots).
--   · Devuelve dos claves nuevas, aditivas: `configurado` y `cerrado`, para que
--     la reserva explique la diferencia ("no cargó horarios" vs "no atiende").
--
-- No destructivo: solo `create or replace` de la misma función, misma firma,
-- mismos grants. No toca datos ni tablas.
--
-- Orden: aplicar después de i116. Ejecutar en el SQL Editor.
-- ============================================================================

begin;

create or replace function public.gadu_reserva_disponibilidad(
    p_salon_id       uuid,
    p_profesional_id uuid,
    p_servicio_id    bigint,
    p_fecha          date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
    v_salon       record;
    v_servicio    record;
    v_hoy         date;
    v_ahora       timestamp;
    v_duracion    integer;
    v_slots       jsonb;
    v_configurado boolean := false;
    v_cerrado     boolean := false;
begin
    if p_fecha is null or p_servicio_id is null then
        raise exception 'fecha_invalida';
    end if;

    v_ahora := now() at time zone 'America/Argentina/Buenos_Aires';
    v_hoy := v_ahora::date;

    if p_fecha < v_hoy then
        return jsonb_build_object('slots', '[]'::jsonb,
                                  'configurado', false, 'cerrado', false);
    end if;

    select s.*
      into v_salon
      from public.salones s
     where s.id = p_salon_id
       and s.activo is true;

    if not found then
        raise exception 'salon_no_disponible';
    end if;

    if not exists (
        select 1
          from public.planes pl
         where pl.id = v_salon.plan_id
           and coalesce((pl.caracteristicas ->> 'reservas_link')::boolean, false)
    ) then
        raise exception 'reservas_no_habilitadas';
    end if;

    select v.*
      into v_servicio
      from public.servicios v
     where v.id = p_servicio_id
       and v.salon_id = p_salon_id;

    if not found then
        raise exception 'servicio_invalido';
    end if;

    v_duracion := greatest(coalesce(nullif(v_servicio.duracion_minutos, 0), 60), 1);

    -- I117 · ¿alguien cargó horarios? (cualquier fila, activa o no)
    select exists (
        select 1
          from public.profesional_horarios h
          join public.miembros_salon m on m.id = h.miembro_id
         where h.salon_id = p_salon_id
           and m.salon_id = p_salon_id
           and m.activo
           and (p_profesional_id is null or h.miembro_id = p_profesional_id)
    ) into v_configurado;

    with profesionales as (
        select m.id as miembro_id, m.user_id, m.rol
          from public.miembros_salon m
          join public.salones s on s.id = m.salon_id
         where m.salon_id = p_salon_id
           and m.activo
           and m.user_id is not null
           and (p_profesional_id is null or m.id = p_profesional_id)
           and (public.gadu_es_pro(s.id) or m.rol = 'owner')
    ),
    horarios as (
        select p.miembro_id, h.hora_inicio, h.hora_fin
          from profesionales p
          join public.profesional_horarios h
            on h.miembro_id = p.miembro_id
           and h.salon_id = p_salon_id
           and h.activo
           and h.dia_semana = extract(dow from p_fecha)::int
        union all
        -- Compat: solo si el profesional NO tiene ninguna fila cargada.
        select p.miembro_id, time '09:00', time '20:00'
          from profesionales p
         where not exists (
             select 1 from public.profesional_horarios h2
              where h2.miembro_id = p.miembro_id
                and h2.salon_id = p_salon_id
         )
    )
    select coalesce(jsonb_agg(jsonb_build_object(
               'hora', to_char(q.slot_ts, 'HH24:MI'),
               'profesional_id', q.miembro_id
           ) order by q.slot_ts), '[]'::jsonb)
      into v_slots
      from (
          select distinct on (g.slot_ts) g.slot_ts, b.miembro_id
            from (
                select p.miembro_id, p.user_id, p.rol, h.hora_inicio, h.hora_fin
                  from profesionales p
                  join horarios h on h.miembro_id = p.miembro_id
            ) b
            cross join lateral generate_series(
                (p_fecha + b.hora_inicio)::timestamp,
                (p_fecha + b.hora_fin)::timestamp - make_interval(mins => v_duracion),
                interval '30 minutes'
            ) as g(slot_ts)
           where g.slot_ts > v_ahora
             and (
                 not exists (
                     select 1
                       from public.servicio_profesionales sp0
                      where sp0.miembro_id = b.miembro_id
                        and sp0.salon_id = p_salon_id
                        and sp0.activo
                 )
                 or exists (
                     select 1
                       from public.servicio_profesionales sp
                      where sp.miembro_id = b.miembro_id
                        and sp.salon_id = p_salon_id
                        and sp.servicio_id = p_servicio_id
                        and sp.activo
                 )
             )
             and not exists (
                 select 1
                   from public.profesional_bloqueos bl
                  where bl.miembro_id = b.miembro_id
                    and bl.salon_id = p_salon_id
                    and bl.activo
                    and bl.fecha = p_fecha
                    and g.slot_ts < (p_fecha + bl.hora_fin)::timestamp
                    and (p_fecha + bl.hora_inicio)::timestamp
                        < g.slot_ts + make_interval(mins => v_duracion)
             )
             and not exists (
                 select 1
                   from public.turnos t
                   left join public.servicios sv on sv.id = t.servicio_id
                  where t.salon_id = p_salon_id
                    and t.appointment_date = p_fecha
                    and t.status not in ('cancelled', 'cancelado')
                    and (
                        t.staff_user_id = b.user_id
                        or (b.rol = 'owner' and t.staff_user_id is null)
                    )
                    and g.slot_ts
                        < (p_fecha + t.appointment_time)::timestamp
                          + make_interval(mins => greatest(coalesce(nullif(sv.duracion_minutos, 0), 60), 1))
                    and (p_fecha + t.appointment_time)::timestamp
                        < g.slot_ts + make_interval(mins => v_duracion)
             )
             and not exists (
                 select 1
                   from public.solicitudes_reserva sr
                  where sr.salon_id = p_salon_id
                    and sr.estado = 'pendiente'
                    and sr.fecha = p_fecha
                    and (
                        sr.staff_user_id = b.user_id
                        or sr.profesional_id = b.miembro_id
                    )
                    and g.slot_ts
                        < (p_fecha + sr.hora)::timestamp
                          + make_interval(mins => greatest(coalesce(nullif(sr.servicio_duracion, 0), v_duracion), 1))
                    and (p_fecha + sr.hora)::timestamp
                        < g.slot_ts + make_interval(mins => v_duracion)
             )
           order by g.slot_ts, b.miembro_id
      ) q;

    -- I117 · ¿hay configuración pero ese día no hay ningún tramo activo?
    v_cerrado := v_configurado and not exists (
        select 1
          from public.profesional_horarios h
          join public.miembros_salon m on m.id = h.miembro_id
         where h.salon_id = p_salon_id
           and m.activo
           and m.salon_id = p_salon_id
           and h.activo
           and h.dia_semana = extract(dow from p_fecha)::int
           and (p_profesional_id is null or h.miembro_id = p_profesional_id)
    );

    return jsonb_build_object(
        'slots', coalesce(v_slots, '[]'::jsonb),
        'configurado', v_configurado,
        'cerrado', v_cerrado
    );
end $$;

comment on function public.gadu_reserva_disponibilidad(uuid, uuid, bigint, date) is
    'GADU Turnos I113/I117: slots libres reales. Fallback 09-20 solo si el profesional nunca cargó horarios; día sin tramos = cerrado.';

revoke all on function public.gadu_reserva_disponibilidad(uuid, uuid, bigint, date) from public;
grant execute on function public.gadu_reserva_disponibilidad(uuid, uuid, bigint, date) to anon, authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura, después del commit)
-- ============================================================================
-- 1) Firma y grants:
-- select p.proname, coalesce(array_to_string(p.proacl, ' | '), '(default)')
--   from pg_proc p
--  where p.pronamespace = 'public'::regnamespace
--    and p.proname = 'gadu_reserva_disponibilidad';
--
-- 2) Profesional con horarios solo lunes a viernes → sábado debe dar:
-- select public.gadu_reserva_disponibilidad('<salon>', '<miembro>', <servicio>, '<sabado>');
--    Esperado: slots = [] , configurado = true, cerrado = true.
--
-- 3) Profesional sin horarios cargados → mismo día:
--    Esperado: slots con 09:00.., configurado = false, cerrado = false.
--
-- 4) Profesional con horarios y día laborable con turnos → slots con las horas
--    libres, configurado = true, cerrado = false.
-- ============================================================================
