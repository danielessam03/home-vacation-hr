-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_070.sql
-- Annual leave must be requested at least N days before it starts (Daniel, 2026-11-29: "no one can request an
-- annual leave unless it's 4+ days before"). N lives in app_settings leave_policy.annual_notice_days (default 4,
-- editable in Settings -> Leave policy). Enforced in the database for EVERYONE — staff, managers, HR, the CEO.
-- History imports (import_key set) are not affected. Additive only. Applied 2026-11-29.
-- =====================================================================

-- 1. the number, next to the other leave rules
insert into public.app_settings (key, value)
select 'leave_policy', '{"annual_notice_days": 4}'::jsonb
 where not exists (select 1 from public.app_settings where key = 'leave_policy');
update public.app_settings
   set value = coalesce(value, '{}'::jsonb) || '{"annual_notice_days": 4}'::jsonb
 where key = 'leave_policy' and not (coalesce(value, '{}'::jsonb) ? 'annual_notice_days');

-- 2. the guard: refuses an annual leave request that starts too soon (Egypt date)
create or replace function public.leave_req_notice_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_code  text;
  v_days  int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
begin
  if new.import_key is not null then return new; end if;                         -- imported history, not a request
  select code into v_code from leave_types where id = new.leave_type_id;
  if coalesce(v_code, '') <> 'annual' then return new; end if;
  select coalesce((value->>'annual_notice_days')::int, 4) into v_days from app_settings where key = 'leave_policy';
  v_days := coalesce(v_days, 4);
  if v_days > 0 and new.start_date < v_today + v_days then
    raise exception 'ANNUAL_NOTICE:% annual leave must be requested at least % days before it starts (earliest start %)', v_days, v_days, v_today + v_days
      using errcode = 'check_violation';
  end if;
  return new;
end $$;

drop trigger if exists trg_leave_req_notice on public.leave_requests;
create trigger trg_leave_req_notice before insert on public.leave_requests
  for each row execute function public.leave_req_notice_guard();

notify pgrst, 'reload schema';
