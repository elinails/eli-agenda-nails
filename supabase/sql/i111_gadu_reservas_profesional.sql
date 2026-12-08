-- ============================================================================
-- GADU TURNOS · I111 · Reservas por profesional, disponibilidad, seña
--
-- No destructivo:
--   · No hay DROP TABLE, DELETE ni TRUNCATE.
--   · Solo agrega columnas/tablas/políticas y reemplaza RPCs.
--   · La baja de profesionales es lógica (activo = false).
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1 · Profesionales y seña
-- ----------------------------------------------------------------------------
alter table public.miembros_salon
    add column if not exists telefono_publico text,
    add column if not exists telefono_publico_visible boolean not null default false,
    add column if not exists color_agenda text;

alter table public.salones
    add column if not exists sena_online_activa boolean not null default false,
    add column if not exists sena_online_monto integer not null default 0;

do $$
begin
    if not exists (
        select 1 from pg_constraint
         where conrelid = 'public.salones'::regclass
           and conname = 'salones_sena_online_monto_check'
    ) then
        alter table public.salones
            add constraint salones_sena_online_monto_check
            check (sena_online_monto >= 0);
    end if;
end $$;

alter table public.clientes
    add column if not exists es_cliente_amigo boolean not null default false;

alter table public.solicitudes_reserva
    add column if not exists profesional_id uuid references public.miembros_salon(id) on delete set null,
    add column if not exists staff_user_id uuid references auth.users(id) on delete set null,
    add column if not exists requiere_sena boolean not null default false,
    add column if not exists sena_monto integer not null default 0,
    add column if not exists sena_estado text not null default 'no_requiere';

do $$
begin
    if not exists (
        select 1 from pg_constraint
         where conrelid = 'public.solicitudes_reserva'::regclass
           and conname = 'solicitudes_sena_monto_check'
    ) then
        alter table public.solicitudes_reserva
            add constraint solicitudes_sena_monto_check
            check (sena_monto >= 0);
    end if;

    if not exists (
        select 1 from pg_constraint
         where conrelid = 'public.solicitudes_reserva'::regclass
           and conname = 'solicitudes_sena_estado_check'
    ) then
        alter table public.solicitudes_reserva
            add constraint solicitudes_sena_estado_check
            check (sena_estado in ('no_requiere', 'pendiente', 'recibida', 'exenta'));
    end if;
end $$;

-- El link de reservas deja de ser exclusivo de Pro: Gratis puede reservar
-- con la dueña como único profesional. La selección multi-profesional sigue
-- reservada a Pro/Fundador.
update public.planes
   set caracteristicas = coalesce(caracteristicas, '{}'::jsonb)
       || jsonb_build_object('reservas_link', true)
 where id = 'gratis';

-- ----------------------------------------------------------------------------
-- 2 · Horarios, bloqueos y servicios por profesional
-- ----------------------------------------------------------------------------
create table if not exists public.profesional_horarios (
    id bigint generated always as identity primary key,
    salon_id uuid not null references public.salones(id) on delete cascade,
    miembro_id uuid not null references public.miembros_salon(id) on delete cascade,
    dia_semana smallint not null,
    hora_inicio time without time zone not null,
    hora_fin time without time zone not null,
    activo boolean not null default true,
    creado_en timestamptz not null default now(),
    constraint profesional_horarios_dia_check check (dia_semana between 0 and 6),
    constraint profesional_horarios_rango_check check (hora_fin > hora_inicio),
    unique (salon_id, miembro_id, dia_semana, hora_inicio, hora_fin)
);

create index if not exists profesional_horarios_salon_idx
    on public.profesional_horarios (salon_id, miembro_id, dia_semana)
    where activo;

create table if not exists public.profesional_bloqueos (
    id bigint generated always as identity primary key,
    salon_id uuid not null references public.salones(id) on delete cascade,
    miembro_id uuid not null references public.miembros_salon(id) on delete cascade,
    fecha date not null,
    hora_inicio time without time zone not null,
    hora_fin time without time zone not null,
    motivo text,
    activo boolean not null default true,
    creado_en timestamptz not null default now(),
    constraint profesional_bloqueos_rango_check check (hora_fin > hora_inicio)
);

create index if not exists profesional_bloqueos_salon_fecha_idx
    on public.profesional_bloqueos (salon_id, miembro_id, fecha)
    where activo;

create table if not exists public.servicio_profesionales (
    salon_id uuid not null references public.salones(id) on delete cascade,
    servicio_id bigint not null references public.servicios(id) on delete cascade,
    miembro_id uuid not null references public.miembros_salon(id) on delete cascade,
    activo boolean not null default true,
    creado_en timestamptz not null default now(),
    primary key (servicio_id, miembro_id)
);

alter table public.profesional_horarios enable row level security;
alter table public.profesional_bloqueos enable row level security;
alter table public.servicio_profesionales enable row level security;

create policy profesional_horarios_lectura on public.profesional_horarios
for select to authenticated
using (
    public.es_owner(salon_id)
    or exists (
        select 1 from public.miembros_salon m
         where m.id = miembro_id
           and m.user_id = auth.uid()
           and m.activo
    )
);

create policy profesional_horarios_owner on public.profesional_horarios
for all to authenticated
using (public.es_owner(salon_id))
with check (public.es_owner(salon_id));

create policy profesional_bloqueos_lectura on public.profesional_bloqueos
for select to authenticated
using (
    public.es_owner(salon_id)
    or exists (
        select 1 from public.miembros_salon m
         where m.id = miembro_id
           and m.user_id = auth.uid()
           and m.activo
    )
);

create policy profesional_bloqueos_owner on public.profesional_bloqueos
for all to authenticated
using (public.es_owner(salon_id))
with check (public.es_owner(salon_id));

create policy servicio_profesionales_lectura on public.servicio_profesionales
for select to authenticated
using (public.es_miembro(salon_id));

create policy servicio_profesionales_owner on public.servicio_profesionales
for all to authenticated
using (public.es_owner(salon_id))
with check (public.es_owner(salon_id));

-- Staff solo ve sus propias solicitudes; la dueña ve todas.
alter policy solicitudes_owner_lectura on public.solicitudes_reserva
using (
    public.es_owner(salon_id)
    or exists (
        select 1 from public.miembros_salon m
         where m.id = profesional_id
           and m.user_id = auth.uid()
           and m.activo
    )
);

-- ----------------------------------------------------------------------------
-- 3 · Detalle público: profesionales y seña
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
        'telefono',       s.telefono_contacto,
        'tema',           coalesce(nullif(s.landing_tema, ''), 'libreta'),
        'modo',           coalesce(nullif(s.landing_modo, ''), 'dia'),
        'multi_staff',    coalesce(s.es_fundador, false) or s.plan_id in ('pro', 'premium'),
        'requiere_sena',  coalesce(s.sena_online_activa, false) and coalesce(s.sena_online_monto, 0) > 0,
        'sena_monto',     coalesce(s.sena_online_monto, 0),
        'reservas_habilitadas',
            coalesce((pl.caracteristicas ->> 'reservas_link')::boolean, false),
        'profesionales', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'id', m.id,
                       'nombre', coalesce(nullif(m.nombre, ''), 'Profesional'),
                       'color', m.color_agenda,
                       'telefono', case when m.telefono_publico_visible then m.telefono_publico else null end,
                       'servicios', coalesce((
                           select jsonb_agg(sp.servicio_id)
                             from public.servicio_profesionales sp
                            where sp.miembro_id = m.id
                              and sp.salon_id = s.id
                              and sp.activo
                       ), '[]'::jsonb)
                   ) order by case when m.rol = 'owner' then 0 else 1 end, m.creado_en)
              from public.miembros_salon m
             where m.salon_id = s.id
               and m.activo
               and m.user_id is not null
               and (
                   coalesce(s.es_fundador, false)
                   or s.plan_id in ('pro', 'premium')
                   or m.rol = 'owner'
               )
        ), '[]'::jsonb),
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

revoke all on function public.gadu_reserva_salon(text, uuid) from public;
grant execute on function public.gadu_reserva_salon(text, uuid) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4 · Disponibilidad real por profesional
-- ----------------------------------------------------------------------------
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
    v_salon record;
    v_servicio record;
    v_hoy date;
    v_ahora timestamp;
    v_duracion integer;
    v_slots jsonb;
begin
    if p_fecha is null or p_servicio_id is null then
        raise exception 'fecha_invalida';
    end if;

    v_ahora := now() at time zone 'America/Argentina/Buenos_Aires';
    v_hoy := v_ahora::date;

    if p_fecha < v_hoy then
        return jsonb_build_object('slots', '[]'::jsonb);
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

    with profesionales as (
        select m.id as miembro_id, m.user_id, m.rol
          from public.miembros_salon m
          join public.salones s on s.id = m.salon_id
         where m.salon_id = p_salon_id
           and m.activo
           and m.user_id is not null
           and (p_profesional_id is null or m.id = p_profesional_id)
           and (
               coalesce(s.es_fundador, false)
               or s.plan_id in ('pro', 'premium')
               or m.rol = 'owner'
           )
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
        select p.miembro_id, time '09:00', time '20:00'
          from profesionales p
         where not exists (
             select 1 from public.profesional_horarios h2
              where h2.miembro_id = p.miembro_id
                and h2.salon_id = p_salon_id
                and h2.dia_semana = extract(dow from p_fecha)::int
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

    return jsonb_build_object('slots', coalesce(v_slots, '[]'::jsonb));
end $$;

revoke all on function public.gadu_reserva_disponibilidad(uuid, uuid, bigint, date) from public;
grant execute on function public.gadu_reserva_disponibilidad(uuid, uuid, bigint, date) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 5 · Solicitud con profesional
-- ----------------------------------------------------------------------------
create or replace function public.gadu_reserva_solicitud_v2(
    p_salon_id          uuid,
    p_profesional_id    uuid,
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
    v_nombre text := btrim(coalesce(p_cliente_nombre, ''));
    v_tel text := regexp_replace(coalesce(p_cliente_telefono, ''), '\D', '', 'g');
    v_hoy date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    v_ahora time := (now() at time zone 'America/Argentina/Buenos_Aires')::time;
    v_salon record;
    v_prof record;
    v_servicio record;
    v_disp jsonb;
    v_cantidad integer;
    v_id bigint;
    v_requiere_sena boolean := false;
    v_sena_monto integer := 0;
    v_sena_estado text := 'no_requiere';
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
    if p_fecha < v_hoy or (p_fecha = v_hoy and p_hora <= v_ahora) then
        raise exception 'hora_invalida';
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

    select m.id, m.user_id, m.rol
      into v_prof
      from public.miembros_salon m
     where m.salon_id = p_salon_id
       and m.activo
       and m.user_id is not null
       and (p_profesional_id is null or m.id = p_profesional_id)
       and (
           coalesce(v_salon.es_fundador, false)
           or v_salon.plan_id in ('pro', 'premium')
           or m.rol = 'owner'
       )
     order by case when m.rol = 'owner' then 0 else 1 end, m.creado_en
     limit 1;

    if not found then
        raise exception 'profesional_no_disponible';
    end if;

    select v.*
      into v_servicio
      from public.servicios v
     where v.id = p_servicio_id
       and v.salon_id = p_salon_id;

    if not found then
        raise exception 'servicio_invalido';
    end if;

    v_disp := public.gadu_reserva_disponibilidad(
        p_salon_id,
        v_prof.id,
        p_servicio_id,
        p_fecha
    );

    if not exists (
        select 1
          from jsonb_array_elements(coalesce(v_disp -> 'slots', '[]'::jsonb)) s
         where s ->> 'hora' = to_char(p_hora, 'HH24:MI')
           and s ->> 'profesional_id' = v_prof.id::text
    ) then
        raise exception 'horario_no_disponible';
    end if;

    v_requiere_sena := coalesce(v_salon.sena_online_activa, false)
        and coalesce(v_salon.sena_online_monto, 0) > 0;
    v_sena_monto := case when v_requiere_sena then coalesce(v_salon.sena_online_monto, 0) else 0 end;
    v_sena_estado := case when v_requiere_sena then 'pendiente' else 'no_requiere' end;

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
        (salon_id, profesional_id, staff_user_id,
         cliente_nombre, cliente_telefono, fecha, hora,
         servicio_id, servicio_nombre, servicio_precio, servicio_duracion,
         requiere_sena, sena_monto, sena_estado, estado)
    values
        (p_salon_id, v_prof.id, v_prof.user_id,
         v_nombre, v_tel, p_fecha, p_hora,
         v_servicio.id, v_servicio.nombre, v_servicio.precio_base, v_servicio.duracion_minutos,
         v_requiere_sena, v_sena_monto, v_sena_estado, 'pendiente')
    returning id into v_id;

    return jsonb_build_object(
        'id', v_id,
        'estado', 'pendiente',
        'profesional_id', v_prof.id,
        'requiere_sena', v_requiere_sena,
        'sena_monto', v_sena_monto,
        'sena_estado', v_sena_estado
    );
end $$;

revoke all on function public.gadu_reserva_solicitud_v2(uuid, uuid, text, text, date, time, bigint) from public;
grant execute on function public.gadu_reserva_solicitud_v2(uuid, uuid, text, text, date, time, bigint) to anon, authenticated;

create or replace function public.gadu_reserva_solicitud(
    p_salon_id          uuid,
    p_cliente_nombre    text,
    p_cliente_telefono  text,
    p_fecha             date,
    p_hora              time,
    p_servicio_id       bigint
)
returns jsonb
language sql
security definer
set search_path = public
as $$
    select public.gadu_reserva_solicitud_v2(
        p_salon_id, null, p_cliente_nombre, p_cliente_telefono,
        p_fecha, p_hora, p_servicio_id
    );
$$;

revoke all on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) from public;
grant execute on function public.gadu_reserva_solicitud(uuid, text, text, date, time, bigint) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 6 · Aprobación por profesional
-- ----------------------------------------------------------------------------
create or replace function public.solicitud_aprobar(p_id bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
    s           record;
    v_prof      record;
    v_cliente   bigint;
    v_turno     bigint;
    v_staff     uuid;
    v_es_owner  boolean;
    v_hoy       date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    v_ahora     time := (now() at time zone 'America/Argentina/Buenos_Aires')::time;
    v_duracion  integer;
    v_inicio    integer;
    v_fin       integer;
    v_sena      integer := 0;
    v_plan_pro  boolean := false;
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
    select coalesce(sa.es_fundador, false) or sa.plan_id in ('pro', 'premium')
      into v_plan_pro
      from public.salones sa
     where sa.id = s.salon_id;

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

    select c.id into v_cliente
      from public.clientes c
     where c.salon_id = s.salon_id
       and regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g')
           = regexp_replace(coalesce(s.cliente_telefono, ''), '\D', '', 'g')
     limit 1;

    if v_cliente is null then
        insert into public.clientes (salon_id, user_id, nombre, telefono, staff_user_id)
        values (s.salon_id, auth.uid(), s.cliente_nombre, s.cliente_telefono, v_staff)
        returning id into v_cliente;
    end if;

    if coalesce(s.sena_estado, 'no_requiere') = 'recibida' then
        v_sena := coalesce(s.sena_monto, 0);
    end if;

    insert into public.turnos
        (salon_id, user_id, cliente_id, servicio_id, client_name, service_type,
         appointment_date, appointment_time, price, sena, notes, status, staff_user_id)
    values
        (s.salon_id, auth.uid(), v_cliente, s.servicio_id, s.cliente_nombre,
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
    'GADU Turnos I111: aprueba por profesional solicitado, bloquea el día y valida seña.';

revoke all on function public.solicitud_aprobar(bigint) from public;
grant execute on function public.solicitud_aprobar(bigint) to authenticated;

-- Alias que usa el frontend actual.
create or replace function public.aprobar_solicitud(p_solicitud bigint)
returns bigint
language sql
security definer
set search_path = public
as $$
    select public.solicitud_aprobar(p_solicitud);
$$;

revoke all on function public.aprobar_solicitud(bigint) from public;
grant execute on function public.aprobar_solicitud(bigint) to authenticated;

-- ----------------------------------------------------------------------------
-- 7 · Configuración del dueño
-- ----------------------------------------------------------------------------
create or replace function public.gadu_guardar_sena_config(
    p_salon_id uuid,
    p_activa boolean,
    p_monto integer
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
    if not public.es_owner(p_salon_id) then
        raise exception 'sin_permisos';
    end if;
    if coalesce(p_monto, 0) < 0 then
        raise exception 'monto_invalido';
    end if;

    update public.salones
       set sena_online_activa = coalesce(p_activa, false),
           sena_online_monto = coalesce(p_monto, 0)
     where id = p_salon_id;
end $$;

revoke all on function public.gadu_guardar_sena_config(uuid, boolean, integer) from public;
grant execute on function public.gadu_guardar_sena_config(uuid, boolean, integer) to authenticated;

create or replace function public.gadu_guardar_profesional(
    p_miembro_id uuid,
    p_nombre text,
    p_telefono text,
    p_visible boolean,
    p_color text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_salon uuid;
begin
    select m.salon_id into v_salon
      from public.miembros_salon m
     where m.id = p_miembro_id;

    if v_salon is null or not public.es_owner(v_salon) then
        raise exception 'sin_permisos';
    end if;

    update public.miembros_salon
       set nombre = nullif(btrim(coalesce(p_nombre, '')), ''),
           telefono_publico = nullif(btrim(coalesce(p_telefono, '')), ''),
           telefono_publico_visible = coalesce(p_visible, false),
           color_agenda = nullif(btrim(coalesce(p_color, '')), '')
     where id = p_miembro_id
       and salon_id = v_salon;
end $$;

revoke all on function public.gadu_guardar_profesional(uuid, text, text, boolean, text) from public;
grant execute on function public.gadu_guardar_profesional(uuid, text, text, boolean, text) to authenticated;

create or replace function public.gadu_guardar_servicios_profesional(
    p_miembro_id uuid,
    p_servicios bigint[]
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_salon uuid;
begin
    select m.salon_id into v_salon
      from public.miembros_salon m
     where m.id = p_miembro_id;

    if v_salon is null or not public.es_owner(v_salon) then
        raise exception 'sin_permisos';
    end if;

    update public.servicio_profesionales
       set activo = false
     where salon_id = v_salon
       and miembro_id = p_miembro_id;

    insert into public.servicio_profesionales (salon_id, servicio_id, miembro_id, activo)
    select v_salon, v.id, p_miembro_id, true
      from public.servicios v
     where v.salon_id = v_salon
       and v.id = any(coalesce(p_servicios, array[]::bigint[]))
    on conflict (servicio_id, miembro_id)
    do update set activo = true;
end $$;

revoke all on function public.gadu_guardar_servicios_profesional(uuid, bigint[]) from public;
grant execute on function public.gadu_guardar_servicios_profesional(uuid, bigint[]) to authenticated;

create or replace function public.gadu_guardar_horarios(
    p_miembro_id uuid,
    p_horarios jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_salon uuid;
begin
    select m.salon_id into v_salon
      from public.miembros_salon m
     where m.id = p_miembro_id;

    if v_salon is null or not public.es_owner(v_salon) then
        raise exception 'sin_permisos';
    end if;

    -- Baja lógica de los tramos anteriores; el frontend envía la semana completa.
    update public.profesional_horarios
       set activo = false
     where salon_id = v_salon
       and miembro_id = p_miembro_id;

    insert into public.profesional_horarios
        (salon_id, miembro_id, dia_semana, hora_inicio, hora_fin, activo)
    select v_salon, p_miembro_id, x.dia_semana, x.hora_inicio, x.hora_fin, coalesce(x.activo, true)
      from jsonb_to_recordset(coalesce(p_horarios, '[]'::jsonb))
           as x(dia_semana int, hora_inicio time, hora_fin time, activo boolean)
     where x.dia_semana between 0 and 6
       and x.hora_fin > x.hora_inicio
    on conflict (salon_id, miembro_id, dia_semana, hora_inicio, hora_fin)
    do update set activo = excluded.activo;
end $$;

revoke all on function public.gadu_guardar_horarios(uuid, jsonb) from public;
grant execute on function public.gadu_guardar_horarios(uuid, jsonb) to authenticated;

create or replace function public.gadu_guardar_bloqueo(
    p_miembro_id uuid,
    p_fecha date,
    p_inicio time,
    p_fin time,
    p_motivo text,
    p_id bigint default null,
    p_activo boolean default true
)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
    v_salon uuid;
    v_id bigint;
begin
    select m.salon_id into v_salon
      from public.miembros_salon m
     where m.id = p_miembro_id;

    if v_salon is null or not public.es_owner(v_salon) then
        raise exception 'sin_permisos';
    end if;
    if p_fecha is null or p_inicio is null or p_fin is null or p_fin <= p_inicio then
        raise exception 'bloqueo_invalido';
    end if;

    if p_id is not null then
        update public.profesional_bloqueos
           set fecha = p_fecha,
               hora_inicio = p_inicio,
               hora_fin = p_fin,
               motivo = nullif(btrim(coalesce(p_motivo, '')), ''),
               activo = coalesce(p_activo, true)
         where id = p_id
           and salon_id = v_salon
           and miembro_id = p_miembro_id
        returning id into v_id;
    else
        insert into public.profesional_bloqueos
            (salon_id, miembro_id, fecha, hora_inicio, hora_fin, motivo, activo)
        values
            (v_salon, p_miembro_id, p_fecha, p_inicio, p_fin,
             nullif(btrim(coalesce(p_motivo, '')), ''), coalesce(p_activo, true))
        returning id into v_id;
    end if;

    return v_id;
end $$;

revoke all on function public.gadu_guardar_bloqueo(uuid, date, time, time, text, bigint, boolean) from public;
grant execute on function public.gadu_guardar_bloqueo(uuid, date, time, time, text, bigint, boolean) to authenticated;

create or replace function public.gadu_anular_bloqueo(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_salon uuid;
begin
    select salon_id into v_salon
      from public.profesional_bloqueos
     where id = p_id;

    if v_salon is null or not public.es_owner(v_salon) then
        raise exception 'sin_permisos';
    end if;

    update public.profesional_bloqueos
       set activo = false
     where id = p_id
       and salon_id = v_salon;
end $$;

revoke all on function public.gadu_anular_bloqueo(bigint) from public;
grant execute on function public.gadu_anular_bloqueo(bigint) to authenticated;

create or replace function public.gadu_marcar_sena(
    p_solicitud_id bigint,
    p_estado text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_solicitud record;
    v_es_owner boolean;
begin
    select * into v_solicitud
      from public.solicitudes_reserva
     where id = p_solicitud_id;

    if not found then
        raise exception 'solicitud_no_existe';
    end if;
    if p_estado not in ('pendiente', 'recibida', 'exenta', 'no_requiere') then
        raise exception 'estado_invalido';
    end if;

    v_es_owner := public.es_owner(v_solicitud.salon_id);
    if not v_es_owner and not exists (
        select 1 from public.miembros_salon m
         where m.salon_id = v_solicitud.salon_id
           and m.id = v_solicitud.profesional_id
           and m.user_id = auth.uid()
           and m.activo
    ) then
        raise exception 'sin_permisos';
    end if;

    update public.solicitudes_reserva
       set sena_estado = p_estado,
           actualizado_en = now()
     where id = p_solicitud_id;
end $$;

revoke all on function public.gadu_marcar_sena(bigint, text) from public;
grant execute on function public.gadu_marcar_sena(bigint, text) to authenticated;

notify pgrst, 'reload schema';

commit;
