-- 文字回饋不限字數：原本後端存檔時會截到 2000 字（含題目 id 的 JSON 一起算），
-- 太長會被無聲截斷，JSON 也會壞掉。這裡只拿掉截斷，函式其他內容完全不動。
do $$
declare f text; d text; n text;
begin
  foreach f in array array['student_rate_group', 'student_rate_member'] loop
    select pg_get_functiondef(p.oid) into strict d from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = f;
    n := replace(d, 'left(coalesce(p_comment, ''''), 2000)', 'coalesce(p_comment, '''')');
    if n <> d then execute n; end if;
    if position('2000' in n) > 0 then raise exception '% 仍有字數上限', f; end if;
  end loop;
end $$;
