-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_075.sql
-- Late annual leaves (Daniel, 2026-12-02: "the CEOs are the ones who are able to add annual leaves even after the
-- leave was done — I want to be able to log late annual leaves for anyone"). The notice rule of migration_070
-- (annual leave N days before it starts) now skips a request filed by a CEO login: a CEO may log an annual leave
-- for anyone on any dates, past ones included. Everyone else is still held to the notice.
-- ADDITIVE ONLY. Safe to re-run. Applied 2026-12-02.
-- =====================================================================

create or replace function public.leave_req_notice_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_code  text;
  v_days  int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
begin
  if new.import_key is not null then return new; end if;                         -- imported history, not a request
  if public.has_role('ceo') then return new; end if;                              -- migration_075: the CEO logs late leaves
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

notify pgrst, 'reload schema';
