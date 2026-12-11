-- Graphball accounts: a username and password per player, with their progress saved on the server.
-- Paste all of this into the Supabase SQL editor and press Run. It is safe to run again.
--
-- The web page only ever calls the gb_* functions below. The tables themselves are closed to it:
-- passwords are stored as bcrypt hashes, sessions as SHA-256 hashes of the token the browser keeps,
-- and a save can only add progress (a solved level stays solved, a best score only gets shorter).

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.gb_players (
  name_key   text primary key,                    -- the username in lower case: names are case-insensitive
  name       text not null,                       -- the username as the player typed it
  pass_hash  text not null,                       -- bcrypt hash, never the password itself
  progress   jsonb not null default '{}'::jsonb,
  fails      int not null default 0,              -- wrong passwords in a row
  fail_at    timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.gb_sessions (
  token_hash text primary key,                    -- SHA-256 of the token the browser keeps
  name_key   text not null references public.gb_players (name_key) on delete cascade,
  created_at timestamptz not null default now(),
  used_at    timestamptz not null default now()
);

alter table public.gb_players enable row level security;
alter table public.gb_sessions enable row level security;
revoke all on public.gb_players, public.gb_sessions from public, anon, authenticated;

-- an object, or {} for anything else
create or replace function public.gb_obj(x jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select case when jsonb_typeof(x) = 'object' then x else '{}'::jsonb end
$$;

-- combine two progress records: best scores keep the lowest, run counts the highest,
-- the newer record (b) wins for the current level and the functions typed on each level
create or replace function public.gb_merge(a jsonb, b jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select jsonb_build_object(
    'v', 2,
    'level', case when jsonb_typeof(b -> 'level') = 'number' then b -> 'level'
                  when jsonb_typeof(a -> 'level') = 'number' then a -> 'level' else '0'::jsonb end,
    'savedAt', to_jsonb(greatest(
                  case when jsonb_typeof(a -> 'savedAt') = 'number' then (a ->> 'savedAt')::numeric else 0 end,
                  case when jsonb_typeof(b -> 'savedAt') = 'number' then (b ->> 'savedAt')::numeric else 0 end)),
    'exprs', gb_obj(a -> 'exprs') || gb_obj(b -> 'exprs'),
    'best', coalesce((
      select jsonb_object_agg(k, to_jsonb(m)) from (
        select key as k, min((value #>> '{}')::numeric) as m from (
          select * from jsonb_each(gb_obj(a -> 'best')) union all select * from jsonb_each(gb_obj(b -> 'best'))
        ) e where jsonb_typeof(value) = 'number' group by key
      ) t), '{}'::jsonb),
    'runs', coalesce((
      select jsonb_object_agg(k, to_jsonb(m)) from (
        select key as k, max((value #>> '{}')::numeric) as m from (
          select * from jsonb_each(gb_obj(a -> 'runs')) union all select * from jsonb_each(gb_obj(b -> 'runs'))
        ) e where jsonb_typeof(value) = 'number' group by key
      ) t), '{}'::jsonb)
  )
$$;

create or replace function public.gb_new_session(p_key text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare t text := encode(gen_random_bytes(32), 'hex');
begin
  insert into gb_sessions (token_hash, name_key) values (encode(digest(t, 'sha256'), 'hex'), p_key);
  return t;
end $$;

create or replace function public.gb_session_key(p_token text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare k text;
begin
  update gb_sessions set used_at = now()
   where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex')
  returning name_key into k;
  return k;
end $$;

-- The functions the page calls. Each returns {"error": "..."} instead of raising,
-- so a wrong password is still counted.

create or replace function public.gb_sign_up(p_name text, p_password text, p_progress jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare n text := btrim(coalesce(p_name, '')); k text := lower(btrim(coalesce(p_name, '')));
begin
  if n !~ '^[A-Za-z0-9_]{3,20}$' then return jsonb_build_object('error', 'bad_name'); end if;
  if length(coalesce(p_password, '')) < 4 or length(p_password) > 72 then return jsonb_build_object('error', 'bad_password'); end if;
  if octet_length(coalesce(p_progress, '{}'::jsonb)::text) > 200000 then return jsonb_build_object('error', 'too_big'); end if;
  if exists (select 1 from gb_players where name_key = k) then return jsonb_build_object('error', 'name_taken'); end if;
  insert into gb_players (name_key, name, pass_hash, progress)
  values (k, n, crypt(p_password, gen_salt('bf', 8)), gb_merge('{}'::jsonb, coalesce(p_progress, '{}'::jsonb)));
  return jsonb_build_object('token', gb_new_session(k), 'name', n, 'progress', (select progress from gb_players where name_key = k));
exception when unique_violation then
  return jsonb_build_object('error', 'name_taken');
end $$;

create or replace function public.gb_sign_in(p_name text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p gb_players;
begin
  select * into p from gb_players where name_key = lower(btrim(coalesce(p_name, '')));
  if not found then return jsonb_build_object('error', 'no_such_name'); end if;
  if p.fails >= 8 and p.fail_at > now() - interval '5 minutes' then return jsonb_build_object('error', 'too_many_tries'); end if;
  if p.pass_hash <> crypt(coalesce(p_password, ''), p.pass_hash) then
    update gb_players
       set fails = case when fail_at > now() - interval '5 minutes' then fails + 1 else 1 end, fail_at = now()
     where name_key = p.name_key;
    return jsonb_build_object('error', 'wrong_password');
  end if;
  update gb_players set fails = 0, fail_at = null where name_key = p.name_key;
  return jsonb_build_object('token', gb_new_session(p.name_key), 'name', p.name, 'progress', p.progress);
end $$;

create or replace function public.gb_load(p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := gb_session_key(p_token);
begin
  if k is null then return jsonb_build_object('error', 'signed_out'); end if;
  return (select jsonb_build_object('name', name, 'progress', progress) from gb_players where name_key = k);
end $$;

create or replace function public.gb_save(p_token text, p_progress jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text; merged jsonb;
begin
  if octet_length(coalesce(p_progress, '{}'::jsonb)::text) > 200000 then return jsonb_build_object('error', 'too_big'); end if;
  k := gb_session_key(p_token);
  if k is null then return jsonb_build_object('error', 'signed_out'); end if;
  update gb_players set progress = gb_merge(progress, coalesce(p_progress, '{}'::jsonb)), updated_at = now()
   where name_key = k returning progress into merged;
  return jsonb_build_object('progress', merged);
end $$;

create or replace function public.gb_sign_out(p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from gb_sessions where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex');
  return '{}'::jsonb;
end $$;

revoke all on function public.gb_obj(jsonb), public.gb_merge(jsonb, jsonb), public.gb_new_session(text), public.gb_session_key(text)
  from public, anon, authenticated;
revoke all on function public.gb_sign_up(text, text, jsonb), public.gb_sign_in(text, text), public.gb_load(text),
  public.gb_save(text, jsonb), public.gb_sign_out(text) from public;
grant execute on function public.gb_sign_up(text, text, jsonb), public.gb_sign_in(text, text), public.gb_load(text),
  public.gb_save(text, jsonb), public.gb_sign_out(text) to anon, authenticated;

notify pgrst, 'reload schema';
