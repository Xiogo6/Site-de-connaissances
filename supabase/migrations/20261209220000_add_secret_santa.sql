-- Secret Santa entre amis (page secret-santa/).
--
-- Les amis n'ont pas de compte Atlas : la page parle a Supabase avec la seule
-- cle publiable, donc en role anon. Les deux tables ci-dessous ont la RLS
-- active et AUCUNE politique : ni anon ni authenticated ne peuvent les lire ou
-- les ecrire directement. Tout passe par les fonctions secret_santa_*, en
-- security definer, qui ne renvoient jamais plus que ce que l'appelant a le
-- droit de voir.
--
-- Qui voit quoi :
--   - Le lien du groupe (code aleatoire) donne la liste des PRENOMS inscrits
--     et l'etat du tirage. Jamais les attributions.
--   - Chaque inscrit recoit a l'inscription un jeton personnel, garde sur son
--     telephone. Seul ce jeton permet de lire LA personne qu'il a tiree.
--   - L'organisateur recoit un jeton d'organisateur a la creation : il peut
--     retirer un inscrit et lancer le tirage, mais ne voit pas les resultats.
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

-- Creer un groupe. Renvoie le code (a partager) et le jeton d'organisateur.
create or replace function public.secret_santa_create(p_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(coalesce(p_name, ''));
  v_code text := public.secret_santa_new_token(9);
  v_admin text := public.secret_santa_new_token(24);
begin
  if v_name = '' then
    v_name := 'Secret Santa';
  end if;
  if char_length(v_name) > 80 then
    raise exception 'Nom du groupe trop long' using errcode = '22023';
  end if;

  insert into public.secret_santa_groups (code, name, admin_token_hash)
  values (v_code, v_name, public.secret_santa_hash(v_admin));

  return jsonb_build_object('code', v_code, 'adminToken', v_admin);
end;
$$;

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

-- Etat du groupe. Les jetons sont facultatifs : sans jeton, on n'a que la
-- liste des prenoms. Avec son jeton personnel, on a en plus SON resultat.
create or replace function public.secret_santa_status(
  p_code text,
  p_token text default null,
  p_admin_token text default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_me public.secret_santa_participants;
  v_receiver text;
  v_is_admin boolean;
begin
  select * into v_group from public.secret_santa_groups where code = p_code;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;

  v_is_admin := p_admin_token is not null
    and public.secret_santa_hash(p_admin_token) = v_group.admin_token_hash;

  if p_token is not null then
    select * into v_me from public.secret_santa_participants
    where group_id = v_group.id and token_hash = public.secret_santa_hash(p_token);
    if found and v_me.receiver_id is not null then
      select name into v_receiver from public.secret_santa_participants where id = v_me.receiver_id;
    end if;
  end if;

  return jsonb_build_object(
    'name', v_group.name,
    'drawn', v_group.drawn_at is not null,
    'drawnAt', v_group.drawn_at,
    'isAdmin', v_is_admin,
    'participants', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name) order by p.created_at)
      from public.secret_santa_participants p
      where p.group_id = v_group.id
    ), '[]'::jsonb),
    'me', case when v_me.id is null then null else jsonb_build_object(
      'id', v_me.id,
      'name', v_me.name,
      'receiver', v_receiver
    ) end
  );
end;
$$;

-- Retirer un inscrit (organisateur, avant le tirage). Ou se retirer soi-meme
-- avec son jeton personnel.
create or replace function public.secret_santa_remove(
  p_code text,
  p_participant_id uuid,
  p_admin_token text default null,
  p_token text default null
)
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

  if p_admin_token is not null
     and public.secret_santa_hash(p_admin_token) = v_group.admin_token_hash then
    delete from public.secret_santa_participants
    where group_id = v_group.id and id = p_participant_id;
  elsif p_token is not null then
    delete from public.secret_santa_participants
    where group_id = v_group.id and id = p_participant_id
      and token_hash = public.secret_santa_hash(p_token);
  else
    raise exception 'Non autorise' using errcode = '42501';
  end if;
end;
$$;

-- Lancer le tirage (organisateur). Melange uniforme sans point fixe : on
-- melange au hasard et on recommence tant que quelqu'un se tire lui-meme
-- (en moyenne moins de 3 essais). Chaque prenom apparait une seule fois.
create or replace function public.secret_santa_draw(p_code text, p_admin_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_givers uuid[];
  v_receivers uuid[];
  v_count integer;
  v_ok boolean := false;
  v_try integer := 0;
  i integer;
begin
  select * into v_group from public.secret_santa_groups where code = p_code for update;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;
  if p_admin_token is null
     or public.secret_santa_hash(p_admin_token) <> v_group.admin_token_hash then
    raise exception 'Seul l''organisateur peut lancer le tirage' using errcode = '42501';
  end if;
  if v_group.drawn_at is not null then
    raise exception 'Le tirage a deja eu lieu' using errcode = '55000';
  end if;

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

  return jsonb_build_object('drawn', true, 'count', v_count);
end;
$$;

revoke all on function public.secret_santa_create(text) from public;
revoke all on function public.secret_santa_join(text, text) from public;
revoke all on function public.secret_santa_status(text, text, text) from public;
revoke all on function public.secret_santa_remove(text, uuid, text, text) from public;
revoke all on function public.secret_santa_draw(text, text) from public;

grant execute on function public.secret_santa_create(text) to anon, authenticated;
grant execute on function public.secret_santa_join(text, text) to anon, authenticated;
grant execute on function public.secret_santa_status(text, text, text) to anon, authenticated;
grant execute on function public.secret_santa_remove(text, uuid, text, text) to anon, authenticated;
grant execute on function public.secret_santa_draw(text, text) to anon, authenticated;
