-- =====================================================================
-- Home Vacation HR & Payroll  --  migration_073.sql   (Finance bell, shared database)
-- 🔔 hv_alerts_fin gains two HV Finance phase-3 items, read through public.fin_alert_counts() (HV Finance sql/035):
--   «استحقاقات للإنشاء أو الترحيل» (Dues to raise or post → #go/alerts) = dues_to_raise + dues_to_post
--   «ملاك جاهزون للصرف» (Owners ready to pay → #go/owners)            = owners_ready
-- A strict superset of migration_054's hv_alerts_fin (every line kept): the new block sits inside the existing
-- "p_uid = auth.uid()" branch, right after «إيجارات مستحقة», and swallows any error the same way (the bell never breaks).
-- hv_alert_counts() is not touched. Until Finance sql/035 is applied the two items simply stay hidden.
-- ADDITIVE ONLY. Safe to re-run.
-- =====================================================================

do $$ begin
  if to_regprocedure('public.fin_alert_counts()') is null then
    raise notice 'migration_073: public.fin_alert_counts() does not exist yet — the two Finance items stay hidden until HV Finance sql/035 is applied';
  end if;
end $$;

-- ---------------------------------------------------------------- 🔔 Finance: migration_054's hv_alerts_fin + the dues and owners-ready items
create or replace function public.hv_alerts_fin(p_uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare
  v_role text;
  v_items jsonb := '[]'::jsonb;
  v_n int;
  v_late int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_c jsonb;   -- migration_073: the Finance counts (fin_alert_counts)
begin
  select public.fin_role_of(a) into v_role from app_users a where a.id = p_uid and a.is_active and coalesce(a.access_fin, false);
  if v_role is null then return null; end if;

  -- tasks given to me (migration_054)
  select count(*) filter (where t.due_date is null or t.due_date >= v_today), count(*) filter (where t.due_date < v_today)
    into v_n, v_late
    from fin_tasks t where t.assigned_to = p_uid and t.status in ('todo', 'doing');
  if v_late > 0 then v_items := v_items || jsonb_build_object('en', 'Your late tasks', 'ar', 'مهامك المتأخرة', 'n', v_late, 'page', 'tasks'); end if;
  if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Your open tasks', 'ar', 'مهامك المفتوحة', 'n', v_n, 'page', 'tasks'); end if;

  if v_role <> 'viewer' then
    select (select count(*) from fin_journals j where j.status = 'draft' and not exists (select 1 from fin_vouchers v where v.journal_id = j.id))
         + (select count(*) from fin_vouchers v where v.status = 'draft')
         + (select count(*) from fin_invoices i where i.status = 'draft' and i.source_table is not null)
         + (select count(*) from fin_bills b where b.status = 'draft' and b.source_table is not null) into v_n;
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Drafts to post', 'ar', 'مسودات بانتظار الترحيل', 'n', v_n, 'page', 'journals'); end if;
    select count(*) into v_n from fin_invoices i where i.kind = 'invoice' and i.status in ('issued','partial') and i.due_date < v_today;
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Overdue invoices', 'ar', 'فواتير متأخرة', 'n', v_n, 'page', 'invoices'); end if;
    select count(*) into v_n from fin_bills b where b.kind = 'bill' and b.status in ('approved','partial') and b.due_date < v_today;
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Overdue bills', 'ar', 'مستحقات موردين متأخرة', 'n', v_n, 'page', 'bills'); end if;
    select count(*) into v_n from fin_tax_returns r where r.status = 'filed' and coalesce(r.amount_due, 0) > 0;
    if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Filed tax returns not yet paid', 'ar', 'إقرارات ضريبية لم تُسدد', 'n', v_n, 'page', 'tax'); end if;
    if p_uid = auth.uid() then
      begin
        select count(*) into v_n from public.fin_rent_reminders() r where r.days_left <= 0;
        if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Rent payments due', 'ar', 'إيجارات مستحقة', 'n', v_n, 'page', 'rentals'); end if;
      exception when others then null;
      end;
      -- migration_073: the monthly dues to raise or post, and the owners ready to pay (HV Finance sql/035 fin_alert_counts)
      begin
        v_c := public.fin_alert_counts();
        v_n := coalesce((v_c ->> 'dues_to_raise')::int, 0) + coalesce((v_c ->> 'dues_to_post')::int, 0);
        if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Dues to raise or post', 'ar', 'استحقاقات للإنشاء أو الترحيل', 'n', v_n, 'page', 'alerts'); end if;
        v_n := coalesce((v_c ->> 'owners_ready')::int, 0);
        if v_n > 0 then v_items := v_items || jsonb_build_object('en', 'Owners ready to pay', 'ar', 'ملاك جاهزون للصرف', 'n', v_n, 'page', 'owners'); end if;
      exception when others then null;
      end;
    end if;
  end if;
  return jsonb_build_object('n', (select coalesce(sum((x->>'n')::int), 0) from jsonb_array_elements(v_items) x), 'items', v_items);
end;
$fn$;

-- the bell's helpers are called by hv_alert_counts() (security definer), never by a login directly (as migration_054)
revoke all on function public.hv_alerts_fin(uuid) from public, anon, authenticated;

notify pgrst, 'reload schema';
