-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_077.sql
-- Repeat on chosen days of the week (Daniel, 2026-12-08: "I want to be able to repeat on specific days of the week").
-- hr_tasks.repeat gains the value 'weekly' with hr_tasks.repeat_days = the days (Postgres dow: 0 = Sunday … 6 = Saturday).
-- The series works exactly like the daily one (migration_067): the root is the first matching day, hr_tasks_rollover()
-- makes today's copy only when today is one of the chosen days, cancelling any copy stops the series, editing (076)
-- writes the days on the root. Create / update accept repeat = 'weekly' + repeat_days = [int, …].
-- ADDITIVE ONLY. Safe to re-run. Applied 2026-12-08.
-- =====================================================================

alter table public.hr_tasks add column if not exists repeat_days smallint[];
alter table public.hr_tasks drop constraint if exists hr_tasks_repeat_check;
alter table public.hr_tasks add constraint hr_tasks_repeat_check check (repeat is null or repeat in ('daily', 'weekly'));

-- the chosen days out of a json array: distinct, 0..6, sorted; null when none
create or replace function public.hr_repeat_days(p_days jsonb)
returns smallint[] language sql immutable as $fn$
  select nullif(array_agg(d order by d), '{}')
    from (select distinct (x #>> '{}')::int::smallint d
            from jsonb_array_elements(case when jsonb_typeof(p_days) = 'array' then p_days else '[]'::jsonb end) x
           where (x #>> '{}') ~ '^[0-6]$') s;
$fn$;

-- the first day on/after p_from that the series runs on
create or replace function public.hr_repeat_first_day(p_rep text, p_days smallint[], p_from date)
returns date language plpgsql immutable as $fn$
declare i int;
begin
  if p_rep <> 'weekly' or p_days is null then return p_from; end if;
  for i in 0..6 loop
    if extract(dow from p_from + i)::smallint = any (p_days) then return p_from + i; end if;
  end loop;
  return p_from;
end;
$fn$;

-- create (several people) --------------------------------------------------------------------------------------
create or replace function public.hr_task_create_many(p_task jsonb)
returns setof public.hr_tasks language plpgsql security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid(); v_ids uuid[]; v_one uuid; v_name text; v_file uuid; v_sort int; v_rep text; v_days smallint[]; v_due date; v_prio text; v_title text; v_desc text;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
begin
  if v_uid is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  select array_agg(distinct (x #>> '{}')::uuid) into v_ids
    from jsonb_array_elements(case when jsonb_typeof(p_task -> 'employee_ids') = 'array' then p_task -> 'employee_ids' else '[]'::jsonb end) x;
  v_one := nullif(p_task->>'employee_id', '')::uuid;
  if v_one is not null then v_ids := array_prepend(v_one, coalesce(array_remove(v_ids, v_one), '{}'::uuid[])); end if;
  if v_ids is null or array_length(v_ids, 1) is null then raise exception 'EMPLOYEE_REQUIRED'; end if;
  if exists (select 1 from unnest(v_ids) i where not public.hr_can_give(i)) then raise exception 'NOT_ALLOWED' using errcode = '42501'; end if;
  v_title := btrim(coalesce(p_task->>'title', ''));
  if v_title = '' then raise exception 'TITLE_REQUIRED'; end if;
  v_desc := nullif(btrim(coalesce(p_task->>'description', '')), '');
  v_file := nullif(p_task->>'file_id', '')::uuid;
  if v_file is not null and not exists (select 1 from hr_task_files where id = v_file) then raise exception 'FILE_NOT_FOUND'; end if;
  v_rep := case when p_task->>'repeat' in ('daily', 'weekly') then p_task->>'repeat' else null end;
  v_days := case when v_rep = 'weekly' then public.hr_repeat_days(p_task -> 'repeat_days') end;
  if v_rep = 'weekly' and v_days is null then raise exception 'DAYS_REQUIRED'; end if;
  v_prio := case when p_task->>'priority' in ('low', 'normal', 'high', 'urgent') then p_task->>'priority' else 'normal' end;
  v_due := nullif(p_task->>'due_date', '')::date;
  if v_rep is not null then v_due := public.hr_repeat_first_day(v_rep, v_days, coalesce(v_due, v_today)); end if;   -- a series always has a first day
  select coalesce(nullif(a.full_name_en, ''), a.full_name_ar, a.username) into v_name from app_users a where a.id = v_uid;
  select coalesce(max(sort), 0) into v_sort from hr_tasks where file_id is not distinct from v_file;
  return query
  insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, status, source, created_by, created_by_name, file_id, sort, repeat, repeat_days)
  select v_title, v_desc, e.id, e.user_id, v_prio, v_due, 'todo', 'hr', v_uid, v_name, v_file, v_sort + (row_number() over (order by e.full_name_en))::int, v_rep, v_days
    from employees e where e.id = any (v_ids)
  returning *;
end;
$fn$;

-- cancelling any task of a series stops the series ------------------------------------------------------------
create or replace function public.hr_task_set_status(p_id uuid, p_status text, p_note text default null)
returns public.hr_tasks language plpgsql volatile security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid();
  v_t public.hr_tasks;
  v_mine boolean;
  v_boss boolean;
begin
  if v_uid is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  select * into v_t from hr_tasks where id = p_id for update;
  if v_t.id is null then raise exception 'TASK_NOT_FOUND'; end if;
  v_mine := v_t.assigned_to = v_uid or exists (select 1 from employees e where e.id = v_t.employee_id and e.user_id = v_uid);
  v_boss := public.has_role('ceo', 'hr');
  if not (coalesce(v_mine, false) or v_boss or v_t.created_by = v_uid) then raise exception 'NOT_YOUR_TASK' using errcode = '42501'; end if;
  if v_t.status in ('done', 'cancelled') then raise exception 'TASK_CLOSED'; end if;
  if p_status = 'doing' and v_mine then
    update hr_tasks set status = 'doing', started_at = coalesce(started_at, now()), updated_at = now() where id = p_id returning * into v_t;
  elsif p_status = 'done' and v_mine then
    update hr_tasks set status = 'done', started_at = coalesce(started_at, now()), completed_at = now(),
                        done_note = nullif(btrim(coalesce(p_note, '')), ''), updated_at = now()
     where id = p_id returning * into v_t;
  elsif p_status = 'cancelled' and (v_boss or v_t.created_by = v_uid) then
    update hr_tasks set status = 'cancelled', cancelled_by = v_uid, cancelled_at = now(), updated_at = now() where id = p_id returning * into v_t;
    if v_t.repeat in ('daily', 'weekly') then
      update hr_tasks set repeat_stopped_at = coalesce(repeat_stopped_at, now()), updated_at = now()
       where id = coalesce(v_t.repeat_of, v_t.id);
    end if;
  else
    raise exception 'BAD_STATUS';
  end if;
  return v_t;
end;
$fn$;

-- today's copies of every live series (idempotent; the app calls it when the Tasks page loads) ------------------
create or replace function public.hr_tasks_rollover()
returns integer language plpgsql volatile security definer set search_path = public as $fn$
declare
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_dow smallint := extract(dow from (now() at time zone 'Africa/Cairo'))::smallint;
  v_n integer := 0;
  r record;
begin
  if auth.uid() is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  for r in
    select root.*
      from hr_tasks root
      join employees e on e.id = root.employee_id and e.status = 'active'
     where root.repeat in ('daily', 'weekly') and root.repeat_of is null and root.repeat_stopped_at is null
       and (root.repeat = 'daily' or v_dow = any (coalesce(root.repeat_days, '{}'::smallint[])))   -- weekly: only on a chosen day
       and root.status <> 'cancelled' and coalesce(root.due_date, v_today) < v_today
       and not exists (select 1 from hr_tasks c where (c.id = root.id or c.repeat_of = root.id) and c.due_date = v_today)
       and (root.file_id is null or exists (select 1 from hr_task_files f where f.id = root.file_id and f.status <> 'archived'))
  loop
    insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, status, source, created_by, created_by_name, file_id, sort, repeat, repeat_days, repeat_of)
    select r.title, r.description, r.employee_id, e.user_id, r.priority, v_today, 'todo', r.source, r.created_by, r.created_by_name, r.file_id,
           (select coalesce(max(sort), 0) + 1 from hr_tasks where file_id is not distinct from r.file_id), r.repeat, r.repeat_days, r.id
      from employees e where e.id = r.employee_id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$fn$;

-- edit (migration_076) with the weekly days -----------------------------------------------------------------------
create or replace function public.hr_task_update(p_id uuid, p_patch jsonb)
returns public.hr_tasks language plpgsql volatile security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid();
  v_t public.hr_tasks;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_title text; v_desc text; v_emp uuid; v_assignee uuid; v_old_assignee uuid; v_prio text; v_due date; v_file uuid; v_rep text; v_days smallint[];
  v_root uuid;
begin
  if v_uid is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  select * into v_t from hr_tasks where id = p_id for update;
  if v_t.id is null then raise exception 'TASK_NOT_FOUND'; end if;
  if not (public.has_role('ceo', 'hr') or v_t.created_by = v_uid) then raise exception 'NOT_ALLOWED' using errcode = '42501'; end if;
  if v_t.status in ('done', 'cancelled') then raise exception 'TASK_CLOSED'; end if;
  v_old_assignee := v_t.assigned_to;
  v_root := coalesce(v_t.repeat_of, v_t.id);   -- the series this task belongs to (itself when it is the root)

  -- what stays and what changes (a key that is absent keeps the old value)
  v_title := case when p_patch ? 'title' then btrim(coalesce(p_patch->>'title', '')) else v_t.title end;
  if v_title = '' then raise exception 'TITLE_REQUIRED'; end if;
  v_desc := case when p_patch ? 'description' then nullif(btrim(coalesce(p_patch->>'description', '')), '') else v_t.description end;
  v_emp := case when p_patch ? 'employee_id' then nullif(p_patch->>'employee_id', '')::uuid else v_t.employee_id end;
  if v_emp is null then raise exception 'EMPLOYEE_REQUIRED'; end if;
  if v_emp is distinct from v_t.employee_id and not public.hr_can_give(v_emp) then raise exception 'NOT_ALLOWED' using errcode = '42501'; end if;
  select e.user_id into v_assignee from employees e where e.id = v_emp;
  if not found then raise exception 'EMPLOYEE_REQUIRED'; end if;
  v_prio := case when p_patch->>'priority' in ('low', 'normal', 'high', 'urgent') then p_patch->>'priority' else v_t.priority end;
  v_due := case when p_patch ? 'due_date' then nullif(p_patch->>'due_date', '')::date else v_t.due_date end;
  v_file := case when p_patch ? 'file_id' then nullif(p_patch->>'file_id', '')::uuid else v_t.file_id end;
  if v_file is not null and not exists (select 1 from hr_task_files where id = v_file) then raise exception 'FILE_NOT_FOUND'; end if;
  v_rep := case when p_patch ? 'repeat' then (case when p_patch->>'repeat' in ('daily', 'weekly') then p_patch->>'repeat' else null end) else v_t.repeat end;
  v_days := case when v_rep = 'weekly' then (case when p_patch ? 'repeat_days' then public.hr_repeat_days(p_patch -> 'repeat_days') else v_t.repeat_days end) end;
  if v_rep = 'weekly' and v_days is null then raise exception 'DAYS_REQUIRED'; end if;
  -- a series switched on here (this task becomes its root): its first day must be a running day
  if v_rep is not null and (v_t.repeat is null or v_t.repeat_of is null) then v_due := public.hr_repeat_first_day(v_rep, v_days, coalesce(v_due, v_today)); end if;

  update hr_tasks
     set title = v_title, description = v_desc, employee_id = v_emp, assigned_to = v_assignee, priority = v_prio,
         due_date = v_due, file_id = v_file, repeat = v_rep, repeat_days = v_days,
         repeat_of = case when v_rep is null then null else repeat_of end,                                  -- off: no longer part of a series
         repeat_stopped_at = case when v_rep is not null and repeat_of is null then null else repeat_stopped_at end,   -- on (as a root): series live again
         updated_at = now()
   where id = p_id returning * into v_t;

  -- a copy of a series: the root carries the words / person / priority / file / days for the next copies
  if v_t.repeat is not null and v_t.repeat_of is not null then
    update hr_tasks set title = v_title, description = v_desc, employee_id = v_emp, assigned_to = v_assignee, priority = v_prio,
                        file_id = v_file, repeat = v_rep, repeat_days = v_days, repeat_stopped_at = null, updated_at = now()
     where id = v_t.repeat_of;
  end if;
  -- repeat switched off on a copy: the series stops (this row keeps its own day)
  if v_rep is null and (p_patch ? 'repeat') and v_root <> v_t.id then
    update hr_tasks set repeat_stopped_at = coalesce(repeat_stopped_at, now()), updated_at = now() where id = v_root and repeat is not null;
  end if;

  -- a new person gets the usual task notification
  if v_t.assigned_to is distinct from v_old_assignee and v_t.assigned_to is not null then
    begin
      perform public.hv_notify(v_t.assigned_to, 'hr', 'task', v_t.id::text, 'Task: ' || v_t.title,
        coalesce('Due ' || to_char(v_t.due_date, 'DD Mon'), 'No due date') || case when v_t.priority in ('high', 'urgent') then ' · ' || v_t.priority else '' end
          || coalesce(' · from ' || v_t.created_by_name, ''),
        'https://home-vacation-hr.pages.dev/#go/tasks');
    exception when others then null;
    end;
  end if;
  return v_t;
end;
$fn$;

revoke all on function public.hr_repeat_days(jsonb), public.hr_repeat_first_day(text, smallint[], date) from public, anon;
grant execute on function public.hr_repeat_days(jsonb), public.hr_repeat_first_day(text, smallint[], date) to authenticated;
notify pgrst, 'reload schema';
