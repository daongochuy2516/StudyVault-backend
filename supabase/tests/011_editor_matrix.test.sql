-- P6-01 (biên tập viên, space_members), P6-02 (mức restricted, mời vào không gian), D-36.
-- Đặc tả: docs/project/baseline/04-access-control.md §2.1, §4, §8; 06-data-model.md §11.
--
-- Ma trận đọc: 12 danh tính × 30 không gian (5 mức × nháp / xuất bản / đã xoá × biến thể "o" do
-- editor_owner sở hữu và biến thể "c" do admin sở hữu, editor_coeditor được mời sửa). Mỗi ô so
-- số dòng thấy được ở spaces / items / links / quizzes / questions / lessons / assets, số file
-- đọc được, reason và can_edit của space_access với bảng kỳ vọng viết độc lập (tests.expect).
-- Ma trận ghi: 11 danh tính × 30 không gian qua mọi RPC ghi nội dung (tests.write_expect).
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

create schema tests;
grant usage on schema tests to anon, authenticated;

-- p_meta: raw_user_meta_data (đăng ký bằng mã mời); null = tài khoản admin tạo.
create function tests.new_user(p_email text, p_anon boolean default false, p_meta jsonb default null)
returns uuid language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                          is_anonymous, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          case when p_anon or p_meta is not null then '{}'::jsonb
               else '{"provisioned_by":"admin"}'::jsonb end,
          coalesce(p_meta, '{}'::jsonb), p_anon, now(), now());
  return v;
end;
$$;

create function tests.act_as(p_uid uuid, p_anon boolean default false)
returns void language plpgsql as $$
begin
  if p_uid is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', p_uid, 'role', 'authenticated', 'is_anonymous', p_anon)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- 'ok' hoặc thông báo lỗi (lỗi thì savepoint của khối exception huỷ mọi thứ câu lệnh đã ghi).
create function tests.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

-- Số dòng bị ảnh hưởng, hoặc thông báo lỗi.
create function tests.n(p_sql text) returns text language plpgsql as $$
declare
  v int;
begin
  execute p_sql;
  get diagnostics v = row_count;
  return v::text;
exception when others then
  return sqlerrm;
end;
$$;

create function tests.json(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
begin
  execute p_sql into v;
  return v;
end;
$$;

-- Danh tính ----------------------------------------------------------------------------
-- editor_uid_with_anon_claim: có profile editor thật nhưng JWT ghi is_anonymous = true.
-- editor_demoted: từng là editor (còn dòng space_members 'editor'), nay role = member.

create table tests.who (name text primary key, id uuid, anon boolean not null, ord serial);
insert into tests.who (name, id, anon) values
  ('visitor', null, false),
  ('anon_unlocked', tests.new_user(null, true), true),
  ('member', tests.new_user('member@test.local'), false),
  ('member_viewer', tests.new_user('viewer@test.local'), false),
  ('editor_owner', tests.new_user('owner@test.local'), false),
  ('editor_coeditor', tests.new_user('coeditor@test.local'), false),
  ('editor_viewer_only', tests.new_user('edviewer@test.local'), false),
  ('editor_unrelated', tests.new_user('unrelated@test.local'), false),
  ('editor_disabled', tests.new_user('eddisabled@test.local'), false),
  ('editor_demoted', tests.new_user('demoted@test.local'), false),
  ('editor_uid_with_anon_claim', tests.new_user('anonclaim@test.local'), true),
  ('admin', tests.new_user('admin@test.local'), false);

update public.profiles set role = 'editor'
where email in ('owner@test.local', 'coeditor@test.local', 'edviewer@test.local',
                'unrelated@test.local', 'eddisabled@test.local', 'anonclaim@test.local');
update public.profiles set disabled = true where email = 'eddisabled@test.local';
update public.profiles set role = 'admin' where email = 'admin@test.local';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language sql as $$
  select tests.act_as(w.id, w.anon) from tests.who w where w.name = p_name;
$$;

-- Không gian ---------------------------------------------------------------------------

create table tests.sp (
  name text primary key,
  id uuid not null default gen_random_uuid(),
  variant text not null,
  visibility text not null,
  published boolean not null,
  deleted boolean not null,
  item_a uuid not null default gen_random_uuid(),   -- link xuất bản
  item_b uuid not null default gen_random_uuid(),   -- link nháp
  item_q uuid not null default gen_random_uuid(),   -- quiz xuất bản (1 phần, 1 câu)
  item_l uuid not null default gen_random_uuid(),   -- bài học xuất bản
  section uuid not null default gen_random_uuid(),
  question uuid not null default gen_random_uuid()
);
insert into tests.sp (name, variant, visibility, published, deleted)
select v.variant || '_' || m.vis || '_' || st.s, v.variant, m.vis, st.s <> 'draft', st.s = 'deleted'
from (values ('o'), ('c')) as v(variant)
cross join (values ('public'), ('password'), ('members'), ('restricted'), ('private')) as m(vis)
cross join (values ('draft'), ('pub'), ('deleted')) as st(s);

create function tests.slug(p_name text) returns text language sql immutable as $$
  select replace(p_name, '_', '-');
$$;

create function tests.sid(p_name text) returns uuid language sql stable as $$
  select id from tests.sp where name = p_name;
$$;

-- Chạy dưới postgres (không phải API): owner_id giữ nguyên giá trị chèn.
insert into public.spaces (id, slug, title, visibility, status, owner_id)
select id, tests.slug(name), 'Không gian ' || name, visibility, 'draft',
       case when variant = 'o' then tests.uid('editor_owner') else tests.uid('admin') end
from tests.sp;

insert into public.space_secrets (space_id, password_hash)
select id, extensions.crypt('dung-roi', extensions.gen_salt('bf', 4))
from tests.sp where visibility = 'password';
update public.spaces s set password_version = 1
from tests.sp t where t.id = s.id and t.visibility = 'password';
update public.spaces s set status = 'published'
from tests.sp t where t.id = s.id and t.published;
update public.spaces s set deleted_at = now()
from tests.sp t where t.id = s.id and t.deleted;

insert into public.items (id, space_id, type, slug, title, status, sort_order)
select item_a, id, 'link', 'a', 'Link xuất bản', 'published', 10 from tests.sp
union all
select item_b, id, 'link', 'b', 'Link nháp', 'draft', 20 from tests.sp
union all
select item_q, id, 'quiz', 'q', 'Quiz', 'published', 30 from tests.sp
union all
select item_l, id, 'lesson', 'l', 'Bài học', 'published', 40 from tests.sp;

insert into public.links (item_id, url)
select item_a, 'https://example.com/a' from tests.sp
union all
select item_b, 'https://example.com/b' from tests.sp;

insert into public.quiz_sections (id, quiz_id, key, title, sort_order)
select section, item_q, 's1', 'Phần 1', 10 from tests.sp;
insert into public.questions (id, section_id, number, type, stem_md, options, answer, sort_order)
select question, section, 1, 'single', 'Câu một', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]',
       '"a"', 10
from tests.sp;

insert into public.assets (space_id, name, storage_path, mime, size_bytes)
select id, 'chung.png', id || '/_shared/a1-chung.png', 'image/png', 10 from tests.sp;

-- Thành viên không gian.
insert into public.space_members (space_id, user_id, role)
select t.id, tests.uid(w.name), 'viewer'
from tests.sp t cross join (values ('member_viewer'), ('editor_viewer_only')) as w(name)
union all
select t.id, tests.uid(w.name), 'editor'
from tests.sp t
cross join (values ('editor_coeditor'), ('editor_disabled'), ('editor_demoted'),
                   ('editor_uid_with_anon_claim')) as w(name)
where t.variant = 'c';

-- Quyền mở khoá còn hạn của anon_unlocked trên mọi không gian password.
insert into public.space_grants (space_id, user_id, password_version, expires_at)
select id, tests.uid('anon_unlocked'), 1, now() + interval '1 day'
from tests.sp where visibility = 'password';

-- Mọi mục chưa xoá của không gian (đọc vượt RLS) cho reorder_items.
-- volatile: thấy cả mục vừa chèn trong cùng câu lệnh (hàm stable dùng snapshot của câu gọi).
create function tests.all_items(p_space uuid) returns uuid[]
language sql volatile security definer set search_path = '' as $$
  select coalesce(array_agg(i.id order by i.sort_order, i.id), '{}'::uuid[])
  from public.items i where i.space_id = p_space and i.deleted_at is null;
$$;

-- Kỳ vọng, viết độc lập với can_view_space / can_edit_space ---------------------------------

create function tests.flags(p_who text, p_sp tests.sp)
returns table (edit boolean, manage boolean, acct boolean, meta boolean, content boolean)
language sql stable as $$
  with f as (
    select
      p_who = 'admin'
        or (p_who = 'editor_owner' and p_sp.variant = 'o')
        or (p_who = 'editor_coeditor' and p_sp.variant = 'c') as edit,
      p_who = 'admin' or (p_who = 'editor_owner' and p_sp.variant = 'o') as manage,
      p_who in ('member', 'member_viewer', 'editor_owner', 'editor_coeditor', 'editor_viewer_only',
                'editor_unrelated', 'editor_demoted', 'admin') as acct,
      p_who in ('member_viewer', 'editor_viewer_only')
        or (p_sp.variant = 'c' and p_who in ('editor_coeditor', 'editor_disabled', 'editor_demoted',
                                             'editor_uid_with_anon_claim')) as invited,
      p_sp.published and not p_sp.deleted as live
  )
  select edit, manage, acct,
         edit or (live and p_sp.visibility <> 'private'),
         edit or (live and case p_sp.visibility
           when 'public' then true
           when 'password' then p_who = 'anon_unlocked' or acct
           when 'members' then acct
           when 'restricted' then acct and invited
           else false end)
  from f;
$$;

create function tests.expect(p_who text, p_sp tests.sp) returns text language sql stable as $$
  select format(
    'spaces=%s items=%s links=%s quizzes=%s questions=%s lessons=%s assets=%s files=%s reason=%s can_edit=%s',
    case when meta then 1 else 0 end,
    case when not content then 0 when edit then 4 else 3 end,
    case when not content then 0 when edit then 2 else 1 end,
    case when content then 1 else 0 end,
    case when content then 1 else 0 end,
    case when content then 1 else 0 end,
    case when content then 1 else 0 end,
    case when not content then 0 when edit then 3 else 2 end,
    case when not meta then 'not_found'
         when content then 'ok'
         when p_sp.visibility = 'password' then 'need_password'
         when p_sp.visibility = 'restricted' and acct then 'not_invited'
         else 'need_login' end,
    case when not meta then 'null' else edit::text end)
  from tests.flags(p_who, p_sp);
$$;

-- Thực tế: chạy dưới role / claim của danh tính.
create function tests.observe(p_sp tests.sp) returns text language plpgsql as $$
declare
  v_access jsonb := public.space_access(tests.slug(p_sp.name));
begin
  return format(
    'spaces=%s items=%s links=%s quizzes=%s questions=%s lessons=%s assets=%s files=%s reason=%s can_edit=%s',
    (select count(*) from public.spaces where id = p_sp.id),
    (select count(*) from public.items where space_id = p_sp.id),
    (select count(*) from public.links l where l.item_id in (p_sp.item_a, p_sp.item_b)),
    (select count(*) from public.quizzes q where q.item_id = p_sp.item_q),
    (select count(x.id) from public.questions x where x.quiz_id = p_sp.item_q),
    (select count(*) from public.lessons l where l.item_id = p_sp.item_l),
    (select count(*) from public.assets a where a.space_id = p_sp.id),
    cardinality(public.readable_content_objects(array[
      p_sp.id || '/' || p_sp.item_a || '/abc-file.pdf',
      p_sp.id || '/' || p_sp.item_b || '/abc-file.pdf',
      p_sp.id || '/_shared/anh.png'])),
    v_access ->> 'reason',
    coalesce(v_access ->> 'can_edit', 'null'));
end;
$$;

create table tests.observed (who text, sp text, result text);
create table tests.wobserved (who text, sp text, result text);

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.observed, tests.wobserved to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

create function tests.snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.observed select p_who, s.name, tests.observe(s) from tests.sp s;
  reset role;
end;
$$;

select tests.snapshot(name) from tests.who;

-- Ma trận đọc ----------------------------------------------------------------------------

select is(o.result, tests.expect(o.who, s), format('Đọc: %s × %s', o.who, o.sp))
from tests.observed o
join tests.sp s on s.name = o.sp
order by o.who, o.sp;

select is((select count(*)::int from tests.observed), 360, 'Ma trận đọc đủ 12 × 30 ô');

-- Hàm quyền theo danh tính -----------------------------------------------------------------

create table tests.fn_observed (who text, is_editor boolean, can_create boolean);
grant insert on tests.fn_observed to anon, authenticated;

create function tests.fn_snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.fn_observed values (p_who, public.is_editor(), public.can_create_space());
  reset role;
end;
$$;

select tests.fn_snapshot(name) from tests.who;

select is(f.is_editor,
          f.who in ('editor_owner', 'editor_coeditor', 'editor_viewer_only', 'editor_unrelated'),
          format('is_editor(): %s', f.who))
from tests.fn_observed f order by f.who;

select is(f.can_create,
          f.who in ('admin', 'editor_owner', 'editor_coeditor', 'editor_viewer_only',
                    'editor_unrelated'),
          format('can_create_space(): %s', f.who))
from tests.fn_observed f order by f.who;

-- can_manage_space: chủ (biên tập viên) và admin; biên tập viên cùng sửa không.
select tests.login('editor_owner');
select is(public.can_manage_space(tests.sid('o_public_pub')), true, 'Chủ không gian quản lý được');
select is(public.can_manage_space(tests.sid('c_public_pub')), false,
  'editor_owner không quản lý không gian của người khác');
reset role;
select tests.login('editor_coeditor');
select is(public.can_manage_space(tests.sid('c_public_pub')), false,
  'Biên tập viên cùng sửa không quản lý được');
select is(public.can_edit_space(tests.sid('c_public_pub')), true, 'Biên tập viên cùng sửa sửa được');
reset role;
select tests.login('admin');
select is(public.can_manage_space(tests.sid('c_private_draft')), true, 'Admin quản lý mọi không gian');
reset role;
select tests.login('editor_disabled');
select is(public.can_manage_space(tests.sid('c_public_pub')), false, 'Biên tập viên bị khoá: không');
reset role;
select is(public.can_edit_space(null), false, 'can_edit_space(null) = false');
select is(public.can_manage_space(null), false, 'can_manage_space(null) = false');

-- list_editable_spaces ---------------------------------------------------------------------

create function tests.editable(p_trashed boolean) returns text language sql as $$
  select format('n=%s o=%s c=%s',
    count(*), count(*) filter (where slug like 'o-%'), count(*) filter (where slug like 'c-%'))
  from public.list_editable_spaces(p_trashed);
$$;

select tests.login('editor_owner');
select is(tests.editable(false), 'n=10 o=10 c=0', 'list_editable_spaces: chủ thấy 10 không gian chưa xoá');
select is(tests.editable(true), 'n=15 o=15 c=0', 'list_editable_spaces(true): kèm 5 không gian đã xoá');
select is((select count(*)::int from public.list_editable_spaces()), 10,
  'list_editable_spaces() mặc định bỏ không gian đã xoá');
reset role;
select tests.login('editor_coeditor');
select is(tests.editable(false), 'n=10 o=0 c=10', 'list_editable_spaces: biên tập viên cùng sửa');
select is(tests.editable(true), 'n=15 o=0 c=15', 'list_editable_spaces(true): biên tập viên cùng sửa');
reset role;
select tests.login('editor_viewer_only');
select is(tests.editable(true), 'n=0 o=0 c=0', 'list_editable_spaces: chỉ được xem thì rỗng');
reset role;
select tests.login('editor_unrelated');
select is(tests.editable(true), 'n=0 o=0 c=0', 'list_editable_spaces: không liên quan thì rỗng');
reset role;
select tests.login('member');
select is(tests.editable(true), 'n=0 o=0 c=0', 'list_editable_spaces: thành viên rỗng');
reset role;
select tests.login('editor_demoted');
select is(tests.editable(true), 'n=0 o=0 c=0', 'list_editable_spaces: editor bị hạ vai trò rỗng');
reset role;
select tests.login('admin');
select is((select count(*)::int from public.list_editable_spaces(false)),
          (select count(*)::int from public.spaces where deleted_at is null),
  'list_editable_spaces: admin thấy mọi không gian chưa xoá');
select is((select count(*)::int from public.list_editable_spaces(true)),
          (select count(*)::int from public.spaces),
  'list_editable_spaces(true): admin thấy mọi không gian');
reset role;
select tests.login('visitor');
select throws_ok('select * from public.list_editable_spaces()', '42501', null,
  'Khách không gọi được list_editable_spaces');
reset role;

-- Ma trận ghi nội dung ---------------------------------------------------------------------

create function tests.import_payload(p_number int) returns jsonb language sql immutable as $$
  select jsonb_build_object('title', null, 'language', 'vi', 'sections', jsonb_build_array(
    jsonb_build_object('key', 's1', 'title', 'Phần 1', 'description', null, 'questions',
      jsonb_build_array(jsonb_build_object(
        'number', p_number, 'type', 'single', 'stem_md', 'Câu nhập ' || p_number,
        'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a',
        'explanation_md', null, 'lock_options', false, 'tags', '[]'::jsonb, 'difficulty', null,
        'source_ref', null, 'flags', '[]'::jsonb)))));
$$;

create function tests.write_probe(p_who text, p_sp tests.sp) returns text language plpgsql as $$
declare
  v_slug text := 'p-' || tests.slug(p_who);
  v_number int := 100 + (select ord from tests.who where name = p_who);
begin
  return format('ins=%s upd=%s reorder=%s question=%s import=%s lesson=%s asset=%s cwo=%s cpm=%s',
    tests.err(format($q$insert into public.items (space_id, type, slug, title)
                        values (%L, 'link', %L, 'Thử')$q$, p_sp.id, v_slug)),
    tests.n(format('update public.spaces set title = title where id = %L', p_sp.id)),
    tests.err(format('select public.reorder_items(%L, %L::uuid[])', p_sp.id,
                     tests.all_items(p_sp.id))),
    tests.err(format('select public.save_question(%L::jsonb)', jsonb_build_object(
      'id', p_sp.question, 'section_id', p_sp.section, 'type', 'single',
      'stem_md', 'Sửa bởi ' || p_who, 'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb,
      'answer', 'a'))),
    tests.err(format('select public.import_quiz(%L, %L::jsonb, %L)', p_sp.item_q,
                     tests.import_payload(v_number), 'append')),
    tests.err(format('select public.save_lesson(%L, %L::jsonb)', p_sp.item_l, '{"layout":"paged"}')),
    tests.err(format('select public.register_asset(%L, %L::jsonb)', p_sp.id, jsonb_build_object(
      'name', v_slug || '.png', 'mime', 'image/png', 'size_bytes', 10,
      'storage_path', p_sp.id || '/_shared/a1-' || v_slug || '.png'))),
    public.can_write_content_object(p_sp.id || '/_shared/x.png')::text,
    public.can_write_public_media('covers/' || p_sp.id || '/a.webp')::text);
end;
$$;

create function tests.write_expect(p_who text, p_sp tests.sp) returns text language sql stable as $$
  select case
    -- 015_trash (D-42, R3): không gian trong thùng rác thì mọi đường ghi nội dung báo in_trash.
    when edit and p_sp.deleted then 'ins=in_trash upd=1 reorder=in_trash question=in_trash '
      'import=in_trash lesson=in_trash asset=in_trash cwo=false cpm=false'
    when edit then 'ins=ok upd=1 reorder=ok question=ok import=ok lesson=ok asset=ok cwo=true cpm=true'
    else format('ins=new row violates row-level security policy for table "items" upd=0 '
                'reorder=forbidden question=%1$s import=%1$s lesson=%1$s asset=%1$s cwo=false cpm=false',
                case when content then 'forbidden' else 'not_found' end)
  end
  from tests.flags(p_who, p_sp);
$$;

create function tests.write_snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.wobserved select p_who, s.name, tests.write_probe(p_who, s) from tests.sp s;
  reset role;
end;
$$;

select tests.write_snapshot(name) from tests.who where name <> 'visitor';

select is(o.result, tests.write_expect(o.who, s), format('Ghi: %s × %s', o.who, o.sp))
from tests.wobserved o
join tests.sp s on s.name = o.sp
order by o.who, o.sp;

select is((select count(*)::int from tests.wobserved), 330, 'Ma trận ghi đủ 11 × 30 ô');

select is((select count(*)::int from public.items where slug = 'p-editor-coeditor'
             and space_id in (select id from tests.sp where variant = 'c')), 10,
  'Biên tập viên cùng sửa thêm được mục ở mọi không gian được mời còn sống (kể cả nháp; thùng rác thì không, 015)');
select is((select count(*)::int from public.items where slug = 'p-editor-owner'
             and space_id in (select id from tests.sp where variant = 'c')), 0,
  'editor_owner không thêm được mục vào không gian của người khác');

-- Khách: RPC ghi không cấp cho anon.
select tests.login('visitor');
select throws_ok(format($$ insert into public.items (space_id, type, slug, title)
                           values (%L, 'link', 'khach', 'x') $$, tests.sid('o_public_pub')),
  '42501', null, 'Khách không thêm được mục');
select throws_ok(format($$ select public.save_lesson(%L, '{}'::jsonb) $$,
                        (select item_l from tests.sp where name = 'o_public_pub')),
  '42501', null, 'Khách không gọi được save_lesson');
reset role;

-- Quản lý: cột truy cập, mật khẩu, xuất bản (chỉ chủ / admin) ------------------------------

select tests.login('editor_coeditor');
select throws_ok(format($$ update public.spaces set visibility = 'members' where id = %L $$,
                        tests.sid('c_public_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không đổi được visibility');
select throws_ok(format($$ update public.spaces set listed = false where id = %L $$,
                        tests.sid('c_public_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không đổi được listed');
select throws_ok(format($$ update public.spaces set status = 'draft' where id = %L $$,
                        tests.sid('c_public_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không đổi được status');
select throws_ok(format($$ update public.spaces set members_skip_password = false where id = %L $$,
                        tests.sid('c_password_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không đổi được members_skip_password');
select throws_ok(format($$ update public.spaces set grant_ttl = interval '1 day' where id = %L $$,
                        tests.sid('c_password_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không đổi được grant_ttl');
select throws_ok(format($$ select public.set_space_password(%L, 'mat-khau-moi') $$,
                        tests.sid('c_password_pub')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không đặt được mật khẩu');
select throws_ok(format($$ select public.set_space_password(%L, null) $$, tests.sid('c_password_draft')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không gỡ được mật khẩu');
select throws_ok(format($$ select public.publish_space(%L, true) $$, tests.sid('c_public_draft')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không xuất bản được');
select throws_ok(format($$ select public.publish_space(%L, false) $$, tests.sid('c_public_pub')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không gỡ xuất bản được');
select is(tests.n(format($$ update public.spaces set title = 'Đổi tên', description_md = 'Mô tả',
                              icon = 'x', accent = 'rose', cover_path = 'covers/a/b.webp'
                            where id = %L $$, tests.sid('c_public_pub'))), '1',
  'Biên tập viên cùng sửa đổi được nội dung không gian (tiêu đề, mô tả, icon, màu, bìa)');
select is(tests.n(format($$ update public.spaces set slug = 'c-public-pub-moi' where id = %L $$,
                         tests.sid('c_public_pub'))), '1',
  'Biên tập viên cùng sửa đổi được slug');
select is(public.space_has_password(tests.sid('c_password_pub')), true,
  'Biên tập viên cùng sửa biết không gian đã có mật khẩu');
reset role;
update public.spaces set slug = 'c-public-pub' where id = tests.sid('c_public_pub');

select tests.login('editor_owner');
select is(tests.n(format($$ update public.spaces set visibility = 'members', listed = false,
                              members_skip_password = false, grant_ttl = interval '7 days'
                            where id = %L $$, tests.sid('o_public_pub'))), '1',
  'Chủ không gian đổi được mức truy cập, listed, members_skip_password, grant_ttl');
select is(tests.n(format($$ update public.spaces set visibility = 'public', listed = true,
                              members_skip_password = true, grant_ttl = interval '30 days'
                            where id = %L $$, tests.sid('o_public_pub'))), '1', 'Chủ không gian đổi lại');
select is(public.publish_space(tests.sid('o_public_draft'), true), 'published',
  'Chủ không gian xuất bản được');
select ok((select published_at is not null from public.spaces where id = tests.sid('o_public_draft')),
  'Xuất bản: published_at được đặt');
select is(public.publish_space(tests.sid('o_public_draft'), false), 'draft',
  'Chủ không gian gỡ xuất bản được');
select is(public.set_space_password(tests.sid('o_password_pub'), 'mat-khau-moi'), 2,
  'Chủ không gian đổi mật khẩu: password_version = 2');
select throws_ok(format($$ select public.publish_space(%L, true) $$, tests.sid('c_public_draft')),
  '42501', 'forbidden', 'editor_owner không xuất bản không gian của người khác');
select throws_ok(format($$ select public.set_space_password(%L, 'abcd1234') $$,
                        tests.sid('c_password_draft')),
  '42501', 'forbidden', 'editor_owner không đặt mật khẩu không gian của người khác');
select is(tests.n(format($$ update public.spaces set title = 'x' where id = %L $$,
                         tests.sid('c_public_pub'))), '0',
  'editor_owner không sửa được không gian của người khác');
reset role;

select tests.login('editor_viewer_only');
select throws_ok(format($$ select public.publish_space(%L, true) $$, tests.sid('c_public_draft')),
  '42501', 'forbidden', 'Biên tập viên chỉ được xem không xuất bản được');
select is(tests.n(format($$ update public.spaces set title = 'x' where id = %L $$,
                         tests.sid('c_restricted_pub'))), '0',
  'Biên tập viên chỉ được xem không sửa được không gian');
select is(public.space_has_password(tests.sid('c_password_pub')), false,
  'space_has_password chỉ trả true cho người sửa được');
reset role;

select tests.login('admin');
select is(public.publish_space(tests.sid('o_public_draft'), true), 'published',
  'Admin xuất bản được không gian của biên tập viên');
select is(public.publish_space(tests.sid('o_public_draft'), false), 'draft', 'Admin gỡ xuất bản');
reset role;

-- Giả mạo cột hệ thống -----------------------------------------------------------------------

-- INSERT … RETURNING chạy dưới quyền người gọi (policy spaces_select áp cho dòng trả về).
create function tests.create_space(p_slug text, p_fake_owner uuid) returns uuid
language plpgsql as $$
declare
  v uuid;
begin
  insert into public.spaces (slug, title, owner_id, sort_order, deleted_at, published_at,
                             password_version)
  values (p_slug, 'Mới', p_fake_owner, 99, now(), '2000-01-01', 7)
  returning id into v;
  return v;
end;
$$;

create table tests.vars (name text primary key, id uuid, txt text);
grant insert, select on tests.vars to anon, authenticated;

select tests.login('editor_owner');
select lives_ok($$ insert into tests.vars (name, id)
                   values ('created', tests.create_space('bien-tap-tao', tests.uid('admin'))) $$,
  'Biên tập viên tạo không gian bằng INSERT … RETURNING');
select is((select count(*)::int from public.spaces where slug = 'bien-tap-tao'), 1,
  'Biên tập viên đọc lại được không gian mình vừa tạo (nháp)');
select is(public.can_edit_space((select id from tests.vars where name = 'created')), true,
  'Biên tập viên sửa được không gian mình tạo');
select is(public.can_manage_space((select id from tests.vars where name = 'created')), true,
  'Biên tập viên quản lý được không gian mình tạo');
reset role;
select is((select format('owner=%s sort=%s deleted=%s published=%s pwv=%s',
                         owner_id = tests.uid('editor_owner'), sort_order, deleted_at is null,
                         published_at is null, password_version)
           from public.spaces where slug = 'bien-tap-tao'),
  'owner=t sort=0 deleted=t published=t pwv=0',
  'Tạo không gian: owner_id, sort_order, deleted_at, published_at, password_version do server đặt');

select tests.login('editor_owner');
select throws_ok(format($$ update public.spaces set owner_id = %L where id = %L $$,
                        tests.uid('editor_coeditor'), tests.sid('o_public_pub')),
  '42501', 'forbidden_field', 'Không đổi được owner_id');
select throws_ok(format($$ update public.spaces set sort_order = 5 where id = %L $$,
                        tests.sid('o_public_pub')),
  '42501', 'forbidden_field', 'Không đổi thẳng được sort_order');
select throws_ok(format($$ update public.spaces set deleted_at = now() where id = %L $$,
                        tests.sid('o_public_pub')),
  '42501', 'forbidden_field', 'Không đổi thẳng được deleted_at');
select throws_ok(format($$ update public.spaces set deleted_at = null where id = %L $$,
                        tests.sid('o_public_deleted')),
  '42501', 'forbidden_field', 'Không khôi phục thẳng được không gian đã xoá');
select throws_ok(format($$ update public.spaces set id = gen_random_uuid() where id = %L $$,
                        tests.sid('o_public_pub')),
  '42501', 'forbidden_field', 'Không đổi được id');
select is(tests.n(format($$ update public.spaces set published_at = '2000-01-01' where id = %L $$,
                         tests.sid('o_public_pub'))), '1', 'Gửi published_at không lỗi');
reset role;
select isnt((select published_at from public.spaces where id = tests.sid('o_public_pub')),
            '2000-01-01'::timestamptz, 'published_at client gửi lên bị bỏ qua');

-- RPC thùng rác (Phase 6 W2) bật cờ studyvault.trash_rpc trong transaction.
select tests.login('editor_owner');
select set_config('studyvault.trash_rpc', 'on', true);
select lives_ok(format($$ update public.spaces set deleted_at = now() where id = %L $$,
                       tests.sid('o_public_draft')),
  'Có cờ studyvault.trash_rpc thì đổi được deleted_at');
select set_config('studyvault.trash_rpc', 'off', true);
reset role;
update public.spaces set deleted_at = null where id = tests.sid('o_public_draft');

select tests.login('editor_coeditor');
select throws_ok(format($$ update public.spaces set owner_id = auth.uid() where id = %L $$,
                        tests.sid('c_public_pub')),
  '42501', 'forbidden_field', 'Biên tập viên cùng sửa không chiếm được quyền chủ');
reset role;

select tests.login('admin');
select is(tests.n(format($$ update public.spaces set sort_order = 7 where id = %L $$,
                         tests.sid('c_public_pub'))), '1', 'Admin vẫn đổi thẳng được sort_order');
reset role;

-- reorder_spaces vẫn chỉ admin.
select tests.login('editor_owner');
select throws_ok(format($$ select public.reorder_spaces(array[%L]::uuid[]) $$, tests.sid('o_public_pub')),
  '42501', 'forbidden', 'Biên tập viên không sắp xếp được trang chủ');
reset role;
select tests.login('admin');
select lives_ok(format($$ select public.reorder_spaces(array[%L, %L]::uuid[]) $$,
                       tests.sid('o_public_pub'), tests.sid('c_public_pub')),
  'Admin sắp xếp được trang chủ');
reset role;

-- Xoá không gian, xoá quyền mở khoá: chỉ người quản lý ---------------------------------------

insert into tests.vars (name, id) values ('xdel', gen_random_uuid());
insert into public.spaces (id, slug, title, owner_id)
values ((select id from tests.vars where name = 'xdel'), 'x-xoa', 'Sẽ xoá', tests.uid('editor_owner'));
insert into public.space_members (space_id, user_id, role)
values ((select id from tests.vars where name = 'xdel'), tests.uid('editor_coeditor'), 'editor');

-- 022_lockdown: không ai xoá thẳng bảng spaces; xoá = trash_space rồi purge_space (015).
select tests.login('editor_coeditor');
select is(tests.n(format('delete from public.spaces where id = %L', (select id from tests.vars where name = 'xdel'))),
  'permission denied for table spaces', 'Biên tập viên cùng sửa không xoá thẳng được không gian');
select is(tests.err(format('select public.trash_space(%L)', (select id from tests.vars where name = 'xdel'))),
  'forbidden', 'Biên tập viên cùng sửa không chuyển được không gian vào thùng rác');
reset role;
select tests.login('editor_viewer_only');
select is(tests.n(format('delete from public.spaces where id = %L', (select id from tests.vars where name = 'xdel'))),
  'permission denied for table spaces', 'Biên tập viên không liên quan không xoá thẳng được không gian');
select is(tests.err(format('select public.trash_space(%L)', (select id from tests.vars where name = 'xdel'))),
  'not_found', 'Biên tập viên không liên quan không thấy không gian để chuyển vào thùng rác');
reset role;
select tests.login('editor_owner');
select is(tests.n(format('delete from public.spaces where id = %L', (select id from tests.vars where name = 'xdel'))),
  'permission denied for table spaces', 'Chủ không gian cũng không xoá thẳng được không gian');
select is(tests.err(format('select public.trash_space(%L), public.purge_space(%L)',
                           (select id from tests.vars where name = 'xdel'), (select id from tests.vars where name = 'xdel'))),
  'ok', 'Chủ không gian xoá được không gian (thùng rác rồi xoá vĩnh viễn)');
reset role;

-- id do server sinh: biên tập viên không tạo lại được không gian trùng id một không gian đã xoá
-- hẳn (file R2 dưới tiền tố <space_id>/ của nó còn lại; can_edit_space sẽ mở chúng ra).
create function tests.create_space_with_id(p_id uuid, p_slug text) returns uuid
language plpgsql as $$
declare
  v uuid;
begin
  insert into public.spaces (id, slug, title) values (p_id, p_slug, 'Trùng id') returning id into v;
  return v;
end;
$$;

select tests.login('editor_unrelated');
select is(public.can_read_content_object((select id from tests.vars where name = 'xdel') || '/_shared/x.png'),
  false, 'Biên tập viên không đọc được file mồ côi của không gian đã xoá');
select lives_ok($$ insert into tests.vars (name, id)
                   values ('reuse', tests.create_space_with_id((select id from tests.vars where name = 'xdel'),
                                                               'trung-id')) $$,
  'Biên tập viên chèn không gian kèm id: không lỗi');
select isnt((select id from tests.vars where name = 'reuse'), (select id from tests.vars where name = 'xdel'),
  'Biên tập viên chèn không gian kèm id: id do server sinh lại');
select is(public.can_read_content_object((select id from tests.vars where name = 'xdel') || '/_shared/x.png'),
  false, 'Sau khi tạo không gian: vẫn không đọc được file mồ côi');
select is(public.can_write_content_object((select id from tests.vars where name = 'xdel') || '/_shared/x.png'),
  false, 'Sau khi tạo không gian: không ghi được vào tiền tố cũ');
select is(public.can_delete_content_object((select id from tests.vars where name = 'xdel') || '/_shared/x.png'),
  false, 'Sau khi tạo không gian: không xoá được file mồ côi');
reset role;
select is((select count(*)::int from public.spaces where id = (select id from tests.vars where name = 'xdel')), 0,
  'Không có không gian nào mang id đã xoá');
select is((select owner_id from public.spaces where slug = 'trung-id'), tests.uid('editor_unrelated'),
  'Không gian tạo kèm id vẫn thuộc người tạo');
-- Admin vẫn tự chọn được id (khôi phục, nhập dữ liệu).
insert into tests.vars (name, id) values ('adminid', gen_random_uuid());
select tests.login('admin');
select is(tests.create_space_with_id((select id from tests.vars where name = 'adminid'), 'admin-chon-id'),
  (select id from tests.vars where name = 'adminid'), 'Admin chèn không gian kèm id: giữ nguyên id');
reset role;

select tests.login('editor_coeditor');
select is((select count(*)::int from public.space_grants where space_id = tests.sid('c_password_pub')), 0,
  'Biên tập viên cùng sửa không thấy quyền mở khoá của người khác');
select is(tests.n(format('delete from public.space_grants where space_id = %L', tests.sid('c_password_pub'))),
  '0', 'Biên tập viên cùng sửa không xoá được quyền mở khoá');
reset role;
select tests.login('editor_owner');
select is((select count(*)::int from public.space_grants where space_id = tests.sid('o_password_draft')), 1,
  'Chủ không gian thấy quyền mở khoá của không gian mình');
select is(tests.n(format('delete from public.space_grants where space_id = %L', tests.sid('o_password_draft'))),
  '1', 'Chủ không gian xoá được quyền mở khoá');
reset role;
select tests.login('anon_unlocked');
select is(tests.n(format('delete from public.space_grants where space_id = %L', tests.sid('c_password_draft'))),
  '1', 'Người dùng vẫn tự xoá được quyền mở khoá của mình');
reset role;
-- Nhánh người quản lý chỉ chạy cho biên tập viên (is_editor() là InitPlan, tính một lần), không
-- gọi can_manage_space từng dòng cho mọi người.
select ok((select bool_and(coalesce(p.qual, '') ~ 'is_editor\(\)[^()]*\) AND (public\.)?can_manage_space\(space_id\)')
           from pg_policies p
           where p.schemaname = 'public' and p.tablename = 'space_grants'
             and p.policyname in ('space_grants_select', 'space_grants_delete')),
  'space_grants: nhánh can_manage_space có chặn is_editor() đi trước');
select tests.login('admin');
select is((select count(*)::int from public.space_grants where space_id = tests.sid('c_password_pub')) > 0, true,
  'Admin vẫn thấy quyền mở khoá');
reset role;

-- Vai trò bị hạ / tài khoản bị khoá: mất quyền ngay, owner_id giữ nguyên -----------------------

insert into tests.who (name, id, anon) values ('editor_tmp', tests.new_user('tmp@test.local'), false);
update public.profiles set role = 'editor' where id = tests.uid('editor_tmp');

select tests.login('editor_tmp');
select lives_ok($$ insert into tests.vars (name, id) values ('tmp', tests.create_space('tam-thoi', null)) $$,
  'editor_tmp tạo không gian');
select is(public.can_edit_space((select id from tests.vars where name = 'tmp')), true,
  'editor_tmp sửa được không gian mình tạo');
reset role;

update public.profiles set role = 'member' where id = tests.uid('editor_tmp');
select tests.login('editor_tmp');
select is(public.can_edit_space((select id from tests.vars where name = 'tmp')), false,
  'Hạ vai trò: mất quyền sửa ngay');
select is((select count(*)::int from public.spaces where id = (select id from tests.vars where name = 'tmp')), 0,
  'Hạ vai trò: không còn thấy không gian nháp của mình');
select is(tests.n(format($$ update public.spaces set title = 'x' where id = %L $$,
                         (select id from tests.vars where name = 'tmp'))), '0',
  'Hạ vai trò: không sửa được');
select throws_ok($$ insert into public.spaces (slug, title) values ('ha-vai-tro', 'x') $$, '42501', null,
  'Hạ vai trò: không tạo được không gian');
reset role;
select is((select owner_id from public.spaces where id = (select id from tests.vars where name = 'tmp')),
  tests.uid('editor_tmp'), 'Hạ vai trò: owner_id giữ nguyên');

update public.profiles set role = 'editor', disabled = true where id = tests.uid('editor_tmp');
select tests.login('editor_tmp');
select is(public.can_edit_space((select id from tests.vars where name = 'tmp')), false,
  'Tài khoản bị khoá: mất quyền sửa');
select is(public.is_editor(), false, 'Tài khoản bị khoá: is_editor() = false');
reset role;

update public.profiles set disabled = false where id = tests.uid('editor_tmp');
select tests.login('editor_tmp');
select is(public.can_edit_space((select id from tests.vars where name = 'tmp')), true,
  'Phong lại / mở khoá: có lại quyền (vì vẫn là chủ)');
reset role;

-- Cùng uid nhưng JWT ẩn danh: không có quyền biên tập.
select tests.act_as(tests.uid('editor_owner'), true);
select is(public.is_editor(), false, 'JWT ẩn danh: is_editor() = false');
select is(public.can_edit_space(tests.sid('o_public_pub')), false, 'JWT ẩn danh: không sửa được');
select is(public.can_create_space(), false, 'JWT ẩn danh: không tạo được không gian');
reset role;

-- Thành viên không gian ---------------------------------------------------------------------

create function tests.members(p_space text) returns text language sql as $$
  select string_agg(format('%s:%s:%s', w.name, m ->> 'role', coalesce(m ->> 'email', '-')), ' '
                    order by (m ->> 'role' = 'owner') desc, w.name collate "C")
  from jsonb_array_elements(public.list_space_members(tests.sid(p_space))) with ordinality as e(m, ord)
  left join tests.who w on w.id = (m ->> 'user_id')::uuid;
$$;

select tests.login('editor_owner');
select is(tests.members('o_public_pub'),
  'editor_owner:owner:- editor_viewer_only:viewer:- member_viewer:viewer:-',
  'list_space_members: chủ và thành viên; không có email khi không phải admin');
select is(public.list_space_members(tests.sid('o_public_pub')) -> 0 ->> 'role', 'owner',
  'list_space_members: chủ đứng đầu danh sách');
select is(public.add_space_member(tests.sid('o_public_pub'), 'member@test.local') ->> 'status', 'added',
  'add_space_member: thêm thành viên (mặc định viewer)');
select is(public.add_space_member(tests.sid('o_public_pub'), '  MEMBER@Test.Local ', 'viewer') ->> 'status',
  'updated', 'add_space_member: email không phân biệt hoa thường, đã có thì updated');
select is(public.add_space_member(tests.sid('o_public_pub'), 'member@test.local', 'editor') ->> 'status',
  'not_editor_account', 'add_space_member: vai trò editor cần tài khoản editor / admin');
select is(public.add_space_member(tests.sid('o_public_pub'), 'unrelated@test.local', 'editor') ->> 'status',
  'added', 'add_space_member: mời biên tập viên cùng sửa');
select is(public.add_space_member(tests.sid('o_public_pub'), 'khong-co@test.local') ->> 'status',
  'not_found', 'add_space_member: email không có tài khoản');
select is(public.add_space_member(tests.sid('o_public_pub'), 'eddisabled@test.local') ->> 'status',
  'not_found', 'add_space_member: tài khoản bị khoá coi như không có');
select is(public.add_space_member(tests.sid('o_public_pub'), 'owner@test.local') ->> 'status',
  'is_owner', 'add_space_member: chính chủ không gian');
select throws_ok(format($$ select public.add_space_member(%L, 'member@test.local', 'admin') $$,
                        tests.sid('o_public_pub')),
  '22023', 'invalid_role', 'add_space_member: vai trò lạ');
select throws_ok(format($$ select public.add_space_member(%L, '   ') $$, tests.sid('o_public_pub')),
  '22023', 'invalid_email', 'add_space_member: email rỗng');
reset role;

select tests.login('editor_unrelated');
select is(public.can_edit_space(tests.sid('o_public_pub')), true,
  'Được mời làm editor: sửa được ngay');
select is(public.can_manage_space(tests.sid('o_public_pub')), false,
  'Được mời làm editor: không quản lý được');
reset role;

select tests.login('editor_owner');
select throws_ok(format($$ select public.set_space_member_role(%L, %L, 'editor') $$,
                        tests.sid('o_public_pub'), tests.uid('member')),
  'P0001', 'not_editor_account', 'set_space_member_role: thành viên thường không làm editor được');
select lives_ok(format($$ select public.set_space_member_role(%L, %L, 'viewer') $$,
                       tests.sid('o_public_pub'), tests.uid('editor_unrelated')),
  'set_space_member_role: hạ editor xuống viewer');
select throws_ok(format($$ select public.set_space_member_role(%L, %L, 'viewer') $$,
                        tests.sid('o_public_pub'), tests.uid('editor_coeditor')),
  'P0002', 'not_found', 'set_space_member_role: người không phải thành viên');
reset role;

select tests.login('editor_unrelated');
select is(public.can_edit_space(tests.sid('o_public_pub')), false, 'Hạ xuống viewer: mất quyền sửa ngay');
reset role;

select tests.login('editor_owner');
select throws_ok(format($$ select public.remove_space_member(%L, %L) $$,
                        tests.sid('o_public_pub'), tests.uid('editor_owner')),
  'P0001', 'owner_implicit', 'remove_space_member: không gỡ được chủ không gian');
select lives_ok(format($$ select public.remove_space_member(%L, %L) $$,
                       tests.sid('o_public_pub'), tests.uid('editor_unrelated')),
  'remove_space_member: gỡ thành viên');
select throws_ok(format($$ select public.remove_space_member(%L, %L) $$,
                        tests.sid('o_public_pub'), tests.uid('editor_unrelated')),
  'P0002', 'not_found', 'remove_space_member: gỡ lần hai = not_found');
select is(tests.members('o_public_pub'),
  'editor_owner:owner:- editor_viewer_only:viewer:- member:viewer:- member_viewer:viewer:-',
  'list_space_members sau khi thêm / gỡ');
-- Người được mời vào không gian restricted rồi bị gỡ: mất quyền xem ngay, tiến độ giữ nguyên.
select is(public.add_space_member(tests.sid('o_restricted_pub'), 'member@test.local') ->> 'status',
  'added', 'Mời thành viên vào không gian restricted');
reset role;

select tests.login('member');
select is(public.space_access('o-restricted-pub') ->> 'reason', 'ok', 'Được mời: vào được không gian restricted');
select is((select count(*)::int from public.items where space_id = tests.sid('o_restricted_pub')), 3,
  'Được mời: thấy mục đã xuất bản');
reset role;
insert into public.lesson_progress (user_id, item_id, completed_at)
values (tests.uid('member'), (select item_l from tests.sp where name = 'o_restricted_pub'), now());

select tests.login('editor_owner');
select lives_ok(format($$ select public.remove_space_member(%L, %L) $$,
                       tests.sid('o_restricted_pub'), tests.uid('member')),
  'Gỡ thành viên khỏi không gian restricted');
reset role;
select tests.login('member');
select is(public.space_access('o-restricted-pub') ->> 'reason', 'not_invited', 'Bị gỡ: not_invited ngay');
select is((select count(*)::int from public.items where space_id = tests.sid('o_restricted_pub')), 0,
  'Bị gỡ: không còn thấy mục');
reset role;
select is((select count(*)::int from public.lesson_progress
           where user_id = tests.uid('member')
             and item_id = (select item_l from tests.sp where name = 'o_restricted_pub')), 1,
  'Bị gỡ: tiến độ học giữ nguyên');

-- Biên tập viên cùng sửa: xem được danh sách, không thêm / đổi / gỡ.
select tests.login('editor_coeditor');
select is(tests.members('c_public_pub'),
  'admin:owner:- editor_coeditor:editor:- editor_demoted:editor:- editor_disabled:editor:- '
  'editor_uid_with_anon_claim:editor:- editor_viewer_only:viewer:- member_viewer:viewer:-',
  'Biên tập viên cùng sửa xem được danh sách thành viên');
select throws_ok(format($$ select public.add_space_member(%L, 'member@test.local') $$, tests.sid('c_public_pub')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không thêm được thành viên');
select throws_ok(format($$ select public.set_space_member_role(%L, %L, 'editor') $$,
                        tests.sid('c_public_pub'), tests.uid('editor_viewer_only')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không đổi được vai trò');
select throws_ok(format($$ select public.remove_space_member(%L, %L) $$,
                        tests.sid('c_public_pub'), tests.uid('member_viewer')),
  '42501', 'forbidden', 'Biên tập viên cùng sửa không gỡ được thành viên');
select is(tests.n(format($$ insert into public.space_members (space_id, user_id, role) values (%L, %L, 'editor') $$,
                         tests.sid('c_public_pub'), tests.uid('editor_unrelated'))),
  'new row violates row-level security policy for table "space_members"',
  'Ghi thẳng space_members: chỉ admin');
reset role;

select tests.login('editor_viewer_only');
select throws_ok(format($$ select public.list_space_members(%L) $$, tests.sid('c_public_pub')),
  '42501', 'forbidden', 'Chỉ được xem: không xem được danh sách thành viên');
reset role;
select tests.login('member');
select throws_ok(format($$ select public.list_space_members(%L) $$, tests.sid('o_public_pub')),
  '42501', 'forbidden', 'Thành viên không xem được danh sách thành viên');
reset role;

select tests.login('admin');
select is((select count(*)::int from jsonb_array_elements(public.list_space_members(tests.sid('o_public_pub'))) m
           where m ->> 'email' is not null), 4, 'Admin thấy email thành viên');
select is((select count(*)::int from jsonb_array_elements(public.list_space_members(tests.sid('o_public_pub'))) m
           where m ->> 'account_role' is not null and m ->> 'disabled' is not null), 4,
  'Admin thấy vai trò tài khoản và trạng thái khoá của thành viên');
reset role;
-- Biên tập viên (chủ) không dò được vai trò / trạng thái tài khoản của người khác qua danh sách.
select tests.login('editor_owner');
select is((select count(*)::int from jsonb_array_elements(public.list_space_members(tests.sid('o_public_pub'))) m
           where jsonb_typeof(m -> 'account_role') <> 'null' or jsonb_typeof(m -> 'disabled') <> 'null'
              or jsonb_typeof(m -> 'email') <> 'null'), 0,
  'list_space_members: không phải admin thì email / account_role / disabled là null');
select ok((select count(*) from jsonb_array_elements(public.list_space_members(tests.sid('o_public_pub')))) >= 4,
  'list_space_members: không phải admin vẫn thấy đủ thành viên');
reset role;
select tests.login('admin');
select is(public.add_space_member(tests.sid('c_public_pub'), 'admin@test.local', 'viewer') ->> 'status',
  'is_owner', 'Admin là chủ không gian c');
select is(public.add_space_member(tests.sid('o_public_pub'), 'admin@test.local', 'editor') ->> 'status',
  'added', 'Tài khoản admin được mời làm editor');
select throws_ok(format($$ select public.add_space_member(%L, 'member@test.local') $$, gen_random_uuid()),
  'P0002', 'not_found', 'add_space_member: không gian không tồn tại');
reset role;

-- Thống kê quiz: số liệu gộp cho người sửa được, danh sách người làm chỉ admin -----------------

insert into public.attempts (user_id, quiz_id, client_id, mode, correct, wrong, blank, total, finished_at)
values (tests.uid('member'), (select item_q from tests.sp where name = 'o_public_pub'), gen_random_uuid(),
        'exam', 1, 0, 0, 1, now());

select tests.login('editor_owner');
select is(tests.json(format('select public.quiz_stats(%L)', (select item_q from tests.sp where name = 'o_public_pub')))
            - 'top_wrong' - 'quiz_id' - 'avg_score_pct' - 'exam_flags',
  '{"attempts": 1, "users": 1, "takers": []}'::jsonb,
  'quiz_stats: biên tập viên nhận số liệu gộp, không có danh sách người làm');
select throws_ok(format('select public.quiz_stats(%L)', (select item_q from tests.sp where name = 'c_public_pub')),
  '42501', 'forbidden', 'quiz_stats: không gian không sửa được = forbidden');
reset role;
select tests.login('editor_viewer_only');
select throws_ok(format('select public.quiz_stats(%L)', (select item_q from tests.sp where name = 'o_public_pub')),
  '42501', 'forbidden', 'quiz_stats: chỉ được xem = forbidden');
reset role;
select tests.login('admin');
select is(jsonb_array_length(tests.json(format('select public.quiz_stats(%L)',
            (select item_q from tests.sp where name = 'o_public_pub'))) -> 'takers'), 1,
  'quiz_stats: admin thấy danh sách người làm');
reset role;

-- Mã mời gắn không gian ----------------------------------------------------------------------

select tests.login('admin');
select matches(public.create_invite('Mã cũ', 2), '^[A-Z2-7]{12}$',
  'create_invite theo vị trí (bản 4 tham số) vẫn chạy');
select matches(public.create_invite(p_note => 'Có tên', p_max_uses => 1, p_expires_at => null,
                                    p_role => 'member'), '^[A-Z2-7]{12}$',
  'create_invite gọi có tên 4 tham số (như PostgREST) vẫn chạy');
select lives_ok(format($$ insert into tests.vars (name, txt)
                          values ('code', public.create_invite('Lớp', 5, null, 'member', %L)) $$,
                       tests.sid('o_restricted_pub')),
  'create_invite 5 tham số gắn không gian');
select is((select space_id from public.invite_codes where code = (select txt from tests.vars where name = 'code')),
  tests.sid('o_restricted_pub'), 'invite_codes.space_id được lưu');
select is((select space_id from public.invite_codes c where c.note = 'Có tên'), null::uuid,
  'Mã không gắn không gian: space_id null');
select throws_ok($$ select public.create_invite('x', 1, null, 'member', gen_random_uuid()) $$,
  'P0002', 'not_found', 'create_invite: không gian không tồn tại');
select throws_ok(format($$ select public.create_invite('x', 1, null, 'admin', %L) $$, tests.sid('o_public_pub')),
  '22023', 'invalid_role', 'create_invite 5 tham số vẫn kiểm vai trò');
reset role;

select tests.login('editor_owner');
select throws_ok(format($$ select public.create_invite('x', 1, null, 'member', %L) $$, tests.sid('o_public_pub')),
  '42501', 'forbidden', 'Biên tập viên không tạo được mã mời (kể cả cho không gian của mình)');
reset role;

insert into tests.who (name, id, anon)
values ('signup', tests.new_user('moi@test.local', false,
                                 jsonb_build_object('display_name', 'Người mới',
                                                    'invite_code', (select txt from tests.vars where name = 'code'))),
        false);
select is((select role from public.space_members
           where space_id = tests.sid('o_restricted_pub') and user_id = tests.uid('signup')), 'viewer',
  'Đăng ký bằng mã gắn không gian: tự vào space_members (viewer)');
select is((select role from public.profiles where id = tests.uid('signup')), 'member',
  'Đăng ký bằng mã gắn không gian: vai trò tài khoản theo mã');
select tests.login('signup');
select is(public.space_access('o-restricted-pub') ->> 'reason', 'ok',
  'Người đăng ký bằng mã gắn không gian vào được không gian restricted');
select is(public.space_access('c-restricted-pub') ->> 'reason', 'not_invited',
  'Không gian restricted khác: not_invited');
reset role;

insert into tests.who (name, id, anon)
values ('signup_plain', tests.new_user('thuong@test.local', false,
          jsonb_build_object('invite_code', (select code from public.invite_codes where note = 'Có tên'))), false);
select is((select count(*)::int from public.space_members where user_id = tests.uid('signup_plain')), 0,
  'Đăng ký bằng mã không gắn không gian: không vào không gian nào');

-- Xoá không gian thì mã mời còn, space_id thành null.
insert into tests.vars (name, id) values ('xinv', gen_random_uuid());
insert into public.spaces (id, slug, title) values ((select id from tests.vars where name = 'xinv'), 'x-moi', 'x');
select tests.login('admin');
select lives_ok(format($$ insert into tests.vars (name, txt)
                          values ('code2', public.create_invite('Sẽ mồ côi', 1, null, 'member', %L)) $$,
                       (select id from tests.vars where name = 'xinv')), 'Mã mời cho không gian sắp xoá');
reset role;
delete from public.spaces where id = (select id from tests.vars where name = 'xinv');
select is((select format('exists=%s space=%s', count(*), coalesce(max(space_id::text), 'null'))
           from public.invite_codes where code = (select txt from tests.vars where name = 'code2')),
  'exists=1 space=null', 'Xoá không gian: mã mời còn, space_id = null');

-- Quyền hàm ---------------------------------------------------------------------------------

select ok(not has_function_privilege('anon', f, 'execute'), format('Khách không gọi được %s', f))
from unnest(array['public.list_editable_spaces(boolean)', 'public.list_space_members(uuid)',
                  'public.add_space_member(uuid, text, text)',
                  'public.set_space_member_role(uuid, uuid, text)',
                  'public.remove_space_member(uuid, uuid)',
                  'public.create_invite(text, integer, timestamp with time zone, text, uuid)',
                  'public.create_invite(text, integer, timestamp with time zone, text)']) as f;
select ok(has_function_privilege('authenticated', f, 'execute'), format('authenticated gọi được %s', f))
from unnest(array['public.list_editable_spaces(boolean)', 'public.list_space_members(uuid)',
                  'public.add_space_member(uuid, text, text)',
                  'public.set_space_member_role(uuid, uuid, text)',
                  'public.remove_space_member(uuid, uuid)',
                  'public.create_invite(text, integer, timestamp with time zone, text, uuid)',
                  'public.create_invite(text, integer, timestamp with time zone, text)',
                  'public.is_editor()', 'public.can_manage_space(uuid)']) as f;
select ok(has_function_privilege('anon', f, 'execute'), format('Khách gọi được hàm quyền %s', f))
from unnest(array['public.is_editor()', 'public.can_manage_space(uuid)']) as f;
select ok(not has_function_privilege('authenticated', 'public.join_invite_space()', 'execute'),
  'join_invite_space không gọi thẳng được');
select ok((select prosecdef and proconfig @> array['search_path=""']
           from pg_proc where oid = 'public.can_manage_space(uuid)'::regprocedure),
  'can_manage_space: security definer, search_path rỗng');
select ok((select not prosecdef from pg_proc where oid = 'public.list_editable_spaces(boolean)'::regprocedure),
  'list_editable_spaces là security invoker');
select ok(exists (select 1 from public.app_migrations where id = '011_editor_members'),
  '011_editor_members đã ghi sổ');

select * from finish();
rollback;
