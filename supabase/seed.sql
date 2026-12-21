-- Dữ liệu mẫu cho Supabase local (CI: Playwright, chạy tay: npx supabase db reset). KHÔNG chạy ở prod.
-- Tài khoản (mật khẩu chung: Matkhau123!):
--   admin@studyvault.test     admin
--   member@studyvault.test    thành viên
--   disabled@studyvault.test  thành viên bị khoá
--   editor@studyvault.test    biên tập viên, chủ không gian nháp bien-tap
--   coeditor@studyvault.test  biên tập viên, cùng sửa bien-tap (member@ được mời xem)
-- Mã mời 100 lượt: SEEDINVITE22 (thành viên; Playwright chạy nhiều project + retry). Mật khẩu không gian password: matkhau1.

begin;

-- Trigger handle_new_user là deferred: chạy ngay để có profiles trước khi đặt role.
set constraints auth.on_auth_user_created immediate;

create or replace function pg_temp.seed_user(p_id uuid, p_email text, p_name text)
returns void
language sql
as $$
  insert into auth.users (
    id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change,
    email_change_token_current, phone_change, phone_change_token, reauthentication_token
  )
  values (
    p_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
    extensions.crypt('Matkhau123!', extensions.gen_salt('bf')), now(),
    jsonb_build_object('provider', 'email', 'providers', jsonb_build_array('email'),
                       'provisioned_by', 'admin', 'initial_role', 'member'),
    jsonb_build_object('display_name', p_name), now(), now(),
    '', '', '', '', '', '', '', ''
  );
  insert into auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at,
                               created_at, updated_at)
  values (gen_random_uuid(), p_id, p_id::text, 'email',
          jsonb_build_object('sub', p_id::text, 'email', p_email, 'email_verified', true),
          now(), now(), now());
$$;

select pg_temp.seed_user('a0000000-0000-4000-8000-000000000001', 'admin@studyvault.test', 'Quản trị');
select pg_temp.seed_user('a0000000-0000-4000-8000-000000000002', 'member@studyvault.test', 'Thành viên');
select pg_temp.seed_user('a0000000-0000-4000-8000-000000000003', 'disabled@studyvault.test', 'Bị khoá');
select pg_temp.seed_user('a0000000-0000-4000-8000-000000000004', 'editor@studyvault.test', 'Biên tập');
select pg_temp.seed_user('a0000000-0000-4000-8000-000000000005', 'coeditor@studyvault.test', 'Cùng sửa');

update public.profiles set role = 'admin' where id = 'a0000000-0000-4000-8000-000000000001';
update public.profiles set disabled = true where id = 'a0000000-0000-4000-8000-000000000003';
update public.profiles set role = 'editor'
where id in ('a0000000-0000-4000-8000-000000000004', 'a0000000-0000-4000-8000-000000000005');
update auth.users set banned_until = now() + interval '100 years'
where id = 'a0000000-0000-4000-8000-000000000003';

insert into public.invite_codes (code, role, max_uses, note, expires_at, created_by)
values ('SEEDINVITE22', 'member', 100, 'Mã cho Playwright', now() + interval '30 days',
        'a0000000-0000-4000-8000-000000000001');

-- Không gian: tạo ở trạng thái nháp, đặt mật khẩu, rồi mới xuất bản (trigger đòi mật khẩu trước).
insert into public.spaces (id, slug, title, description_md, accent, visibility, status, sort_order)
values
  ('b0000000-0000-4000-8000-000000000001', 'triet-hoc', 'Triết học Mác – Lênin',
   'Ôn tập **giữa kỳ**: câu hỏi trắc nghiệm và tài liệu tham khảo.', 'indigo', 'public', 'draft', 1),
  ('b0000000-0000-4000-8000-000000000002', 'kinh-te-vi-mo', 'Kinh tế vĩ mô',
   'Tài liệu của lớp, cần mật khẩu.', 'emerald', 'password', 'draft', 2),
  ('b0000000-0000-4000-8000-000000000003', 'lop-k1', 'Không gian lớp K1',
   'Chỉ thành viên đã đăng nhập.', 'amber', 'members', 'draft', 3),
  ('b0000000-0000-4000-8000-000000000004', 'ghi-chu-rieng', 'Ghi chú riêng',
   null, 'rose', 'private', 'draft', 4),
  ('b0000000-0000-4000-8000-000000000005', 'ban-nhap', 'Bản nháp chưa xuất bản',
   null, 'sky', 'public', 'draft', 5);

insert into public.space_secrets (space_id, password_hash)
values ('b0000000-0000-4000-8000-000000000002',
        extensions.crypt('matkhau1', extensions.gen_salt('bf')));
update public.spaces set password_version = 1 where id = 'b0000000-0000-4000-8000-000000000002';

-- Không gian của biên tập viên (Phase 6, D-36): nháp, chủ editor@, coeditor@ cùng sửa, member@ được mời.
insert into public.spaces (id, slug, title, description_md, accent, visibility, status, sort_order,
                           owner_id)
values ('b0000000-0000-4000-8000-000000000006', 'bien-tap', 'Không gian biên tập',
        'Không gian mẫu của biên tập viên.', 'violet', 'members', 'draft', 6,
        'a0000000-0000-4000-8000-000000000004');
insert into public.space_members (space_id, user_id, role)
values ('b0000000-0000-4000-8000-000000000006', 'a0000000-0000-4000-8000-000000000005', 'editor'),
       ('b0000000-0000-4000-8000-000000000006', 'a0000000-0000-4000-8000-000000000002', 'viewer');

update public.spaces set status = 'published'
where id in ('b0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000000002',
             'b0000000-0000-4000-8000-000000000003', 'b0000000-0000-4000-8000-000000000004');

insert into public.items (id, space_id, type, slug, title, summary, group_label, sort_order, status)
values
  ('c0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000000001', 'link',
   'giao-trinh', 'Giáo trình chính thức', 'Bản PDF của Bộ.', 'Tài liệu', 1, 'published'),
  ('c0000000-0000-4000-8000-000000000002', 'b0000000-0000-4000-8000-000000000001', 'link',
   'bai-giang-video', 'Bài giảng video', null, 'Tài liệu', 2, 'published'),
  ('c0000000-0000-4000-8000-000000000003', 'b0000000-0000-4000-8000-000000000002', 'link',
   'de-cuong', 'Đề cương ôn tập', 'Chỉ người có mật khẩu.', null, 1, 'published'),
  ('c0000000-0000-4000-8000-000000000004', 'b0000000-0000-4000-8000-000000000003', 'link',
   'lich-hoc', 'Lịch học của lớp', null, null, 1, 'published'),
  ('c0000000-0000-4000-8000-000000000005', 'b0000000-0000-4000-8000-000000000004', 'link',
   'nhap-tay', 'Ghi chú cá nhân', null, null, 1, 'published');

insert into public.links (item_id, url, note_md)
values
  ('c0000000-0000-4000-8000-000000000001', 'https://example.com/giao-trinh.pdf',
   'Đọc **chương 1–3** trước buổi ôn.'),
  ('c0000000-0000-4000-8000-000000000002', 'https://example.com/video', null),
  ('c0000000-0000-4000-8000-000000000003', 'https://example.com/de-cuong', null),
  ('c0000000-0000-4000-8000-000000000004', 'https://example.com/lich', null),
  ('c0000000-0000-4000-8000-000000000005', 'https://example.com/rieng', null);

-- Quiz mẫu (Phase 2) trong không gian công khai: trigger tự tạo dòng quizzes.
insert into public.items (id, space_id, type, slug, title, summary, group_label, sort_order, status)
values ('c0000000-0000-4000-8000-000000000010', 'b0000000-0000-4000-8000-000000000001', 'quiz',
        'trac-nghiem', 'Trắc nghiệm ôn tập', 'Câu hỏi mẫu cho Playwright.', 'Luyện tập', 3, 'published');

insert into public.quiz_sections (id, quiz_id, key, title, description, sort_order)
values
  ('d0000000-0000-4000-8000-000000000001', 'c0000000-0000-4000-8000-000000000010', 'p1', 'Phần 1',
   'Vật chất và ý thức', 1),
  ('d0000000-0000-4000-8000-000000000002', 'c0000000-0000-4000-8000-000000000010', 'p2', 'Phần 2',
   'Phép biện chứng', 2);

insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                              explanation_md, lock_options, sort_order)
values
  ('c0000000-0000-4000-8000-000000000010', 'd0000000-0000-4000-8000-000000000001', 1, 'single',
   'Hình thức tồn tại của vật chất là gì?',
   '[{"id":"a","md":"Không gian, thời gian"},{"id":"b","md":"Vận động, phát triển"},{"id":"c","md":"Nguyên nhân, kết quả"},{"id":"d","md":"Linh hồn, ý niệm"}]',
   '"a"', 'Không gian và thời gian là **hình thức** tồn tại của vật chất.', false, 1),
  ('c0000000-0000-4000-8000-000000000010', 'd0000000-0000-4000-8000-000000000001', 2, 'single',
   'Phương thức tồn tại của vật chất là gì?',
   '[{"id":"a","md":"Không gian"},{"id":"b","md":"Vận động"},{"id":"c","md":"Thời gian"},{"id":"d","md":"Ý thức"}]',
   '"b"', null, false, 2),
  ('c0000000-0000-4000-8000-000000000010', 'd0000000-0000-4000-8000-000000000001', 3, 'true_false',
   'Ý thức có trước, vật chất có sau là quan điểm duy vật.',
   '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]', '"b"', 'Đó là quan điểm **duy tâm**.', false, 3),
  ('c0000000-0000-4000-8000-000000000010', 'd0000000-0000-4000-8000-000000000002', 1, 'multiple',
   'Những cặp nào là cặp phạm trù của phép biện chứng duy vật?',
   '[{"id":"a","md":"Cái chung – cái riêng"},{"id":"b","md":"Vật chất – ý thức"},{"id":"c","md":"Nguyên nhân – kết quả"},{"id":"d","md":"Tồn tại – tư duy"}]',
   '["a","c"]', null, false, 1),
  ('c0000000-0000-4000-8000-000000000010', 'd0000000-0000-4000-8000-000000000002', 2, 'single',
   'Điều kiện ra đời của triết học?',
   '[{"id":"a","md":"Nguồn gốc nhận thức"},{"id":"b","md":"Nguồn gốc xã hội"},{"id":"c","md":"Cả A và B"},{"id":"d","md":"Không có đáp án đúng"}]',
   '"c"', null, true, 2);

commit;
