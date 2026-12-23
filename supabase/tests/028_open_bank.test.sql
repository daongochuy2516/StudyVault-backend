-- 028_open_bank (D-66): quiz_settings_clean nhận khoá openBank; các khoá khác giữ nguyên luật của 023.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

select is(public.quiz_settings_clean('{"openBank":true}'), '{"openBank":true}'::jsonb,
  'openBank true được nhận');
select is(public.quiz_settings_clean('{"openBank":false}'), '{"openBank":false}'::jsonb,
  'openBank false được nhận');
select throws_ok($$ select public.quiz_settings_clean('{"openBank":"x"}') $$,
  'P0001', 'invalid_settings', 'openBank không phải boolean → invalid_settings');
select throws_ok($$ select public.quiz_settings_clean('{"openBank":null}') $$,
  'P0001', 'invalid_settings', 'openBank null → invalid_settings');
select throws_ok($$ select public.quiz_settings_clean('{"khac":true}') $$,
  'P0001', 'invalid_settings', 'Khoá lạ vẫn bị từ chối');
select is(
  public.quiz_settings_clean('{"modes":["practice","exam"],"defaultTimeMin":45,"defaultCount":40,
    "showExplanationInExam":true,"examAccountsOnly":null,"openBank":true}'),
  '{"modes":["practice","exam"],"defaultTimeMin":45,"defaultCount":40,
    "showExplanationInExam":true,"openBank":true}'::jsonb,
  'Đi cùng các khoá cũ; examAccountsOnly null vẫn là bỏ khoá');
select ok(exists (select 1 from public.app_migrations where id = '028_open_bank'),
  'Đã ghi app_migrations');

select * from finish();
rollback;
