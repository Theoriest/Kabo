-- Kabo — auth: profiles, roles and JWT claims
-- ---------------------------------------------------------------
-- Every auth.users row gets a public profile carrying the app role
-- ('owner' | 'attendant'). The role is embedded in the JWT via the
-- custom access token hook so Edge Functions and row-level security
-- can authorise without extra lookups.
--
-- Auth method today: email + password (Supabase Auth).
-- Phone OTP login and phone-OTP 2FA are wired in the Edge Functions
-- and activated through config once SMS credentials exist.

-- ----------------------------------------------------------------
-- 1. Profiles
-- ----------------------------------------------------------------
create table if not exists public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  email       text,
  full_name   text not null default '',
  phone       text,
  -- Safe default: direct database provisioning gets 'attendant'.
  -- The signup API passes the requested role explicitly.
  role        text not null default 'attendant'
              check (role in ('owner', 'attendant')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table public.profiles is
  'App profile for each auth user. role controls owner vs attendant permissions.';

-- Shared updated_at trigger function (reused by all Kabo tables).
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists profiles_set_updated_at on public.profiles;
create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

-- ----------------------------------------------------------------
-- 2. Provision profile on signup
-- ----------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email, full_name, phone, role)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', ''),
    coalesce(nullif(new.phone, ''), new.raw_user_meta_data ->> 'phone'),
    case
      when new.raw_user_meta_data ->> 'role' in ('owner', 'attendant')
        then new.raw_user_meta_data ->> 'role'
      else 'attendant'
    end
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ----------------------------------------------------------------
-- 3. Custom access token hook — embed app_role in every JWT
-- ----------------------------------------------------------------
create or replace function public.custom_access_token_hook(event jsonb)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  user_id uuid;
  app_role text;
begin
  user_id := (event ->> 'user_id')::uuid;

  select coalesce(p.role, 'attendant')
    into app_role
  from public.profiles p
  where p.id = user_id;

  event := jsonb_set(event, '{claims,app_role}', to_jsonb(coalesce(app_role, 'attendant')));
  return event;
end;
$$;

-- GoTrue (supabase_auth_admin) must be able to run the hook and read
-- profiles; nobody else may execute the hook directly.
grant usage on schema public to supabase_auth_admin;
grant execute on function public.custom_access_token_hook to supabase_auth_admin;
grant select on table public.profiles to supabase_auth_admin;
revoke execute on function public.custom_access_token_hook from authenticated, anon, public;

-- ----------------------------------------------------------------
-- 4. Row-level security
-- ----------------------------------------------------------------
alter table public.profiles enable row level security;

drop policy if exists "profiles_select_own" on public.profiles;
create policy "profiles_select_own"
  on public.profiles for select
  to authenticated
  using (id = (select auth.uid()));

drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own"
  on public.profiles for update
  to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

drop policy if exists "profiles_select_auth_admin" on public.profiles;
create policy "profiles_select_auth_admin"
  on public.profiles for select
  to supabase_auth_admin
  using (true);

-- Role changes are privileged: profiles are only ever created and
-- role-annotated by the signup Edge Function (service role).
create or replace function public.guard_profile_role()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.role is distinct from old.role
     and current_user not in ('postgres', 'supabase_auth_admin', 'service_role') then
    raise exception 'profile role can only be changed by privileged services';
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_guard_role on public.profiles;
create trigger profiles_guard_role
  before update of role on public.profiles
  for each row execute function public.guard_profile_role();
