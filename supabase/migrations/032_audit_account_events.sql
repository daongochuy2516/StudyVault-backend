-- 032_audit_account_events.sql · Nhật ký khi admin xác nhận email / đặt lại mật khẩu (P6-40, D-71)
--
-- Làm gì:     hàm audit_account_event(p_user, p_event) ghi một dòng audit_logs cho thao tác nằm trong
--             schema auth (trigger nhật ký của 017 chỉ gắn ở schema public nên không thấy):
--               'confirm_email'  → action update, diff email_confirmed false → true
--               'password_reset' → action password_change, diff rỗng (không bao giờ có mật khẩu)
-- Người làm:  audit_actor() (017): header x-sv-actor của Edge Function admin-users, chỉ tin khi claim
--             role là service_role và người đó là admin đang hoạt động.
-- Ai gọi:     chỉ service_role. Hàm chỉ ghi hai loại dòng cố định trên, không sửa / xoá dòng nào.
-- Chạy trước: 017_audit, 031_prune_job_log.
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): chỉ thêm hàm; admin-users bản cũ không gọi tới.

create or replace function public.audit_account_event(p_user uuid, p_event text)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_label text;
  v_actor uuid;
  v_actor_name text;
  v_actor_role text;
begin
  if p_event is null or p_event not in ('confirm_email', 'password_reset') then
    raise exception 'invalid_event' using errcode = '22023';
  end if;

  select p.display_name into v_label from public.profiles p where p.id = p_user;
  if not found then
    return false;
  end if;

  select a.o_id, a.o_name, a.o_role into v_actor, v_actor_name, v_actor_role
  from public.audit_actor() as a;

  insert into public.audit_logs (actor_id, actor_name, actor_role, action, entity, entity_id,
                                 entity_label, diff)
  values (v_actor, left(v_actor_name, 80), v_actor_role,
          case p_event when 'password_reset' then 'password_change' else 'update' end,
          'profiles', p_user::text, left(v_label, 200),
          case p_event
            when 'password_reset' then '{}'::jsonb
            else '{"old": {"email_confirmed": false}, "new": {"email_confirmed": true}}'::jsonb
          end);
  return true;
end;
$$;

revoke all on function public.audit_account_event(uuid, text) from public, anon, authenticated;
grant execute on function public.audit_account_event(uuid, text) to service_role;

insert into public.app_migrations (id) values ('032_audit_account_events') on conflict (id) do nothing;
