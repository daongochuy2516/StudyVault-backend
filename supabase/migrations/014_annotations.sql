-- 014_annotations.sql · Dấu trang, tô sáng, ghi chú, nét vẽ của người học (Phase 6: P6-17, nền cho P6-14)
--
-- Làm gì:     bảng annotations (kind bookmark | highlight | note | ink) cho mục lesson / pdf. Riêng
--             tư tuyệt đối (D-39): chỉ chính chủ đọc / sửa, admin cũng không thấy; mất quyền xem
--             mục (rời không gian restricted, hết hạn mật khẩu, mục bị ẩn / xoá) là dòng bị ẩn,
--             không lộ trích dẫn nội dung. Trigger check_annotation_row: loại mục, hình dạng anchor,
--             ink chỉ cho pdf, ≤ 2000 dòng / (người, mục), user_id / item_id không đổi.
--             RPC: my_annotations (đọc dòng của mình còn xem được, một mục hoặc tất cả: đường đọc
--             chính, kiểm quyền một lần mỗi mục thay vì mỗi dòng như policy), my_bookmarks (danh
--             sách dấu trang còn xem được), delete_my_annotations (xoá dòng của chính mình, kể cả
--             dòng đã bị ẩn vì mất quyền; một RPC cho "xoá mọi ghi chú").
--             W9 (tô sáng, ghi chú, nét vẽ) dùng chung bảng này, không cần migration riêng.
-- Chạy trước: 009_lessons_files (mục lesson / pdf), 002_accounts (is_account), 003_spaces.
-- Chạy lại:   an toàn.
--
-- Đặc tả: docs/project/baseline/06-data-model.md §6b; 04-access-control.md; 12-decisions.md D-39.
--
-- Mã lỗi: forbidden (42501: không phải tài khoản thật, ghi hộ người khác, hoặc không xem được mục;
-- mục không tồn tại cũng là forbidden để không lộ id), item_type_mismatch (P0001: mục không phải
-- lesson / pdf), invalid_annotation (P0001, detail = anchor | ink | immutable), annotation_limit
-- (P0001: đã có 2000 dòng cho mục này), invalid_input (22023, detail = kinds).
-- Không có job pg_cron.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.annotations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  item_id uuid not null references public.items (id) on delete cascade,
  kind text not null check (kind in ('bookmark', 'highlight', 'note', 'ink')),
  -- lesson: { heading?, quote?, prefix?, suffix?, offset? }; pdf: { page, rects?, quote? }.
  -- Hình dạng chi tiết kiểm trong trigger (annotation_anchor_reason).
  anchor jsonb not null default '{}'::jsonb
    constraint annotations_anchor_check
    check (jsonb_typeof(anchor) = 'object' and octet_length(anchor::text) <= 4096),
  color text constraint annotations_color_check
    check (color in ('yellow', 'green', 'blue', 'pink', 'purple')),
  label text constraint annotations_label_check check (char_length(label) <= 120),
  note_md text constraint annotations_note_md_check check (char_length(note_md) <= 5000),
  -- Nét vẽ trên trang pdf (toạ độ chuẩn hoá 0..1), chỉ kind = 'ink'.
  ink jsonb constraint annotations_ink_check check (octet_length(ink::text) <= 65536),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.annotations is
  'Dấu trang / tô sáng / ghi chú / nét vẽ của người học. Chỉ chính chủ đọc (cả admin không, D-39); '
  'mất quyền xem mục thì dòng bị ẩn. Xoá dòng đã ẩn qua RPC delete_my_annotations.';

create index if not exists annotations_user_item_idx on public.annotations (user_id, item_id);
create index if not exists annotations_item_idx on public.annotations (item_id);

-- Hàm phụ -----------------------------------------------------------------------------

-- Lý do anchor sai (null = hợp lệ). Khoá lạ bị từ chối để dữ liệu luôn theo đúng hình dạng.
create or replace function public.annotation_anchor_reason(p_type text, p_anchor jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_key text;
  v_val jsonb;
  v_rect jsonb;
  v_num jsonb;
  v_n numeric;
  v_max int;
begin
  if p_anchor is null or jsonb_typeof(p_anchor) is distinct from 'object' then
    return 'anchor';
  end if;

  for v_key, v_val in select e.key, e.value from jsonb_each(p_anchor) as e loop
    if v_key in ('heading', 'quote', 'prefix', 'suffix') then
      if p_type = 'pdf' and v_key <> 'quote' then
        return 'anchor';
      end if;
      if jsonb_typeof(v_val) <> 'string' then
        return 'anchor';
      end if;
      v_max := case v_key when 'heading' then 200 when 'quote' then 1000 else 64 end;
      if char_length(v_val #>> '{}') > v_max
         or (v_key = 'heading' and char_length(v_val #>> '{}') = 0) then
        return 'anchor';
      end if;
    elsif v_key = 'offset' and p_type = 'lesson' then
      if jsonb_typeof(v_val) <> 'number' then
        return 'anchor';
      end if;
      v_n := (v_val #>> '{}')::numeric;
      if v_n <> trunc(v_n) or v_n < 0 or v_n > 100000000 then
        return 'anchor';
      end if;
    elsif v_key = 'page' and p_type = 'pdf' then
      if jsonb_typeof(v_val) <> 'number' then
        return 'anchor';
      end if;
      v_n := (v_val #>> '{}')::numeric;
      if v_n <> trunc(v_n) or v_n < 1 or v_n > 100000 then
        return 'anchor';
      end if;
    elsif v_key = 'rects' and p_type = 'pdf' then
      if jsonb_typeof(v_val) <> 'array' or jsonb_array_length(v_val) > 50 then
        return 'anchor';
      end if;
      for v_rect in select r.value from jsonb_array_elements(v_val) as r loop
        if jsonb_typeof(v_rect) <> 'array' or jsonb_array_length(v_rect) <> 4 then
          return 'anchor';
        end if;
        for v_num in select n.value from jsonb_array_elements(v_rect) as n loop
          if jsonb_typeof(v_num) <> 'number' then
            return 'anchor';
          end if;
          v_n := (v_num #>> '{}')::numeric;
          if v_n < 0 or v_n > 1 then
            return 'anchor';
          end if;
        end loop;
      end loop;
    else
      return 'anchor';
    end if;
  end loop;

  if p_type = 'pdf' and not (p_anchor ? 'page') then
    return 'anchor';
  end if;
  return null;
end;
$$;

-- Trigger -----------------------------------------------------------------------------

-- Chạy trước kiểm RLS (with check) và trước ràng buộc check: nên kiểm quyền xem trước tiên, để mục
-- không xem được / không tồn tại luôn ra forbidden (không lộ loại mục hay số dòng của người khác).
-- Security definer để đọc items (kể cả mục nháp / đã xoá) và đếm dòng không qua RLS.
create or replace function public.check_annotation_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_reason text;
begin
  if tg_op = 'UPDATE' then
    if new.user_id is distinct from old.user_id or new.item_id is distinct from old.item_id then
      raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'immutable';
    end if;
  end if;

  if public.is_api_caller() then
    if not public.is_account() or new.user_id is distinct from auth.uid()
       or not public.can_view_item(new.item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
  end if;

  select i.type into v_type from public.items i where i.id = new.item_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if v_type not in ('lesson', 'pdf') then
    raise exception 'item_type_mismatch' using errcode = 'P0001', detail = 'annotation';
  end if;

  v_reason := public.annotation_anchor_reason(v_type, new.anchor);
  if v_reason is not null then
    raise exception 'invalid_annotation' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Nét vẽ chỉ có nghĩa trên trang pdf cố định (bài học tự dàn trang lại).
  if new.kind = 'ink' then
    if v_type <> 'pdf' or new.ink is null
       or jsonb_typeof(new.ink) not in ('object', 'array') then
      raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'ink';
    end if;
  elsif new.ink is not null then
    raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'ink';
  end if;

  if tg_op = 'INSERT' then
    new.created_at := now();
    new.updated_at := now();
    -- Khoá theo (người, mục) để hai lệnh ghi đồng thời không cùng lọt qua giới hạn.
    perform pg_advisory_xact_lock(
      hashtextextended('annotations:' || new.user_id::text || ':' || new.item_id::text, 0));
    if (select count(*) from public.annotations a
        where a.user_id = new.user_id and a.item_id = new.item_id) >= 2000 then
      raise exception 'annotation_limit' using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists annotations_check on public.annotations;
create trigger annotations_check
  before insert or update on public.annotations
  for each row execute function public.check_annotation_row();

drop trigger if exists annotations_set_updated_at on public.annotations;
create trigger annotations_set_updated_at
  before update on public.annotations
  for each row execute function public.set_updated_at();

-- RLS ---------------------------------------------------------------------------------
-- Chỉ chính chủ (tài khoản thật) và chỉ khi còn xem được mục. Không có nhánh admin (D-39).
-- Xoá: chỉ cần là dòng của mình. Lệnh DELETE có WHERE / RETURNING đọc cột còn phải qua policy
-- select, nên `delete ... where id = …` không xoá được dòng đã ẩn vì mất quyền: xoá bằng RPC
-- delete_my_annotations. (DELETE không WHERE chỉ qua policy delete nên xoá cả dòng đã ẩn của
-- chính mình: vô hại, vẫn là dữ liệu của mình.)
--
-- Hiệu năng: can_view_item là hàm SQL security definer, không inline được, tốn ~2 ms mỗi lần gọi;
-- policy gọi nó MỖI DÒNG (2000 dòng ≈ 4 s). Policy chỉ là lưới an toàn cho ghi / xoá theo id
-- (một dòng); đọc nhiều dòng đi qua RPC my_annotations / my_bookmarks (kiểm một lần mỗi mục).

alter table public.annotations enable row level security;

drop policy if exists annotations_select on public.annotations;
create policy annotations_select on public.annotations
  for select to authenticated
  using (
    user_id = (select auth.uid()) and (select public.is_account()) and public.can_view_item(item_id)
  );

drop policy if exists annotations_insert on public.annotations;
create policy annotations_insert on public.annotations
  for insert to authenticated
  with check (
    user_id = (select auth.uid()) and (select public.is_account()) and public.can_view_item(item_id)
  );

drop policy if exists annotations_update on public.annotations;
create policy annotations_update on public.annotations
  for update to authenticated
  using (
    user_id = (select auth.uid()) and (select public.is_account()) and public.can_view_item(item_id)
  )
  with check (
    user_id = (select auth.uid()) and (select public.is_account()) and public.can_view_item(item_id)
  );

drop policy if exists annotations_delete on public.annotations;
create policy annotations_delete on public.annotations
  for delete to authenticated
  using (user_id = (select auth.uid()) and (select public.is_account()));

-- Ghi: không cho tự đặt created_at / updated_at; sửa không đụng id / user_id / item_id.
revoke all on table public.annotations from public, anon, authenticated;
grant select, delete on table public.annotations to authenticated;
grant insert (id, user_id, item_id, kind, anchor, color, label, note_md, ink)
  on table public.annotations to authenticated;
grant update (kind, anchor, color, label, note_md, ink) on table public.annotations to authenticated;

-- RPC ---------------------------------------------------------------------------------

-- Dòng của chính mình còn xem được: một mục (p_item_id) hoặc mọi mục (null), lọc loại (p_kinds,
-- null = mọi loại; mảng rỗng / có null / loại lạ = invalid_input). Trả [{ id, item_id, kind,
-- anchor, color, label, note_md, ink, created_at, updated_at }], cũ trước. Mục không xem được
-- (hoặc không tồn tại) cho mảng rỗng, như RLS. Đường đọc chính của client (trình đọc, xuất dữ
-- liệu W9): can_view_item chạy một lần mỗi mục (CTE materialized), không phải mỗi dòng.
create or replace function public.my_annotations(
  p_item_id uuid default null,
  p_kinds text[] default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_uid := auth.uid();

  if p_kinds is not null and (
       cardinality(p_kinds) = 0
       or exists (select 1 from unnest(p_kinds) as k(v)
                  where k.v is null or k.v not in ('bookmark', 'highlight', 'note', 'ink'))) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'kinds';
  end if;

  return coalesce((
    with ids as materialized (
      select distinct a.item_id
      from public.annotations a
      where a.user_id = v_uid
        and (p_item_id is null or a.item_id = p_item_id)
        and (p_kinds is null or a.kind = any (p_kinds))
    ),
    ok as materialized (
      select ids.item_id from ids where public.can_view_item(ids.item_id)
    )
    select jsonb_agg(
             jsonb_build_object(
               'id', a.id,
               'item_id', a.item_id,
               'kind', a.kind,
               'anchor', a.anchor,
               'color', a.color,
               'label', a.label,
               'note_md', a.note_md,
               'ink', a.ink,
               'created_at', a.created_at,
               'updated_at', a.updated_at
             ) order by a.created_at, a.id)
    from public.annotations a
    join ok on ok.item_id = a.item_id
    where a.user_id = v_uid
      and (p_kinds is null or a.kind = any (p_kinds))
  ), '[]'::jsonb);
end;
$$;

-- Dấu trang của chính mình còn xem được: [{ id, item_id, title, type, space_id, space_slug,
-- space_title, item_slug, anchor, label, created_at }], mới nhất trước, tối đa 1000.
-- Bỏ mục / không gian đã vào thùng rác (deleted_at) kể cả với người sửa được (can_view_item vẫn
-- true cho họ), và mục không còn xem được (rời không gian, hết hạn mật khẩu, nháp).
-- can_view_item chạy một lần mỗi mục (CTE materialized), không phải mỗi dấu trang.
create or replace function public.my_bookmarks()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_uid := auth.uid();

  return coalesce((
    with ids as materialized (
      select distinct a.item_id
      from public.annotations a
      where a.user_id = v_uid and a.kind = 'bookmark'
    ),
    live as materialized (
      select i.id as item_id, i.title, i.type, i.slug as item_slug,
             s.id as space_id, s.slug as space_slug, s.title as space_title
      from ids
      join public.items i on i.id = ids.item_id
      join public.spaces s on s.id = i.space_id
      where i.deleted_at is null
        and s.deleted_at is null
    ),
    ok as materialized (
      select live.* from live where public.can_view_item(live.item_id)
    )
    select jsonb_agg(x.row_json order by x.created_at desc, x.id)
    from (
      select a.id, a.created_at,
             jsonb_build_object(
               'id', a.id,
               'item_id', a.item_id,
               'title', ok.title,
               'type', ok.type,
               'space_id', ok.space_id,
               'space_slug', ok.space_slug,
               'space_title', ok.space_title,
               'item_slug', ok.item_slug,
               'anchor', a.anchor,
               'label', a.label,
               'created_at', a.created_at
             ) as row_json
      from public.annotations a
      join ok on ok.item_id = a.item_id
      where a.user_id = v_uid
        and a.kind = 'bookmark'
      order by a.created_at desc, a.id
      limit 1000
    ) x
  ), '[]'::jsonb);
end;
$$;

-- Xoá dòng của chính mình: một mục (p_item_id) hoặc tất cả (null); p_kinds lọc loại (null = mọi
-- loại). Không kiểm quyền xem mục: dòng đã ẩn vì mất quyền vẫn xoá được. Trả số dòng đã xoá.
create or replace function public.delete_my_annotations(
  p_item_id uuid default null,
  p_kinds text[] default null
)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_count int;
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_uid := auth.uid();

  if p_kinds is not null and (
       cardinality(p_kinds) = 0
       or exists (select 1 from unnest(p_kinds) as k(v)
                  where k.v is null or k.v not in ('bookmark', 'highlight', 'note', 'ink'))) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'kinds';
  end if;

  delete from public.annotations a
  where a.user_id = v_uid
    and (p_item_id is null or a.item_id = p_item_id)
    and (p_kinds is null or a.kind = any (p_kinds));
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Quyền gọi ---------------------------------------------------------------------------

revoke all on function public.annotation_anchor_reason(text, jsonb) from public, anon, authenticated;
revoke all on function public.check_annotation_row() from public, anon, authenticated;
revoke all on function public.my_annotations(uuid, text[]) from public, anon, authenticated;
revoke all on function public.my_bookmarks() from public, anon, authenticated;
revoke all on function public.delete_my_annotations(uuid, text[]) from public, anon, authenticated;

grant execute on function public.my_annotations(uuid, text[]) to authenticated;
grant execute on function public.my_bookmarks() to authenticated;
grant execute on function public.delete_my_annotations(uuid, text[]) to authenticated;

notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('014_annotations') on conflict (id) do nothing;
