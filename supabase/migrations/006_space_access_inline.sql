-- 006_space_access_inline.sql · Bỏ hàm space_public_json(spaces)
--
-- Làm gì:     hàm nhận đúng một tham số kiểu dòng `spaces` bị PostgREST coi là "computed field"
--             của bảng spaces (hiện thành cột ảo space_public_json trong API và kiểu sinh tự
--             động). Dựng lại space_access với jsonb viết thẳng, rồi bỏ hàm đó.
-- Chạy trước: 003_spaces.
-- Chạy lại:   an toàn.

-- Giao diện cần biết hiện trang nào (RLS chỉ trả rỗng, không nói vì sao).
-- reason: ok | need_password | need_login | not_invited | not_found.
-- Không gian riêng tư / nháp / đã xoá với người không sửa được = not_found (như không tồn tại).
create or replace function public.space_access(p_slug text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_space public.spaces%rowtype;
  v_reason text;
begin
  select * into v_space from public.spaces s where s.slug = lower(btrim(p_slug));
  if not found
     or (not public.can_edit_space(v_space.id)
         and (v_space.status <> 'published' or v_space.deleted_at is not null
              or v_space.visibility = 'private')) then
    return jsonb_build_object('space', null, 'can_view', false, 'reason', 'not_found');
  end if;

  if public.can_view_space(v_space.id) then
    v_reason := 'ok';
  elsif v_space.visibility = 'password' then
    v_reason := 'need_password';
  elsif v_space.visibility = 'restricted' and public.is_account() then
    v_reason := 'not_invited';
  else
    v_reason := 'need_login';
  end if;

  return jsonb_build_object(
    'space', jsonb_build_object(
      'id', v_space.id,
      'slug', v_space.slug,
      'title', v_space.title,
      'description_md', v_space.description_md,
      'cover_path', v_space.cover_path,
      'accent', v_space.accent,
      'icon', v_space.icon,
      'visibility', v_space.visibility,
      'members_skip_password', v_space.members_skip_password,
      'listed', v_space.listed,
      'status', v_space.status,
      'published_at', v_space.published_at
    ),
    'can_view', v_reason = 'ok',
    'reason', v_reason,
    'can_edit', public.can_edit_space(v_space.id)
  );
end;
$$;

drop function if exists public.space_public_json(public.spaces);

grant execute on function public.space_access(text) to anon, authenticated;

insert into public.app_migrations (id) values ('006_space_access_inline') on conflict (id) do nothing;
