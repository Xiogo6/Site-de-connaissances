-- Retrait du Secret Santa (Noel 2026), a la demande de Kevin le 2027-01-01.
-- Supprime les tables, leurs donnees et les fonctions creees par
-- 20261209220000_add_secret_santa.sql et 20261209230000_secret_santa_claim.sql.

drop function if exists public.secret_santa_claim(text, uuid);
drop function if exists public.secret_santa_pick(text, text);
drop function if exists public.secret_santa_leave(text, text);
drop function if exists public.secret_santa_status(text, text);
drop function if exists public.secret_santa_join(text, text);
drop function if exists public.secret_santa_find(uuid, text);
drop function if exists public.secret_santa_new_token(integer);
drop function if exists public.secret_santa_hash(text);

drop table if exists public.secret_santa_tokens;
drop table if exists public.secret_santa_participants;
drop table if exists public.secret_santa_groups;
