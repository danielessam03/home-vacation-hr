-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_076.sql
-- Edit a task (Daniel, 2026-12-08: "I want to be able to edit all the tasks on the HR system").
-- hr_task_update(p_id, p_patch): CEO / HR may change any open task; the person who gave a task may change their own.
-- Patch keys (all optional): title, description, employee_id (who does it), due_date, priority, file_id, repeat ('daily' / null).
--   * a new assignee gets the usual 🔔 (same text as a new task);
--   * a task of a daily series: the words, person, priority and file are also written on the series root, so
--     tomorrow's copy carries the change; switching repeat off stops the series; switching it on starts one.
-- ADDITIVE ONLY. Safe to re-run. Applied 2026-12-08.
-- =====================================================================

create or replace function public.hr_task_update(p_id uuid, p_patch jsonb)
returns public.hr_tasks language plpgsql volatile security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid();
  v_t public.hr_tasks;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_title text; v_desc text; v_emp uuid; v_assignee uuid; v_old_assignee uuid; v_prio text; v_due date; v_file uuid; v_rep text;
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
  v_rep := case when p_patch ? 'repeat' then (case when p_patch->>'repeat' = 'daily' then 'daily' else null end) else v_t.repeat end;
  if v_rep = 'daily' and v_due is null then v_due := v_today; end if;   -- a daily task always has a first day

  update hr_tasks
     set title = v_title, description = v_desc, employee_id = v_emp, assigned_to = v_assignee, priority = v_prio,
         due_date = v_due, file_id = v_file, repeat = v_rep,
         repeat_of = case when v_rep is null then null else repeat_of end,                                  -- off: no longer part of a series
         repeat_stopped_at = case when v_rep = 'daily' and repeat_of is null then null else repeat_stopped_at end,   -- on (as a root): series live again
         updated_at = now()
   where id = p_id returning * into v_t;

  -- a copy of a daily series: the root carries the words / person / priority / file for tomorrow's copies
  if v_t.repeat = 'daily' and v_t.repeat_of is not null then
    update hr_tasks set title = v_title, description = v_desc, employee_id = v_emp, assigned_to = v_assignee, priority = v_prio,
                        file_id = v_file, repeat_stopped_at = null, updated_at = now()
     where id = v_t.repeat_of;
  end if;
  -- repeat switched off on a task that was daily: the series stops (this row keeps its own day)
  if v_rep is null and (p_patch ? 'repeat') and v_root <> v_t.id then
    update hr_tasks set repeat_stopped_at = coalesce(repeat_stopped_at, now()), updated_at = now() where id = v_root and repeat = 'daily';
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

revoke all on function public.hr_task_update(uuid, jsonb) from public, anon;
grant execute on function public.hr_task_update(uuid, jsonb) to authenticated;
notify pgrst, 'reload schema';
