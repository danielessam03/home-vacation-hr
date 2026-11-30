-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_071.sql
-- Trips (Daniel, 2026-11-30):
--   1. every employee sees ONLY their own trips (managers no longer see their team's);
--      the CEO, HR and the accountant see everyone's (the accountant pays them).
--   2. a trip that was not recorded on the phone can be added by hand ("manual" trip):
--      date, purpose, transport, from / to, kilometres, taxi amount. It is NOT counted
--      (no fuel compensation, no taxi fare, not in the payout extract) until the CEO/HR
--      approves it. A manual trip added by the CEO/HR themselves is approved at once.
--   3. trip_review(): the CEO/HR approve or reject (with a note). Rejected trips stay
--      visible to the employee with the note.
--   4. 🔔 "Manual trips to approve" for the CEO/HR (hv_alerts_hr).
-- ADDITIVE ONLY. Safe to re-run. Applied 2026-11-30.
-- =====================================================================

-- 1. columns -----------------------------------------------------------
alter table public.trips add column if not exists source          text not null default 'app';
alter table public.trips add column if not exists approval_status text;            -- manual trips only: pending | approved | rejected (null = recorded on the phone)
alter table public.trips add column if not exists from_place      text;
alter table public.trips add column if not exists to_place        text;
alter table public.trips add column if not exists reviewed_by     uuid references public.app_users(id);
alter table public.trips add column if not exists reviewed_at     timestamptz;
alter table public.trips add column if not exists review_note     text;
alter table public.trips drop constraint if exists trips_source_check;
alter table public.trips add constraint trips_source_check check (source in ('app', 'manual'));
alter table public.trips drop constraint if exists trips_approval_check;
alter table public.trips add constraint trips_approval_check check (approval_status is null or approval_status in ('pending', 'approved', 'rejected'));
create index if not exists idx_trips_pending on public.trips(approval_status) where approval_status = 'pending';

-- 2. the guard: a manual trip is closed, has no GPS points, and waits for the CEO/HR;
--    nobody but the CEO/HR can touch the approval fields -----------------------
create or replace function public.trips_manual_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_admin boolean := public.has_role('ceo', 'hr');
begin
  if tg_op = 'INSERT' then
    if new.source = 'manual' then
      if coalesce(new.manual_km, 0) <= 0 and coalesce(new.fare_egp, 0) <= 0 then
        raise exception 'MANUAL_TRIP: a manual trip needs the kilometres or the taxi amount';
      end if;
      new.status      := 'closed';
      new.waypoints   := '[]'::jsonb;
      new.route       := null;
      new.distance_km := null;
      new.ended_at    := coalesce(new.ended_at, new.started_at);
      if v_admin then
        new.approval_status := 'approved'; new.reviewed_by := auth.uid(); new.reviewed_at := now(); new.review_note := null;
      else
        new.approval_status := 'pending';  new.reviewed_by := null;       new.reviewed_at := null;  new.review_note := null;
      end if;
    else
      new.source := 'app'; new.approval_status := null; new.reviewed_by := null; new.reviewed_at := null; new.review_note := null;
    end if;
    return new;
  end if;
  -- UPDATE: the kind of trip never changes; the decision is only taken through trip_review() (which sets hv.trip_review)
  new.source := old.source;
  if current_setting('hv.trip_review', true) is distinct from '1' then
    new.approval_status := old.approval_status; new.reviewed_by := old.reviewed_by; new.reviewed_at := old.reviewed_at; new.review_note := old.review_note;
  end if;
  return new;
end $$;
drop trigger if exists trg_trips_manual_guard on public.trips;
create trigger trg_trips_manual_guard before insert or update on public.trips
  for each row execute function public.trips_manual_guard();

-- 3. the decision --------------------------------------------------------
create or replace function public.trip_review(p_id uuid, p_decision text, p_note text default null)
returns public.trips language plpgsql security definer set search_path = public as $fn$
declare
  v public.trips;
begin
  if not public.has_role('ceo', 'hr') then raise exception 'not allowed'; end if;
  if p_decision not in ('approved', 'rejected') then raise exception 'bad decision'; end if;
  select * into v from public.trips where id = p_id;
  if v.id is null then raise exception 'trip not found'; end if;
  if v.source <> 'manual' then raise exception 'only a manual trip needs a decision'; end if;
  if p_decision = 'rejected' and nullif(trim(coalesce(p_note, '')), '') is null then raise exception 'REVIEW_NOTE: write why the trip is rejected'; end if;
  -- the trigger keeps the old decision on an ordinary update; this flag (this transaction only) lets the decision through
  perform set_config('hv.trip_review', '1', true);
  update public.trips
     set approval_status = p_decision, reviewed_by = auth.uid(), reviewed_at = now(), review_note = nullif(left(trim(coalesce(p_note, '')), 300), '')
   where id = p_id returning * into v;
  perform set_config('hv.trip_review', '0', true);
  return v;
end;
$fn$;
revoke all on function public.trip_review(uuid, text, text) from public, anon;
grant execute on function public.trip_review(uuid, text, text) to authenticated;

-- 4. who sees what: own trips only; CEO / HR / accountant see everyone's ------------
drop policy if exists trips_select on public.trips;
create policy trips_select on public.trips for select to authenticated
  using ( public.has_role('ceo', 'hr', 'accountant') or employee_id = public.my_employee_id() );

-- 5. 🔔 for the CEO / HR: manual trips waiting (same function as migration_069 + one block) ------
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
    -- manual trips waiting for a decision (migration_071)
    select count(*) into v_n from trips x where x.source = 'manual' and x.approval_status = 'pending';
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Manual trips to approve', 'ar', 'مشاوير يدوية بانتظار الاعتماد', 'n', v_n, 'page', 'attendance', 'action', 'att-tab-trips'); end if;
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
