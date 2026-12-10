-- Kabo — local development seed data.
-- Loaded automatically after migrations on `supabase db reset`.
--
-- Demo scenario: "Mama Njeri's Duka" with an owner and an attendant,
-- five products, stock intake, two sales (cash + M-Pesa) and expenses.
-- Login: owner@demo.kabo.test / demopass123
--        attendant@demo.kabo.test / demopass123
--
-- All IDs are fixed so tests and demos can reference them.

create extension if not exists pgcrypto with schema extensions;

-- ----------------------------------------------------------------
-- Users (the auth.profiles rows are created by the signup trigger)
-- ----------------------------------------------------------------
insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
  -- GoTrue writes empty strings (not NULL) for its token columns and
  -- cannot scan NULLs back — without these the seeded users cannot log in.
  confirmation_token, recovery_token, email_change, email_change_token_new,
  email_change_token_current, phone_change, phone_change_token,
  reauthentication_token,
  created_at, updated_at
) values (
  '00000000-0000-0000-0000-000000000000',
  '11111111-1111-1111-1111-111111111111',
  'authenticated', 'authenticated',
  'owner@demo.kabo.test',
  extensions.crypt('demopass123', extensions.gen_salt('bf')),
  now(),
  '{"provider":"email","providers":["email"]}',
  '{"full_name":"Mama Njeri","role":"owner","phone":"+254700000001"}',
  '', '', '', '', '', '', '', '',
  now(), now()
), (
  '00000000-0000-0000-0000-000000000000',
  '22222222-2222-2222-2222-222222222222',
  'authenticated', 'authenticated',
  'attendant@demo.kabo.test',
  extensions.crypt('demopass123', extensions.gen_salt('bf')),
  now(),
  '{"provider":"email","providers":["email"]}',
  '{"full_name":"Kiprotich","role":"attendant","phone":"+254700000002"}',
  '', '', '', '', '', '', '', '',
  now(), now()
)
on conflict (id) do nothing;

insert into auth.identities (
  id, user_id, provider_id, identity_data, provider,
  last_sign_in_at, created_at, updated_at
) values (
  gen_random_uuid(),
  '11111111-1111-1111-1111-111111111111',
  '11111111-1111-1111-1111-111111111111',
  '{"sub":"11111111-1111-1111-1111-111111111111","email":"owner@demo.kabo.test","email_verified":true}',
  'email', now(), now(), now()
), (
  gen_random_uuid(),
  '22222222-2222-2222-2222-222222222222',
  '22222222-2222-2222-2222-222222222222',
  '{"sub":"22222222-2222-2222-2222-222222222222","email":"attendant@demo.kabo.test","email_verified":true}',
  'email', now(), now(), now()
)
on conflict (id) do nothing;

-- ----------------------------------------------------------------
-- Shop and members
-- ----------------------------------------------------------------
insert into public.shops (id, name, phone, kra_pin)
values (
  '33333333-3333-3333-3333-333333333333',
  'Mama Njeri''s Duka', '+254700000001', 'P051234567X'
)
on conflict (id) do nothing;

insert into public.members (shop_id, user_id, role) values
  ('33333333-3333-3333-3333-333333333333', '11111111-1111-1111-1111-111111111111', 'owner'),
  ('33333333-3333-3333-3333-333333333333', '22222222-2222-2222-2222-222222222222', 'attendant')
on conflict (shop_id, user_id) do nothing;

-- ----------------------------------------------------------------
-- Products
-- ----------------------------------------------------------------
insert into public.products (id, shop_id, barcode, name, unit, cost_price, selling_price, reorder_level) values
  ('44444444-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', '6001240100011', 'Sugar 1kg',        'kg',    120, 150, 5),
  ('44444444-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', '6001240100028', 'Unga 2kg',         'piece', 150, 180, 5),
  ('44444444-0000-0000-0000-000000000003', '33333333-3333-3333-3333-333333333333', '6001240100035', 'Cooking oil 1L',   'litre', 250, 300, 4),
  ('44444444-0000-0000-0000-000000000004', '33333333-3333-3333-3333-333333333333', '6001240100042', 'Tea leaves 250g',  'piece',  70,  90, 6),
  ('44444444-0000-0000-0000-000000000005', '33333333-3333-3333-3333-333333333333', null,            'Bread',            'piece',  55,  70, 5)
on conflict (id) do nothing;

-- ----------------------------------------------------------------
-- Stock intake (the ledger starts with deliveries)
-- ----------------------------------------------------------------
insert into public.stock_movements (id, shop_id, product_id, movement_type, quantity, unit_cost, note, created_by) values
  ('55555555-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000001', 'intake', 20, 120, 'Wholesale delivery', '11111111-1111-1111-1111-111111111111'),
  ('55555555-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000002', 'intake', 15, 150, 'Wholesale delivery', '11111111-1111-1111-1111-111111111111'),
  ('55555555-0000-0000-0000-000000000003', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000003', 'intake', 10, 250, 'Wholesale delivery', '11111111-1111-1111-1111-111111111111'),
  ('55555555-0000-0000-0000-000000000004', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000004', 'intake', 25,  70, 'Wholesale delivery', '11111111-1111-1111-1111-111111111111'),
  ('55555555-0000-0000-0000-000000000005', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000005', 'intake', 30,  50, 'Morning delivery',   '11111111-1111-1111-1111-111111111111')
on conflict (id) do nothing;

-- ----------------------------------------------------------------
-- Two sales (written by hand here; the app uses create_sale())
-- Sale 1: 2x Sugar + 1x Bread = 370 (cash)
-- Sale 2: 1x Cooking oil + 2x Tea = 480 (M-Pesa)
-- ----------------------------------------------------------------
insert into public.sales (id, shop_id, receipt_number, sold_by, sold_at, total_amount, mpesa_reference, client_uuid) values
  ('66666666-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 1, '22222222-2222-2222-2222-222222222222', now() - interval '2 hours', 370, null,              '77777777-0000-0000-0000-000000000001'),
  ('66666666-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', 2, '22222222-2222-2222-2222-222222222222', now() - interval '1 hour',  480, 'SGH7K2LM9P',      '77777777-0000-0000-0000-000000000002')
on conflict (id) do nothing;

insert into public.sale_items (sale_id, shop_id, product_id, quantity, unit_price, unit_cost) values
  ('66666666-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000001', 2, 150, 120),
  ('66666666-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000005', 1,  70,  55),
  ('66666666-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000003', 1, 300, 250),
  ('66666666-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000004', 2,  90,  70);

insert into public.stock_movements (id, shop_id, product_id, movement_type, quantity, unit_cost, sale_id, created_by) values
  ('55555555-0000-0000-0000-000000000006', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000001', 'sale', -2, 120, '66666666-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222'),
  ('55555555-0000-0000-0000-000000000007', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000005', 'sale', -1,  55, '66666666-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222'),
  ('55555555-0000-0000-0000-000000000008', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000003', 'sale', -1, 250, '66666666-0000-0000-0000-000000000002', '22222222-2222-2222-2222-222222222222'),
  ('55555555-0000-0000-0000-000000000009', '33333333-3333-3333-3333-333333333333', '44444444-0000-0000-0000-000000000004', 'sale', -2,  70, '66666666-0000-0000-0000-000000000002', '22222222-2222-2222-2222-222222222222')
on conflict (id) do nothing;

insert into public.payments (sale_id, shop_id, method, amount, reference) values
  ('66666666-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'cash',  370, null),
  ('66666666-0000-0000-0000-000000000002', '33333333-3333-3333-3333-333333333333', 'mpesa', 480, 'SGH7K2LM9P');

-- ----------------------------------------------------------------
-- Expenses
-- ----------------------------------------------------------------
insert into public.expenses (shop_id, category, description, amount, incurred_on, recorded_by) values
  ('33333333-3333-3333-3333-333333333333', 'Rent',      'Shop rent, December', 5000, current_date - 3, '11111111-1111-1111-1111-111111111111'),
  ('33333333-3333-3333-3333-333333333333', 'Transport', 'Matatu to Gikomba market', 800, current_date - 1, '11111111-1111-1111-1111-111111111111');
