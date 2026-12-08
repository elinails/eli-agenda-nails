-- ============================================================================
-- GADU TURNOS · I110 · Tema visual de la página pública de reservas
--
-- Objetivo:
--   · Agregar landing_tema / landing_modo a public.salones.
--   · Valores por defecto: libreta / dia.
--   · Devolver tema y modo en la misma consulta pública del salón.
--
-- No destructivo:
--   · No hay DROP TABLE, DROP COLUMN, DELETE ni TRUNCATE.
--   · Solo agrega columnas con default y reemplaza una función existente.
--   · Las filas existentes quedan con libreta/dia.
-- ============================================================================

begin;

alter table public.salones
    add column if not exists landing_tema text not null default 'libreta',
    add column if not exists landing_modo text not null default 'dia';

do $$
begin
    if not exists (
        select 1
          from pg_constraint
         where conrelid = 'public.salones'::regclass
           and conname = 'salones_landing_modo_check'
    ) then
        alter table public.salones
            add constraint salones_landing_modo_check
            check (landing_modo in ('dia', 'noche'));
    end if;

    if not exists (
        select 1
          from pg_constraint
         where conrelid = 'public.salones'::regclass
           and conname = 'salones_landing_tema_check'
    ) then
        alter table public.salones
            add constraint salones_landing_tema_check
            check (landing_tema in (
                'libreta', 'noir', 'tinta', 'rose', 'bosque', 'pizarra',
                'cobalto', 'lavanda', 'violeta', 'durazno', 'fucsia', 'turquesa'
            ));
    end if;
end $$;

comment on column public.salones.landing_tema is
    'GADU Turnos: tema de la página pública de reservas. Default libreta.';
comment on column public.salones.landing_modo is
    'GADU Turnos: dia | noche para la página pública de reservas. Default dia.';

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
        'tema',           coalesce(nullif(s.landing_tema, ''), 'libreta'),
        'modo',           coalesce(nullif(s.landing_modo, ''), 'dia'),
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

revoke all on function public.gadu_reserva_salon(text, uuid) from public;
grant execute on function public.gadu_reserva_salon(text, uuid) to anon, authenticated;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFICACIÓN (solo lectura)
-- ============================================================================
-- select id, nombre, landing_tema, landing_modo
--   from public.salones
--  order by nombre
--  limit 20;
--
-- select public.gadu_reserva_salon('mi-salon', null);
-- ============================================================================
