-- 017_audit.sql · Nhật ký thao tác do trigger ghi (Phase 6: P6-03, D-43)
--
-- Làm gì:     bảng audit_logs (chỉ trigger ghi; admin đọc hết, biên tập viên đọc dòng của không
--             gian mình sửa được); trigger dòng audit_row trên spaces, items, links, quizzes,
--             lessons, item_files, assets, space_members, invite_codes, site_settings,
--             prompt_overrides, import_runs (chỉ hoàn tác), space_secrets (chỉ sự kiện đổi mật
--             khẩu), profiles (chỉ khi đổi role / disabled / display_name, và khi xoá); trigger câu
--             lệnh audit_stmt (REFERENCING NEW / OLD TABLE) trên questions và quiz_sections: một
--             dòng tóm tắt cho mỗi (câu lệnh, quiz); hàm prune_audit_logs + audit_retention (180
--             ngày; CHƯA hẹn giờ: job pg_cron nằm ở supabase/proposals/017b_prune_audit.sql, chờ
--             chủ dự án duyệt vì có xoá dữ liệu).
-- Chạy trước: 016_approved_jobs.
-- Kèm theo:   sửa lỗi có sẵn của check_asset_row (009): xoá tài khoản từng tải ảnh lên hỏng vì khoá
--             ngoại assets.created_by "on delete set null" vấp asset_immutable. Nay cho created_by
--             thành null khi hồ sơ người đó không còn (đúng trường hợp khoá ngoại), ngoài ra vẫn khoá.
-- Chạy lại:   an toàn (create … if not exists, create or replace, drop trigger if exists).
--
-- Luật ghi (06-data-model.md §7, D-43):
--   - Cột "nhiễu" truyền qua TG_ARGV (updated_at, sort_order, question_count…): lệnh update chỉ
--     đổi các cột đó thì bỏ qua; diff không chứa chúng.
--   - diff chỉ có cột đã đổi ({old, new}); insert = {new}, delete = {old}, bỏ cột null.
--     Cột chữ lớn (body_md, stem_md, explanation_md, description_md, note_md, body) thay bằng
--     {len, md5}. Không bao giờ có password_hash. diff > 16 KB → {truncated, bytes, keys}.
--   - deleted_at null → có giá trị = trash; ngược lại = restore; status draft → published =
--     publish, ngược lại = unpublish.
--   - Xoá do khoá ngoại cascade không ghi: dòng của bảng cha đã đủ (xoá vĩnh viễn một không gian
--     = một dòng, không phải hàng nghìn dòng). Nhận ra cascade bằng "dòng cha không còn" (không
--     gian / mục / người / phần của câu), không bằng pg_trigger_depth(): cascade của khoá ngoại
--     hoãn trigger AFTER của bảng con tới cuối câu lệnh ngoài, cùng độ sâu với dòng cha.
--     profiles ghi cả khi cascade (xoá tài khoản ở auth.users), tham số '+cascade'.
--   - Không có người gọi (cron, SQL của chủ dự án) → actor_role 'system'. Edge Function admin-users
--     (service_role, auth.uid() null) gửi admin đã kiểm qua header x-sv-actor: chỉ tin khi claim role
--     của JWT là service_role và người đó là admin đang hoạt động (audit_actor). Xoá tài khoản đi
--     thẳng GoTrue (không có header): Edge Function gọi audit_attribute_account_delete (chỉ
--     service_role) sau khi xoá xong để gắn người làm vào các dòng 'system' của lần xoá đó.
--   - Khoá ngoại "on delete set null" khi xoá tài khoản (created_by, deleted_by, updated_by,
--     undone_by, actor_id → null) không ghi: dòng xoá hồ sơ đã đủ. spaces.owner_id vẫn ghi.
--   - Dòng bỏ qua (cascade, chỉ đổi cột nhiễu / set null) xét trước khối exception: không mở
--     subtransaction cho chúng; phần dựng diff + insert vẫn nằm trong khối exception.
--   - Mọi lỗi trong trigger thành warning: nhật ký không bao giờ làm hỏng lệnh ghi.
--   - invite_codes: cột space_id của nhật ký để null (chỉ admin đọc; mã mời không lộ cho biên
--     tập viên), không gian của mã nằm trong diff.
--
-- Đặc tả: docs/project/baseline/06-data-model.md §7; 10-security-and-privacy.md §4; D-43.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.audit_logs (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  -- Không khoá ngoại: nhật ký giữ nguyên khi tài khoản / không gian / mục bị xoá.
  actor_id uuid,
  actor_name text check (char_length(actor_name) <= 80),
  actor_role text not null default 'system'
    check (actor_role in ('system', 'visitor', 'anonymous', 'member', 'editor', 'admin')),
  action text not null
    check (action in ('insert', 'update', 'delete', 'trash', 'restore', 'publish', 'unpublish',
                      'password_change', 'bulk_insert', 'bulk_update', 'bulk_delete', 'undo')),
  entity text not null check (char_length(entity) between 1 and 40),
  entity_id text check (char_length(entity_id) <= 200),
  -- Tên dễ đọc lúc ghi (tiêu đề mục / không gian, tên ảnh, tên người…): dòng gốc có thể đã mất.
  entity_label text check (char_length(entity_label) <= 200),
  space_id uuid,
  item_id uuid,
  diff jsonb not null default '{}'::jsonb
    check (jsonb_typeof(diff) = 'object' and octet_length(diff::text) <= 16384)
);

comment on table public.audit_logs is
  'Nhật ký thao tác (P6-03, D-43). Chỉ trigger ghi; admin đọc hết, biên tập viên đọc dòng của không gian sửa được.';

create index if not exists audit_logs_created_idx on public.audit_logs (created_at desc, id desc);
create index if not exists audit_logs_space_idx on public.audit_logs (space_id, created_at desc)
  where space_id is not null;
create index if not exists audit_logs_actor_idx on public.audit_logs (actor_id, created_at desc)
  where actor_id is not null;

alter table public.audit_logs enable row level security;

drop policy if exists audit_logs_select on public.audit_logs;
create policy audit_logs_select on public.audit_logs
  for select to authenticated
  using ((select public.is_admin()) or (space_id is not null and public.can_edit_space(space_id)));

-- Không client nào ghi / sửa / xoá được (kể cả service_role): chỉ trigger security definer ghi.
revoke all on public.audit_logs from public, anon, authenticated;
revoke insert, update, delete, truncate on public.audit_logs from service_role;
grant select on public.audit_logs to authenticated;

-- Hàm phụ (không cấp cho client) --------------------------------------------------------

-- Giữ nhật ký bao lâu (job dọn ở proposals/017b_prune_audit.sql). Hàm riêng để đổi một chỗ.
create or replace function public.audit_retention()
returns interval
language sql
immutable
set search_path = ''
as $$
  select interval '180 days';
$$;

-- Làm sạch một object dòng: bỏ cột nhiễu, bỏ password_hash, cột chữ lớn → {len, md5}; p_strip
-- bỏ cột có giá trị null (insert / delete).
create or replace function public.audit_clean(p_row jsonb, p_drop text[], p_strip boolean)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(jsonb_object_agg(e.key,
           case when e.key in ('body_md', 'stem_md', 'explanation_md', 'description_md', 'note_md',
                               'body')
                     and jsonb_typeof(e.value) = 'string'
                then jsonb_build_object('len', char_length(e.value #>> '{}'),
                                        'md5', md5(e.value #>> '{}'))
                else e.value end), '{}'::jsonb)
  from jsonb_each(coalesce(p_row, '{}'::jsonb)) as e
  where e.key <> 'password_hash'
    and not (e.key = any (coalesce(p_drop, '{}'::text[])))
    and not (p_strip and jsonb_typeof(e.value) = 'null');
$$;

-- Chỉ giữ các khoá trong p_keys.
create or replace function public.audit_pick(p_row jsonb, p_keys text[])
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
  from jsonb_each(coalesce(p_row, '{}'::jsonb)) as e
  where e.key = any (p_keys);
$$;

-- Trần 16 KB của diff: vượt thì chỉ giữ danh sách cột đã đổi.
create or replace function public.audit_cap(p_diff jsonb, p_keys text[])
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select case
    when octet_length(p_diff::text) <= 16384 then p_diff
    else jsonb_build_object(
      'truncated', true,
      'bytes', octet_length(p_diff::text),
      'keys', to_jsonb((coalesce(p_keys,
        array(select k from jsonb_object_keys(coalesce(p_diff -> 'new', p_diff -> 'old', p_diff)) as k
              order by k)))[1:50]))
  end;
$$;

-- Người làm của dòng nhật ký: phiên đăng nhập (auth.uid()); nếu không có mà người gọi là
-- service_role (Edge Function admin-users) thì lấy admin trong header x-sv-actor, chỉ khi người đó
-- là admin đang hoạt động; còn lại 'system'. Client thường không có claim service_role nên header
-- của họ không bao giờ được tin.
create or replace function public.audit_actor(out o_id uuid, out o_name text, out o_role text)
language plpgsql
stable
set search_path = ''
as $$
declare
  v_hdr text;
begin
  o_id := auth.uid();
  if o_id is not null then
    select p.display_name into o_name from public.profiles p where p.id = o_id;
    o_role := public.current_role_name();
    return;
  end if;
  o_role := 'system';
  begin
    if coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role')
       = 'service_role' then
      v_hdr := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-sv-actor';
      if v_hdr ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
        select p.id, p.display_name into o_id, o_name
        from public.profiles p
        where p.id = v_hdr::uuid and p.role = 'admin' and not p.disabled;
        if o_id is not null then
          o_role := 'admin';
        end if;
      end if;
    end if;
  exception when others then
    -- Claim / header hỏng: coi như không có người gọi.
    o_id := null;
    o_name := null;
    o_role := 'system';
  end;
end;
$$;

-- Trigger dòng --------------------------------------------------------------------------

create or replace function public.audit_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_noise text[] := array['updated_at'];
  v_cascade boolean := false;
  v_arg text;
  v_old jsonb;
  v_new jsonb;
  v_row jsonb;
  v_action text;
  v_diff jsonb;
  v_keys text[];
  v_space uuid;
  v_item uuid;
  v_entity_id text;
  v_label text;
  v_item_space uuid;
  v_item_title text;
  v_actor uuid;
  v_actor_name text;
  v_actor_role text;
begin
  -- Phần quyết định bỏ qua nằm ngoài khối exception: dòng bỏ qua (cascade, chỉ đổi cột nhiễu,
  -- set null do xoá tài khoản) không mở subtransaction. Chỉ to_jsonb, so sánh và tra khoá chính.
  for i in 0 .. tg_nargs - 1 loop
    v_arg := tg_argv[i];
    if v_arg = '+cascade' then
      v_cascade := true;
    else
      v_noise := v_noise || v_arg;
    end if;
  end loop;

  if tg_op <> 'INSERT' then
    v_old := to_jsonb(old);
  end if;
  if tg_op <> 'DELETE' then
    v_new := to_jsonb(new);
  end if;

  -- Xoá do cascade (dòng cha đã mất trong cùng câu lệnh): dòng của bảng cha đã đủ.
  if tg_op = 'DELETE' and not v_cascade
     and ((v_old ->> 'space_id' is not null
           and not exists (select 1 from public.spaces s where s.id = (v_old ->> 'space_id')::uuid))
          or (v_old ->> 'item_id' is not null
              and not exists (select 1 from public.items i where i.id = (v_old ->> 'item_id')::uuid))
          or (tg_table_name = 'space_members'
              and not exists (select 1 from public.profiles p
                              where p.id = (v_old ->> 'user_id')::uuid))) then
    return null;
  end if;

  if tg_op = 'UPDATE' and tg_table_name not in ('space_secrets', 'import_runs') then
    select array_agg(e.key order by e.key) into v_keys
    from jsonb_each(v_new) as e
    where not (e.key = any (v_noise))
      and e.value is distinct from v_old -> e.key;
    if v_keys is null then
      return null; -- chỉ đổi cột nhiễu
    end if;
    -- Khoá ngoại "on delete set null" khi xoá tài khoản: chỉ các cột tham chiếu người thành null.
    if not exists (select 1 from unnest(v_keys) as k
                   where not (k = any (array['created_by', 'deleted_by', 'updated_by', 'undone_by',
                                             'actor_id'])
                              and v_new -> k = 'null'::jsonb)) then
      return null;
    end if;
  end if;

  begin
    v_row := coalesce(v_new, v_old);

    if tg_table_name = 'space_secrets' then
      -- Chỉ sự kiện: không bao giờ ghi hash.
      v_action := 'password_change';
      v_diff := case when tg_op = 'DELETE' then '{"cleared": true}'::jsonb else '{}'::jsonb end;
    elsif tg_table_name = 'import_runs' then
      v_action := 'undo';
      v_diff := jsonb_build_object('kind', v_row -> 'kind', 'mode', v_row -> 'mode',
                                   'stats', v_row -> 'stats', 'run_at', v_row -> 'created_at');
    elsif tg_op = 'INSERT' then
      v_action := 'insert';
      v_diff := jsonb_build_object('new',
        public.audit_clean(v_new, v_noise || array['created_at'], true));
    elsif tg_op = 'DELETE' then
      v_action := 'delete';
      v_diff := jsonb_build_object('old',
        public.audit_clean(v_old, v_noise || array['created_at'], true));
    else
      v_action := case
        when v_old ? 'deleted_at' and v_old ->> 'deleted_at' is null
             and v_new ->> 'deleted_at' is not null then 'trash'
        when v_old ? 'deleted_at' and v_old ->> 'deleted_at' is not null
             and v_new ->> 'deleted_at' is null then 'restore'
        when v_old ? 'status' and v_old ->> 'status' = 'draft'
             and v_new ->> 'status' = 'published' then 'publish'
        when v_old ? 'status' and v_old ->> 'status' = 'published'
             and v_new ->> 'status' = 'draft' then 'unpublish'
        else 'update'
      end;
      v_diff := jsonb_build_object(
        'old', public.audit_clean(public.audit_pick(v_old, v_keys), null, false),
        'new', public.audit_clean(public.audit_pick(v_new, v_keys), null, false));
    end if;

    v_diff := public.audit_cap(v_diff, v_keys);

    v_entity_id := case tg_table_name
      when 'site_settings' then null
      when 'space_members' then v_row ->> 'user_id'
      when 'invite_codes' then v_row ->> 'code'
      when 'prompt_overrides' then v_row ->> 'template_id'
      else coalesce(v_row ->> 'id', v_row ->> 'item_id')
    end;
    v_space := case tg_table_name
      when 'spaces' then (v_row ->> 'id')::uuid
      when 'invite_codes' then null
      else (v_row ->> 'space_id')::uuid
    end;
    v_item := case tg_table_name
      when 'items' then (v_row ->> 'id')::uuid
      else (v_row ->> 'item_id')::uuid
    end;
    v_label := case tg_table_name
      when 'profiles' then v_row ->> 'display_name'
      when 'site_settings' then v_row ->> 'site_name'
      when 'invite_codes' then coalesce(nullif(btrim(v_row ->> 'note'), ''), v_row ->> 'code')
      when 'prompt_overrides' then v_row ->> 'template_id'
      when 'space_members' then (select p.display_name from public.profiles p
                                 where p.id = (v_row ->> 'user_id')::uuid)
      when 'space_secrets' then (select s.title from public.spaces s
                                 where s.id = (v_row ->> 'space_id')::uuid)
      else coalesce(v_row ->> 'title', v_row ->> 'name')
    end;

    -- Bảng con của mục (links, quizzes, lessons, item_files, import_runs): lấy không gian / tên mục.
    if v_item is not null and (v_space is null or v_label is null) then
      select i.space_id, i.title into v_item_space, v_item_title
      from public.items i where i.id = v_item;
      v_space := coalesce(v_space, v_item_space);
      v_label := coalesce(v_label, v_item_title);
    end if;

    select a.o_id, a.o_name, a.o_role into v_actor, v_actor_name, v_actor_role
    from public.audit_actor() as a;

    insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                   entity_label, space_id, item_id, diff)
    values (v_actor, left(v_actor_name, 80), v_actor_role, v_action, tg_table_name,
            left(v_entity_id, 200), left(v_label, 200), v_space, v_item, v_diff);
  exception when others then
    raise warning 'audit_row(%): % (%)', tg_table_name, sqlerrm, sqlstate;
  end;
  return null;
end;
$$;

-- Trigger câu lệnh (questions, quiz_sections) -------------------------------------------
-- Một dòng cho mỗi (câu lệnh, quiz): {n, sample_numbers ≤ 20} (questions) hoặc
-- {n, sample_keys ≤ 20} (quiz_sections); update thêm fields (cột đã đổi) và bỏ dòng chỉ đổi cột
-- nhiễu. Transition table tên audit_old / audit_new.

create or replace function public.audit_stmt()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_noise text[] := array['updated_at'];
  v_col text := case tg_table_name when 'questions' then 'number' else 'key' end;
  v_sample text := case tg_table_name when 'questions' then 'sample_numbers' else 'sample_keys' end;
  v_actor uuid;
  v_actor_name text;
  v_actor_role text;
begin
  begin
    for i in 0 .. tg_nargs - 1 loop
      v_noise := v_noise || tg_argv[i];
    end loop;

    select a.o_id, a.o_name, a.o_role into v_actor, v_actor_name, v_actor_role
    from public.audit_actor() as a;

    if tg_op = 'INSERT' then
      insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                     entity_label, space_id, item_id, diff)
      select v_actor, left(v_actor_name, 80), v_actor_role, 'bulk_insert', tg_table_name,
             g.quiz_id::text, left(i.title, 200), i.space_id, g.quiz_id,
             public.audit_cap(jsonb_build_object('n', g.n, v_sample, g.sample), null)
      from (select r.quiz_id, count(*)::int as n,
                   to_jsonb((array_agg(to_jsonb(r) -> v_col order by to_jsonb(r) -> v_col))[1:20])
                     as sample
            from audit_new as r group by r.quiz_id) as g
      left join public.items as i on i.id = g.quiz_id;
    elsif tg_op = 'DELETE' then
      insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                     entity_label, space_id, item_id, diff)
      select v_actor, left(v_actor_name, 80), v_actor_role, 'bulk_delete', tg_table_name,
             g.quiz_id::text, left(i.title, 200), i.space_id, g.quiz_id,
             public.audit_cap(jsonb_build_object('n', g.n, v_sample, g.sample), null)
      from (select r.quiz_id, count(*)::int as n,
                   to_jsonb((array_agg(to_jsonb(r) -> v_col order by to_jsonb(r) -> v_col))[1:20])
                     as sample
            from audit_old as r
            -- Cascade từ mục / quiz / phần đã xoá: dòng của bảng cha đã đủ.
            where exists (select 1 from public.items x where x.id = r.quiz_id)
              and (to_jsonb(r) ->> 'section_id' is null
                   or exists (select 1 from public.quiz_sections x
                              where x.id = (to_jsonb(r) ->> 'section_id')::uuid))
            group by r.quiz_id) as g
      left join public.items as i on i.id = g.quiz_id;
    else
      insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                     entity_label, space_id, item_id, diff)
      select v_actor, left(v_actor_name, 80), v_actor_role, 'bulk_update', tg_table_name,
             g.quiz_id::text, left(i.title, 200), i.space_id, g.quiz_id,
             public.audit_cap(jsonb_build_object(
               'n', g.n, v_sample, g.sample,
               'fields', coalesce(
                 (select to_jsonb(array_agg(distinct f.key order by f.key))
                  from audit_new as n2
                  join audit_old as o2 on o2.id = n2.id
                  cross join lateral jsonb_each(to_jsonb(n2)) as f
                  where n2.quiz_id = g.quiz_id
                    and not (f.key = any (v_noise))
                    and f.value is distinct from to_jsonb(o2) -> f.key), '[]'::jsonb)), null)
      from (select c.quiz_id, count(*)::int as n,
                   to_jsonb((array_agg(c.nj -> v_col order by c.nj -> v_col))[1:20]) as sample
            from (select n.quiz_id, to_jsonb(n) as nj
                  from audit_new as n
                  join audit_old as o on o.id = n.id
                  where (to_jsonb(n) - v_noise) is distinct from (to_jsonb(o) - v_noise)) as c
            group by c.quiz_id) as g
      left join public.items as i on i.id = g.quiz_id;
    end if;
  exception when others then
    raise warning 'audit_stmt(%): % (%)', tg_table_name, sqlerrm, sqlstate;
  end;
  return null;
end;
$$;

-- Gắn người làm cho lần xoá tài khoản (Edge Function admin-users, chỉ service_role). GoTrue xoá
-- auth.users trong giao dịch riêng, không có header nên các dòng của lần xoá đó (profiles:delete,
-- spaces:update owner_id → null…) mang 'system'. Gọi ngay sau khi xoá xong: chỉ đụng dòng 'system'
-- cùng giao dịch (cùng created_at = now() của giao dịch) với dòng xoá hồ sơ p_user trong 10 phút
-- gần nhất và có nhắc tới p_user (chính dòng đó, hoặc diff chứa id của người bị xoá); chỉ khi
-- p_actor là admin đang hoạt động. Trả số dòng đã gắn.
create or replace function public.audit_attribute_account_delete(p_actor uuid, p_user uuid)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_id bigint;
  v_at timestamptz;
  v_n int;
begin
  select p.display_name into v_name
  from public.profiles p
  where p.id = p_actor and p.role = 'admin' and not p.disabled;
  if not found then
    return 0;
  end if;

  select a.id, a.created_at into v_id, v_at
  from public.audit_logs a
  where a.entity = 'profiles' and a.action = 'delete' and a.entity_id = p_user::text
    and a.actor_id is null and a.actor_role = 'system'
    and a.created_at > now() - interval '10 minutes'
  order by a.id desc
  limit 1;
  if v_at is null then
    return 0;
  end if;

  update public.audit_logs a
  set actor_id = p_actor, actor_name = left(v_name, 80), actor_role = 'admin'
  where a.created_at = v_at and a.actor_id is null and a.actor_role = 'system'
    and (a.id = v_id or strpos(a.diff::text, '"' || p_user::text || '"') > 0);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Dọn nhật ký cũ (không cấp cho client; job pg_cron chờ duyệt ở proposals/017b_prune_audit.sql).
create or replace function public.prune_audit_logs()
returns int
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_deleted int;
begin
  delete from public.audit_logs where created_at < now() - public.audit_retention();
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke all on function public.audit_retention() from public, anon, authenticated;
revoke all on function public.audit_clean(jsonb, text[], boolean) from public, anon, authenticated;
revoke all on function public.audit_pick(jsonb, text[]) from public, anon, authenticated;
revoke all on function public.audit_cap(jsonb, text[]) from public, anon, authenticated;
revoke all on function public.audit_row() from public, anon, authenticated;
revoke all on function public.audit_stmt() from public, anon, authenticated;
revoke all on function public.audit_actor() from public, anon, authenticated;
revoke all on function public.audit_attribute_account_delete(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.audit_attribute_account_delete(uuid, uuid) to service_role;
revoke all on function public.prune_audit_logs() from public, anon, authenticated;

-- Gắn trigger --------------------------------------------------------------------------
-- Tham số: cột nhiễu (updated_at luôn là nhiễu); '+cascade' = ghi cả khi xoá do cascade.

drop trigger if exists spaces_audit on public.spaces;
create trigger spaces_audit
  after insert or update or delete on public.spaces
  for each row execute function public.audit_row('sort_order', 'password_version');

drop trigger if exists items_audit on public.items;
create trigger items_audit
  after insert or update or delete on public.items
  for each row execute function public.audit_row('sort_order');

drop trigger if exists links_audit on public.links;
create trigger links_audit
  after insert or update or delete on public.links
  for each row execute function public.audit_row();

-- quizzes / lessons: dòng tự tạo cùng mục (insert) và xoá cùng mục (cascade) không cần ghi.
drop trigger if exists quizzes_audit on public.quizzes;
create trigger quizzes_audit
  after update on public.quizzes
  for each row execute function public.audit_row('question_count');

drop trigger if exists lessons_audit on public.lessons;
create trigger lessons_audit
  after update on public.lessons
  for each row execute function public.audit_row('toc', 'reading_minutes');

drop trigger if exists item_files_audit on public.item_files;
create trigger item_files_audit
  after insert or update or delete on public.item_files
  for each row execute function public.audit_row();

drop trigger if exists assets_audit on public.assets;
create trigger assets_audit
  after insert or update or delete on public.assets
  for each row execute function public.audit_row();

drop trigger if exists space_members_audit on public.space_members;
create trigger space_members_audit
  after insert or update or delete on public.space_members
  for each row execute function public.audit_row();

drop trigger if exists invite_codes_audit on public.invite_codes;
create trigger invite_codes_audit
  after insert or update or delete on public.invite_codes
  for each row execute function public.audit_row('used_count');

drop trigger if exists site_settings_audit on public.site_settings;
create trigger site_settings_audit
  after update on public.site_settings
  for each row execute function public.audit_row();

drop trigger if exists prompt_overrides_audit on public.prompt_overrides;
create trigger prompt_overrides_audit
  after insert or update or delete on public.prompt_overrides
  for each row execute function public.audit_row('updated_by');

-- Lịch sử nhập: chỉ ghi lần hoàn tác (undone_at null → có giá trị).
drop trigger if exists import_runs_audit on public.import_runs;
create trigger import_runs_audit
  after update of undone_at on public.import_runs
  for each row
  when (old.undone_at is null and new.undone_at is not null)
  execute function public.audit_row();

-- Mật khẩu không gian: chỉ sự kiện password_change, không bao giờ ghi hash.
drop trigger if exists space_secrets_audit on public.space_secrets;
create trigger space_secrets_audit
  after insert or update or delete on public.space_secrets
  for each row execute function public.audit_row();

-- profiles: chỉ khi đổi role / disabled / display_name (touch_last_seen không bao giờ kích hoạt);
-- email không vào diff.
drop trigger if exists profiles_audit on public.profiles;
create trigger profiles_audit
  after update on public.profiles
  for each row
  when (old.role is distinct from new.role
        or old.disabled is distinct from new.disabled
        or old.display_name is distinct from new.display_name)
  execute function public.audit_row('last_seen_at', 'email');

drop trigger if exists profiles_audit_delete on public.profiles;
create trigger profiles_audit_delete
  after delete on public.profiles
  for each row execute function public.audit_row('+cascade', 'last_seen_at', 'email');

-- questions / quiz_sections: tóm tắt theo câu lệnh (một trigger mỗi sự kiện: transition table
-- không dùng được cho trigger nhiều sự kiện).
drop trigger if exists questions_audit_insert on public.questions;
create trigger questions_audit_insert
  after insert on public.questions
  referencing new table as audit_new
  for each statement execute function public.audit_stmt('sort_order');

drop trigger if exists questions_audit_update on public.questions;
create trigger questions_audit_update
  after update on public.questions
  referencing old table as audit_old new table as audit_new
  for each statement execute function public.audit_stmt('sort_order');

drop trigger if exists questions_audit_delete on public.questions;
create trigger questions_audit_delete
  after delete on public.questions
  referencing old table as audit_old
  for each statement execute function public.audit_stmt('sort_order');

drop trigger if exists quiz_sections_audit_insert on public.quiz_sections;
create trigger quiz_sections_audit_insert
  after insert on public.quiz_sections
  referencing new table as audit_new
  for each statement execute function public.audit_stmt('sort_order');

drop trigger if exists quiz_sections_audit_update on public.quiz_sections;
create trigger quiz_sections_audit_update
  after update on public.quiz_sections
  referencing old table as audit_old new table as audit_new
  for each statement execute function public.audit_stmt('sort_order');

drop trigger if exists quiz_sections_audit_delete on public.quiz_sections;
create trigger quiz_sections_audit_delete
  after delete on public.quiz_sections
  referencing old table as audit_old
  for each statement execute function public.audit_stmt('sort_order');

-- Sửa lỗi có sẵn (009): khoá ngoại assets.created_by "on delete set null" vấp asset_immutable nên
-- xoá tài khoản từng tải ảnh lên hỏng ("Database error deleting user"). created_by được thành
-- null khi hồ sơ người đó không còn (đúng lúc khoá ngoại chạy); mọi đổi khác vẫn là asset_immutable.
-- Phần còn lại giữ nguyên bản 009.
create or replace function public.check_asset_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reason text;
begin
  if tg_op = 'UPDATE' then
    if new.space_id is distinct from old.space_id or new.item_id is distinct from old.item_id
       or new.storage_path is distinct from old.storage_path or new.mime is distinct from old.mime
       or new.size_bytes is distinct from old.size_bytes or new.width is distinct from old.width
       or new.height is distinct from old.height or new.sha256 is distinct from old.sha256
       or (new.created_by is distinct from old.created_by
           and (new.created_by is not null
                or exists (select 1 from public.profiles p where p.id = old.created_by)))
       or new.created_at is distinct from old.created_at then
      raise exception 'asset_immutable' using errcode = 'P0001';
    end if;
  elsif new.created_by is null then
    new.created_by := (select p.id from public.profiles p where p.id = auth.uid());
  end if;

  if new.name is null or new.name !~ '^[a-z0-9]([a-z0-9._-]*[a-z0-9_-])?$'
     or char_length(new.name) > 120 then
    v_reason := 'name';
  elsif new.item_id is not null
        and not exists (select 1 from public.items i
                        where i.id = new.item_id and i.space_id = new.space_id) then
    v_reason := 'item';
  elsif not public.content_path_matches(new.storage_path, new.space_id, new.item_id) then
    v_reason := 'storage_path';
  elsif new.mime is null or new.mime not in ('image/png', 'image/jpeg', 'image/webp', 'image/gif',
                                             'image/avif', 'application/pdf') then
    v_reason := 'mime';
  elsif new.size_bytes is null or new.size_bytes not between 1 and 10485760 then
    v_reason := 'size_bytes';
  elsif (new.width is not null and new.width not between 1 and 20000)
        or (new.height is not null and new.height not between 1 and 20000) then
    v_reason := 'dimensions';
  elsif new.sha256 is not null and new.sha256 !~ '^[0-9a-f]{64}$' then
    v_reason := 'sha256';
  end if;

  if v_reason is not null then
    raise exception 'invalid_asset' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Đường dẫn đã thuộc item_files (xem check_item_file_row) = asset_path_taken, như khi trùng
  -- đường dẫn của asset khác. storage_path không đổi sau khi tạo nên chỉ cần kiểm lúc insert.
  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtext('studyvault.content_path'), hashtext(new.storage_path));
    if exists (select 1 from public.item_files f where f.storage_path = new.storage_path) then
      raise exception 'asset_path_taken' using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;

revoke all on function public.check_asset_row() from public, anon, authenticated;

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('017_audit') on conflict (id) do nothing;
