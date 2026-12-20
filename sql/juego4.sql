-- Juego 4 en línea (familiar). Tablas aparte con prefijo juego4_, sin relación con Cobra.
-- Acceso solo por funciones (RPC); las tablas no se pueden leer directo desde la app.

create table if not exists public.juego4_jugadores (
  id uuid primary key default gen_random_uuid(),
  clave uuid not null default gen_random_uuid(),
  nombre text not null,
  codigo text not null unique,
  creado timestamptz not null default now(),
  visto timestamptz not null default now()
);

create table if not exists public.juego4_amigos (
  jugador uuid not null references public.juego4_jugadores(id) on delete cascade,
  amigo uuid not null references public.juego4_jugadores(id) on delete cascade,
  creado timestamptz not null default now(),
  primary key (jugador, amigo)
);

create table if not exists public.juego4_partidas (
  id uuid primary key default gen_random_uuid(),
  rojo uuid not null references public.juego4_jugadores(id) on delete cascade,
  amarillo uuid not null references public.juego4_jugadores(id) on delete cascade,
  tablero text not null default repeat('0', 42),
  turno smallint not null default 1,
  estado text not null default 'jugando',
  ganadoras int[] not null default '{}',
  ultima int,
  movimientos int not null default 0,
  creado timestamptz not null default now(),
  actualizado timestamptz not null default now()
);
create index if not exists juego4_partidas_rojo on public.juego4_partidas(rojo);
create index if not exists juego4_partidas_amarillo on public.juego4_partidas(amarillo);

alter table public.juego4_jugadores enable row level security;
alter table public.juego4_amigos enable row level security;
alter table public.juego4_partidas enable row level security;
revoke all on public.juego4_jugadores, public.juego4_amigos, public.juego4_partidas from anon, authenticated;

-- Quién soy, a partir de la clave secreta guardada en el teléfono
create or replace function public.juego4_quien(p_clave uuid) returns uuid
language sql security definer set search_path = public as $$
  select id from juego4_jugadores where clave = p_clave
$$;

create or replace function public.juego4_registrar(p_nombre text)
returns json language plpgsql security definer set search_path = public as $$
declare v_codigo text; v_j juego4_jugadores;
begin
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Escribe tu nombre'; end if;
  loop
    select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random()*31)::int, 1), '') into v_codigo
      from generate_series(1, 5);
    exit when not exists (select 1 from juego4_jugadores where codigo = v_codigo);
  end loop;
  insert into juego4_jugadores(nombre, codigo) values (left(trim(p_nombre), 24), v_codigo) returning * into v_j;
  return json_build_object('id', v_j.id, 'clave', v_j.clave, 'nombre', v_j.nombre, 'codigo', v_j.codigo);
end $$;

create or replace function public.juego4_yo(p_clave uuid)
returns json language plpgsql security definer set search_path = public as $$
declare v_id uuid := juego4_quien(p_clave); v_j juego4_jugadores;
begin
  if v_id is null then raise exception 'sin_cuenta'; end if;
  update juego4_jugadores set visto = now() where id = v_id returning * into v_j;
  return json_build_object(
    'id', v_j.id, 'nombre', v_j.nombre, 'codigo', v_j.codigo,
    'amigos', coalesce((
      select json_agg(json_build_object('id', j.id, 'nombre', j.nombre,
        'enLinea', j.visto > now() - interval '30 seconds',
        'ganados', (select count(*) from juego4_partidas p where ((p.rojo = v_id and p.amarillo = j.id and p.estado = 'gano_1') or (p.amarillo = v_id and p.rojo = j.id and p.estado = 'gano_2'))),
        'perdidos', (select count(*) from juego4_partidas p where ((p.rojo = v_id and p.amarillo = j.id and p.estado = 'gano_2') or (p.amarillo = v_id and p.rojo = j.id and p.estado = 'gano_1'))),
        'empates', (select count(*) from juego4_partidas p where ((p.rojo = v_id and p.amarillo = j.id) or (p.amarillo = v_id and p.rojo = j.id)) and p.estado = 'empate')
      ) order by j.nombre)
      from juego4_amigos a join juego4_jugadores j on j.id = a.amigo where a.jugador = v_id), '[]'::json),
    'partidas', coalesce((
      select json_agg(x order by x->>'actualizado' desc) from (
        select json_build_object('id', p.id, 'estado', p.estado, 'actualizado', p.actualizado,
          'rival', case when p.rojo = v_id then ja.nombre else jr.nombre end,
          'miTurno', p.estado = 'jugando' and ((p.turno = 1 and p.rojo = v_id) or (p.turno = 2 and p.amarillo = v_id))) as x
        from juego4_partidas p
        join juego4_jugadores jr on jr.id = p.rojo
        join juego4_jugadores ja on ja.id = p.amarillo
        where (p.rojo = v_id or p.amarillo = v_id) and (p.estado = 'jugando' or p.actualizado > now() - interval '1 day')
        order by p.actualizado desc limit 15) s), '[]'::json)
  );
end $$;

create or replace function public.juego4_agregar_amigo(p_clave uuid, p_codigo text)
returns json language plpgsql security definer set search_path = public as $$
declare v_id uuid := juego4_quien(p_clave); v_amigo juego4_jugadores;
begin
  if v_id is null then raise exception 'sin_cuenta'; end if;
  select * into v_amigo from juego4_jugadores where codigo = upper(trim(p_codigo));
  if v_amigo.id is null then raise exception 'No existe nadie con ese código'; end if;
  if v_amigo.id = v_id then raise exception 'Ese es tu propio código'; end if;
  insert into juego4_amigos(jugador, amigo) values (v_id, v_amigo.id), (v_amigo.id, v_id) on conflict do nothing;
  return json_build_object('id', v_amigo.id, 'nombre', v_amigo.nombre);
end $$;

create or replace function public.juego4_retar(p_clave uuid, p_amigo uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid := juego4_quien(p_clave); v_p uuid; v_ultima juego4_partidas;
begin
  if v_id is null then raise exception 'sin_cuenta'; end if;
  if not exists (select 1 from juego4_amigos where jugador = v_id and amigo = p_amigo) then raise exception 'Primero agrégalo como amigo'; end if;
  select id into v_p from juego4_partidas
   where estado = 'jugando' and ((rojo = v_id and amarillo = p_amigo) or (rojo = p_amigo and amarillo = v_id))
   order by actualizado desc limit 1;
  if v_p is not null then return v_p; end if;
  -- Se turnan quién empieza: el que no empezó la última vez arranca con rojo
  select * into v_ultima from juego4_partidas
   where (rojo = v_id and amarillo = p_amigo) or (rojo = p_amigo and amarillo = v_id)
   order by creado desc limit 1;
  if v_ultima.id is not null and v_ultima.rojo = v_id then
    insert into juego4_partidas(rojo, amarillo) values (p_amigo, v_id) returning id into v_p;
  else
    insert into juego4_partidas(rojo, amarillo) values (v_id, p_amigo) returning id into v_p;
  end if;
  return v_p;
end $$;

create or replace function public.juego4_estado(v_id uuid, p_partida uuid)
returns json language sql security definer set search_path = public as $$
  select json_build_object('id', p.id, 'tablero', p.tablero, 'turno', p.turno, 'estado', p.estado,
    'ganadoras', p.ganadoras, 'ultima', p.ultima, 'movimientos', p.movimientos,
    'rojo', json_build_object('id', jr.id, 'nombre', jr.nombre),
    'amarillo', json_build_object('id', ja.id, 'nombre', ja.nombre),
    'yo', case when p.rojo = v_id then 1 else 2 end,
    'rivalEnLinea', case when p.rojo = v_id then ja.visto else jr.visto end > now() - interval '30 seconds',
    'marcador', (select json_build_object(
        'rojo', count(*) filter (where (q.rojo = p.rojo and q.estado = 'gano_1') or (q.amarillo = p.rojo and q.estado = 'gano_2')),
        'amarillo', count(*) filter (where (q.rojo = p.amarillo and q.estado = 'gano_1') or (q.amarillo = p.amarillo and q.estado = 'gano_2')),
        'empates', count(*) filter (where q.estado = 'empate'))
      from juego4_partidas q
      where (q.rojo = p.rojo and q.amarillo = p.amarillo) or (q.rojo = p.amarillo and q.amarillo = p.rojo)))
  from juego4_partidas p
  join juego4_jugadores jr on jr.id = p.rojo
  join juego4_jugadores ja on ja.id = p.amarillo
  where p.id = p_partida and (p.rojo = v_id or p.amarillo = v_id)
$$;
revoke all on function public.juego4_estado(uuid, uuid) from public, anon, authenticated;
revoke all on function public.juego4_quien(uuid) from public, anon, authenticated;

create or replace function public.juego4_partida(p_clave uuid, p_partida uuid)
returns json language plpgsql security definer set search_path = public as $$
declare v_id uuid := juego4_quien(p_clave); v json;
begin
  if v_id is null then raise exception 'sin_cuenta'; end if;
  update juego4_jugadores set visto = now() where id = v_id;
  v := juego4_estado(v_id, p_partida);
  if v is null then raise exception 'Partida no encontrada'; end if;
  return v;
end $$;

create or replace function public.juego4_jugar(p_clave uuid, p_partida uuid, p_columna int)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := juego4_quien(p_clave); p juego4_partidas; v_yo int; v_fila int := -1; v_idx int;
  b text[]; r int; c int; dr int; dc int; k int; v_linea int[]; d int[][] := array[[0,1],[1,0],[1,1],[1,-1]]; i int;
  v_tab text;
begin
  if v_id is null then raise exception 'sin_cuenta'; end if;
  select * into p from juego4_partidas where id = p_partida for update;
  if p.id is null or (p.rojo <> v_id and p.amarillo <> v_id) then raise exception 'Partida no encontrada'; end if;
  if p.estado <> 'jugando' then raise exception 'La partida ya terminó'; end if;
  v_yo := case when p.rojo = v_id then 1 else 2 end;
  if p.turno <> v_yo then raise exception 'Espera tu turno'; end if;
  update juego4_jugadores set visto = now() where id = v_id;
  if p_columna < 0 or p_columna > 6 then raise exception 'Columna inválida'; end if;
  b := string_to_array(p.tablero, null);
  for r in reverse 5..0 loop
    if b[r*7 + p_columna + 1] = '0' then v_fila := r; exit; end if;
  end loop;
  if v_fila < 0 then raise exception 'Esa columna está llena'; end if;
  v_idx := v_fila*7 + p_columna;
  b[v_idx + 1] := v_yo::text;
  v_tab := array_to_string(b, '');
  p.estado := 'jugando';
  -- ¿Ganó? revisa las 4 direcciones desde la ficha nueva
  for i in 1..4 loop
    dr := d[i][1]; dc := d[i][2];
    v_linea := array[v_idx];
    for k in 1..3 loop
      r := v_fila + dr*k; c := p_columna + dc*k;
      exit when r < 0 or r > 5 or c < 0 or c > 6 or b[r*7+c+1] <> v_yo::text;
      v_linea := v_linea || (r*7+c);
    end loop;
    for k in 1..3 loop
      r := v_fila - dr*k; c := p_columna - dc*k;
      exit when r < 0 or r > 5 or c < 0 or c > 6 or b[r*7+c+1] <> v_yo::text;
      v_linea := v_linea || (r*7+c);
    end loop;
    if array_length(v_linea, 1) >= 4 then
      p.estado := 'gano_' || v_yo; p.ganadoras := v_linea; exit;
    end if;
  end loop;
  if p.estado = 'jugando' and position('0' in v_tab) = 0 then p.estado := 'empate'; end if;
  update juego4_partidas set tablero = v_tab, turno = case when v_yo = 1 then 2 else 1 end,
    estado = p.estado, ganadoras = p.ganadoras, ultima = v_idx, movimientos = movimientos + 1, actualizado = now()
   where id = p_partida;
  return juego4_estado(v_id, p_partida);
end $$;

create or replace function public.juego4_cambiar_nombre(p_clave uuid, p_nombre text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Escribe tu nombre'; end if;
  update juego4_jugadores set nombre = left(trim(p_nombre), 24) where clave = p_clave;
end $$;

grant execute on function public.juego4_registrar(text) to anon;
grant execute on function public.juego4_yo(uuid) to anon;
grant execute on function public.juego4_agregar_amigo(uuid, text) to anon;
grant execute on function public.juego4_retar(uuid, uuid) to anon;
grant execute on function public.juego4_partida(uuid, uuid) to anon;
grant execute on function public.juego4_jugar(uuid, uuid, int) to anon;
grant execute on function public.juego4_cambiar_nombre(uuid, text) to anon;

-- Registro de diagnóstico del sonido (para revisar celulares donde no suena)
create table if not exists public.juego4_diag (
  id bigserial primary key,
  jugador uuid references public.juego4_jugadores(id) on delete cascade,
  datos jsonb not null,
  creado timestamptz not null default now()
);
alter table public.juego4_diag enable row level security;
revoke all on public.juego4_diag from anon, authenticated;
create or replace function public.juego4_diag(p_clave uuid, p_datos jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if length(p_datos::text) > 4000 then return; end if;
  insert into juego4_diag(jugador, datos) values (juego4_quien(p_clave), p_datos);
  delete from juego4_diag where creado < now() - interval '14 days';
end $$;
grant execute on function public.juego4_diag(uuid, jsonb) to anon;
