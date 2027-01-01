-- Puissance 4 a distance (page puissance-4/).
--
-- Comme le Secret Santa, la page n'a pas de compte : elle parle a Supabase avec
-- la seule cle publiable. La table a la RLS active et AUCUNE politique, donc
-- personne ne la lit ni ne l'ecrit directement : tout passe par les fonctions
-- puissance4_*, qui ne touchent qu'a cette table.
--
-- Un duel = une ligne = un lien (code de 10 caracteres au hasard). Il garde les
-- deux prenoms, le compte des victoires et la partie en cours. Le score est
-- donc sur le serveur, pas dans le telephone : le navigateur de WhatsApp oublie
-- son stockage d'une ouverture a l'autre. Consequence assumee : qui a le lien
-- peut jouer a la place d'un des deux joueurs en touchant son prenom.
--
-- Les regles sont verifiees ICI : a qui le tour, colonne pleine, quatre pions
-- alignes, grille pleine. La partie est gardee comme la suite des colonnes
-- jouees ("3342..."), d'ou se deduisent la grille et le joueur dont c'est le tour.

create table public.puissance4_duels (
  code text primary key,
  name1 text not null check (char_length(name1) between 1 and 20),
  name2 text check (char_length(name2) between 1 and 20),
  wins1 integer not null default 0,
  wins2 integer not null default 0,
  draws integer not null default 0,
  round integer not null default 1,
  -- Joueur qui ouvre la partie en cours : au hasard la premiere fois, puis
  -- chacun son tour.
  starter smallint not null check (starter in (1, 2)),
  moves text not null default '' check (moves ~ '^[0-6]{0,42}$'),
  -- null : en cours ; 0 : match nul ; 1 ou 2 : vainqueur.
  winner smallint check (winner in (0, 1, 2)),
  -- Suite de coups de la partie precedente : si l'adversaire relance avant que
  -- mon telephone ait vu le dernier coup, la page peut encore me le montrer.
  previous_moves text not null default '',
  previous_starter smallint,
  version integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.puissance4_duels enable row level security;
revoke all on public.puissance4_duels from public, anon, authenticated;

create or replace function public.puissance4_json(d public.puissance4_duels)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object(
    'code', d.code, 'names', jsonb_build_array(d.name1, d.name2),
    'wins', jsonb_build_array(d.wins1, d.wins2), 'draws', d.draws,
    'round', d.round, 'starter', d.starter, 'moves', d.moves, 'winner', d.winner,
    'previousMoves', d.previous_moves, 'previousStarter', d.previous_starter,
    'version', d.version
  );
$$;

create or replace function public.puissance4_clean_name(p_name text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_name text := regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g');
begin
  if v_name = '' or char_length(v_name) > 20 then
    raise exception 'Prénom invalide (20 caractères maximum)' using errcode = '22023';
  end if;
  return v_name;
end;
$$;

-- Le dernier coup de la suite aligne-t-il quatre pions (ou plus) ?
create or replace function public.puissance4_last_move_wins(p_moves text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_grid integer[] := array_fill(0, array[42]); -- case = colonne + 7 * rangee + 1
  v_height integer[] := array_fill(0, array[7]);
  v_dx integer[] := array[1, 0, 1, 1];
  v_dy integer[] := array[0, 1, 1, -1];
  v_col integer;
  v_row integer;
  v_who integer;
  v_count integer;
  x integer;
  y integer;
  i integer;
  d integer;
  s integer;
begin
  if p_moves = '' then return false; end if;
  for i in 1..length(p_moves) loop
    v_col := substr(p_moves, i, 1)::integer;
    v_row := v_height[v_col + 1];
    v_who := 1 + (i - 1) % 2;
    v_grid[v_col + 7 * v_row + 1] := v_who;
    v_height[v_col + 1] := v_row + 1;
  end loop;
  for d in 1..4 loop
    v_count := 1;
    foreach s in array array[1, -1] loop
      x := v_col + s * v_dx[d];
      y := v_row + s * v_dy[d];
      while x between 0 and 6 and y between 0 and 5 loop
        exit when v_grid[x + 7 * y + 1] <> v_who;
        v_count := v_count + 1;
        x := x + s * v_dx[d];
        y := y + s * v_dy[d];
      end loop;
    end loop;
    if v_count >= 4 then return true; end if;
  end loop;
  return false;
end;
$$;

-- Ouvrir un duel : l'appelant est le joueur 1 (rouge).
create or replace function public.puissance4_create(p_name text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_name text := public.puissance4_clean_name(p_name);
  v public.puissance4_duels;
begin
  -- Menage : duels que personne n'a rejoints, et duels oublies depuis un an.
  delete from public.puissance4_duels
  where (name2 is null and updated_at < now() - interval '30 days')
     or updated_at < now() - interval '1 year';
  if (select count(*) from public.puissance4_duels) >= 5000 then
    raise exception 'Trop de duels ouverts, réessaie plus tard' using errcode = '54000';
  end if;
  insert into public.puissance4_duels (code, name1, starter)
  values (
    substr(encode(extensions.gen_random_bytes(8), 'hex'), 1, 10),
    v_name,
    1 + get_byte(extensions.gen_random_bytes(1), 0) % 2
  )
  returning * into v;
  return public.puissance4_json(v);
end;
$$;

-- Prendre la seconde place (joueur 2, jaune).
create or replace function public.puissance4_join(p_code text, p_name text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_name text := public.puissance4_clean_name(p_name);
  v public.puissance4_duels;
begin
  select * into v from public.puissance4_duels where code = p_code for update;
  if not found then
    raise exception 'Duel introuvable' using errcode = 'P0002';
  end if;
  if v.name2 is not null then
    raise exception 'Ce duel a déjà ses deux joueurs' using errcode = '55000';
  end if;
  if lower(v.name1) = lower(v_name) then
    raise exception 'Ce prénom est déjà pris par ton adversaire' using errcode = '23505';
  end if;
  update public.puissance4_duels
  set name2 = v_name, version = version + 1, updated_at = now()
  where code = p_code returning * into v;
  return public.puissance4_json(v);
end;
$$;

-- Etat du duel ; null si rien n'a change depuis la version deja connue.
create or replace function public.puissance4_state(p_code text, p_version integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v public.puissance4_duels;
begin
  select * into v from public.puissance4_duels where code = p_code;
  if not found then
    raise exception 'Duel introuvable' using errcode = 'P0002';
  end if;
  if v.version = p_version then return null; end if;
  return public.puissance4_json(v);
end;
$$;

-- Jouer. p_round et p_index (nombre de pions deja poses) disent quel coup
-- l'appelant croit jouer : un envoi repete apres une coupure ne joue pas deux fois.
create or replace function public.puissance4_play(
  p_code text, p_player integer, p_round integer, p_index integer, p_column integer
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.puissance4_duels;
  v_turn integer;
  v_moves text;
  v_winner smallint;
begin
  select * into v from public.puissance4_duels where code = p_code for update;
  if not found then
    raise exception 'Duel introuvable' using errcode = 'P0002';
  end if;
  if p_player is null or p_player not in (1, 2) or p_column is null or p_column not between 0 and 6 then
    raise exception 'Coup invalide' using errcode = '22023';
  end if;
  -- Coup d'une autre partie ou deja enregistre : on renvoie l'etat reel.
  if p_round is distinct from v.round or p_index is distinct from length(v.moves) then
    return public.puissance4_json(v);
  end if;
  if v.name2 is null then
    raise exception 'Ton adversaire n''est pas encore là' using errcode = '55000';
  end if;
  if v.winner is not null then
    raise exception 'La partie est terminée' using errcode = '55000';
  end if;
  v_turn := case when length(v.moves) % 2 = 0 then v.starter else 3 - v.starter end;
  if v_turn <> p_player then
    raise exception 'Ce n''est pas ton tour' using errcode = '55000';
  end if;
  if length(v.moves) - length(replace(v.moves, p_column::text, '')) >= 6 then
    raise exception 'Cette colonne est pleine' using errcode = '22023';
  end if;

  v_moves := v.moves || p_column::text;
  if public.puissance4_last_move_wins(v_moves) then
    v_winner := p_player;
  elsif length(v_moves) = 42 then
    v_winner := 0;
  end if;

  update public.puissance4_duels set
    moves = v_moves,
    winner = v_winner,
    wins1 = wins1 + case when v_winner = 1 then 1 else 0 end,
    wins2 = wins2 + case when v_winner = 2 then 1 else 0 end,
    draws = draws + case when v_winner = 0 then 1 else 0 end,
    version = version + 1,
    updated_at = now()
  where code = p_code returning * into v;
  return public.puissance4_json(v);
end;
$$;

-- Rejouer : un seul des deux suffit. Si les deux appuient, le second appel
-- arrive avec un numero de partie depasse et ne relance rien.
create or replace function public.puissance4_rematch(p_code text, p_round integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.puissance4_duels;
begin
  select * into v from public.puissance4_duels where code = p_code for update;
  if not found then
    raise exception 'Duel introuvable' using errcode = 'P0002';
  end if;
  if v.winner is not null and v.round = p_round then
    update public.puissance4_duels set
      previous_moves = moves,
      previous_starter = starter,
      round = round + 1,
      starter = 3 - starter,
      moves = '',
      winner = null,
      version = version + 1,
      updated_at = now()
    where code = p_code returning * into v;
  end if;
  return public.puissance4_json(v);
end;
$$;

revoke all on function public.puissance4_json(public.puissance4_duels) from public, anon, authenticated;
revoke all on function public.puissance4_clean_name(text) from public, anon, authenticated;
revoke all on function public.puissance4_last_move_wins(text) from public, anon, authenticated;
revoke all on function public.puissance4_create(text) from public;
revoke all on function public.puissance4_join(text, text) from public;
revoke all on function public.puissance4_state(text, integer) from public;
revoke all on function public.puissance4_play(text, integer, integer, integer, integer) from public;
revoke all on function public.puissance4_rematch(text, integer) from public;

grant execute on function public.puissance4_create(text) to anon, authenticated;
grant execute on function public.puissance4_join(text, text) to anon, authenticated;
grant execute on function public.puissance4_state(text, integer) to anon, authenticated;
grant execute on function public.puissance4_play(text, integer, integer, integer, integer) to anon, authenticated;
grant execute on function public.puissance4_rematch(text, integer) to anon, authenticated;
