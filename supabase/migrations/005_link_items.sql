-- 005_link_items.sql · RPC lưu mục loại link (Phase 1: P1-18)
--
-- Làm gì:     save_link_item tạo / sửa mục `link` cùng dòng `links` trong một transaction
--             (thao tác nhiều dòng = một RPC).
-- Chạy trước: 003_spaces.
-- Chạy lại:   an toàn.

-- p_item_id null = tạo mới. p_data: { slug, title, summary?, group_label?, status?, url, note_md? }.
create or replace function public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid := p_item_id;
  v_status text := coalesce(p_data ->> 'status', 'draft');
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if jsonb_typeof(p_data) is distinct from 'object' or v_status not in ('draft', 'published') then
    raise exception 'invalid_input' using errcode = '22023';
  end if;

  if v_id is null then
    insert into public.items (space_id, type, slug, title, summary, group_label, status, sort_order)
    values (p_space_id, 'link', p_data ->> 'slug', p_data ->> 'title',
            nullif(btrim(p_data ->> 'summary'), ''), nullif(btrim(p_data ->> 'group_label'), ''),
            v_status,
            coalesce((select max(i.sort_order) + 10 from public.items i
                      where i.space_id = p_space_id), 10))
    returning id into v_id;
  else
    update public.items
    set slug = p_data ->> 'slug',
        title = p_data ->> 'title',
        summary = nullif(btrim(p_data ->> 'summary'), ''),
        group_label = nullif(btrim(p_data ->> 'group_label'), ''),
        status = v_status
    where id = v_id and space_id = p_space_id and type = 'link';
    if not found then
      raise exception 'not_found' using errcode = 'P0002';
    end if;
  end if;

  insert into public.links (item_id, url, note_md)
  values (v_id, p_data ->> 'url', nullif(btrim(p_data ->> 'note_md'), ''))
  on conflict (item_id) do update set url = excluded.url, note_md = excluded.note_md;

  return v_id;
end;
$$;

revoke all on function public.save_link_item(uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function public.save_link_item(uuid, uuid, jsonb) to authenticated;

insert into public.app_migrations (id) values ('005_link_items') on conflict (id) do nothing;
