-- migration_068 (2026-11-23)
--  1. work_sessions_close_stale(): a live session left open from an earlier day is ended (so the next check-in
--     starts a fresh one and the Live board shows today only). Called by the app when the live session loads.
--  2. hr_task_create_many(): one task per chosen person (HR -> Tasks -> Add task now takes several people).
--  3. mgmt_give_task(): the Ops branch now accepts "people" (several), like HR / Finance / Maintenance.
--  4. hv_invoice_contacts + hv_invoices.client_contact_id / client_extra: saved people for the maintenance quotation.

-- 1 ---------------------------------------------------------------------------------------------------------
create or replace function public.work_sessions_close_stale()
returns integer language plpgsql volatile security definer set search_path = public as $fn$
declare v_n integer;
begin
  if auth.uid() is null then raise exception 'NOT_SIGNED_IN' using errcode = '42501'; end if;
  with stale as (
    update work_sessions w
       set status = 'ended',
           ended_at = greatest(w.started_at, coalesce(w.last_heartbeat_at, w.started_at), coalesce(w.last_activity_at, w.started_at),
                               coalesce(w.break_started_at, w.started_at)),
           break_seconds = coalesce(w.break_seconds, 0) + case when w.status = 'break' and w.break_started_at is not null
                             then greatest(0, extract(epoch from (greatest(coalesce(w.last_heartbeat_at, w.break_started_at), w.break_started_at) - w.break_started_at)))::int else 0 end,
           break_started_at = null
     where w.status <> 'ended'
       and (w.started_at at time zone 'Africa/Cairo')::date < (now() at time zone 'Africa/Cairo')::date
     returning w.id, w.employee_id)
  insert into session_events (session_id, employee_id, kind, meta)
  select id, employee_id, 'end', jsonb_build_object('reason', 'stale_auto_close') from stale;
  get diagnostics v_n = row_count;
  return v_n;
end;
$fn$;
revoke all on function public.work_sessions_close_stale() from public, anon;
grant execute on function public.work_sessions_close_stale() to authenticated;

-- 2 ---------------------------------------------------------------------------------------------------------
create or replace function public.hr_task_create_many(p_task jsonb)
returns setof public.hr_tasks language plpgsql security definer set search_path = public as $fn$
declare
  v_uid uuid := auth.uid(); v_ids uuid[]; v_one uuid; v_name text; v_file uuid; v_sort int; v_rep text; v_due date; v_prio text; v_title text; v_desc text;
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
  v_rep := case when p_task->>'repeat' = 'daily' then 'daily' else null end;
  v_prio := case when p_task->>'priority' in ('low', 'normal', 'high', 'urgent') then p_task->>'priority' else 'normal' end;
  v_due := coalesce(nullif(p_task->>'due_date', '')::date, case when v_rep is not null then (now() at time zone 'Africa/Cairo')::date end);
  select coalesce(nullif(a.full_name_en, ''), a.full_name_ar, a.username) into v_name from app_users a where a.id = v_uid;
  select coalesce(max(sort), 0) into v_sort from hr_tasks where file_id is not distinct from v_file;
  return query
  insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, status, source, created_by, created_by_name, file_id, sort, repeat)
  select v_title, v_desc, e.id, e.user_id, v_prio, v_due, 'todo', 'hr', v_uid, v_name, v_file, v_sort + (row_number() over (order by e.full_name_en))::int, v_rep
    from employees e where e.id = any (v_ids)
  returning *;
end;
$fn$;
revoke all on function public.hr_task_create_many(jsonb) from public, anon;
grant execute on function public.hr_task_create_many(jsonb) to authenticated;

-- 3 ---------------------------------------------------------------------------------------------------------
-- Same as the live definition (migrations 053/054 + later) except the Ops branch: "people" (array) and/or "assigned_to";
-- the first is the main assignee, the rest go to ops_tasks.assigned_to_multi.
CREATE OR REPLACE FUNCTION public.mgmt_give_task(p_system text, p_task jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid uuid := auth.uid();
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_by text; v_id text; v_title text; v_names text; v_due date;
  v_type hv_task_types%rowtype; v_loc text; v_prop bigint; v_src bigint; v_dst bigint; v_people bigint[]; v_start date; v_end date; v_subs jsonb;
  v_assignee uuid; v_prio text; v_due_at timestamptz; v_cprop uuid; v_ctype text;
  v_ids uuid[]; v_new text[]; v_desc text; v_ftype text; v_amount numeric; v_cur text; v_me text;
begin
  perform public.mgmt_require();
  select coalesce((select u.name from hv_users u where u.auth_user_id = v_uid limit 1), nullif(a.full_name_ar, ''), a.full_name_en, a.username),
         coalesce(nullif(a.full_name_en, ''), a.username)
    into v_by, v_me from app_users a where a.id = v_uid;

  if p_system = 'maint' then
    select * into v_type from hv_task_types where id = (p_task ->> 'task_type_id')::bigint;
    if v_type.id is null then raise exception 'TASK_TYPE_REQUIRED'; end if;
    v_loc := coalesce(nullif(p_task ->> 'location_type', ''), 'unit_only');
    if v_loc not in ('unit_only', 'store_only', 'store_to_unit', 'unit_to_store', 'store_to_store', 'general') then raise exception 'BAD_LOCATION_TYPE'; end if;
    v_prop := nullif(p_task ->> 'property_id', '')::bigint; v_src := nullif(p_task ->> 'source_store', '')::bigint; v_dst := nullif(p_task ->> 'destination_store', '')::bigint;
    if v_loc in ('unit_only', 'store_to_unit', 'unit_to_store') and not exists (select 1 from hv_properties where id = v_prop) then raise exception 'PROPERTY_REQUIRED'; end if;
    if v_loc in ('store_only', 'store_to_unit', 'store_to_store') and not exists (select 1 from hv_stores where id = v_src) then raise exception 'STORE_REQUIRED'; end if;
    if v_loc in ('unit_to_store', 'store_to_store') and not exists (select 1 from hv_stores where id = v_dst) then raise exception 'STORE_REQUIRED'; end if;
    if v_loc = 'store_to_store' and v_src = v_dst then raise exception 'SAME_STORE'; end if;
    if v_loc not in ('unit_only', 'store_to_unit', 'unit_to_store') then v_prop := null; end if;
    if v_loc not in ('store_only', 'store_to_unit', 'store_to_store') then v_src := null; end if;
    if v_loc not in ('unit_to_store', 'store_to_store') then v_dst := null; end if;
    select array_agg(distinct (x #>> '{}')::bigint) into v_people from jsonb_array_elements(coalesce(p_task -> 'people', '[]'::jsonb)) x;
    if v_people is null or exists (select 1 from unnest(v_people) i where not exists (select 1 from hv_users u where u.id = i and coalesce(u.is_active, true))) then raise exception 'ASSIGNEE_REQUIRED'; end if;
    v_start := coalesce(nullif(p_task ->> 'start_date', '')::date, v_today);
    v_end := coalesce(nullif(p_task ->> 'end_date', '')::date, v_start);
    if v_end < v_start then raise exception 'END_BEFORE_START'; end if;
    v_subs := case when jsonb_typeof(p_task -> 'subtasks') = 'array' and jsonb_array_length(p_task -> 'subtasks') > 0 then p_task -> 'subtasks' else coalesce(v_type.subtasks, '[]'::jsonb) end;
    if jsonb_array_length(v_subs) = 0 then raise exception 'SUBTASK_REQUIRED'; end if;
    if nullif(p_task ->> 'file_id', '') is not null and not exists (select 1 from hv_task_files f where f.id = (p_task ->> 'file_id')::bigint) then raise exception 'FILE_NOT_FOUND'; end if;
    insert into hv_tasks (task_type_id, location_type, property_id, source_store, destination_store, assigned_to, assigned_to_multi,
                          task_date, start_date, end_date, is_range, admin_notes, checked_subtasks, employee_progress, final_revision_by_employee,
                          employee_notes, extra_work, custom_subtasks, audit_trail, recurrence_config, file_id)
    values (v_type.id, v_loc, v_prop, v_src, v_dst, v_people[1], to_jsonb(v_people),
            v_start, v_start, v_end, v_end > v_start, coalesce(p_task ->> 'notes', ''), '[]'::jsonb, '{}'::jsonb, false,
            '', '', v_subs,
            jsonb_build_array(jsonb_build_object('action', 'إنشاء المهمة من HV Management' || case when v_end > v_start then ' (' || v_start || ' → ' || v_end || ')' else '' end || ' مع ' || jsonb_array_length(v_subs) || ' بنود',
                                                 'by', v_by, 'timestamp', now())),
            null, nullif(p_task ->> 'file_id', '')::bigint)
    returning id::text into v_id;
    v_title := v_type.title; v_due := v_end;
    select string_agg(u.name, ', ' order by u.name) into v_names from hv_users u where u.id = any (v_people);

  elsif p_system = 'ops' then
    v_title := btrim(coalesce(p_task ->> 'title', ''));
    if v_title = '' then raise exception 'TITLE_REQUIRED'; end if;
    select array_agg(distinct (x #>> '{}')::uuid) into v_ids
      from jsonb_array_elements(case when jsonb_typeof(p_task -> 'people') = 'array' then p_task -> 'people' else '[]'::jsonb end) x;
    v_assignee := nullif(p_task ->> 'assigned_to', '')::uuid;
    if v_assignee is not null then v_ids := array_prepend(v_assignee, coalesce(array_remove(v_ids, v_assignee), '{}'::uuid[])); end if;
    if v_ids is null or array_length(v_ids, 1) is null
       or exists (select 1 from unnest(v_ids) i where not exists (select 1 from app_users a where a.id = i and a.is_active and coalesce(a.access_ops, false))) then
      raise exception 'ASSIGNEE_REQUIRED';
    end if;
    v_prio := coalesce(nullif(p_task ->> 'priority', ''), 'normal');
    if v_prio not in ('low', 'normal', 'high', 'urgent') then raise exception 'BAD_PRIORITY'; end if;
    v_due_at := nullif(p_task ->> 'due_at', '')::timestamptz;
    insert into ops_tasks (title, description, task_type, assigned_to, assigned_to_multi, priority, due_at, created_by)
    values (v_title, nullif(btrim(coalesce(p_task ->> 'description', '')), ''), nullif(p_task ->> 'task_type', ''), v_ids[1],
            case when array_length(v_ids, 1) > 1 then v_ids[2:] else '{}'::uuid[] end, v_prio::ops_task_priority, v_due_at, v_uid)
    returning id::text into v_id;
    v_due := (v_due_at at time zone 'Africa/Cairo')::date;
    select string_agg(coalesce(nullif(a.full_name_en, ''), a.username), ', ' order by a.full_name_en) into v_names from app_users a where a.id = any (v_ids);

  elsif p_system = 'crm' then
    v_title := btrim(coalesce(p_task ->> 'title', ''));
    if v_title = '' then raise exception 'TITLE_REQUIRED'; end if;
    v_cprop := nullif(p_task ->> 'property_id', '')::uuid;
    if v_cprop is null or not exists (select 1 from properties where id = v_cprop) then raise exception 'PROPERTY_REQUIRED'; end if;
    v_ctype := coalesce(nullif(p_task ->> 'task_type', ''), 'other');
    if v_ctype not in ('cleaning', 'maintenance', 'inspection', 'collection', 'other') then raise exception 'BAD_TASK_TYPE'; end if;
    v_prio := coalesce(nullif(p_task ->> 'priority', ''), 'high');
    if v_prio not in ('normal', 'high', 'urgent') then raise exception 'BAD_PRIORITY'; end if;
    v_start := coalesce(nullif(p_task ->> 'start_date', '')::date, v_today);
    v_end := coalesce(nullif(p_task ->> 'end_date', '')::date, v_start);
    if v_end < v_start then raise exception 'END_BEFORE_START'; end if;
    insert into tasks (property_id, title, task_type, start_date, end_date, is_range, priority, status, notes)
    values (v_cprop, v_title, v_ctype, v_start, v_end, v_end > v_start, v_prio, 'pending', nullif(btrim(coalesce(p_task ->> 'notes', '')), ''))
    returning id::text into v_id;
    insert into activity (property_id, kind, description, at) values (v_cprop, 'task', 'مهمة من HV Management: ' || v_title, now());   -- the CRM's own log line
    v_due := v_end;
    select p.name into v_names from properties p where p.id = v_cprop;

  elsif p_system in ('hr', 'fin') then
    v_title := btrim(coalesce(p_task ->> 'title', ''));
    if v_title = '' then raise exception 'TITLE_REQUIRED'; end if;
    v_desc := nullif(btrim(coalesce(p_task ->> 'description', '')), '');
    v_prio := coalesce(nullif(p_task ->> 'priority', ''), 'normal');
    if v_prio not in ('low', 'normal', 'high', 'urgent') then raise exception 'BAD_PRIORITY'; end if;
    v_due := nullif(p_task ->> 'due_date', '')::date;
    if v_due < v_today then raise exception 'DUE_IN_PAST'; end if;
    select array_agg(distinct (x #>> '{}')::uuid) into v_ids
      from jsonb_array_elements(case when jsonb_typeof(p_task -> 'people') = 'array' then p_task -> 'people' else '[]'::jsonb end) x;
    if v_ids is null then raise exception 'ASSIGNEE_REQUIRED'; end if;

    if p_system = 'hr' then
      -- only active employees whose HR login works can see the task
      if exists (select 1 from unnest(v_ids) i where not exists (
                   select 1 from employees e join app_users a on a.id = e.user_id
                    where e.id = i and e.status = 'active' and a.is_active and coalesce(a.access_hr, true) and coalesce(a.approval_status, 'approved') = 'approved')) then
        raise exception 'ASSIGNEE_REQUIRED';
      end if;
      if nullif(p_task ->> 'file_id', '') is not null and not exists (select 1 from hr_task_files f where f.id = (p_task ->> 'file_id')::uuid) then raise exception 'FILE_NOT_FOUND'; end if;
      with ins as (
        insert into hr_tasks (title, description, employee_id, assigned_to, priority, due_date, source, created_by, created_by_name, file_id, sort)
        select v_title, v_desc, e.id, e.user_id, v_prio, v_due, 'mgmt', v_uid, v_me, nullif(p_task ->> 'file_id', '')::uuid,
               coalesce((select max(t.sort) from hr_tasks t where t.file_id is not distinct from nullif(p_task ->> 'file_id', '')::uuid), 0) + row_number() over (order by e.full_name_en)
          from employees e where e.id = any (v_ids)
        returning id, employee_id)
      select array_agg(ins.id::text order by e.full_name_en), string_agg(coalesce(nullif(e.full_name_en, ''), e.full_name_ar), ', ' order by e.full_name_en)
        into v_new, v_names from ins join employees e on e.id = ins.employee_id;
    else
      v_ftype := coalesce(nullif(p_task ->> 'task_type', ''), 'other');
      if v_ftype not in ('collect', 'pay', 'invoice', 'entries', 'reconcile', 'tax', 'report', 'other') then raise exception 'BAD_TASK_TYPE'; end if;
      v_amount := nullif(p_task ->> 'amount', '')::numeric;
      if v_amount is not null and v_amount <= 0 then raise exception 'BAD_AMOUNT'; end if;
      v_cur := case when v_amount is null then null else coalesce(nullif(p_task ->> 'currency', ''), 'EGP') end;
      if v_cur is not null and not exists (select 1 from fin_currencies c where c.code = v_cur) then raise exception 'BAD_CURRENCY'; end if;
      if exists (select 1 from unnest(v_ids) i where not exists (select 1 from app_users a where a.id = i and a.is_active and coalesce(a.access_fin, false))) then
        raise exception 'ASSIGNEE_REQUIRED';
      end if;
      with ins as (
        insert into fin_tasks (title, description, task_type, assigned_to, employee_id, amount, currency, priority, due_date, source, created_by, created_by_name)
        select v_title, v_desc, v_ftype, a.id, (select e.id from employees e where e.user_id = a.id and e.status = 'active' limit 1),
               round(v_amount, 2), v_cur, v_prio, v_due, 'mgmt', v_uid, v_me
          from app_users a where a.id = any (v_ids)
        returning id, assigned_to)
      select array_agg(ins.id::text order by a.full_name_en), string_agg(coalesce(nullif(a.full_name_en, ''), a.username), ', ' order by a.full_name_en)
        into v_new, v_names from ins join app_users a on a.id = ins.assigned_to;
    end if;
    v_id := v_new[1];
    -- not written to mgmt_task_log (its system check is maint / ops / crm): the task row itself remembers it (source 'mgmt')
    return jsonb_build_object('system', p_system, 'id', v_id, 'ids', to_jsonb(v_new), 'title', v_title, 'assignees', v_names);

  else
    raise exception 'UNKNOWN_SYSTEM';
  end if;

  insert into mgmt_task_log (system, target_id, title, assignees, due, created_by) values (p_system, v_id, v_title, v_names, v_due, v_uid);
  return jsonb_build_object('system', p_system, 'id', v_id, 'title', v_title, 'assignees', v_names);
end;
$function$;

-- 4 ---------------------------------------------------------------------------------------------------------
create table if not exists public.hv_invoice_contacts (
  id bigserial primary key,
  name text not null,
  phone text,
  phone2 text,
  address text,
  id_number text,
  notes text,
  created_by text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.hv_invoice_contacts enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'hv_invoice_contacts' and policyname = 'allow_all_invoice_contacts') then
    create policy allow_all_invoice_contacts on public.hv_invoice_contacts for all using (true) with check (true);
  end if;
end $$;
grant select, insert, update, delete on public.hv_invoice_contacts to anon, authenticated;
grant usage, select on sequence public.hv_invoice_contacts_id_seq to anon, authenticated;
alter table public.hv_invoices add column if not exists client_contact_id bigint references public.hv_invoice_contacts(id) on delete set null;
alter table public.hv_invoices add column if not exists client_extra jsonb;
notify pgrst, 'reload schema';
