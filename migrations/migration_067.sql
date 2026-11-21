-- migration_067: HR tasks that repeat every day.
-- A task created with repeat = 'daily' is the ROOT of a series. Every day (the first time anyone opens the Tasks
-- page — the app calls hr_tasks_rollover on load) a copy for today is created for the same person, until the
-- series is stopped: cancelling ANY task of the series (root or copy) stops it (repeat_stopped_at on the root).
-- Done never affects the series. Copies carry repeat = 'daily' (for the 🔁 badge) and repeat_of = root id.
alter table public.hr_tasks add column if not exists repeat text;
alter table public.hr_tasks add column if not exists repeat_of uuid references public.hr_tasks(id) on delete set null;
alter table public.hr_tasks add column if not exists repeat_stopped_at timestamptz;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'hr_tasks_repeat_check') then
    alter table public.hr_tasks add constraint hr_tasks_repeat_check check (repeat is null or repeat in ('daily'));
  end if;
end $$;
create index if not exists hr_tasks_repeat_of_idx on public.hr_tasks (repeat_of) where repeat_of is not null;

-- create: accepts p_task->>'repeat' = 'daily'
create or replace function public.hr_task_create(p_task jsonb)
returns public.hr_tasks language plpgsql security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid(); v_emp uuid; v_t public.hr_tasks; v_name text; v_file uuid; v_sort int; v_rep text;
begin
  if v_uid is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  v_emp := nullif(p_task->>'employee_id', '')::uuid;
  if v_emp is null then raise exception 'EMPLOYEE_REQUIRED'; end if;
  if not public.hr_can_give(v_emp) then raise exception 'NOT_ALLOWED' using errcode = '42501'; end if;
  if btrim(coalesce(p_task->>'title', '')) = '' then raise exception 'TITLE_REQUIRED'; end if;
  v_file := nullif(p_task->>'file_id', '')::uuid;
  if v_file is not null and not exists (select 1 from hr_task_files where id = v_file) then raise exception 'FILE_NOT_FOUND'; end if;
  v_rep := case when p_task->>'repeat' = 'daily' then 'daily' else null end;
  select coalesce(nullif(a.full_name_en, ''), a.full_name_ar, a.username) into v_name from app_users a where a.id = v_uid;
  select coalesce(max(sort), 0) + 1 into v_sort from hr_tasks where file_id is not distinct from v_file;
  insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, status, source, created_by, created_by_name, file_id, sort, repeat)
  select btrim(p_task->>'title'), nullif(btrim(coalesce(p_task->>'description', '')), ''), v_emp, e.user_id,
         case when p_task->>'priority' in ('low', 'normal', 'high', 'urgent') then p_task->>'priority' else 'normal' end,
         -- a daily task always has a first day: today when none was given
         coalesce(nullif(p_task->>'due_date', '')::date, case when v_rep is not null then (now() at time zone 'Africa/Cairo')::date end),
         'todo', 'hr', v_uid, v_name, v_file, v_sort, v_rep
    from employees e where e.id = v_emp
  returning * into v_t;
  return v_t;
end;
$fn$;

-- cancelling any task of a daily series stops the series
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
    if v_t.repeat = 'daily' then
      update hr_tasks set repeat_stopped_at = coalesce(repeat_stopped_at, now()), updated_at = now()
       where id = coalesce(v_t.repeat_of, v_t.id);
    end if;
  else
    raise exception 'BAD_STATUS';
  end if;
  return v_t;
end;
$fn$;

-- today's copies of every live daily series (idempotent; the app calls it when the Tasks page loads)
create or replace function public.hr_tasks_rollover()
returns integer language plpgsql volatile security definer set search_path = public as $fn$
declare
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_n integer := 0;
  r record;
begin
  if auth.uid() is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  for r in
    select root.*
      from hr_tasks root
      join employees e on e.id = root.employee_id and e.status = 'active'
     where root.repeat = 'daily' and root.repeat_of is null and root.repeat_stopped_at is null
       and root.status <> 'cancelled' and coalesce(root.due_date, v_today) < v_today
       and not exists (select 1 from hr_tasks c where (c.id = root.id or c.repeat_of = root.id) and c.due_date = v_today)
       and (root.file_id is null or exists (select 1 from hr_task_files f where f.id = root.file_id and f.status <> 'archived'))
  loop
    insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, status, source, created_by, created_by_name, file_id, sort, repeat, repeat_of)
    select r.title, r.description, r.employee_id, e.user_id, r.priority, v_today, 'todo', r.source, r.created_by, r.created_by_name, r.file_id,
           (select coalesce(max(sort), 0) + 1 from hr_tasks where file_id is not distinct from r.file_id), 'daily', r.id
      from employees e where e.id = r.employee_id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$fn$;

revoke all on function public.hr_tasks_rollover() from public, anon;
grant execute on function public.hr_tasks_rollover() to authenticated;
notify pgrst, 'reload schema';
