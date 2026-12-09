-- Secret Santa entre amis (page secret-santa/).
--
-- Les amis n'ont pas de compte Atlas : la page parle a Supabase avec la seule
-- cle publiable, donc en role anon. Les deux tables ci-dessous ont la RLS
-- active et AUCUNE politique : ni anon ni authenticated ne peuvent les lire ou
-- les ecrire directement. Tout passe par les fonctions secret_santa_*, en
-- security definer, qui ne renvoient jamais plus que ce que l'appelant a le
-- droit de voir.
--
-- Un seul groupe, code 'noel', cree par cette migration (la page l'utilise
-- en dur). Qui voit quoi :
--   - Tout le monde voit la liste des PRENOMS inscrits et leur nombre.
--     Jamais les attributions.
--   - Chaque inscrit recoit a l'inscription un jeton personnel, garde sur son
--     telephone. Seul ce jeton permet de lire LA personne qu'il a tiree.
--   - Le premier inscrit qui appuie sur "Tirer" declenche le tirage de TOUT
--     le groupe (les inscriptions se ferment alors) ; chacun ne recoit que
--     son propre resultat.
--   - Les jetons ne sont stockes qu'en empreinte sha256 : meme une lecture de
--     la table ne permet pas de se faire passer pour quelqu'un.
-- Seul le proprietaire de la base, dans le SQL Editor, pourrait relier les
-- lignes entre elles (colonne receiver_id).
--
-- Le tirage est fait ICI, cote serveur, en une transaction : personne ne se
-- tire soi-meme, chaque personne est tiree exactement une fois.

create table public.secret_santa_groups (
  id uuid primary key default extensions.gen_random_uuid(),
  code text not null unique,
  name text not null,
  admin_token_hash text not null,
  drawn_at timestamptz,
  created_at timestamptz not null default now(),
  constraint secret_santa_groups_name_length check (char_length(name) between 1 and 80)
);

create table public.secret_santa_participants (
  id uuid primary key default extensions.gen_random_uuid(),
  group_id uuid not null references public.secret_santa_groups(id) on delete cascade,
  name text not null,
  token_hash text not null unique,
  receiver_id uuid references public.secret_santa_participants(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint secret_santa_participants_name_length check (char_length(name) between 1 and 40)
);

create unique index secret_santa_participants_unique_name
  on public.secret_santa_participants (group_id, lower(name));

alter table public.secret_santa_groups enable row level security;
alter table public.secret_santa_participants enable row level security;
revoke all on public.secret_santa_groups from public, anon, authenticated;
revoke all on public.secret_santa_participants from public, anon, authenticated;

create or replace function public.secret_santa_hash(p_token text)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
$$;

create or replace function public.secret_santa_new_token(p_bytes integer)
returns text
language sql
volatile
set search_path = ''
as $$
  -- base64 url, sans remplissage : lisible dans un lien.
  select translate(rtrim(encode(extensions.gen_random_bytes(p_bytes), 'base64'), '='), '+/', '-_');
$$;

revoke all on function public.secret_santa_hash(text) from public, anon, authenticated;
revoke all on function public.secret_santa_new_token(integer) from public, anon, authenticated;

-- Le groupe unique utilise par la page. Le jeton d'organisateur est aleatoire
-- et jete : personne n'a de role d'organisateur.
insert into public.secret_santa_groups (code, name, admin_token_hash)
values ('noel', 'Secret Santa', public.secret_santa_hash(public.secret_santa_new_token(24)))
on conflict (code) do nothing;

-- S'inscrire. Renvoie le jeton personnel, a garder sur le telephone.
create or replace function public.secret_santa_join(p_code text, p_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_name text := regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g');
  v_token text := public.secret_santa_new_token(24);
  v_id uuid;
begin
  select * into v_group from public.secret_santa_groups where code = p_code for update;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;
  if v_group.drawn_at is not null then
    raise exception 'Le tirage a deja eu lieu' using errcode = '55000';
  end if;
  if v_name = '' or char_length(v_name) > 40 then
    raise exception 'Prenom invalide' using errcode = '22023';
  end if;
  if (select count(*) from public.secret_santa_participants where group_id = v_group.id) >= 60 then
    raise exception 'Groupe complet' using errcode = '54000';
  end if;
  if exists (
    select 1 from public.secret_santa_participants
    where group_id = v_group.id and lower(name) = lower(v_name)
  ) then
    raise exception 'Ce prenom est deja inscrit' using errcode = '23505';
  end if;

  insert into public.secret_santa_participants (group_id, name, token_hash)
  values (v_group.id, v_name, public.secret_santa_hash(v_token))
  returning id into v_id;

  return jsonb_build_object('id', v_id, 'name', v_name, 'token', v_token);
end;
$$;

-- Etat du groupe : prenoms inscrits, tirage fait ou non, et qui est "moi"
-- si le jeton est fourni. Jamais d'attribution ici.
create or replace function public.secret_santa_status(p_code text, p_token text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_me public.secret_santa_participants;
begin
  select * into v_group from public.secret_santa_groups where code = p_code;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;

  if p_token is not null then
    select * into v_me from public.secret_santa_participants
    where group_id = v_group.id and token_hash = public.secret_santa_hash(p_token);
  end if;

  return jsonb_build_object(
    'name', v_group.name,
    'drawn', v_group.drawn_at is not null,
    'participants', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name) order by p.created_at)
      from public.secret_santa_participants p
      where p.group_id = v_group.id
    ), '[]'::jsonb),
    'me', case when v_me.id is null then null
      else jsonb_build_object('id', v_me.id, 'name', v_me.name) end
  );
end;
$$;

-- Se desinscrire soi-meme (avant le tirage), avec son jeton.
create or replace function public.secret_santa_leave(p_code text, p_token text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
begin
  select * into v_group from public.secret_santa_groups where code = p_code for update;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;
  if v_group.drawn_at is not null then
    raise exception 'Le tirage a deja eu lieu' using errcode = '55000';
  end if;
  delete from public.secret_santa_participants
  where group_id = v_group.id and token_hash = public.secret_santa_hash(p_token);
end;
$$;

-- "Tirer" : reserve aux inscrits (jeton). Si le tirage du groupe n'a pas
-- encore eu lieu, il est fait maintenant pour TOUT le monde, d'un coup :
-- melange uniforme sans point fixe (on remelange tant que quelqu'un se tire
-- lui-meme, moins de 3 essais en moyenne), chaque prenom une seule fois.
-- Renvoie uniquement le prenom tire par l'appelant.
create or replace function public.secret_santa_pick(p_code text, p_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_me public.secret_santa_participants;
  v_givers uuid[];
  v_receivers uuid[];
  v_count integer;
  v_ok boolean := false;
  v_try integer := 0;
  v_receiver text;
  i integer;
begin
  select * into v_group from public.secret_santa_groups where code = p_code for update;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;

  select * into v_me from public.secret_santa_participants
  where group_id = v_group.id and token_hash = public.secret_santa_hash(p_token);
  if not found then
    raise exception 'Seuls les inscrits peuvent tirer' using errcode = '42501';
  end if;

  if v_group.drawn_at is null then
    select array_agg(id order by created_at) into v_givers
    from public.secret_santa_participants where group_id = v_group.id;
    v_count := coalesce(array_length(v_givers, 1), 0);
    if v_count < 3 then
      -- A deux, chacun saurait forcement qui l'a tire.
      raise exception 'Il faut au moins 3 inscrits' using errcode = '22023';
    end if;

    while not v_ok and v_try < 1000 loop
      v_try := v_try + 1;
      select array_agg(x order by extensions.gen_random_uuid()) into v_receivers
      from unnest(v_givers) as x;
      v_ok := true;
      for i in 1..v_count loop
        if v_givers[i] = v_receivers[i] then
          v_ok := false;
          exit;
        end if;
      end loop;
    end loop;
    if not v_ok then
      raise exception 'Tirage impossible, reessayer' using errcode = 'P0001';
    end if;

    for i in 1..v_count loop
      update public.secret_santa_participants set receiver_id = v_receivers[i] where id = v_givers[i];
    end loop;
    update public.secret_santa_groups set drawn_at = now() where id = v_group.id;
  end if;

  select r.name into v_receiver
  from public.secret_santa_participants me
  join public.secret_santa_participants r on r.id = me.receiver_id
  where me.id = v_me.id;

  return jsonb_build_object('receiver', v_receiver);
end;
$$;

revoke all on function public.secret_santa_join(text, text) from public;
revoke all on function public.secret_santa_status(text, text) from public;
revoke all on function public.secret_santa_leave(text, text) from public;
revoke all on function public.secret_santa_pick(text, text) from public;

grant execute on function public.secret_santa_join(text, text) to anon, authenticated;
grant execute on function public.secret_santa_status(text, text) to anon, authenticated;
grant execute on function public.secret_santa_leave(text, text) to anon, authenticated;
grant execute on function public.secret_santa_pick(text, text) to anon, authenticated;
