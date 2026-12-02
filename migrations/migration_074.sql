-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_074.sql   (maintenance system, shared database)
-- مقايسة approval chain, الإصدار 8.1 (Daniel, 2026-12-02: "the signing to be admin, accountant, CEO — approvals through
-- only 3 of them"). Chain = الإدارة → الحسابات → الرئيس التنفيذي; the operations manager is no longer a stage.
-- Only the 🔔 helper changes (hv_alerts_maint from migration_072): the estimate counts follow the new stages.
-- ADDITIVE ONLY. Safe to re-run. Applied 2026-12-02.
-- =====================================================================

create or replace function public.hv_alerts_maint(p_uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare
  v_me hv_users%rowtype;
  v_items jsonb := '[]'::jsonb;
  v_rev int; v_late int; v_mine int; v_inv int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_reviewer boolean;
  v_senior boolean;
begin
  if not exists (select 1 from app_users a where a.id = p_uid and a.is_active and coalesce(a.access_maint, false)) then return null; end if;
  select * into v_me from hv_users u where u.auth_user_id = p_uid and coalesce(u.is_active, true) limit 1;
  if v_me.id is null then return null; end if;
  v_reviewer := v_me.role in ('admin','admin_supervisor','ceo','accountant');
  v_senior := v_me.role in ('admin_supervisor','ceo');

  with a as (
    select t.id, t.submitted_at, t.admin_revised_at, t.supervisor_revised_at, t.actual_completion_date, t.employee_progress,
           coalesce(t.start_date, t.task_date) s, coalesce(t.end_date, t.task_date) e,
           coalesce((select array_agg((x#>>'{}')::bigint) from jsonb_array_elements(case when jsonb_typeof(t.assigned_to_multi) = 'array' and jsonb_array_length(t.assigned_to_multi) > 0 then t.assigned_to_multi else '[]'::jsonb end) x),
                    case when t.assigned_to is not null then array[t.assigned_to] else '{}'::bigint[] end) ids
      from hv_tasks t
  ), b as (
    select a.*,
           (a.submitted_at is not null
            or (cardinality(a.ids) > 0 and not exists (
                  select 1 from unnest(a.ids) i join hv_users u on u.id = i and coalesce(u.is_active, true)
                   where coalesce(a.employee_progress -> i::text ->> 'submitted_at', '') = ''))) as full_sub
      from a
  )
  select
    count(*) filter (where v_reviewer and ((m.admin_revised_at is null and m.full_sub) or (v_senior and m.admin_revised_at is not null and m.supervisor_revised_at is null))),
    count(*) filter (where m.actual_completion_date is null and m.supervisor_revised_at is null and m.admin_revised_at is null and not m.full_sub
                        and m.e < v_today and (v_reviewer or v_me.id = any (m.ids))),
    count(*) filter (where v_me.id = any (m.ids) and m.admin_revised_at is null and m.supervisor_revised_at is null and m.actual_completion_date is null
                        and coalesce(m.employee_progress -> v_me.id::text ->> 'submitted_at', '') = '' and (m.s is null or m.s <= v_today) and not m.full_sub)
    into v_rev, v_late, v_mine
  from b m;

  -- مقايسات waiting for MY stage (migration_074, الإصدار 8.1): admin = not yet approved by الإدارة;
  -- accountant = approved by الإدارة, not yet confirmed; CEO = confirmed by accounting, not yet final
  select count(*) into v_inv from hv_invoices i
   where (v_me.role = 'admin' and i.admin_approved_at is null)
      or (v_me.role = 'accountant' and i.admin_approved_at is not null and not coalesce(i.accounting_confirmed, false))
      or (v_me.role = 'ceo' and coalesce(i.accounting_confirmed, false) and i.ceo_approved_at is null);

  if v_rev > 0 then v_items := v_items || jsonb_build_object('en', 'Tasks waiting for your review', 'ar', 'مهام بانتظار مراجعتك', 'n', v_rev, 'page', 'my_day'); end if;
  if v_inv > 0 then v_items := v_items || jsonb_build_object('en', 'Estimates waiting for your approval', 'ar', 'مقايسات بانتظار اعتمادك', 'n', v_inv, 'page', 'invoices'); end if;
  if v_late > 0 then v_items := v_items || jsonb_build_object('en', 'Late tasks', 'ar', 'مهام متأخرة', 'n', v_late, 'page', 'my_day'); end if;
  if v_mine > 0 then v_items := v_items || jsonb_build_object('en', 'Your open tasks', 'ar', 'مهامك المفتوحة', 'n', v_mine, 'page', 'my_tasks'); end if;
  return jsonb_build_object('n', (select coalesce(sum((x->>'n')::int), 0) from jsonb_array_elements(v_items) x), 'items', v_items);
end;
$fn$;

notify pgrst, 'reload schema';
