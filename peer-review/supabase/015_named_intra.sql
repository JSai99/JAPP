-- 015：組內互評可記名（只有老師看得到評分者）
-- 記名與否跟著活動走（activities.intra_named）。既有活動維持 false：期中答應過學生完全匿名，也沒有記錄可還原。
-- 既有評分資料一筆都不改：舊列的 rater_id 維持 null。
alter table public.activities add column if not exists intra_named boolean not null default false;
alter table public.intra_scores add column if not exists rater_id uuid references public.members(id) on delete set null;
alter table public.pick_votes  add column if not exists rater_id uuid references public.members(id) on delete set null;

-- 已經有人送出組內評分或票選後，就不能再切換記名與否（學生送出時看到的說明必須算數）
create or replace function public._lock_intra_named() returns trigger
 language plpgsql security definer set search_path to 'public'
as $function$
begin
  if new.intra_named is distinct from old.intra_named and (
       exists (select 1 from intra_done d join members m on m.id = d.rater_id join groups g on g.id = m.group_id where g.activity_id = old.id)
    or exists (select 1 from pick_done d join criteria c on c.id = d.criterion_id where c.activity_id = old.id)) then
    raise exception '已經有學生送出組內評分，不能再切換記名設定' using errcode = 'P0001';
  end if;
  return new;
end $function$;
revoke execute on function public._lock_intra_named() from public, anon, authenticated;
drop trigger if exists lock_intra_named on public.activities;
create trigger lock_intra_named before update on public.activities for each row execute function public._lock_intra_named();

-- 學生頁據此決定顯示哪一句說明
create or replace function public.student_enter(p_code text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare g groups; a activities;
begin
  select * into g from groups where code = upper(trim(p_code));
  if not found then raise exception '找不到這個組別代碼' using errcode = 'P0001'; end if;
  select * into a from activities where id = g.activity_id;
  return jsonb_build_object(
    'activity', jsonb_build_object('id', a.id, 'title', a.title, 'scale_max', a.scale_max, 'is_open', a.is_open, 'intra_enabled', a.intra_enabled, 'intra_named', a.intra_named, 'theme', a.theme, 'inter_paced', a.inter_paced),
    'group', jsonb_build_object('id', g.id, 'name', g.name, 'position', g.position, 'report_order', g.report_order),
    'criteria', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'kind', c.kind, 'label', c.label, 'description', c.description, 'qtype', c.qtype, 'required', c.required) order by c.kind, c.position)
                          from criteria c where c.activity_id = a.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'claimed', m.claim_token is not null) order by m.position)
                         from members m where m.group_id = g.id), '[]'::jsonb),
    'other_groups', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'position', o.position, 'report_order', o.report_order,
                                                                  'opened_at', o.inter_opened_at, 'ended_at', _group_ended_at(o.id))
                                               order by o.report_order nulls last, o.position)
                              from groups o where o.activity_id = a.id and o.id <> g.id), '[]'::jsonb)
  );
end $function$;

create or replace function public.student_rate_member(p_code text, p_member uuid, p_token text, p_target uuid, p_scores jsonb, p_comment text)
 returns void language plpgsql security definer set search_path to 'public'
as $function$
declare m members; a activities; t members; clean jsonb;
begin
  m := _student_member(p_code, p_member, p_token);
  select a2.* into a from activities a2 join groups g on g.activity_id = a2.id where g.id = m.group_id;
  if not a.is_open then raise exception '老師尚未開放評分，或評分已結束' using errcode = 'P0001'; end if;
  if not a.intra_enabled then raise exception '這次活動沒有組內互評' using errcode = 'P0001'; end if;
  select * into t from members where id = p_target and group_id = m.group_id;
  if not found then raise exception '只能評自己組內的組員' using errcode = 'P0001'; end if;
  if t.id = m.id then raise exception '不能評自己' using errcode = 'P0001'; end if;
  clean := _check_scores(a.id, 'intra', p_scores, a.scale_max);
  perform _check_texts(a.id, 'intra', p_comment);
  insert into intra_done (rater_id, target_member_id) values (m.id, t.id);
  insert into intra_scores (target_member_id, scores, comment, rater_id)
  values (t.id, clean, left(coalesce(p_comment, ''), 2000), case when a.intra_named then m.id end);
exception when unique_violation then
  raise exception '你已經評過這位組員了' using errcode = 'P0001';
end $function$;

create or replace function public.student_pick(p_code text, p_member uuid, p_token text, p_criterion uuid, p_target uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare m members; a activities; c criteria;
begin
  m := _student_member(p_code, p_member, p_token);
  select a2.* into a from activities a2 join groups g on g.activity_id = a2.id where g.id = m.group_id;
  if not a.is_open then raise exception '老師尚未開放評分，或評分已結束' using errcode = 'P0001'; end if;
  select * into c from criteria where id = p_criterion and activity_id = a.id and qtype = 'pick';
  if not found then raise exception '找不到這個題目' using errcode = 'P0001'; end if;
  if c.kind = 'inter' then
    if not exists (select 1 from groups where id = p_target and activity_id = a.id and id <> m.group_id) then
      raise exception '只能選其他組' using errcode = 'P0001'; end if;
    insert into pick_done (rater_id, criterion_id) values (m.id, c.id);
    insert into pick_votes (criterion_id, voter_group_id, target_group_id) values (c.id, m.group_id, p_target);
  else
    if not a.intra_enabled then raise exception '這次活動沒有組內互評' using errcode = 'P0001'; end if;
    if not exists (select 1 from members where id = p_target and group_id = m.group_id and id <> m.id) then
      raise exception '只能選自己組內的其他組員' using errcode = 'P0001'; end if;
    insert into pick_done (rater_id, criterion_id) values (m.id, c.id);
    insert into pick_votes (criterion_id, voter_group_id, target_member_id, rater_id)
    values (c.id, m.group_id, p_target, case when a.intra_named then m.id end);
  end if;
exception when unique_violation then
  raise exception '你已經回答過這一題了' using errcode = 'P0001';
end $$;
