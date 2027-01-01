-- Puissance 4 : le premier joueur est tire au hasard a CHAQUE partie (demande
-- de Kevin, 2027-01-01), et non plus chacun son tour. Seule la ligne "starter"
-- change par rapport a 20270101180000_add_puissance4.sql.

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
      starter = 1 + get_byte(extensions.gen_random_bytes(1), 0) % 2,
      moves = '',
      winner = null,
      version = version + 1,
      updated_at = now()
    where code = p_code returning * into v;
  end if;
  return public.puissance4_json(v);
end;
$$;
