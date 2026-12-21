-- save_link_item: chỉ người sửa được không gian; tạo / sửa mục link trong một transaction.
begin;

create extension if not exists pgtap with schema extensions;

select plan(7);

set constraints auth.on_auth_user_created immediate;

create temp table u (name text primary key, id uuid);
grant select on u to authenticated;
insert into u
select n, gen_random_uuid() from unnest(array['admin', 'member']) n;
insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, created_at, updated_at)
select id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       name || '@test.local', '{"provisioned_by":"admin"}', now(), now()
from u;
update public.profiles set role = 'admin' where email = 'admin@test.local';
insert into public.spaces (slug, title, visibility) values ('khong-gian-link', 'K', 'public');

select set_config('request.jwt.claims',
  json_build_object('sub', (select id from u where name = 'member'), 'role', 'authenticated')::text, true);
set local role authenticated;
select throws_ok($$ select public.save_link_item((select id from public.spaces where slug = 'khong-gian-link'),
                    null, '{"slug":"a","title":"A","url":"https://a.example"}') $$,
  '42501', 'forbidden', 'Thành viên không tạo được mục link');
reset role;

select set_config('request.jwt.claims',
  json_build_object('sub', (select id from u where name = 'admin'), 'role', 'authenticated')::text, true);
set local role authenticated;
select lives_ok($$ select public.save_link_item((select id from public.spaces where slug = 'khong-gian-link'),
                   null, '{"slug":"a","title":"A","url":"https://a.example","group_label":" Chương 1 "}') $$,
  'Admin tạo mục link');
select is((select l.url from public.links l join public.items i on i.id = l.item_id where i.slug = 'a'),
  'https://a.example', 'Có dòng links');
select is((select group_label from public.items where slug = 'a'), 'Chương 1', 'Nhãn nhóm được cắt khoảng trắng');
select throws_ok($$ select public.save_link_item((select id from public.spaces where slug = 'khong-gian-link'),
                    null, '{"slug":"b","title":"B","url":"javascript:alert(1)"}') $$,
  '23514', null, 'URL không phải http(s) bị từ chối');
select is((select count(*)::int from public.items where slug = 'b'), 0,
  'Lỗi ở links thì mục cũng không được tạo (một transaction)');
select lives_ok($$ select public.save_link_item((select id from public.spaces where slug = 'khong-gian-link'),
                   (select id from public.items where slug = 'a'),
                   '{"slug":"a2","title":"A2","url":"https://b.example","status":"published"}') $$,
  'Admin sửa mục link');
reset role;

select * from finish();
rollback;
