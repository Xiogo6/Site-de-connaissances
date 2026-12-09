-- Secret Santa : toucher un prenom pour reprendre son inscription.
--
-- Le jeton personnel vit dans le stockage du navigateur. Le navigateur
-- integre de WhatsApp l'oublie entre deux ouvertures : on retombait sur la
-- page d'inscription sans pouvoir tirer. Kevin a choisi (2026-12-09) que
-- toucher un prenom dans la liste reprenne cette inscription, SANS code, avant
-- comme apres le tirage. Consequence acceptee : entre amis, quelqu'un qui
-- touche le prenom d'un autre voit son resultat. Le tirage lui-meme ne change
-- jamais une fois fait, et les inscriptions sont alors fermees.
--
-- Un participant peut donc avoir plusieurs jetons (un par navigateur) : ils
-- vivent dans secret_santa_tokens, en plus du jeton d'inscription.

create table if not exists public.secret_santa_tokens (
  token_hash text primary key,
  participant_id uuid not null references public.secret_santa_participants(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.secret_santa_tokens enable row level security;
revoke all on public.secret_santa_tokens from public, anon, authenticated;

-- Reprendre une inscription (toucher son prenom) : renvoie un jeton neuf
-- pour ce navigateur ; les autres jetons du participant restent valides.
create or replace function public.secret_santa_claim(p_code text, p_participant_id uuid)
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
  where group_id = v_group.id and id = p_participant_id;
  if not found then
    raise exception 'Inscription introuvable' using errcode = 'P0002';
  end if;
  if (select count(*) from public.secret_santa_tokens where participant_id = v_me.id) >= 30 then
    delete from public.secret_santa_tokens
    where token_hash in (
      select token_hash from public.secret_santa_tokens
      where participant_id = v_me.id order by created_at limit 10
    );
  end if;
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

revoke all on function public.secret_santa_claim(text, uuid) from public;
grant execute on function public.secret_santa_claim(text, uuid) to anon, authenticated;
