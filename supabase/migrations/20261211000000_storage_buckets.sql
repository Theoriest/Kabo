-- Kabo — storage buckets (receipt archives, shop logos)
-- ---------------------------------------------------------------
-- Two buckets, both scoped to shops by path convention:
--   kabo-receipts/<shop_id>/<file>   (private — archived receipt PDFs)
--   kabo-logos/<shop_id>/<file>      (public  — logos on printed receipts)
--
-- RLS on storage.objects uses the same membership helpers as the rest
-- of Kabo: a shop's files are visible to its members, and outsiders
-- can neither list nor read them.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('kabo-receipts', 'kabo-receipts', false, 10485760,
   array['application/pdf', 'text/html']),
  ('kabo-logos', 'kabo-logos', true, 2097152,
   array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do nothing;

-- Archived receipts: members of the shop read; members upload
-- (archiving is done by the app/backend); nobody edits or deletes —
-- receipts are immutable documents (docs/receipts.md).
drop policy if exists "kabo_receipts_read" on storage.objects;
create policy "kabo_receipts_read"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'kabo-receipts'
    and public.is_member_of(((storage.foldername(name))[1])::uuid)
  );

drop policy if exists "kabo_receipts_write" on storage.objects;
create policy "kabo_receipts_write"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'kabo-receipts'
    and public.is_member_of(((storage.foldername(name))[1])::uuid)
  );

-- Logos: public read (they appear on printed receipts), owner-managed.
drop policy if exists "kabo_logos_read" on storage.objects;
create policy "kabo_logos_read"
  on storage.objects for select
  to public
  using (bucket_id = 'kabo-logos');

drop policy if exists "kabo_logos_write" on storage.objects;
create policy "kabo_logos_write"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'kabo-logos'
    and public.is_owner_of(((storage.foldername(name))[1])::uuid)
  );

drop policy if exists "kabo_logos_update" on storage.objects;
create policy "kabo_logos_update"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'kabo-logos'
    and public.is_owner_of(((storage.foldername(name))[1])::uuid)
  )
  with check (
    bucket_id = 'kabo-logos'
    and public.is_owner_of(((storage.foldername(name))[1])::uuid)
  );

drop policy if exists "kabo_logos_delete" on storage.objects;
create policy "kabo_logos_delete"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'kabo-logos'
    and public.is_owner_of(((storage.foldername(name))[1])::uuid)
  );
