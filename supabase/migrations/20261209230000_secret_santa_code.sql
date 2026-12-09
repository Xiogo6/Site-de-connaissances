-- Secret Santa : un code a 4 chiffres pour retrouver son inscription.
--
-- Le jeton personnel vit dans le stockage du navigateur. Un lien ouvert depuis
-- WhatsApp, Messenger ou Instagram puis depuis Safari change de navigateur, et
-- le jeton est perdu. Avec son prenom et son code, on recupere un jeton neuf.
--
-- Contre la devinette (10 000 codes possibles) : 5 essais rates bloquent
-- l'inscription. Seule une remise a zero (SQL Editor) la debloque.

alter table public.secret_santa_participants
  add column if not exists pin_hash text,
  add column if not exists failed_logins integer not null default 0;

-- L'ancienne signature est remplacee par une version avec code.
drop function if exists public.secret_santa_join(text, text);

create or replace function public.secret_santa_join(p_code text, p_name text, p_pin text)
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
  if coalesce(p_pin, '') !~ '^[0-9]{4}$' then
    raise exception 'Le code doit faire 4 chiffres' using errcode = '22023';
  end if;
  if (select count(*) from public.secret_santa_participants where group_id = v_group.id) >= 60 then
    raise exception 'Groupe complet' using errcode = '54000';
  end if;
  if exists (
    select 1 from public.secret_santa_participants
    where group_id = v_group.id and lower(name) = lower(v_name)
  ) then
    raise exception 'Ce prenom est deja inscrit. C''est toi ? Utilise "Deja inscrit"' using errcode = '23505';
  end if;

  insert into public.secret_santa_participants (group_id, name, token_hash, pin_hash)
  values (v_group.id, v_name, public.secret_santa_hash(v_token),
          public.secret_santa_hash(v_group.id::text || ':' || p_pin))
  returning id into v_id;

  return jsonb_build_object('id', v_id, 'name', v_name, 'token', v_token);
end;
$$;

-- Retrouver son inscription : prenom + code. Renvoie un jeton neuf (l'ancien
-- appareil garde le sien aussi longtemps qu'il est valide : on ne remplace pas
-- token_hash, on en ajoute un second via la table des jetons ci-dessous).
create table if not exists public.secret_santa_tokens (
  token_hash text primary key,
  participant_id uuid not null references public.secret_santa_participants(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.secret_santa_tokens enable row level security;
revoke all on public.secret_santa_tokens from public, anon, authenticated;

create or replace function public.secret_santa_login(p_code text, p_name text, p_pin text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_me public.secret_santa_participants;
  v_token text := public.secret_santa_new_token(24);
begin
  select * into v_group from public.secret_santa_groups where code = p_code;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;

  select * into v_me from public.secret_santa_participants
  where group_id = v_group.id
    and lower(name) = lower(regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g'))
  for update;
  if not found then
    raise exception 'Prenom ou code incorrect' using errcode = '28000';
  end if;
  if v_me.failed_logins >= 5 then
    raise exception 'Trop d''essais rates, demande a l''organisateur' using errcode = '28000';
  end if;
  if v_me.pin_hash is null
     or v_me.pin_hash <> public.secret_santa_hash(v_group.id::text || ':' || coalesce(p_pin, '')) then
    update public.secret_santa_participants set failed_logins = failed_logins + 1 where id = v_me.id;
    -- Le compteur doit survivre a l'erreur : on renvoie un resultat au lieu
    -- de lever une exception (qui annulerait la mise a jour).
    return jsonb_build_object('error', 'Prenom ou code incorrect');
  end if;

  update public.secret_santa_participants set failed_logins = 0 where id = v_me.id;
  insert into public.secret_santa_tokens (token_hash, participant_id)
  values (public.secret_santa_hash(v_token), v_me.id);

  return jsonb_build_object('id', v_me.id, 'name', v_me.name, 'token', v_token);
end;
$$;

-- Trouver l'inscrit d'un jeton : jeton d'origine ou jeton de reconnexion.
create or replace function public.secret_santa_find(p_group uuid, p_token text)
returns public.secret_santa_participants
language sql
stable
set search_path = ''
as $$
  select p.* from public.secret_santa_participants p
  where p.group_id = p_group
    and (
      p.token_hash = public.secret_santa_hash(p_token)
      or exists (
        select 1 from public.secret_santa_tokens t
        where t.participant_id = p.id and t.token_hash = public.secret_santa_hash(p_token)
      )
    )
  limit 1;
$$;
revoke all on function public.secret_santa_find(uuid, text) from public, anon, authenticated;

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
    v_me := public.secret_santa_find(v_group.id, p_token);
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

create or replace function public.secret_santa_leave(p_code text, p_token text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group public.secret_santa_groups;
  v_me public.secret_santa_participants;
begin
  select * into v_group from public.secret_santa_groups where code = p_code for update;
  if not found then
    raise exception 'Groupe introuvable' using errcode = 'P0002';
  end if;
  if v_group.drawn_at is not null then
    raise exception 'Le tirage a deja eu lieu' using errcode = '55000';
  end if;
  v_me := public.secret_santa_find(v_group.id, p_token);
  if v_me.id is not null then
    delete from public.secret_santa_participants where id = v_me.id;
  end if;
end;
$$;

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

  v_me := public.secret_santa_find(v_group.id, p_token);
  if v_me.id is null then
    raise exception 'Seuls les inscrits peuvent tirer' using errcode = '42501';
  end if;

  if v_group.drawn_at is null then
    select array_agg(id order by created_at) into v_givers
    from public.secret_santa_participants where group_id = v_group.id;
    v_count := coalesce(array_length(v_givers, 1), 0);
    if v_count < 3 then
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

revoke all on function public.secret_santa_join(text, text, text) from public;
revoke all on function public.secret_santa_login(text, text, text) from public;
grant execute on function public.secret_santa_join(text, text, text) to anon, authenticated;
grant execute on function public.secret_santa_login(text, text, text) to anon, authenticated;
