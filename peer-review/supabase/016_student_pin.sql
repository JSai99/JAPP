-- 016：活動可設定「學號加自設密碼」登入
-- 背景：組內互評記名後，冒用別人的名字就有個資與公平問題。原本只靠「先選先贏」加學號接續，同組同學知道彼此學號就能冒用。
-- 做法：活動開啟 pin_required 後，全班掃同一個 QR code（活動代碼），輸入學號，系統找到組別與姓名；
--       第一次登入自設密碼（4 到 20 個字元），之後換手機或瀏覽器都靠密碼；
--       連續猜錯會鎖，密碼只存雜湊（bcrypt），忘記密碼由老師在後台重設。
-- 沒開啟 pin_required 的活動（期中、其他課）行為完全不變。只新增欄位、資料表與函式，不動任何評分資料。

alter table public.activities add column if not exists pin_required boolean not null default false;
-- 全班共用的活動代碼（QR code 用）。8 碼，和 6 碼的組別代碼不會相撞
alter table public.activities add column if not exists join_code text not null default upper(substr(md5(gen_random_uuid()::text), 1, 8));
create unique index if not exists activities_join_code_key on public.activities (join_code);

-- 密碼另外放一張表，開 RLS 且不給任何 policy：前端（含老師後台）都讀不到雜湊，只能透過下面的函式
create table if not exists public.member_pins (
  member_id    uuid primary key references public.members(id) on delete cascade,
  pin_hash     text not null,
  set_at       timestamptz not null default now(),
  fails        int not null default 0,          -- 連續錯誤次數（滿 5 次暫停 15 分鐘）
  total_fails  int not null default 0,          -- 上次成功登入後累計錯誤次數（滿 15 次鎖到老師重設）
  locked_until timestamptz
);
alter table public.member_pins enable row level security;
revoke all on public.member_pins from anon, authenticated;

-- 同一來源的錯誤紀錄，用來限制整體猜測速度
create table if not exists public.pin_fail_log (
  src text not null,
  at  timestamptz not null default now()
);
create index if not exists pin_fail_log_src_at on public.pin_fail_log (src, at);
alter table public.pin_fail_log enable row level security;
revoke all on public.pin_fail_log from anon, authenticated;

-- 來源位址：cf-connecting-ip 與 sb-forwarded-for 由閘道填入，用戶端偽造不了；x-forwarded-for 第一段可以偽造，所以不用
create or replace function public._pin_src()
 returns text
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare h jsonb;
begin
  begin h := current_setting('request.headers', true)::jsonb; exception when others then h := null; end;
  return md5(coalesce(nullif(h->>'cf-connecting-ip', ''), nullif(h->>'sb-forwarded-for', ''), 'none'));
end $function$;

-- 同一來源 10 分鐘內錯 40 次就先擋（全班共用校園網路時，正常打錯遠低於這個數字）
create or replace function public._pin_src_blocked()
 returns boolean
 language sql
 security definer
 set search_path to 'public'
as $function$
  select count(*) >= 40 from pin_fail_log where src = _pin_src() and at > now() - interval '10 minutes'
$function$;

create or replace function public._pin_note_fail()
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  insert into pin_fail_log (src) values (_pin_src());
  delete from pin_fail_log where at < now() - interval '1 day';
end $function$;

-- 第一次登入：學號正確才可設定密碼，並把這個裝置綁給本人
-- 錯誤用回傳值表示而不是 raise：raise 會連同錯誤次數一起回復，就擋不住亂猜
create or replace function public.student_pin_set(p_code text, p_member uuid, p_token text, p_student_no text, p_pin text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare g groups; a activities; m members; no text;
begin
  select * into g from groups where code = upper(trim(p_code));
  if not found then return jsonb_build_object('ok', false, 'error', '找不到這個組別代碼'); end if;
  select * into a from activities where id = g.activity_id;
  if not a.pin_required then return jsonb_build_object('ok', false, 'error', '這場活動不需要設定密碼'); end if;
  select * into m from members where id = p_member and group_id = g.id for update;
  if not found then return jsonb_build_object('ok', false, 'error', '名單中沒有這位組員'); end if;
  if p_token is null or length(p_token) < 16 then return jsonb_build_object('ok', false, 'error', '裝置識別碼無效'); end if;
  if exists (select 1 from member_pins where member_id = m.id) then
    return jsonb_build_object('ok', false, 'code', 'has_pin', 'error', '這個名字已經設定過密碼，請直接輸入密碼。如果不是你設定的，請馬上告訴老師。');
  end if;
  no := upper(btrim(m.student_no));
  if no = '' then return jsonb_build_object('ok', false, 'error', '名單上沒有你的學號，請找老師。'); end if;
  if _pin_src_blocked() or m.rebind_locked_until > now() then
    return jsonb_build_object('ok', false, 'error', '輸入錯誤太多次，請 5 分鐘後再試，或找老師。');
  end if;
  if upper(btrim(coalesce(p_student_no, ''))) <> no then
    update members set rebind_fails = case when rebind_fails >= 4 then 0 else rebind_fails + 1 end,
                       rebind_locked_until = case when rebind_fails >= 4 then now() + interval '5 minutes' end
     where id = m.id;
    perform _pin_note_fail();
    return jsonb_build_object('ok', false, 'error', '學號不符，請再確認一次。');
  end if;
  if length(coalesce(p_pin, '')) not between 4 and 20 then
    return jsonb_build_object('ok', false, 'error', '密碼要 4 到 20 個字。');
  end if;
  if exists (select 1 from members x join groups y on y.id = x.group_id
             where y.activity_id = g.activity_id and x.claim_token = p_token and x.id <> m.id) then
    return jsonb_build_object('ok', false, 'error', '這個裝置已經登入其他同學的名字，一個裝置只能代表一位同學。若選錯了，請找老師重設。');
  end if;
  insert into member_pins (member_id, pin_hash) values (m.id, crypt(p_pin, gen_salt('bf', 8)));
  update members set claim_token = p_token, arrived_at = coalesce(arrived_at, now()), rebind_fails = 0, rebind_locked_until = null
   where id = m.id;
  return jsonb_build_object('ok', true);
end $function$;
revoke execute on function public.student_pin_set(text, uuid, text, text, text) from public;
grant execute on function public.student_pin_set(text, uuid, text, text, text) to anon, authenticated;

-- 之後登入：密碼正確就把這個裝置綁給本人（原本的裝置失效），已送出的評分保留
create or replace function public.student_pin_login(p_code text, p_member uuid, p_token text, p_pin text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare g groups; a activities; m members; p member_pins;
begin
  select * into g from groups where code = upper(trim(p_code));
  if not found then return jsonb_build_object('ok', false, 'error', '找不到這個組別代碼'); end if;
  select * into a from activities where id = g.activity_id;
  if not a.pin_required then return jsonb_build_object('ok', false, 'error', '這場活動不需要密碼'); end if;
  select * into m from members where id = p_member and group_id = g.id for update;
  if not found then return jsonb_build_object('ok', false, 'error', '名單中沒有這位組員'); end if;
  if p_token is null or length(p_token) < 16 then return jsonb_build_object('ok', false, 'error', '裝置識別碼無效'); end if;
  select * into p from member_pins where member_id = m.id for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'no_pin', 'error', '這個名字還沒設定密碼，請先設定。');
  end if;
  if p.locked_until = 'infinity' then
    return jsonb_build_object('ok', false, 'error', '密碼錯誤次數太多，已經鎖定。請找老師重設，已送出的評分會保留。');
  end if;
  if p.locked_until > now() or _pin_src_blocked() then
    return jsonb_build_object('ok', false, 'error', '輸入錯誤太多次，請 15 分鐘後再試，或找老師重設。');
  end if;
  if length(coalesce(p_pin, '')) not between 4 and 20 or crypt(p_pin, p.pin_hash) <> p.pin_hash then
    update member_pins set
      fails = case when fails >= 4 then 0 else fails + 1 end,
      total_fails = total_fails + 1,
      locked_until = case when total_fails >= 14 then 'infinity'::timestamptz
                          when fails >= 4 then now() + interval '15 minutes' end
     where member_id = m.id;
    perform _pin_note_fail();
    return jsonb_build_object('ok', false, 'error', '密碼不對，請再試一次。連續錯 5 次會暫停 15 分鐘。');
  end if;
  if exists (select 1 from members x join groups y on y.id = x.group_id
             where y.activity_id = g.activity_id and x.claim_token = p_token and x.id <> m.id) then
    return jsonb_build_object('ok', false, 'error', '這個裝置已經登入其他同學的名字，一個裝置只能代表一位同學。若選錯了，請找老師重設。');
  end if;
  update member_pins set fails = 0, total_fails = 0, locked_until = null where member_id = m.id;
  if m.claim_token is distinct from p_token then
    update members set claim_token = p_token, arrived_at = coalesce(arrived_at, now()),
                       rebind_count = rebind_count + case when m.claim_token is null then 0 else 1 end,
                       rebound_at = case when m.claim_token is null then rebound_at else now() end
     where id = m.id;
  end if;
  return jsonb_build_object('ok', true);
end $function$;
revoke execute on function public.student_pin_login(text, uuid, text, text) from public;
grant execute on function public.student_pin_login(text, uuid, text, text) to anon, authenticated;

-- 選名字：需要密碼的活動不能只靠「先選先贏」綁定，一定要走上面兩個函式
create or replace function public._student_member(p_code text, p_member uuid, p_token text, p_bind boolean)
 returns members
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare g groups; m members;
begin
  select * into g from groups where code = upper(trim(p_code));
  if not found then raise exception '找不到這個組別代碼' using errcode = 'P0001'; end if;
  select * into m from members where id = p_member and group_id = g.id;
  if not found then raise exception '名單中沒有這位組員' using errcode = 'P0001'; end if;
  if p_token is null or length(p_token) < 16 then raise exception '裝置識別碼無效' using errcode = 'P0001'; end if;
  if m.claim_token is null then
    if not p_bind then raise exception '老師已重設你的名字，請重新選擇' using errcode = 'P0001'; end if;
    if (select pin_required from activities where id = g.activity_id) then
      raise exception '這場活動要用學號和密碼登入，請重新選擇你的名字' using errcode = 'P0001';
    end if;
    if exists (select 1 from members x join groups y on y.id = x.group_id
               where y.activity_id = g.activity_id and x.claim_token = p_token and x.id <> m.id) then
      raise exception '這支手機已經選過其他名字，一支手機只能代表一位同學。若選錯了，請找老師重設。' using errcode = 'P0001';
    end if;
    update members set claim_token = p_token, arrived_at = coalesce(arrived_at, now()) where id = m.id returning * into m;
  elsif m.claim_token <> p_token then
    raise exception '這個名字已經在另一支手機上使用。若是你本人，請找老師重設。' using errcode = 'P0001';
  end if;
  return m;
end $function$;
revoke execute on function public._student_member(text, uuid, text, boolean) from public, anon, authenticated;

-- 學號接續：需要密碼的活動改用密碼，不能只憑學號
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
  if (select pin_required from activities where id = g.activity_id) then
    return jsonb_build_object('ok', false, 'error', '這場活動請用密碼登入。');
  end if;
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

-- 多回傳 pin_required 與每位組員是否已設密碼（前端決定顯示「第一次設定」還是「輸入密碼」）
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
    'activity', jsonb_build_object('id', a.id, 'title', a.title, 'scale_max', a.scale_max, 'is_open', a.is_open, 'intra_enabled', a.intra_enabled, 'intra_named', a.intra_named, 'theme', a.theme, 'inter_paced', a.inter_paced, 'pin_required', a.pin_required,
                                    'join_code', case when a.pin_required then a.join_code end),
    'group', jsonb_build_object('id', g.id, 'name', g.name, 'position', g.position, 'report_order', g.report_order),
    'criteria', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'kind', c.kind, 'label', c.label, 'description', c.description, 'qtype', c.qtype, 'required', c.required) order by c.kind, c.position)
                          from criteria c where c.activity_id = a.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'claimed', m.claim_token is not null,
                                                             'has_pin', exists (select 1 from member_pins p where p.member_id = m.id)) order by m.position)
                         from members m where m.group_id = g.id), '[]'::jsonb),
    'other_groups', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'position', o.position, 'report_order', o.report_order,
                                                                  'opened_at', o.inter_opened_at, 'ended_at', _group_ended_at(o.id))
                                               order by o.report_order nulls last, o.position)
                              from groups o where o.activity_id = a.id and o.id <> g.id), '[]'::jsonb)
  );
end $function$;

-- 全班共用 QR code 進來：只回傳活動名稱與主題，學生接著輸入學號
create or replace function public.student_activity(p_join text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare a activities;
begin
  select * into a from activities where join_code = upper(trim(p_join)) and pin_required;
  if not found then raise exception '找不到這個代碼' using errcode = 'P0001'; end if;
  return jsonb_build_object('id', a.id, 'title', a.title, 'theme', a.theme, 'pin_required', true, 'join_code', a.join_code);
end $function$;
revoke execute on function public.student_activity(text) from public;
grant execute on function public.student_activity(text) to anon, authenticated;

-- 輸入學號：找到本人的組別與姓名（給本人確認），並告知是否已設過密碼
create or replace function public.student_lookup(p_join text, p_student_no text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare a activities; n int; m members; g groups; no text := upper(btrim(coalesce(p_student_no, '')));
begin
  select * into a from activities where join_code = upper(trim(p_join)) and pin_required;
  if not found then return jsonb_build_object('ok', false, 'error', '找不到這個代碼'); end if;
  if _pin_src_blocked() then return jsonb_build_object('ok', false, 'error', '輸入錯誤太多次，請 10 分鐘後再試，或找老師。'); end if;
  select count(*) into n from members x join groups y on y.id = x.group_id
   where y.activity_id = a.id and upper(btrim(x.student_no)) = no and no <> '';
  if n = 0 then
    perform _pin_note_fail();
    return jsonb_build_object('ok', false, 'error', '名單上找不到這個學號，請再確認一次。若確定沒打錯，請找老師。');
  end if;
  if n > 1 then return jsonb_build_object('ok', false, 'error', '名單上這個學號重複了，請找老師。'); end if;
  select x.* into m from members x join groups y on y.id = x.group_id
   where y.activity_id = a.id and upper(btrim(x.student_no)) = no;
  select * into g from groups where id = m.group_id;
  return jsonb_build_object('ok', true, 'code', g.code, 'member', m.id, 'name', m.name,
                            'group_name', g.name, 'group_position', g.position,
                            'has_pin', exists (select 1 from member_pins p where p.member_id = m.id));
end $function$;
revoke execute on function public.student_lookup(text, text) from public;
grant execute on function public.student_lookup(text, text) to anon, authenticated;

-- 老師後台：誰設了密碼、誰被鎖（不回傳雜湊）
create or replace function public.teacher_pin_status(p_activity uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if not is_teacher() then raise exception '只有老師可以使用' using errcode = 'P0001'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('member_id', p.member_id, 'set_at', p.set_at,
                                                       'locked', coalesce(p.locked_until > now(), false), 'locked_forever', coalesce(p.locked_until = 'infinity', false)))
                   from member_pins p join members m on m.id = p.member_id join groups g on g.id = m.group_id
                   where g.activity_id = p_activity), '[]'::jsonb);
end $function$;
revoke execute on function public.teacher_pin_status(uuid) from public, anon;
grant execute on function public.teacher_pin_status(uuid) to authenticated;

-- 老師後台「重設」：清掉密碼與裝置綁定，學生可以重新設定；已送出的評分保留
create or replace function public.teacher_reset_pin(p_member uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if not is_teacher() then raise exception '只有老師可以使用' using errcode = 'P0001'; end if;
  delete from member_pins where member_id = p_member;
  update members set claim_token = null, rebind_fails = 0, rebind_locked_until = null where id = p_member;
end $function$;
revoke execute on function public.teacher_reset_pin(uuid) from public, anon;
grant execute on function public.teacher_reset_pin(uuid) to authenticated;

revoke execute on function public._pin_src() from public, anon, authenticated;
revoke execute on function public._pin_src_blocked() from public, anon, authenticated;
revoke execute on function public._pin_note_fail() from public, anon, authenticated;
