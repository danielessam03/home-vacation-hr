-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_069.sql
-- Attendance -> Totals: the CEO/HR can EXCUSE a month's attendance deductions or EDIT the amount for one employee,
-- with a reason. The same engine (computePayrollItem) applies it in Totals and in the payroll run, so the
-- accountant sees it in Totals (money columns), in the payroll item, on the payslip and as a 🔔 line.
-- Additive only. Applied 2026-11-29.
-- =====================================================================

-- 1. one adjustment per employee and month
create table if not exists public.attendance_adjustments (
  id              uuid primary key default gen_random_uuid(),
  employee_id     uuid not null references public.employees(id),
  year            int  not null,
  month           int  not null check (month between 1 and 12),
  kind            text not null check (kind in ('excuse','amount')),   -- excuse = no attendance deduction at all; amount = deduct this instead
  amount          numeric(14,2) not null default 0,                     -- the attendance deduction after the adjustment (0 when excused)
  original        numeric(14,2),                                        -- what the engine had computed when it was saved (for the record)
  reason          text not null,
  created_by      uuid references public.app_users(id),
  created_by_name text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (employee_id, year, month)
);
create index if not exists idx_att_adj_month on public.attendance_adjustments(year, month);
drop trigger if exists trg_att_adj_touch on public.attendance_adjustments;
create trigger trg_att_adj_touch before update on public.attendance_adjustments
  for each row execute function public.touch_updated_at();

alter table public.attendance_adjustments enable row level security;
drop policy if exists att_adj_select on public.attendance_adjustments;
create policy att_adj_select on public.attendance_adjustments for select to authenticated
  using ( public.has_role('ceo','hr','accountant') or employee_id = public.my_employee_id() );
drop policy if exists att_adj_write on public.attendance_adjustments;
create policy att_adj_write on public.attendance_adjustments for all to authenticated
  using ( public.has_role('ceo','hr') ) with check ( public.has_role('ceo','hr') );
grant select, insert, update, delete on public.attendance_adjustments to authenticated;

-- 2. the payroll item carries the adjustment (signed: negative = less deducted) and the reason
alter table public.payroll_items add column if not exists att_adjustment      numeric(14,2) not null default 0;
alter table public.payroll_items add column if not exists att_adjustment_note text;

-- 3. 🔔 HR alerts: the accountant gets a line for adjustments to check
create or replace function public.hv_alerts_hr(p_uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare
  v_role text;
  v_emp  uuid;
  v_boss boolean;          -- ceo / hr: sees everything
  v_items jsonb := '[]'::jsonb;
  v_n int;
  v_late int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_weekend jsonb;
  v_lead boolean;
  v_last timestamptz;
begin
  select a.role into v_role from app_users a where a.id = p_uid and a.is_active and coalesce(a.access_hr, false);
  if v_role is null then return null; end if;
  select e.id into v_emp from employees e where e.user_id = p_uid and e.status = 'active' limit 1;
  v_boss := v_role in ('ceo','hr');

  -- tasks given to me (migration_054): the late ones, then the other open ones
  select count(*) filter (where t.due_date is null or t.due_date >= v_today), count(*) filter (where t.due_date < v_today)
    into v_n, v_late
    from hr_tasks t
   where t.status in ('todo', 'doing') and (t.assigned_to = p_uid or (v_emp is not null and t.employee_id = v_emp));
  if v_late > 0 then v_items := v_items || jsonb_build_object('en', 'Your late tasks', 'ar', 'مهامك المتأخرة', 'n', v_late, 'page', 'tasks'); end if;
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Your open tasks', 'ar', 'مهامك المفتوحة', 'n', v_n, 'page', 'tasks'); end if;

  -- leave requests waiting for me (manager: my team's new ones; HR/CEO: new + manager-approved)
  select count(*) into v_n from leave_requests r join employees e on e.id = r.employee_id
   where (v_boss and r.status in ('pending','manager_approved'))
      or (not v_boss and v_emp is not null and r.status = 'pending' and e.manager_id = v_emp and e.id <> v_emp);
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Leave requests to approve', 'ar', 'طلبات إجازة بانتظار الاعتماد', 'n', v_n, 'page', 'leave', 'action', 'leave-tab-approvals'); end if;

  -- late / break / early-leave notes waiting for a decision
  select count(*) into v_n from attendance_exceptions x join employees e on e.id = x.employee_id
   where x.status = 'pending' and x.kind <> 'missing_punch'
     and (v_boss or (v_emp is not null and e.manager_id = v_emp and e.id <> v_emp));
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Attendance notes to decide', 'ar', 'أذونات حضور بانتظار القرار', 'n', v_n, 'page', 'attendance', 'action', 'att-tab-exceptions'); end if;

  -- days that ended without a check-out and still need a decision (last 31 days)
  select coalesce((select value->'weekend_days' from app_settings where key = 'work_week'), '[5,6]'::jsonb) into v_weekend;
  select count(*) into v_n from (
    select p.employee_id, (p.punch_time at time zone 'Africa/Cairo')::date d
      from attendance_punches p join employees e on e.id = p.employee_id
     where p.employee_id is not null and e.status = 'active' and not coalesce(e.attendance_exempt, false)
       and p.punch_time >= now() - interval '31 days'
       and (v_boss or (v_emp is not null and e.manager_id = v_emp and e.id <> v_emp))
     group by 1, 2
    having bool_or(p.direction = 'in') and not bool_or(p.direction = 'out')
       and (p.punch_time at time zone 'Africa/Cairo')::date < (now() at time zone 'Africa/Cairo')::date
  ) d
  join employees e on e.id = d.employee_id
  where not (coalesce(e.weekend_days, v_weekend) @> to_jsonb(extract(dow from d.d)::int))
    and not exists (select 1 from attendance_exceptions x where x.employee_id = d.employee_id and x.exc_date = d.d and x.kind = 'missing_punch' and x.status in ('approved','rejected'));
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Missing check-outs to decide', 'ar', 'بصمات انصراف ناقصة تحتاج قراراً', 'n', v_n, 'page', 'attendance', 'action', 'att-tab-review'); end if;

  -- KPI results waiting for approval
  select count(*) into v_n from kpi_entries k join employees e on e.id = k.employee_id
   where k.status = 'pending' and (v_boss or (v_emp is not null and e.manager_id = v_emp and e.id <> v_emp));
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'KPI results to approve', 'ar', 'نتائج مؤشرات بانتظار الاعتماد', 'n', v_n, 'page', 'kpi', 'action', 'kpi-tab-approvals'); end if;

  -- make-up day claims
  select count(*) into v_n from leave_makeups m join employees e on e.id = m.employee_id
   where m.status = 'pending' and (v_boss or (v_emp is not null and e.manager_id = v_emp and e.id <> v_emp));
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Make-up day claims', 'ar', 'طلبات أيام تعويض', 'n', v_n, 'page', 'leave', 'action', 'leave-tab-makeup'); end if;

  if v_boss then
    select count(*) into v_n from app_users a where a.approval_status = 'pending';
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Sign-ups to approve', 'ar', 'حسابات جديدة بانتظار الموافقة', 'n', v_n, 'page', 'users'); end if;
    select count(*) into v_n from password_reset_requests r where r.status = 'pending';
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Password reset requests', 'ar', 'طلبات إعادة تعيين كلمة المرور', 'n', v_n, 'page', 'users'); end if;
  end if;

  -- weekly Engaz upload overdue (sales team leaders, and CEO/HR)
  v_lead := v_emp is not null and v_role <> 'staff' and exists (
    select 1 from employees e left join departments d on d.id = e.department_id
     where e.id = v_emp
       and ((d.name_en || ' ' || coalesce(d.name_ar, '')) ~* 'sales|مبيعات' or coalesce(e.job_title_en, '') ~* 'sales' or coalesce(e.job_title_ar, '') ~ 'مبيعات')
       and (exists (select 1 from employees r where r.manager_id = e.id and r.status = 'active')
            or coalesce(e.job_title_en, '') ~* 'leader|manager|head|supervisor|director' or coalesce(e.job_title_ar, '') ~ 'مدير|قائد|رئيس|مشرف'));
  if v_lead or v_boss then
    select max(created_at) into v_last from engaz_imports;
    if v_last is null or v_last < now() - interval '7 days' then
      v_items := v_items || jsonb_build_object('en', 'Weekly Engaz upload overdue', 'ar', 'تحديث إنجاز الأسبوعي متأخر', 'n', 1, 'page', 'kpi', 'action', 'kpi-tab-engaz');
    end if;
  end if;


  -- attendance deductions excused or edited by the CEO/HR in Attendance -> Totals (migration_069): the accountant checks them
  -- (last 31 days; a month whose payroll is already approved is left out)
  if v_role = 'accountant' then
    select count(*) into v_n from attendance_adjustments a join employees e on e.id = a.employee_id
     where a.updated_at >= now() - interval '31 days'
       and not exists (select 1 from payroll_runs r where r.year = a.year and r.month = a.month and r.branch_id = e.branch_id and r.status = 'approved');
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Attendance deductions excused / edited — to check', 'ar', 'خصومات حضور معفاة أو معدّلة — للمراجعة', 'n', v_n, 'page', 'attendance', 'action', 'att-tab-totals'); end if;
  end if;

  return jsonb_build_object('n', (select coalesce(sum((x->>'n')::int), 0) from jsonb_array_elements(v_items) x), 'items', v_items);
end;
$fn$;

notify pgrst, 'reload schema';
