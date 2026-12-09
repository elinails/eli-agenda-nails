-- ============================================================================
-- GADU TURNOS · I114 · Instrucciones/alias de pago de seña
--
-- No destructivo:
--   · No hay DROP TABLE, DELETE ni TRUNCATE.
--   · Agrega una columna opcional y una RPC nueva.
--   · No modifica datos existentes.
-- ============================================================================

begin;

alter table public.salones
    add column if not exists sena_online_instrucciones text;

do $$
begin
    if not exists (
        select 1 from pg_constraint
         where conrelid = 'public.salones'::regclass
           and conname = 'salones_sena_online_instrucciones_check'
    ) then
        alter table public.salones
            add constraint salones_sena_online_instrucciones_check
            check (
                sena_online_instrucciones is null
                or char_length(sena_online_instrucciones) <= 500
            );
    end if;
end $$;

comment on column public.salones.sena_online_instrucciones is
    'Instrucciones/alias/referencia para pagar la seña online. Texto libre, sin pasarela.';

-- RPC pública: expone las instrucciones solo cuando la seña está activa.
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
        'tema',           case when public.gadu_es_pro(s.id)
                                then coalesce(nullif(s.landing_tema, ''), 'libreta')
                                else 'libreta'
                           end,
        'modo',           coalesce(nullif(s.landing_modo, ''), 'dia'),
        'multi_staff',    public.gadu_es_pro(s.id),
        'requiere_sena',  coalesce(s.sena_online_activa, false) and coalesce(s.sena_online_monto, 0) > 0,
        'sena_monto',     coalesce(s.sena_online_monto, 0),
        'sena_instrucciones',
            case when coalesce(s.sena_online_activa, false) and coalesce(s.sena_online_monto, 0) > 0
                 then nullif(btrim(coalesce(s.sena_online_instrucciones, '')), '')
                 else null
            end,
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
               and (public.gadu_es_pro(s.id) or m.rol = 'owner')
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

create or replace function public.gadu_guardar_sena_config_v2(
    p_salon_id uuid,
    p_activa boolean,
    p_monto integer,
    p_instrucciones text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_instrucciones text := nullif(btrim(coalesce(p_instrucciones, '')), '');
begin
    if not public.es_owner(p_salon_id) then
        raise exception 'sin_permisos';
    end if;
    if coalesce(p_monto, 0) < 0 then
        raise exception 'monto_invalido';
    end if;
    if v_instrucciones is not null and char_length(v_instrucciones) > 500 then
        raise exception 'instrucciones_muy_largas';
    end if;

    update public.salones
       set sena_online_activa = coalesce(p_activa, false),
           sena_online_monto = coalesce(p_monto, 0),
           sena_online_instrucciones = v_instrucciones
     where id = p_salon_id;
end $$;

revoke all on function public.gadu_guardar_sena_config_v2(uuid, boolean, integer, text) from public;
grant execute on function public.gadu_guardar_sena_config_v2(uuid, boolean, integer, text) to authenticated;

notify pgrst, 'reload schema';

commit;
