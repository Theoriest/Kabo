-- ----------------------------------------------------------------
-- Attendant invitations.
--
-- Owners issue one-time invite codes (invite-attendant Edge
-- Function); the attendant redeems the code at signup bound to the
-- email the owner nominated. The code itself is stored only as a
-- SHA-256 hash — a database dump cannot resurrect usable codes.
--
-- RLS is enabled with NO policies: like a secrets table, only the
-- service role (Edge Functions) reads or writes it.
-- ----------------------------------------------------------------

create table public.attendant_invites (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references public.shops (id) on delete cascade,
  invited_by  uuid not null references auth.users (id) on delete cascade,
  -- The invitee address the code is bound to: a leaked code is
  -- useless without it, and signup must present the same email.
  email       text not null,
  code_hash   text not null unique,
  expires_at  timestamptz not null,
  used_at     timestamptz,
  created_at  timestamptz not null default now()
);

comment on table public.attendant_invites is
  'Single-use attendant invite codes issued by shop owners; stored hashed, service-role only.';
comment on column public.attendant_invites.email is
  'Invitee email the code is bound to — signup must present the same address.';
comment on column public.attendant_invites.code_hash is
  'SHA-256 (hex) of the one-time code; the plaintext is shown to the owner exactly once.';
comment on column public.attendant_invites.used_at is
  'Set atomically by consume_attendant_invite() when the code is redeemed.';

alter table public.attendant_invites enable row level security;
-- Deliberately no policies: service-role only.

create index attendant_invites_shop_idx
  on public.attendant_invites (shop_id);

-- Atomic single-use claim: marks used_at and returns the invitation
-- exactly once, and only when the code matches the email, is unused,
-- and has not expired. Two concurrent redemptions cannot both win the
-- UPDATE. An empty result means "invalid, used, expired or wrong
-- email" — indistinguishable on purpose.
create or replace function public.consume_attendant_invite(
  p_code_hash text,
  p_email text
)
returns table (id uuid, shop_id uuid, invited_by uuid)
language plpgsql
security definer
set search_path = ''
as $$
begin
  return query
  update public.attendant_invites
     set used_at = now()
   where attendant_invites.code_hash = p_code_hash
     and lower(attendant_invites.email) = lower(p_email)
     and attendant_invites.used_at is null
     and attendant_invites.expires_at > now()
  returning
    attendant_invites.id,
    attendant_invites.shop_id,
    attendant_invites.invited_by;
end;
$$;

revoke execute on function public.consume_attendant_invite(text, text)
  from public, anon, authenticated;
grant execute on function public.consume_attendant_invite(text, text)
  to service_role;
