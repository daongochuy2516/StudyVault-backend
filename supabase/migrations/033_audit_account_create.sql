-- 033_audit_account_create.sql · Nhật ký khi admin tạo tài khoản / mời qua email (P6-41, D-71)
--
-- Làm gì:     audit_account_event (032) nhận thêm hai sự kiện, đều là action insert trên profiles:
--               'create' → via admin_create     'invite' → via email_invite
--             diff có tên hiển thị, vai trò và cách tạo; email không vào nhật ký (như 017).
--             Hai sự kiện cũ (confirm_email, password_reset) giữ nguyên.
-- Vì sao:     017 không gắn trigger insert cho profiles; người tự đăng ký bằng mã mời vẫn không ghi.
-- Chạy trước: 032_audit_account_events.
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): cùng chữ ký hàm; admin-users bản cũ gọi vẫn đúng.

create or replace function public.audit_account_event(p_user uuid, p_event text)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_label text;
  v_role text;
  v_actor uuid;
  v_actor_name text;
  v_actor_role text;
begin
  if p_event is null or p_event not in ('confirm_email', 'password_reset', 'create', 'invite') then
    raise exception 'invalid_event' using errcode = '22023';
  end if;

  select p.display_name, p.role into v_label, v_role from public.profiles p where p.id = p_user;
  if not found then
    return false;
  end if;

  select a.o_id, a.o_name, a.o_role into v_actor, v_actor_name, v_actor_role
  from public.audit_actor() as a;

  insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                 entity_label, diff)
  values (v_actor, left(v_actor_name, 80), v_actor_role,
          case p_event
            when 'password_reset' then 'password_change'
            when 'confirm_email' then 'update'
            else 'insert'
          end,
          'profiles', p_user::text, left(v_label, 200),
          case p_event
            when 'password_reset' then '{}'::jsonb
            when 'confirm_email' then
              '{"old": {"email_confirmed": false}, "new": {"email_confirmed": true}}'::jsonb
            else jsonb_build_object('new', jsonb_build_object(
              'display_name', v_label, 'role', v_role,
              'via', case p_event when 'invite' then 'email_invite' else 'admin_create' end))
          end);
  return true;
end;
$$;

revoke all on function public.audit_account_event(uuid, text) from public, anon, authenticated;
grant execute on function public.audit_account_event(uuid, text) to service_role;

insert into public.app_migrations (id) values ('033_audit_account_create') on conflict (id) do nothing;
