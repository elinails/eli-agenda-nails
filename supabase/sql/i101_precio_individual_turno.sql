-- ============================================================================
-- ELIMA HUB · I101 · PRECIO INDIVIDUAL POR TURNO
-- (lista / amiga / promo / ajuste)
-- ----------------------------------------------------------------------------
-- OBJETIVO
--   Permitir que un turno tenga un precio distinto al de lista sin romper
--   caja, señas ni Elima Points, y con trazabilidad de quién lo cambió.
--
-- CONTRATO DE DATOS (una sola verdad en toda la app)
--   precio_lista     = precio de catálogo al crear el turno. SNAPSHOT inmutable
--                      (solo admin lo puede mover).
--   price            = monto a cobrar, NETO de puntos  → es lo que suma la caja.
--   descuento_puntos = puntos canjeados en ese turno.
--   precio_original  = price + descuento_puntos        (semántica I68 / I73).
--   descuento_manual = precio_lista - (price + descuento_puntos)
--                      > 0 descuento otorgado · < 0 recargo.
--   precio_tipo      = lista | amiga | promo | ajuste
--
-- REGLAS DE NEGOCIO (decisiones confirmadas)
--   1) Seña: sena <= price (precio acordado, no el de lista).
--   2) Turnos cerrados (completed/realizado/cancelled/cancelado):
--      precio bloqueado, salvo admin o el reverso de puntos al cancelar.
--   3) Elima Points: base = price (monto cobrado). Tope de canje 30% alineado
--      entre I73 (dueña) e I82 (portal): base = price + descuento_puntos.
--   4) Tipo "ajuste": admite descuento o recargo; motivo OBLIGATORIO.
--      Para "amiga" / "promo" el motivo es opcional.
--   5) Override manual de precio: solo owner o admin. Staff queda limitado al
--      precio de lista.
--
-- NO toca RLS (las policies de turnos ya existían y siguen igual).
-- NO borra datos. IDEMPOTENTE: se puede correr varias veces.
--
-- REQUISITOS: i62, i66, i68, i71, i73 e i82 aplicados.
-- USO: Supabase → SQL Editor → pegar todo → Run.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 0 · PRE-CHECK
-- ----------------------------------------------------------------------------
do $i101_pre$
begin
    if to_regclass('public.turnos') is null then
        raise exception 'I101: no existe public.turnos';
    end if;

    if not exists (
        select 1
          from information_schema.columns
         where table_schema = 'public'
           and table_name   = 'turnos'
           and column_name  = 'descuento_puntos'
    ) then
        raise exception 'I101: falta turnos.descuento_puntos (aplicar i68 + i73)';
    end if;

    if to_regprocedure('public.puntos_por_turno(numeric)') is null then
        raise exception 'I101: falta puntos_por_turno (aplicar i66)';
    end if;

    if to_regprocedure('public.canjear_puntos_turno(bigint, numeric, uuid)') is null then
        raise exception 'I101: falta canjear_puntos_turno (aplicar i68 + i73)';
    end if;

    if to_regprocedure('public.es_owner(uuid)') is null
       or to_regprocedure('public.es_super_admin()') is null then
        raise exception 'I101: faltan es_owner / es_super_admin (aplicar 00_baseline)';
    end if;
end
$i101_pre$;


-- ----------------------------------------------------------------------------
-- 1 · COLUMNAS NUEVAS
-- ----------------------------------------------------------------------------
alter table public.turnos
    add column if not exists precio_lista           integer,
    add column if not exists precio_tipo            text not null default 'lista',
    add column if not exists precio_motivo          text,
    add column if not exists precio_actualizado_por uuid,
    add column if not exists precio_actualizado_en  timestamptz;


-- ----------------------------------------------------------------------------
-- 2 · BACKFILL
--   precio_lista = precio original de cada turno ya existente
--   (price neto + puntos canjeados), que es la semántica de I68/I73.
-- ----------------------------------------------------------------------------
update public.turnos
   set precio_lista = greatest(
           coalesce(price, 0) + coalesce(descuento_puntos, 0), 0)
 where precio_lista is null;

alter table public.turnos alter column precio_lista set default 0;
alter table public.turnos alter column precio_lista set not null;

update public.turnos
   set precio_tipo = 'lista'
 where precio_tipo is null
    or precio_tipo not in ('lista', 'amiga', 'promo', 'ajuste');


-- ----------------------------------------------------------------------------
-- 3 · RESTRICCIONES
-- ----------------------------------------------------------------------------
alter table public.turnos drop constraint if exists turnos_precio_tipo_check;
alter table public.turnos add constraint turnos_precio_tipo_check
    check (precio_tipo in ('lista', 'amiga', 'promo', 'ajuste'));

alter table public.turnos drop constraint if exists turnos_precio_no_negativo_check;
alter table public.turnos add constraint turnos_precio_no_negativo_check
    check (price >= 0 and precio_lista >= 0 and coalesce(sena, 0) >= 0);

alter table public.turnos drop constraint if exists turnos_precio_motivo_check;
alter table public.turnos add constraint turnos_precio_motivo_check
    check (precio_motivo is null or char_length(btrim(precio_motivo)) <= 200);

-- NOTA: "sena <= price" NO se pone como CHECK para no romper filas legacy en
-- cualquier UPDATE. Lo valida el trigger, y solo cuando cambian price o sena.


-- ----------------------------------------------------------------------------
-- 4 · ÍNDICE PARA REPORTES DE DESCUENTOS
-- ----------------------------------------------------------------------------
create index if not exists turnos_salon_precio_tipo_idx
    on public.turnos (salon_id, precio_tipo)
    where precio_tipo <> 'lista';


-- ----------------------------------------------------------------------------
-- 5 · GUARD DE PRECIOS · única puerta de escritura
-- ----------------------------------------------------------------------------
create or replace function public.trg_turno_precio_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $i101_guard$
declare
    c_cerrados constant text[] := array['completed', 'realizado', 'cancelled', 'cancelado'];

    v_admin    boolean;
    v_es_owner boolean;
    v_refund   boolean := false;
begin
    v_admin := public.es_super_admin()
            or coalesce(auth.jwt() ->> 'role', '') = 'service_role'
            or session_user in ('postgres', 'supabase_admin');

    v_es_owner := public.es_owner(new.salon_id);

    -- ══════════════════════════════════════════════════════════════════════
    -- ALTA
    -- ══════════════════════════════════════════════════════════════════════
    if tg_op = 'INSERT' then

        if new.precio_tipo is null then
            new.precio_tipo := 'lista';
        end if;

        -- snapshot: si el llamador no manda precio_lista, se deduce
        if new.precio_lista is null then
            new.precio_lista := greatest(
                coalesce(new.price, 0) + coalesce(new.descuento_puntos, 0), 0);
        end if;

        -- motivo obligatorio para "ajuste"
        if new.precio_tipo = 'ajuste'
           and coalesce(btrim(new.precio_motivo), '') = '' then
            raise exception 'motivo_requerido_para_ajuste';
        end if;

        -- staff: solo precio de lista
        if not v_admin and not v_es_owner then
            if new.precio_tipo <> 'lista'
               or new.price <> coalesce(new.precio_lista, 0) - coalesce(new.descuento_puntos, 0) then
                raise exception 'precio_solo_owner';
            end if;
        end if;

        -- seña sobre el precio acordado (price es NETO de puntos, por eso se
        -- le suman los puntos canjeados para obtener el precio original)
        if coalesce(new.sena, 0) > coalesce(new.price, 0) + coalesce(new.descuento_puntos, 0) then
            raise exception 'sena_mayor_que_precio';
        end if;

        return new;
    end if;

    -- ══════════════════════════════════════════════════════════════════════
    -- EDICIÓN
    -- ══════════════════════════════════════════════════════════════════════

    -- precio_lista es snapshot: nadie salvo un admin lo mueve
    if new.precio_lista is distinct from old.precio_lista and not v_admin then
        new.precio_lista := old.precio_lista;
    end if;

    if new.price is distinct from old.price then

        -- Reverso de puntos al cancelar (trg_devolver_puntos_turno):
        --   price += descuento_puntos  y  descuento_puntos = 0
        -- Es la única edición de precio permitida sobre un turno cerrado.
        v_refund := coalesce(old.descuento_puntos, 0) > 0
                    and coalesce(new.descuento_puntos, 0) = 0
                    and new.price = coalesce(old.price, 0) + coalesce(old.descuento_puntos, 0);

        if not v_refund then

            -- 2 · bloqueo en turnos cerrados
            if lower(coalesce(old.status, '')) = any (c_cerrados) and not v_admin then
                raise exception 'turno_cerrado_no_editable';
            end if;

            if new.price < 0 then
                raise exception 'precio_invalido';
            end if;

            -- 4 · motivo obligatorio para "ajuste"
            if new.precio_tipo = 'ajuste'
               and coalesce(btrim(new.precio_motivo), '') = '' then
                raise exception 'motivo_requerido_para_ajuste';
            end if;

            -- 5 · staff: solo precio de lista
            if not v_admin and not v_es_owner then
                if new.precio_tipo <> 'lista'
                   or new.price <> coalesce(new.precio_lista, 0) - coalesce(new.descuento_puntos, 0) then
                    raise exception 'precio_solo_owner';
                end if;
            end if;

            -- clasificación automática: si quedó "lista" pero los números no
            -- dan un precio de lista puro, se marca como ajuste.
            if new.precio_tipo = 'lista'
               and new.price <> coalesce(new.precio_lista, 0) - coalesce(new.descuento_puntos, 0) then
                new.precio_tipo := 'ajuste';
            end if;

            -- 5b · trazabilidad
            new.precio_actualizado_por := auth.uid();
            new.precio_actualizado_en  := now();
        end if;
    end if;

    -- ══════════════════════════════════════════════════════════════════════
    -- INVARIANTES
    -- ══════════════════════════════════════════════════════════════════════

    -- 1 · seña sobre el precio acordado (price + puntos = precio original).
    --     Solo si cambió algo relevante, para no romper filas legacy.
    if (new.price        is distinct from old.price
        or new.sena      is distinct from old.sena)
       and coalesce(new.sena, 0) > coalesce(new.price, 0) + coalesce(new.descuento_puntos, 0) then
        raise exception 'sena_mayor_que_precio';
    end if;

    -- 3 · el canje ya otorgado no puede quedar por encima del tope del 30%
    if coalesce(new.descuento_puntos, 0) > 0
       and coalesce(new.descuento_puntos, 0)
           > floor((coalesce(new.price, 0) + coalesce(new.descuento_puntos, 0)) * 0.30) then
        raise exception 'canje_excede_tope_con_nuevo_precio';
    end if;

    return new;
end
$i101_guard$;

drop trigger if exists trg_turno_precio_guard on public.turnos;

create trigger trg_turno_precio_guard
before insert or update of price, precio_lista, precio_tipo, precio_motivo,
                            descuento_puntos, sena
on public.turnos
for each row
execute function public.trg_turno_precio_guard();

comment on function public.trg_turno_precio_guard() is
    'I101: única puerta de escritura del precio de un turno. Mantiene precio_lista '
    'como snapshot, bloquea editar precio en turnos cerrados, exige motivo en '
    '"ajuste", limita el override manual a owner/admin y valida sena <= price '
    'y el tope de canje del 30%.';


-- ----------------------------------------------------------------------------
-- 6 · I82 · ALINEAR EL PORTAL CON I73
--   base del tope = price + descuento_puntos (precio original)
--   y descuento_puntos se deja EXACTO (no acumulativo), como en I73.
-- ----------------------------------------------------------------------------
create or replace function public.cliente_saldo_puntos_turno(p_turno_id bigint)
returns table (
    saldo_disponible numeric,
    tope_maximo      numeric,
    precio_original  numeric,
    salon_id         uuid,
    salon_nombre     text,
    turno_estado     text
)
language plpgsql
security definer
set search_path = public
as $i101_saldo_cli$
declare
    v_turno      public.turnos%rowtype;
    v_cliente_id bigint;
    v_billetera  uuid;
    v_saldo      numeric;
    v_base       numeric;
    v_tope       numeric;
begin
    select * into v_turno from public.turnos t where t.id = p_turno_id;
    if not found then
        return;
    end if;

    select c.id into v_cliente_id
      from public.clientes c
     where c.salon_id = v_turno.salon_id
       and c.auth_user_id = auth.uid()
     limit 1;

    if v_cliente_id is null then
        select c.id into v_cliente_id
          from public.clientes c
          join auth.users u on u.id = auth.uid()
         where c.salon_id = v_turno.salon_id
           and lower(c.email) = lower(u.email)
         limit 1;
    end if;

    if v_cliente_id is null then
        return;
    end if;

    if lower(coalesce(v_turno.status, '')) = any (
           array['completed', 'realizado', 'cancelled', 'cancelado']) then
        return;
    end if;

    select b.id into v_billetera
      from public.billeteras_puntos b
     where b.cliente_id = v_cliente_id
       and b.salon_id   = v_turno.salon_id;

    if v_billetera is null then
        return;
    end if;

    select b.saldo_actual into v_saldo
      from public.billeteras_puntos b
     where b.id = v_billetera;

    -- I101 · misma base que canjear_puntos_turno (I73)
    v_base := coalesce(v_turno.price, 0) + coalesce(v_turno.descuento_puntos, 0);
    v_tope := floor(v_base * 0.30);

    return query
        select coalesce(v_saldo, 0),
               v_tope,
               v_base,
               v_turno.salon_id,
               s.nombre,
               v_turno.status
          from public.salones s
         where s.id = v_turno.salon_id;
end
$i101_saldo_cli$;

revoke all on function public.cliente_saldo_puntos_turno(bigint) from public, anon;
grant execute on function public.cliente_saldo_puntos_turno(bigint) to authenticated;

comment on function public.cliente_saldo_puntos_turno(bigint) is
    'I101: tope del 30% calculado sobre price + descuento_puntos (precio original).';


create or replace function public.cliente_canjear_puntos(
    p_turno_id bigint,
    p_puntos   numeric
)
returns table (
    ok     boolean,
    puntos numeric,
    saldo  numeric,
    tope   numeric,
    motivo text
)
language plpgsql
security definer
set search_path = public
as $i101_canje_cli$
declare
    c_tope constant numeric := 0.30;

    v_turno      public.turnos%rowtype;
    v_cliente_id bigint;
    v_billetera  uuid;
    v_saldo      numeric;
    v_base       numeric;
    v_tope_calc  numeric;
    v_ya         numeric;
begin
    p_puntos := floor(coalesce(p_puntos, 0));

    if p_puntos <= 0 then
        return query select false, 0::numeric, 0::numeric, 0::numeric, 'puntos_invalidos'::text;
        return;
    end if;

    select * into v_turno from public.turnos t where t.id = p_turno_id;
    if not found then
        return query select false, 0::numeric, 0::numeric, 0::numeric, 'turno_no_existe'::text;
        return;
    end if;

    select c.id into v_cliente_id
      from public.clientes c
     where c.salon_id = v_turno.salon_id
       and c.auth_user_id = auth.uid()
     limit 1;

    if v_cliente_id is null then
        select c.id into v_cliente_id
          from public.clientes c
          join auth.users u on u.id = auth.uid()
         where c.salon_id = v_turno.salon_id
           and lower(c.email) = lower(u.email)
         limit 1;
    end if;

    if v_cliente_id is null then
        return query select false, 0::numeric, 0::numeric, 0::numeric,
                            'turno_no_pertenece_cliente'::text;
        return;
    end if;

    if lower(coalesce(v_turno.status, '')) = any (
           array['completed', 'realizado', 'cancelled', 'cancelado']) then
        return query select false, 0::numeric, 0::numeric, 0::numeric, 'turno_cerrado'::text;
        return;
    end if;

    select b.id into v_billetera
      from public.billeteras_puntos b
     where b.cliente_id = v_cliente_id
       and b.salon_id   = v_turno.salon_id
      for update;

    if v_billetera is null then
        return query select false, 0::numeric, 0::numeric, 0::numeric, 'sin_billetera'::text;
        return;
    end if;

    select b.saldo_actual into v_saldo
      from public.billeteras_puntos b
     where b.id = v_billetera;

    -- I101 · misma base que I73
    v_base := coalesce(v_turno.price, 0) + coalesce(v_turno.descuento_puntos, 0);
    v_tope_calc := floor(v_base * c_tope);

    if coalesce(v_saldo, 0) < p_puntos then
        return query select false, 0::numeric, coalesce(v_saldo, 0),
                            v_tope_calc, 'saldo_insuficiente'::text;
        return;
    end if;

    if p_puntos > v_tope_calc then
        return query select false, v_tope_calc, coalesce(v_saldo, 0),
                            v_tope_calc, 'supera_tope'::text;
        return;
    end if;

    select coalesce(sum(abs(m.monto)), 0) into v_ya
      from public.movimientos_puntos m
     where m.turno_id = p_turno_id
       and m.tipo     = 'canjeado';

    if v_ya > 0 then
        return query select false, v_ya, coalesce(v_saldo, 0),
                            v_tope_calc, 'ya_canjeado'::text;
        return;
    end if;

    insert into public.movimientos_puntos (billetera_id, tipo, monto, motivo, turno_id)
    values (v_billetera, 'canjeado', -p_puntos,
            'Canje en turno #' || p_turno_id || ' (portal cliente)', p_turno_id);

    -- I101 · contrato I73: valor EXACTO, no acumulativo
    update public.turnos t
       set descuento_puntos = p_puntos
     where t.id = p_turno_id;

    perform public.recalcular_saldo_puntos(v_billetera);

    return query select true, p_puntos, coalesce(v_saldo, 0) - p_puntos,
                        v_tope_calc, 'canjeado'::text;
end
$i101_canje_cli$;

revoke all on function public.cliente_canjear_puntos(bigint, numeric) from public, anon;
grant execute on function public.cliente_canjear_puntos(bigint, numeric) to authenticated;

comment on function public.cliente_canjear_puntos(bigint, numeric) is
    'I101: canje desde el portal con tope del 30% sobre price + descuento_puntos '
    'y descuento_puntos exacto (alineado con I73).';


-- ----------------------------------------------------------------------------
-- 7 · DOCUMENTACIÓN DE COLUMNAS
-- ----------------------------------------------------------------------------
comment on column public.turnos.precio_lista is
    'I101: precio de catálogo al crear el turno. Snapshot inmutable (solo admin lo edita).';
comment on column public.turnos.precio_tipo is
    'I101: lista | amiga | promo | ajuste. Clasifica por qué el precio difiere de la lista.';
comment on column public.turnos.precio_motivo is
    'I101: nota del ajuste de precio (máx. 200 caracteres). Obligatoria si precio_tipo = ajuste.';
comment on column public.turnos.precio_actualizado_por is
    'I101: auth.uid() del último cambio de precio.';
comment on column public.turnos.precio_actualizado_en is
    'I101: timestamp del último cambio de precio.';


notify pgrst, 'reload schema';

commit;


-- ============================================================================
-- VERIFICACIÓN · correr después del COMMIT (resultados esperados a la derecha)
-- ============================================================================

-- V1 · las columnas existen (esperado: 5 filas)
select column_name, data_type, column_default, is_nullable
  from information_schema.columns
 where table_schema = 'public'
   and table_name   = 'turnos'
   and column_name in ('precio_lista', 'precio_tipo', 'precio_motivo',
                       'precio_actualizado_por', 'precio_actualizado_en')
 order by column_name;

-- V2 · backfill correcto (esperado: 0)
select count(*) as filas_sin_backfill
  from public.turnos
 where precio_lista = 0
   and coalesce(price, 0) > 0;

-- V3 · filas legacy que violan sena <= price (esperado: 0)
--      Si devuelve filas, corregilas a mano ANTES de usar esos turnos.
select id, price, sena, status
  from public.turnos
 where coalesce(sena, 0) > coalesce(price, 0)
 order by id;

-- V4 · trigger instalado (esperado: 1 fila)
select tgname, tgenabled
  from pg_trigger
 where tgname = 'trg_turno_precio_guard';

-- V5 · constraints activas (esperado: 3 filas)
select conname, pg_get_constraintdef(oid) as definicion
  from pg_constraint
 where conrelid = 'public.turnos'::regclass
   and conname in ('turnos_precio_tipo_check',
                   'turnos_precio_no_negativo_check',
                   'turnos_precio_motivo_check')
 order by conname;

-- V6 · RPC I82 alineadas (esperado: 2 filas)
select proname
  from pg_proc
 where pronamespace = 'public'::regnamespace
   and proname in ('cliente_saldo_puntos_turno', 'cliente_canjear_puntos')
 order by proname;

-- V7 · nuevo KPI de descuentos otorgados (informativo)
select count(*) filter (where precio_tipo <> 'lista')                        as turnos_con_ajuste,
       coalesce(sum(precio_lista - (price + descuento_puntos)), 0)           as descuento_neto_total,
       coalesce(sum(case when precio_tipo = 'amiga' then 1 else 0 end), 0)   as amiga,
       coalesce(sum(case when precio_tipo = 'promo' then 1 else 0 end), 0)   as promo,
       coalesce(sum(case when precio_tipo = 'ajuste' then 1 else 0 end), 0)  as ajuste
  from public.turnos
 where lower(status) in ('completed', 'realizado');

-- V8 · pruebas negativas del guard (descomentar de a una, con un id real)
--
-- (a) precio en turno cerrado  → debe fallar: turno_cerrado_no_editable
-- update public.turnos set price = 1 where id = <ID_COMPLETED>;
--
-- (b) seña mayor al precio     → debe fallar: sena_mayor_que_precio
-- update public.turnos set sena = price + 1000 where id = <ID_ABIERTO>;
--
-- (c) ajuste sin motivo        → debe fallar: motivo_requerido_para_ajuste
-- update public.turnos set price = price - 500, precio_tipo = 'ajuste',
--        precio_motivo = null where id = <ID_ABIERTO>;
--
-- (d) ajuste con motivo        → debe funcionar
-- update public.turnos set price = price - 500, precio_tipo = 'ajuste',
--        precio_motivo = 'Precio de amiga' where id = <ID_ABIERTO>;
-- select id, precio_lista, price, precio_tipo, precio_motivo,
--        precio_actualizado_en from public.turnos where id = <ID_ABIERTO>;

-- ============================================================================
-- ROLLBACK (solo si hiciera falta revertir TODO)
-- ----------------------------------------------------------------------------
-- begin;
-- drop trigger if exists trg_turno_precio_guard on public.turnos;
-- drop function if exists public.trg_turno_precio_guard();
-- drop index if exists public.turnos_salon_precio_tipo_idx;
-- alter table public.turnos
--     drop constraint if exists turnos_precio_tipo_check,
--     drop constraint if exists turnos_precio_no_negativo_check,
--     drop constraint if exists turnos_precio_motivo_check,
--     drop column if exists precio_lista,
--     drop column if exists precio_tipo,
--     drop column if exists precio_motivo,
--     drop column if exists precio_actualizado_por,
--     drop column if exists precio_actualizado_en;
-- -- (las RPC de I82 se pueden volver a correr desde i82_canje_cliente_rpc.sql)
-- commit;
-- ============================================================================
