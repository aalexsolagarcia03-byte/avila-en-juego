-- Ávila en Juego: base de datos (versión 1)
-- Se pega entero en Supabase > SQL Editor > Run. Se puede ejecutar más de una vez sin borrar datos.
-- Nadie toca las tablas directamente: la app solo puede usar las funciones de abajo.

create table if not exists public.perfiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nombre text not null check (char_length(nombre) between 1 and 24),
  creado timestamptz not null default now()
);
create table if not exists public.partidos (
  id uuid primary key default gen_random_uuid(),
  deporte text not null check (deporte in ('futsal','padel','basket','tenis','voley','correr','senior','adaptado')),
  instalacion text not null check (instalacion in ('norte','antonio','cum','t88','sur')),
  empieza timestamptz not null,
  plazas int not null check (plazas between 2 and 30),
  nivel int not null default 0 check (nivel between 0 and 3),
  nota text not null default '' check (char_length(nota) <= 240),
  con_tecnico boolean not null default false,
  organizador uuid references public.perfiles(id) on delete set null,
  creado timestamptz not null default now()
);
create table if not exists public.apuntados (
  partido uuid not null references public.partidos(id) on delete cascade,
  jugador uuid not null references public.perfiles(id) on delete cascade,
  desde timestamptz not null default now(),
  jugo boolean,
  primary key (partido, jugador)
);
create index if not exists partidos_empieza on public.partidos(empieza);
create index if not exists partidos_organizador on public.partidos(organizador);
create index if not exists apuntados_jugador on public.apuntados(jugador);

alter table public.perfiles enable row level security;
alter table public.partidos enable row level security;
alter table public.apuntados enable row level security;
revoke all on public.perfiles, public.partidos, public.apuntados from public, anon, authenticated;

-- Quién soy. Falla si no se ha entrado o si falta el nombre.
create or replace function public.mi_id() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare yo uuid := auth.uid();
begin
  if yo is null then raise exception 'SIN_SESION'; end if;
  if not exists (select 1 from public.perfiles where id = yo) then raise exception 'SIN_NOMBRE'; end if;
  return yo;
end $$;

-- Todo lo que la app enseña, en una sola llamada. Sin sesión no salen nombres de personas.
create or replace function public.tablero() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'nombre', (select nombre from public.perfiles where id = auth.uid()),
    'partidos', coalesce((select jsonb_agg(x.j order by x.empieza) from (
      select p.empieza, jsonb_build_object(
        'id', p.id, 'dep', p.deporte, 'inst', p.instalacion,
        't', (extract(epoch from p.empieza) * 1000)::bigint,
        'plazas', p.plazas, 'niv', p.nivel, 'nota', p.nota, 'tec', p.con_tecnico,
        'mio', coalesce(p.organizador = auth.uid(), false),
        'yo', yo.jugador is not null, 'jugo', yo.jugo,
        'n', (select count(*) from public.apuntados a where a.partido = p.id),
        'org', case when auth.uid() is not null then (select nombre from public.perfiles where id = p.organizador) end,
        'jug', case when auth.uid() is not null then coalesce((
            select jsonb_agg(f.nombre order by a.desde) from public.apuntados a join public.perfiles f on f.id = a.jugador
            where a.partido = p.id and a.jugador <> auth.uid()), '[]'::jsonb) else '[]'::jsonb end
      ) as j
      from public.partidos p
      left join public.apuntados yo on yo.partido = p.id and yo.jugador = auth.uid()
      where p.empieza > now() or yo.jugador is not null
      order by p.empieza desc limit 500
    ) x), '[]'::jsonb));
$$;

create or replace function public.poner_nombre(nuevo text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'SIN_SESION'; end if;
  nuevo := btrim(regexp_replace(coalesce(nuevo, ''), '\s+', ' ', 'g'));
  if char_length(nuevo) not between 1 and 24 then raise exception 'NOMBRE_NO_VALIDO'; end if;
  insert into public.perfiles(id, nombre) values (auth.uid(), nuevo)
  on conflict (id) do update set nombre = excluded.nombre;
end $$;

-- "for update" bloquea el partido: dos personas nunca pueden ocupar la misma plaza.
create or replace function public.unirse(cual uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare yo uuid := public.mi_id(); p public.partidos;
begin
  select * into p from public.partidos where id = cual for update;
  if not found then raise exception 'NO_EXISTE'; end if;
  if p.empieza <= now() then raise exception 'YA_EMPEZO'; end if;
  if exists (select 1 from public.apuntados where partido = cual and jugador = yo) then return; end if;
  if (select count(*) from public.apuntados where partido = cual) >= p.plazas then raise exception 'COMPLETO'; end if;
  insert into public.apuntados(partido, jugador) values (cual, yo);
end $$;

create or replace function public.salir(cual uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare yo uuid := public.mi_id(); p public.partidos;
begin
  select * into p from public.partidos where id = cual for update;
  if not found then return; end if;
  if p.empieza <= now() then raise exception 'YA_EMPEZO'; end if;
  if p.organizador = yo then raise exception 'ERES_ORGANIZADOR'; end if;
  delete from public.apuntados where partido = cual and jugador = yo;
end $$;

create or replace function public.crear_partido(deporte text, instalacion text, empieza timestamptz, plazas int, nivel int, nota text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare yo uuid := public.mi_id(); nuevo uuid;
begin
  if deporte in ('senior','adaptado') then raise exception 'SOLO_TECNICOS'; end if;
  if empieza <= now() or empieza > now() + interval '90 days' then raise exception 'FECHA_NO_VALIDA'; end if;
  -- el perfil se bloquea para que el límite valga también con peticiones a la vez
  perform 1 from public.perfiles f where f.id = yo for update;
  if (select count(*) from public.partidos p where p.organizador = yo and p.empieza > now()) >= 10 then raise exception 'DEMASIADOS'; end if;
  insert into public.partidos(deporte, instalacion, empieza, plazas, nivel, nota, organizador)
  values (crear_partido.deporte, crear_partido.instalacion, crear_partido.empieza, crear_partido.plazas, crear_partido.nivel, btrim(coalesce(crear_partido.nota, '')), yo)
  returning id into nuevo;
  insert into public.apuntados(partido, jugador) values (nuevo, yo);
  return nuevo;
end $$;

create or replace function public.anular_partido(cual uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare yo uuid := public.mi_id();
begin
  delete from public.partidos where id = cual and organizador = yo and empieza > now();
  if not found then raise exception 'NO_PERMITIDO'; end if;
end $$;

create or replace function public.confirmar(cual uuid, si boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare yo uuid := public.mi_id();
begin
  if si is null then raise exception 'NO_PERMITIDO'; end if;
  update public.apuntados a set jugo = si from public.partidos p
  where a.partido = cual and a.jugador = yo and a.jugo is null and p.id = cual and p.empieza <= now();
  if not found then raise exception 'NO_PERMITIDO'; end if;
end $$;

-- Derecho de supresión: borra la cuenta, el nombre, las inscripciones y los partidos futuros que organiza.
create or replace function public.borrar_mi_cuenta() returns void
language plpgsql security definer set search_path = '' as $$
declare yo uuid := auth.uid();
begin
  if yo is null then raise exception 'SIN_SESION'; end if;
  delete from public.partidos where organizador = yo and empieza > now();
  update public.partidos set nota = '' where organizador = yo;
  delete from auth.users where id = yo;
end $$;

-- Permisos: ver el tablero, cualquiera. Lo demás, solo quien ha entrado.
revoke all on function public.mi_id(), public.tablero(), public.poner_nombre(text), public.unirse(uuid), public.salir(uuid),
  public.crear_partido(text,text,timestamptz,int,int,text), public.anular_partido(uuid), public.confirmar(uuid,boolean), public.borrar_mi_cuenta()
  from public, anon, authenticated;
grant execute on function public.tablero() to anon, authenticated;
grant execute on function public.poner_nombre(text), public.unirse(uuid), public.salir(uuid),
  public.crear_partido(text,text,timestamptz,int,int,text), public.anular_partido(uuid), public.confirmar(uuid,boolean), public.borrar_mi_cuenta()
  to authenticated;
