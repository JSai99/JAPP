-- 014：同學換瀏覽器或手機時，本人輸入學號就能自行接續，不必找老師重設
-- 背景：iPhone「控制中心的掃描器」、LINE 等 App 內建瀏覽器的儲存空間和 Safari 是分開的（前者關掉就清空），
--       同一支手機再掃一次就會被當成另一支手機，以前只能請老師重設。
-- 只新增欄位與函式，不動任何評分資料。
alter table public.members add column if not exists rebind_count int not null default 0;     -- 自行接續過幾次（老師後台可見）
alter table public.members add column if not exists rebound_at timestamptz;                  -- 最近一次自行接續的時間
alter table public.members add column if not exists rebind_fails int not null default 0;     -- 連續輸入錯誤次數
alter table public.members add column if not exists rebind_locked_until timestamptz;         -- 錯 5 次後暫停 5 分鐘，防止亂猜

-- 錯誤用回傳值表示而不是 raise：raise 會連同錯誤次數一起回復，就擋不住亂猜
create or replace function public.student_rebind(p_code text, p_member uuid, p_token text, p_student_no text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare g groups; m members;
begin
  select * into g from groups where code = upper(trim(p_code));
  if not found then return jsonb_build_object('ok', false, 'error', '找不到這個組別代碼'); end if;
  select * into m from members where id = p_member and group_id = g.id for update;
  if not found then return jsonb_build_object('ok', false, 'error', '名單中沒有這位組員'); end if;
  if p_token is null or length(p_token) < 16 then return jsonb_build_object('ok', false, 'error', '裝置識別碼無效'); end if;
  if m.claim_token = p_token then return jsonb_build_object('ok', true); end if;
  if btrim(m.student_no) = '' then return jsonb_build_object('ok', false, 'error', '名單上沒有你的學號，請找老師重設。'); end if;
  if m.rebind_locked_until > now() then
    return jsonb_build_object('ok', false, 'error', '輸入錯誤太多次，請 5 分鐘後再試，或找老師重設。');
  end if;
  if upper(btrim(coalesce(p_student_no, ''))) <> upper(btrim(m.student_no)) then
    update members set rebind_fails = case when rebind_fails >= 4 then 0 else rebind_fails + 1 end,
                       rebind_locked_until = case when rebind_fails >= 4 then now() + interval '5 minutes' end
     where id = m.id;
    return jsonb_build_object('ok', false, 'error', '學號不符，請再確認一次。');
  end if;
  if exists (select 1 from members x join groups y on y.id = x.group_id
             where y.activity_id = g.activity_id and x.claim_token = p_token and x.id <> m.id) then
    return jsonb_build_object('ok', false, 'error', '這支手機已經選過其他名字，一支手機只能代表一位同學。若選錯了，請找老師重設。');
  end if;
  update members set claim_token = p_token, arrived_at = coalesce(arrived_at, now()),
                     rebind_count = rebind_count + 1, rebound_at = now(), rebind_fails = 0, rebind_locked_until = null
   where id = m.id;
  return jsonb_build_object('ok', true);
end $function$;
revoke execute on function public.student_rebind(text, uuid, text, text) from public;
grant execute on function public.student_rebind(text, uuid, text, text) to anon, authenticated;

-- 多回傳活動 id：學生手機記得期中的代碼時，才能分辨掃到的是同一場換組，還是新的一場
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
    'activity', jsonb_build_object('id', a.id, 'title', a.title, 'scale_max', a.scale_max, 'is_open', a.is_open, 'intra_enabled', a.intra_enabled, 'theme', a.theme, 'inter_paced', a.inter_paced),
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
