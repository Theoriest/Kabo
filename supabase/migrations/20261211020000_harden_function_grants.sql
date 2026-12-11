-- Kabo — harden function grants (final review)
-- ---------------------------------------------------------------
-- Trigger-only functions (guards and the signup trigger) kept the
-- default PUBLIC EXECUTE grant. They can only fire as triggers and
-- most raise by design, but no client role needs to execute them:
-- revoke from PUBLIC/anon and grant explicitly to the roles whose
-- statements actually fire them (authenticated users, service-role
-- Edge Functions, and GoTrue for the signup trigger).

do $$
declare
  fn text;
begin
  foreach fn in array array[
    'handle_new_user()',
    'guard_profile_role()',
    'guard_member_owner()',
    'guard_product_update()',
    'guard_sales_update()',
    'guard_payments_update()',
    'block_stock_movement_mutation()',
    'block_receipt_mutation()',
    'block_repayment_mutation()',
    'block_message_mutation()',
    'set_updated_at()'
  ]
  loop
    execute format('revoke execute on function public.%s from public, anon', fn);
    execute format(
      'grant execute on function public.%s to authenticated, service_role, supabase_auth_admin',
      fn
    );
  end loop;
end;
$$;
