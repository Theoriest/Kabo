-- Kabo — permission tightening
-- ---------------------------------------------------------------
-- Aligns enforcement with the role matrix (docs/permissions.md):
-- the scope gives attendants "sales and stock intake only", so
-- money-out and financial-report operations are owner territory.
--
--   * expenses: recording/editing is owner-only (attendants sell and
--     take in stock; the owner manages the money)
--   * pnl(): financial reports are owner-only
--
-- Both were reachable by any member before this migration.

-- ----------------------------------------------------------------
-- 1. Expenses: owner-managed
-- ----------------------------------------------------------------
drop policy if exists "expenses_insert_members" on public.expenses;
drop policy if exists "expenses_update_members" on public.expenses;

drop policy if exists "expenses_insert_owner" on public.expenses;
create policy "expenses_insert_owner"
  on public.expenses for insert
  to authenticated
  with check (public.is_owner_of(shop_id));

drop policy if exists "expenses_update_owner" on public.expenses;
create policy "expenses_update_owner"
  on public.expenses for update
  to authenticated
  using (public.is_owner_of(shop_id))
  with check (public.is_owner_of(shop_id));

-- (delete was already owner-only)

-- ----------------------------------------------------------------
-- 2. pnl(): owner-only financial reports
-- ----------------------------------------------------------------
create or replace function public.pnl(
  p_shop_id uuid,
  p_from date,
  p_to date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_revenue numeric(12,2);
  v_cogs numeric(12,2);
  v_expenses numeric(12,2);
begin
  -- Trusted server-side callers (no JWT) pass; users must be owners.
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = p_shop_id and m.user_id = v_uid and m.role = 'owner'
  ) then
    raise exception 'only shop owners can view financial reports';
  end if;

  select
    coalesce(sum(si.line_total), 0),
    coalesce(sum(round(si.quantity * si.unit_cost, 2)), 0)
  into v_revenue, v_cogs
  from public.sale_items si
  join public.sales s on s.id = si.sale_id
  where s.shop_id = p_shop_id
    and s.status = 'completed'
    and s.sold_at >= p_from::timestamptz
    and s.sold_at < (p_to + 1)::timestamptz;

  select coalesce(sum(e.amount), 0)
    into v_expenses
  from public.expenses e
  where e.shop_id = p_shop_id
    and e.incurred_on between p_from and p_to;

  return jsonb_build_object(
    'shop_id', p_shop_id,
    'from', p_from,
    'to', p_to,
    'revenue', v_revenue,
    'cogs', v_cogs,
    'gross_profit', v_revenue - v_cogs,
    'expenses', v_expenses,
    'net_profit', v_revenue - v_cogs - v_expenses
  );
end;
$$;

revoke execute on function public.pnl(uuid, date, date) from public, anon;
grant execute on function public.pnl(uuid, date, date) to authenticated, service_role;
