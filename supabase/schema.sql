-- StudyVault: toàn bộ schema trong một file, chỉ để ĐỌC / tham khảo.
-- Sinh từ database đang chạy (pg_dump --schema-only), trạng thái sau migration 035_exam_paper_on_start. Không có dữ liệu.
-- Dựng database thì dùng supabase/migrations/ (npx supabase start), đừng chạy file này.
-- Không tự cập nhật: migration mới hơn 035_exam_paper_on_start chưa có trong này.

-- ===== Extension =====
create extension if not exists "uuid-ossp" with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pgcrypto with schema extensions;

-- ===== Schema public: bảng, hàm, view, RLS, quyền =====
--
-- PostgreSQL database dump
--


-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.6

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: ack_storage_gc(bigint[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ack_storage_gc(p_ids bigint[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_n int;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  delete from public.storage_gc_queue g where g.id = any (coalesce(p_ids, '{}'));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: add_space_member(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.add_space_member(p_space_id uuid, p_email text, p_role text DEFAULT 'viewer'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_role text := coalesce(p_role, 'viewer');
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_user public.profiles%rowtype;
  v_owner uuid;
  v_deleted timestamptz;
  v_existed boolean;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.owner_id, s.deleted_at into v_owner, v_deleted from public.spaces s where s.id = p_space_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if v_deleted is not null then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if v_role not in ('viewer', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if v_email = '' or char_length(v_email) > 320 then
    raise exception 'invalid_email' using errcode = '22023';
  end if;

  select * into v_user from public.profiles p
  where lower(p.email) = v_email and not p.disabled
  order by p.created_at
  limit 1;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  if v_user.id = v_owner then
    return jsonb_build_object('status', 'is_owner', 'user_id', v_user.id);
  end if;
  if v_role = 'editor' and v_user.role not in ('editor', 'admin') then
    return jsonb_build_object('status', 'not_editor_account', 'user_id', v_user.id);
  end if;

  select exists (select 1 from public.space_members m
                 where m.space_id = p_space_id and m.user_id = v_user.id) into v_existed;
  insert into public.space_members (space_id, user_id, role)
  values (p_space_id, v_user.id, v_role)
  on conflict (space_id, user_id) do update set role = excluded.role;

  return jsonb_build_object('status', case when v_existed then 'updated' else 'added' end,
                            'user_id', v_user.id);
end;
$$;


--
-- Name: admin_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_status() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_cron jsonb;
  v_tables jsonb;
  v_ops jsonb;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- pg_cron có thể chưa cài (bản cài lại từ đầu thiếu extension): trả null, không hỏng cả trang.
  begin
    select coalesce(jsonb_agg(jsonb_build_object(
             'name', j.jobname,
             'schedule', j.schedule,
             'active', j.active,
             'last_status', r.status,
             'last_start', r.start_time,
             'last_end', r.end_time,
             'last_message', left(r.return_message, 300),
             'failed_7d', f.n) order by j.jobname), '[]'::jsonb)
    into v_cron
    from cron.job j
    left join lateral (
      select d.status, d.start_time, d.end_time, d.return_message
      from cron.job_run_details d
      where d.jobid = j.jobid
      order by d.runid desc
      limit 1
    ) r on true
    left join lateral (
      select count(*)::int as n
      from cron.job_run_details d
      where d.jobid = j.jobid and d.status = 'failed' and d.start_time > now() - interval '7 days'
    ) f on true;
  exception when others then
    v_cron := null;
  end;

  select coalesce(jsonb_agg(t order by t.bytes desc), '[]'::jsonb)
  into v_tables
  from (
    select n.nspname as schema, c.relname as name, pg_total_relation_size(c.oid) as bytes,
           case when c.reltuples < 0 then null else c.reltuples::bigint end as rows_estimate
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where c.relkind in ('r', 'p', 'm')
      and n.nspname not in ('pg_catalog', 'information_schema')
      and n.nspname not like 'pg\_toast%'
    order by pg_total_relation_size(c.oid) desc
    limit 15
  ) t;

  select coalesce(jsonb_object_agg(o.key, jsonb_build_object('value', o.value,
                                                             'updated_at', o.updated_at)),
                  '{}'::jsonb)
  into v_ops
  from public.ops_status o
  where o.key not like 'views.%';

  return jsonb_build_object(
    'server_time', now(),
    'pg_version', current_setting('server_version'),
    'db_size', pg_database_size(current_database()),
    'tables', v_tables,
    'counts', jsonb_build_object(
      'profiles', (select count(*) from public.profiles),
      'spaces', (select count(*) from public.spaces),
      'items', (select count(*) from public.items),
      'questions', (select count(*) from public.questions),
      'lessons', (select count(*) from public.lessons),
      'item_files', (select count(*) from public.item_files),
      'assets', (select count(*) from public.assets),
      'attempts', (select count(*) from public.attempts),
      'question_stats', (select count(*) from public.question_stats),
      'annotations', (select count(*) from public.annotations),
      'import_runs', (select count(*) from public.import_runs),
      'audit_logs', (select count(*) from public.audit_logs)),
    'migrations', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id,
                                                                'applied_at', m.applied_at)
                                             order by m.id), '[]'::jsonb)
                   from public.app_migrations m),
    'cron', v_cron,
    'ops', v_ops,
    'storage', jsonb_build_object(
      'item_files_bytes', (select coalesce(sum(f.size_bytes), 0) from public.item_files f),
      'assets_bytes', (select coalesce(sum(a.size_bytes), 0) from public.assets a)),
    'gc_queue', (select jsonb_build_object(
                   'len', count(*),
                   'stuck', count(*) filter (where q.attempts >= public.storage_gc_max_attempts()),
                   'oldest', min(q.enqueued_at))
                 from public.storage_gc_queue q),
    'views', jsonb_build_object(
      'ip_seen_at', (select o.updated_at from public.ops_status o where o.key = 'views.ip'),
      'no_ip_at', (select o.updated_at from public.ops_status o where o.key = 'views.no_ip'),
      'today', (select coalesce(sum(s.views), 0) from public.space_view_daily s
                where s.item_key = public.view_space_key()
                  and s.day = (now() at time zone 'utc')::date))
  );
end;
$$;


--
-- Name: annotation_anchor_reason(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.annotation_anchor_reason(p_type text, p_anchor jsonb) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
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


--
-- Name: annotation_user_ink_cap(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.annotation_user_ink_cap() RETURNS bigint
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 52428800::bigint;
$$;


--
-- Name: annotation_user_row_cap(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.annotation_user_row_cap() RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 20000;
$$;


--
-- Name: audit_account_event(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_account_event(p_user uuid, p_event text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: audit_actor(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_actor(OUT o_id uuid, OUT o_name text, OUT o_role text) RETURNS record
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $_$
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
$_$;


--
-- Name: audit_attribute_account_delete(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_attribute_account_delete(p_actor uuid, p_user uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: audit_cap(jsonb, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_cap(p_diff jsonb, p_keys text[]) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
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


--
-- Name: audit_clean(jsonb, text[], boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_clean(p_row jsonb, p_drop text[], p_strip boolean) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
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


--
-- Name: audit_pick(jsonb, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_pick(p_row jsonb, p_keys text[]) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
  from jsonb_each(coalesce(p_row, '{}'::jsonb)) as e
  where e.key = any (p_keys);
$$;


--
-- Name: audit_retention(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_retention() RETURNS interval
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select interval '180 days';
$$;


--
-- Name: audit_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: audit_stmt(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_stmt() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: backup_claim(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_claim() RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id bigint;
begin
  update public.backup_requests
  set status = 'failed', finished_at = now(), error = 'timeout'
  where status = 'running' and started_at < now() - interval '30 minutes';

  update public.backup_requests b
  set status = 'running', started_at = now()
  where b.id = (
    select p.id from public.backup_requests p
    where p.status = 'pending'
    order by p.requested_at
    limit 1
    for update skip locked
  )
  returning b.id into v_id;
  return v_id;
end;
$$;


--
-- Name: backup_finish(bigint, boolean, text, bigint, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_finish(p_id bigint, p_ok boolean, p_object_key text DEFAULT NULL::text, p_size_bytes bigint DEFAULT NULL::bigint, p_error text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update public.backup_requests
  set status = case when p_ok then 'done' else 'failed' end,
      finished_at = now(),
      object_key = case when p_ok then p_object_key end,
      size_bytes = case when p_ok then p_size_bytes end,
      error = case when p_ok then null else left(coalesce(p_error, 'error'), 500) end
  where id = p_id and status = 'running';
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: backup_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.backup_requests (
    id bigint NOT NULL,
    requested_by uuid,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    object_key text,
    size_bytes bigint,
    error text,
    CONSTRAINT backup_requests_error_check CHECK (((error IS NULL) OR (char_length(error) <= 500))),
    CONSTRAINT backup_requests_object_key_check CHECK (((object_key IS NULL) OR (object_key ~ '^studyvault/backups/[A-Za-z0-9._-]{1,120}$'::text))),
    CONSTRAINT backup_requests_size_bytes_check CHECK (((size_bytes IS NULL) OR (size_bytes >= 0))),
    CONSTRAINT backup_requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'done'::text, 'failed'::text])))
);


--
-- Name: TABLE backup_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.backup_requests IS 'Yêu cầu sao lưu lên R2 (P6-34, D-59): admin tạo qua request_backup(), cron trên VPS xử lý qua backup_claim() / backup_finish().';


--
-- Name: backup_row(public.backup_requests); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_row(p public.backup_requests) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', p.id,
    'requested_at', p.requested_at,
    'requested_by_name', (select pr.display_name from public.profiles pr where pr.id = p.requested_by),
    'status', p.status,
    'started_at', p.started_at,
    'finished_at', p.finished_at,
    'object_key', p.object_key,
    'size_bytes', p.size_bytes,
    'error', p.error
  );
$$;


--
-- Name: block_anonymous_upgrade(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.block_anonymous_upgrade() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if coalesce(old.is_anonymous, false) and not coalesce(new.is_anonymous, false) then
    raise exception 'anonymous_upgrade_disabled' using errcode = 'P0001';
  end if;
  return new;
end;
$$;


--
-- Name: can_create_space(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_create_space() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.is_admin() or public.is_editor();
$$;


--
-- Name: can_delete_content_object(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_delete_content_object(p_path text) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_parts text[];
  v_space uuid;
  v_item uuid;
  v_item_space uuid;
  v_item_deleted timestamptz;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null then
    return false;
  end if;
  if not exists (select 1 from public.spaces s where s.id = v_space) then
    return public.is_admin();
  end if;
  if exists (select 1 from public.spaces s where s.id = v_space and s.deleted_at is not null) then
    return public.is_admin();
  end if;
  if not public.can_edit_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  if v_item is null then
    return false;
  end if;
  select i.space_id, i.deleted_at into v_item_space, v_item_deleted
  from public.items i where i.id = v_item;
  if not found then
    -- Mục đã xoá hẳn: người sửa được không gian dọn được file mồ côi (như 004).
    return true;
  end if;
  if v_item_space <> v_space then
    return false;
  end if;
  if v_item_deleted is not null then
    return public.is_admin();
  end if;
  return true;
end;
$$;


--
-- Name: can_duplicate_from(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_duplicate_from(p_space uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- Không gian phải tồn tại (admin qua được can_manage_space với mọi uuid).
  select exists (
    select 1 from public.spaces s
    where s.id = p_space
      and (public.can_manage_space(s.id)
           or (s.allow_duplicate and public.can_edit_space(s.id)))
  );
$$;


--
-- Name: can_duplicate_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_duplicate_space(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.can_duplicate_from(p_space_id);
$$;


--
-- Name: can_edit_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_edit_item(p_item_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.items i where i.id = p_item_id and public.can_edit_space(i.space_id)
  );
$$;


--
-- Name: can_edit_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_edit_space(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select p_space_id is not null and (
    public.is_admin()
    or (public.is_editor() and exists (
          select 1 from public.spaces s
          where s.id = p_space_id
            and (s.owner_id = auth.uid()
                 or exists (select 1 from public.space_members m
                            where m.space_id = s.id and m.user_id = auth.uid()
                              and m.role = 'editor'))))
  );
$$;


--
-- Name: can_manage_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_manage_space(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select p_space_id is not null and (
    public.is_admin()
    or (public.is_editor() and exists (
          select 1 from public.spaces s
          where s.id = p_space_id and s.owner_id = auth.uid()))
  );
$$;


--
-- Name: can_read_content_object(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_read_content_object(p_path text) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_parts text[];
  v_space uuid;
  v_item uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return public.can_view_space(v_space);
  end if;
  v_item := public.path_uuid(v_parts[2]);
  if v_item is null then
    return false;
  end if;
  return exists (select 1 from public.items i where i.id = v_item and i.space_id = v_space)
         and public.can_view_item(v_item)
         and public.quiz_object_allowed(v_item, p_path);
end;
$$;


--
-- Name: can_view_asset(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view_asset(p_space_id uuid, p_item_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case when p_item_id is null then public.can_view_space(p_space_id)
              else public.can_view_item(p_item_id) end;
$$;


--
-- Name: can_view_asset_row(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.can_view_asset(p_space_id, p_item_id)
         and (p_item_id is null or public.quiz_asset_allowed(p_item_id, p_name));
$$;


--
-- Name: can_view_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view_item(p_item_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.items i
    where i.id = p_item_id
      and (
        public.can_edit_space(i.space_id)
        or (i.status = 'published' and i.deleted_at is null and public.can_view_space(i.space_id))
      )
  );
$$;


--
-- Name: can_view_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view_space(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.spaces s
    where s.id = p_space_id
      and (
        public.can_edit_space(s.id)
        or (
          s.status = 'published' and s.deleted_at is null and (
               s.visibility = 'public'
            or (s.visibility = 'members' and public.is_account())
            or (s.visibility = 'password' and (
                  (s.members_skip_password and public.is_account())
                  or exists (select 1 from public.space_grants g
                             where g.space_id = s.id
                               and g.user_id = auth.uid()
                               and g.password_version = s.password_version
                               and g.expires_at > now())))
            or (s.visibility = 'restricted' and public.is_account() and exists (
                  select 1 from public.space_members m
                  where m.space_id = s.id and m.user_id = auth.uid()))
          )
        )
      )
  );
$$;


--
-- Name: can_write_content_object(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_write_content_object(p_path text) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_parts text[];
  v_space uuid;
  v_item uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null or not public.can_write_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  return v_item is not null
         and exists (select 1 from public.items i
                     where i.id = v_item and i.space_id = v_space and i.deleted_at is null);
end;
$$;


--
-- Name: can_write_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_write_item(p_item_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.can_edit_item(p_item_id) and public.item_live(p_item_id);
$$;


--
-- Name: can_write_public_media(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_write_public_media(p_path text) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_parts text[];
  v_space uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if v_parts[1] = 'site' then
    return public.is_admin();
  end if;
  if v_parts[1] = 'covers' and cardinality(v_parts) >= 3 then
    v_space := public.path_uuid(v_parts[2]);
    return public.can_edit_space(v_space)
           and not exists (select 1 from public.spaces s
                           where s.id = v_space and s.deleted_at is not null);
  end if;
  return false;
end;
$$;


--
-- Name: can_write_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_write_space(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.can_edit_space(p_space_id) and public.space_live(p_space_id);
$$;


--
-- Name: check_annotation_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_annotation_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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

  if tg_op = 'INSERT' or (new.ink is not null and new.ink is distinct from old.ink) then
    -- Khoá theo người để hai lệnh ghi đồng thời không cùng lọt qua giới hạn.
    perform pg_advisory_xact_lock(hashtextextended('annotations:user:' || new.user_id::text, 0));
  end if;
  if tg_op = 'INSERT' then
    new.created_at := now();
    new.updated_at := now();
    if (select count(*) from public.annotations a
        where a.user_id = new.user_id and a.item_id = new.item_id) >= 2000 then
      raise exception 'annotation_limit' using errcode = 'P0001';
    end if;
    if (select count(*) from public.annotations a where a.user_id = new.user_id)
       >= public.annotation_user_row_cap() then
      raise exception 'annotation_limit' using errcode = 'P0001', detail = 'user';
    end if;
  end if;
  if new.ink is not null and (tg_op = 'INSERT' or new.ink is distinct from old.ink)
     and (select coalesce(sum(pg_column_size(a.ink)), 0) from public.annotations a
          where a.user_id = new.user_id and a.ink is not null
            and (tg_op = 'INSERT' or a.id <> new.id))
         + pg_column_size(new.ink) > public.annotation_user_ink_cap() then
    raise exception 'annotation_limit' using errcode = 'P0001', detail = 'ink_bytes';
  end if;
  return new;
end;
$$;


--
-- Name: check_asset_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_asset_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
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
$_$;


--
-- Name: check_embedded_answers(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_space uuid;
  v_results jsonb;
  v_assets jsonb;
begin
  if p_lesson_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_lesson_item_id)
     or not public.can_view_item(p_lesson_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  if jsonb_array_length(p_answers) > (public.exam_limits() ->> 'embed_answers')::int then
    raise exception 'invalid_input' using errcode = '22023', detail = 'too_many_answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_answers) as a(e)
    where jsonb_typeof(a.e) <> 'object'
       or jsonb_typeof(a.e -> 'q') is distinct from 'string'
       or (a.e ->> 'q') !~ c_uuid
       or not public.exam_valid_choice(a.e -> 'c')
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;

  select i.space_id into v_space from public.items i where i.id = p_lesson_item_id;

  with p as (
    select a.o, (a.e ->> 'q')::uuid as q, coalesce(a.e -> 'c', 'null'::jsonb) as c
    from jsonb_array_elements(p_answers) with ordinality as a(e, o)
  ),
  -- Quiz chấm được: kiểm một lần mỗi quiz (≤ 50).
  quiz as materialized (
    select i.id
    from public.items i
    where i.id in (select x.quiz_id from public.questions x where x.id in (select p.q from p))
      and i.space_id = v_space
      and i.type = 'quiz'
      and public.item_live(i.id)
      and public.can_view_item(i.id)
      and (public.quiz_allows(i.id, 'practice') or public.can_edit_item(i.id))
  ),
  g as (
    select p.o, p.q, p.c, x.id as xid, x.quiz_id, x.type, x.answer, x.explanation_md
    from p
    left join public.questions x on x.id = p.q and x.quiz_id in (select quiz.id from quiz)
  )
  select coalesce(jsonb_agg(
           case when g.xid is null then jsonb_build_object('q', g.q, 'checkable', false)
                else jsonb_build_object('q', g.q, 'checkable', true,
                                        'ok', public.progress_grade(g.type, g.answer, g.c),
                                        'answer', g.answer, 'explanation_md', g.explanation_md)
           end
           order by g.o), '[]'::jsonb),
         coalesce((
           select jsonb_agg(e order by e ->> 'name')
           from (
             select distinct on (e ->> 'name') e
             from (
               select distinct g2.quiz_id from g as g2 where g2.xid is not null
             ) as qz
             cross join lateral jsonb_array_elements(public.quiz_assets_json(qz.quiz_id,
               public.quiz_asset_names(qz.quiz_id, array['stem', 'option', 'explanation'],
                 array(select g3.xid from g as g3 where g3.quiz_id = qz.quiz_id and g3.xid is not null))))
               as t(e)
           ) as d), '[]'::jsonb)
  into v_results, v_assets
  from g;

  return jsonb_build_object('results', v_results, 'assets', v_assets);
end;
$_$;


--
-- Name: check_invite(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_invite(p_code text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_code text := regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g');
  v_invite public.invite_codes%rowtype;
begin
  if not coalesce((select s.signup_enabled from public.site_settings s where s.id), true) then
    return jsonb_build_object('valid', false, 'reason', 'signup_disabled');
  end if;
  select * into v_invite from public.invite_codes c where c.code = v_code;
  if not found then
    return jsonb_build_object('valid', false, 'reason', 'not_found');
  elsif v_invite.revoked_at is not null then
    return jsonb_build_object('valid', false, 'reason', 'revoked');
  elsif v_invite.expires_at is not null and v_invite.expires_at <= now() then
    return jsonb_build_object('valid', false, 'reason', 'expired');
  elsif v_invite.used_count >= v_invite.max_uses then
    return jsonb_build_object('valid', false, 'reason', 'used_up');
  end if;
  return jsonb_build_object('valid', true, 'reason', 'ok');
end;
$$;


--
-- Name: check_item_child_type(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_item_child_type() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_type text;
begin
  select i.type into v_type from public.items i where i.id = new.item_id;
  if v_type is distinct from tg_argv[0] then
    raise exception 'item_type_mismatch' using errcode = 'P0001',
      detail = format('Cần mục loại %s, mục này loại %s.', tg_argv[0], coalesce(v_type, '?'));
  end if;
  return new;
end;
$$;


--
-- Name: check_item_file_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_item_file_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_type text;
  v_kind text;
  v_space uuid;
  v_reason text;
begin
  if tg_op = 'UPDATE' and new.item_id is distinct from old.item_id then
    raise exception 'item_type_mismatch' using errcode = 'P0001', detail = 'item_id_immutable';
  end if;
  select i.type, i.space_id into v_type, v_space from public.items i where i.id = new.item_id;
  if v_type is null or v_type not in ('pdf', 'html', 'quiz') then
    raise exception 'item_type_mismatch' using errcode = 'P0001',
      detail = format('Cần mục loại pdf, html hoặc quiz, mục này loại %s.', coalesce(v_type, '?'));
  end if;
  -- Đề của quiz là PDF.
  v_kind := case when v_type = 'quiz' then 'pdf' else v_type end;

  new.original_name := nullif(btrim(new.original_name), '');
  new.allow_download := coalesce(new.allow_download, true);

  -- Một đường dẫn R2 chỉ thuộc một dòng của item_files hoặc assets (xem 009).
  perform pg_advisory_xact_lock(hashtext('studyvault.content_path'), hashtext(new.storage_path));

  if not public.content_path_matches(new.storage_path, v_space, new.item_id) then
    v_reason := 'storage_path';
  elsif exists (select 1 from public.assets a where a.storage_path = new.storage_path) then
    v_reason := 'storage_path';
  elsif new.mime is distinct from (case v_kind when 'pdf' then 'application/pdf' else 'text/html' end) then
    v_reason := 'mime';
  elsif new.size_bytes is null or new.size_bytes < 1
        or new.size_bytes > (case v_kind when 'pdf' then 52428800 else 10485760 end) then
    v_reason := 'size_bytes';
  elsif new.page_count is not null and (v_kind <> 'pdf' or new.page_count not between 1 and 100000) then
    v_reason := 'page_count';
  elsif new.sha256 is not null and new.sha256 !~ '^[0-9a-f]{64}$' then
    v_reason := 'sha256';
  elsif char_length(new.original_name) > 255 then
    v_reason := 'original_name';
  end if;

  if v_reason is not null then
    raise exception 'invalid_file' using errcode = 'P0001', detail = v_reason;
  end if;
  return new;
end;
$_$;


--
-- Name: check_item_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_item_row() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_api boolean := public.is_api_caller();
  v_restricted boolean := v_api and not public.is_admin();
  v_flag boolean := coalesce(current_setting('studyvault.trash_rpc', true), '') = 'on';
begin
  if tg_op = 'UPDATE' then
    if new.type is distinct from old.type then
      raise exception 'item_type_immutable' using errcode = 'P0001';
    end if;
    -- Đường dẫn file trong Storage chứa space_id, nên không cho chuyển mục sang không gian khác.
    if new.space_id is distinct from old.space_id then
      raise exception 'item_space_immutable' using errcode = 'P0001';
    end if;
    if v_api and new.id is distinct from old.id then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'id';
    end if;
    if v_restricted and new.created_by is distinct from old.created_by
       and new.created_by is not null then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'created_by';
    end if;
    if v_api and not v_flag then
      if v_restricted and (new.deleted_at is distinct from old.deleted_at
                           or new.deleted_by is distinct from old.deleted_by) then
        raise exception 'forbidden_field' using errcode = '42501';
      end if;
      if ((old.deleted_at is not null and new.deleted_at is not null)
          or not public.space_live(old.space_id))
         and (to_jsonb(new) - array['sort_order', 'updated_at'])
             is distinct from (to_jsonb(old) - array['sort_order', 'updated_at']) then
        raise exception 'in_trash' using errcode = 'P0001';
      end if;
    end if;
  else
    if v_restricted then
      new.created_by := auth.uid();
    elsif new.created_by is null then
      new.created_by := auth.uid();
    end if;
    if v_restricted then
      -- id do server sinh (như spaces ở 011): không cho tạo mục trùng id một mục đã xoá hẳn ở
      -- không gian khác. Nếu không, đường dẫn R2 <không gian cũ>/<id>/… còn trong storage_gc_queue
      -- thành can_delete_content_object = false với cả admin, kẹt hàng đợi dọn R2.
      new.id := gen_random_uuid();
      new.deleted_at := null;
      new.deleted_by := null;
    end if;
    if v_api and not public.space_live(new.space_id) and public.can_edit_space(new.space_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.slug is distinct from old.slug)
     and exists (select 1 from public.items x
                 where x.space_id = new.space_id and x.slug = new.slug and x.id <> new.id
                   and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  return new;
end;
$$;


--
-- Name: check_lesson_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_lesson_row() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $_$
declare
  v_reason text;
begin
  new.body_md := coalesce(new.body_md, '');
  new.layout := coalesce(new.layout, 'flow');
  new.reading_minutes := coalesce(new.reading_minutes, 0);
  new.toc := coalesce(new.toc, '[]'::jsonb);
  -- Thẻ: cắt khoảng trắng, bỏ trùng (giữ thứ tự).
  new.tags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(coalesce(new.tags, '{}')) with ordinality as u(t, o)
                     group by btrim(u.t)) as d
    order by d.o);

  if char_length(new.body_md) > 500000 then
    v_reason := 'body';
  elsif new.layout not in ('flow', 'paged') then
    v_reason := 'layout';
  elsif cardinality(new.tags) > 20
        or exists (select 1 from unnest(new.tags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'tags';
  elsif new.reading_minutes not between 0 and 10000 then
    v_reason := 'reading_minutes';
  elsif new.source is not null and jsonb_typeof(new.source) <> 'object' then
    v_reason := 'source';
  elsif jsonb_typeof(new.toc) <> 'array' or jsonb_array_length(new.toc) > 1000 then
    v_reason := 'toc';
  elsif exists (select 1 from jsonb_array_elements(new.toc) as a(e)
                where jsonb_typeof(a.e) <> 'object'
                   or jsonb_typeof(a.e -> 'depth') is distinct from 'number'
                   or (a.e ->> 'depth') !~ '^[1-6]$'
                   or jsonb_typeof(a.e -> 'text') is distinct from 'string'
                   or (a.e ->> 'text') !~ '\S'
                   or char_length(a.e ->> 'text') > 300
                   or jsonb_typeof(a.e -> 'slug') is distinct from 'string'
                   or (a.e ->> 'slug') !~ '^[a-z0-9]+(-[a-z0-9]+)*$'
                   or char_length(a.e ->> 'slug') > 100)
        or jsonb_array_length(new.toc)
             <> (select count(distinct a.e ->> 'slug') from jsonb_array_elements(new.toc) as a(e)) then
    v_reason := 'toc';
  end if;

  if v_reason is not null then
    raise exception 'invalid_lesson' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Chỉ giữ { depth, text, slug } của mỗi mục.
  new.toc := coalesce(
    (select jsonb_agg(jsonb_build_object('depth', (a.e ->> 'depth')::int, 'text', a.e ->> 'text',
                                         'slug', a.e ->> 'slug') order by a.o)
     from jsonb_array_elements(new.toc) with ordinality as a(e, o)),
    '[]'::jsonb);
  return new;
end;
$_$;


--
-- Name: check_question_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_question_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_quiz uuid;
  v_key text;
  v_reason text;
  v_ids text[];
  v_n int;
  v_atype text;
begin
  select s.quiz_id, s.key into v_quiz, v_key from public.quiz_sections s where s.id = new.section_id;
  if v_quiz is null then
    v_reason := 'section';
  elsif new.quiz_id is null then
    new.quiz_id := v_quiz;
  elsif new.quiz_id <> v_quiz then
    v_reason := 'section';
  end if;

  -- Chuẩn hoá: thẻ / cờ cắt khoảng trắng, bỏ trùng (giữ thứ tự); chuỗi rỗng thành null.
  new.tags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(new.tags) with ordinality as u(t, o) group by btrim(u.t)) as d
    order by d.o);
  new.flags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(new.flags) with ordinality as u(t, o) group by btrim(u.t)) as d
    order by d.o);
  if new.explanation_md is not null and new.explanation_md !~ '\S' then
    new.explanation_md := null;
  end if;
  new.source_ref := nullif(btrim(new.source_ref), '');
  new.lock_options := coalesce(new.lock_options, false);
  new.options := coalesce(new.options, '[]'::jsonb);

  if v_reason is not null then
    null;
  elsif new.type is null or new.type not in ('single', 'multiple', 'true_false', 'short_text') then
    v_reason := 'type';
  elsif new.number is null or new.number < 1 then
    v_reason := 'number';
  elsif new.stem_md is null or new.stem_md !~ '\S' or char_length(new.stem_md) > 5000 then
    v_reason := 'stem';
  elsif char_length(new.explanation_md) > 10000 then
    v_reason := 'explanation';
  elsif char_length(new.source_ref) > 200 then
    v_reason := 'source_ref';
  elsif new.difficulty is not null and new.difficulty not between 1 and 3 then
    v_reason := 'difficulty';
  elsif cardinality(new.tags) > 20
        or exists (select 1 from unnest(new.tags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'tags';
  elsif cardinality(new.flags) > 20
        or exists (select 1 from unnest(new.flags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'flags';
  elsif jsonb_typeof(new.options) <> 'array' then
    v_reason := 'options';
  elsif exists (select 1 from jsonb_array_elements(new.options) as a(e)
                where jsonb_typeof(a.e) <> 'object'
                   or jsonb_typeof(a.e -> 'id') is distinct from 'string'
                   or jsonb_typeof(a.e -> 'md') is distinct from 'string'
                   or (a.e ->> 'id') !~ '^[a-j]$'
                   or (a.e ->> 'md') !~ '\S'
                   or char_length(a.e ->> 'md') > 2000) then
    v_reason := 'options';
  else
    v_ids := array(select a.e ->> 'id'
                   from jsonb_array_elements(new.options) with ordinality as a(e, o) order by a.o);
    v_n := cardinality(v_ids);
    v_atype := coalesce(jsonb_typeof(new.answer), 'null');
    if v_n <> (select count(distinct u.id) from unnest(v_ids) as u(id)) then
      v_reason := 'option_ids';
    elsif new.type in ('single', 'multiple') and v_n not between 2 and 10 then
      v_reason := 'options_count';
    elsif new.type = 'true_false' and not (v_n = 2 and v_ids @> array['a', 'b']) then
      v_reason := 'options_count';
    elsif new.type = 'short_text' and v_n <> 0 then
      v_reason := 'options_count';
    elsif new.type in ('single', 'true_false') then
      if v_atype <> 'string' then
        v_reason := 'answer';
      elsif not ((new.answer #>> '{}') = any (v_ids)) then
        v_reason := 'answer';
      end if;
    elsif new.type = 'multiple' then
      if v_atype <> 'array' then
        v_reason := 'answer';
      elsif jsonb_array_length(new.answer) < 1
            or exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                       where jsonb_typeof(a.e) <> 'string' or not ((a.e #>> '{}') = any (v_ids)))
            or jsonb_array_length(new.answer)
                 <> (select count(distinct a.e) from jsonb_array_elements(new.answer) as a(e)) then
        v_reason := 'answer';
      end if;
    else
      -- short_text
      if v_atype <> 'array' then
        v_reason := 'answer';
      elsif jsonb_array_length(new.answer) not between 1 and 20
            or exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                       where jsonb_typeof(a.e) <> 'string'
                          or (a.e #>> '{}') !~ '\S'
                          or char_length(a.e #>> '{}') > 200) then
        v_reason := 'answer';
      end if;
    end if;
  end if;

  if v_reason is not null then
    -- Trigger chạy trước RLS WITH CHECK: người không sửa được quiz chỉ nhận forbidden, không
    -- được thấy khoá phần / lý do (không lộ dữ liệu quiz không xem được).
    if public.is_api_caller() and not public.can_edit_item(coalesce(v_quiz, new.quiz_id)) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'invalid_question' using errcode = 'P0001',
      detail = format('%s @ %s#%s', v_reason, coalesce(v_key, '?'), coalesce(new.number::text, '?'));
  end if;

  -- Chỉ giữ { id, md } của mỗi phương án.
  new.options := coalesce(
    (select jsonb_agg(jsonb_build_object('id', a.e ->> 'id', 'md', a.e ->> 'md') order by a.o)
     from jsonb_array_elements(new.options) with ordinality as a(e, o)),
    '[]'::jsonb);
  return new;
end;
$_$;


--
-- Name: check_quiz_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_quiz_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  new.settings := public.quiz_settings_clean(new.settings);
  return new;
end;
$$;


--
-- Name: check_quiz_section_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_quiz_section_row() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  -- Chuyển phần sang quiz khác sẽ làm lệch questions.quiz_id.
  if tg_op = 'UPDATE' and new.quiz_id is distinct from old.quiz_id then
    raise exception 'section_quiz_immutable' using errcode = 'P0001';
  end if;
  if new.description is not null and new.description !~ '\S' then
    new.description := null;
  end if;
  return new;
end;
$$;


--
-- Name: check_short_text_answer(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_short_text_answer() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_key text;
begin
  if new.type = 'short_text' and jsonb_typeof(new.answer) = 'array'
     and exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                 where jsonb_typeof(a.e) = 'string'
                   and public.progress_normalize_text(a.e #>> '{}') = '') then
    -- Như 007: người không sửa được quiz chỉ nhận forbidden, không thấy khoá phần / lý do.
    if public.is_api_caller() and not public.can_edit_item(new.quiz_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    select s.key into v_key from public.quiz_sections s where s.id = new.section_id;
    raise exception 'invalid_question' using errcode = 'P0001',
      detail = format('answer @ %s#%s', coalesce(v_key, '?'), coalesce(new.number::text, '?'));
  end if;
  return new;
end;
$$;


--
-- Name: check_space_row(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_space_row() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_restricted boolean := public.is_api_caller() and not public.is_admin();
begin
  if tg_op = 'INSERT' then
    if new.grant_ttl is null then
      select s.default_grant_ttl into new.grant_ttl from public.site_settings s where s.id;
      new.grant_ttl := coalesce(new.grant_ttl, interval '30 days');
    end if;
    if v_restricted then
      -- id do server sinh: không cho tạo lại không gian trùng id một không gian đã xoá hẳn (file
      -- R2 dưới tiền tố <space_id>/ của nó còn lại, can_edit_space sẽ mở chúng ra).
      new.id := gen_random_uuid();
      new.owner_id := auth.uid();
      new.sort_order := 0;
      new.deleted_at := null;
      new.published_at := null;
      new.password_version := 0;
    elsif new.owner_id is null then
      new.owner_id := auth.uid();
    end if;
  elsif v_restricted then
    if new.id is distinct from old.id
       or new.owner_id is distinct from old.owner_id
       or new.sort_order is distinct from old.sort_order then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    if new.deleted_at is distinct from old.deleted_at
       and coalesce(current_setting('studyvault.trash_rpc', true), '') <> 'on' then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    new.published_at := old.published_at;
    if (new.visibility is distinct from old.visibility
        or new.listed is distinct from old.listed
        or new.status is distinct from old.status
        or new.members_skip_password is distinct from old.members_skip_password
        or new.grant_ttl is distinct from old.grant_ttl)
       and not public.can_manage_space(old.id) then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    -- 025: công tắc cho phép nhân bản chỉ người quản lý đổi.
    if new.allow_duplicate is distinct from old.allow_duplicate
       and not public.can_manage_space(old.id) then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'allow_duplicate';
    end if;
  end if;
  if new.status = 'published' and new.visibility = 'password'
     and not exists (select 1 from public.space_secrets x where x.space_id = new.id) then
    raise exception 'password_required' using errcode = 'P0001',
      hint = 'Đặt mật khẩu trước khi xuất bản không gian có mật khẩu.';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now();
  end if;
  -- password_version chỉ set_space_password đổi (nó bật cờ studyvault.password_rpc trong
  -- transaction; client qua PostgREST không gọi được set_config).
  if tg_op = 'UPDATE' and new.password_version is distinct from old.password_version
     and public.is_api_caller()
     and coalesce(current_setting('studyvault.password_rpc', true), '') <> 'on' then
    raise exception 'forbidden_field' using errcode = '42501';
  end if;
  return new;
end;
$$;


--
-- Name: check_space_trash(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_space_trash() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_api boolean := public.is_api_caller();
  v_restricted boolean := v_api and not public.is_admin();
  v_flag boolean := coalesce(current_setting('studyvault.trash_rpc', true), '') = 'on';
begin
  if tg_op = 'INSERT' then
    if v_restricted then
      new.deleted_by := null;
    end if;
  elsif v_api and not v_flag then
    if v_restricted and new.deleted_by is distinct from old.deleted_by then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    if old.deleted_at is not null and new.deleted_at is not null
       and (to_jsonb(new) - array['sort_order', 'updated_at'])
           is distinct from (to_jsonb(old) - array['sort_order', 'updated_at']) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.slug is distinct from old.slug)
     and exists (select 1 from public.spaces x
                 where x.slug = new.slug and x.id <> new.id and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  return new;
end;
$$;


--
-- Name: claim_storage_gc(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_storage_gc(p_limit integer DEFAULT 100) RETURNS TABLE(id bigint, area text, path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return query
  with c as (
    select g.id from public.storage_gc_queue g
    where (g.claimed_at is null or g.claimed_at < now() - interval '15 minutes')
      and g.attempts < public.storage_gc_max_attempts()
    order by g.id
    limit least(greatest(coalesce(p_limit, 100), 1), 500)
    for update skip locked
  )
  update public.storage_gc_queue g
  set claimed_at = now(), attempts = g.attempts + 1
  from c
  where g.id = c.id
  returning g.id, g.area, g.path;
end;
$$;


--
-- Name: cleanup_access_data(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cleanup_access_data() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  delete from public.unlock_attempts where created_at < now() - interval '30 days';
  delete from public.space_grants where expires_at < now() - interval '30 days';
  delete from auth.users u
  where u.is_anonymous
    and u.created_at < now() - interval '60 days'
    and not exists (select 1 from public.space_grants g
                    where g.user_id = u.id and g.expires_at > now());
$$;


--
-- Name: cleanup_progress_data(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cleanup_progress_data() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  delete from public.attempts
  where finished_at is null and updated_at < now() - interval '30 days';
$$;


--
-- Name: clear_question_flags(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.clear_question_flags(p_ids uuid[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, true);
  if v_quiz is null then
    return 0;
  end if;
  update public.questions x set flags = '{}' where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: content_path_matches(text, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.content_path_matches(p_path text, p_space_id uuid, p_item_id uuid) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select public.valid_file_path(p_path)
     and cardinality(string_to_array(p_path, '/')) = 3
     and split_part(p_path, '/', 1) = p_space_id::text
     and split_part(p_path, '/', 2) = coalesce(p_item_id::text, '_shared');
$$;


--
-- Name: create_invite(text, integer, timestamp with time zone, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_invite(p_note text DEFAULT NULL::text, p_max_uses integer DEFAULT 1, p_expires_at timestamp with time zone DEFAULT (now() + '14 days'::interval), p_role text DEFAULT 'member'::text) RETURNS text
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.create_invite(p_note, p_max_uses, p_expires_at, p_role, null::uuid);
$$;


--
-- Name: create_invite(text, integer, timestamp with time zone, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text, p_space_id uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  c_alphabet constant text := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  v_bytes bytea;
  v_code text;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_role not in ('member', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if p_expires_at is not null and p_expires_at <= now() then
    raise exception 'invalid_expiry' using errcode = '22023';
  end if;
  if p_space_id is not null then
    if not exists (select 1 from public.spaces s where s.id = p_space_id) then
      raise exception 'not_found' using errcode = 'P0002';
    end if;
    if not public.can_manage_space(p_space_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
  end if;

  loop
    -- 256 chia hết cho 32 nên lấy byte % 32 không lệch phân bố.
    v_bytes := extensions.gen_random_bytes(12);
    v_code := '';
    for i in 0..11 loop
      v_code := v_code || substr(c_alphabet, (get_byte(v_bytes, i) % 32) + 1, 1);
    end loop;
    exit when not exists (select 1 from public.invite_codes c where c.code = v_code);
  end loop;

  insert into public.invite_codes (code, note, role, max_uses, expires_at, created_by, space_id)
  values (v_code, nullif(btrim(p_note), ''), p_role, coalesce(p_max_uses, 1), p_expires_at,
          auth.uid(), p_space_id);
  return v_code;
end;
$$;


--
-- Name: create_lesson_for_item(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_lesson_for_item() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.lessons (item_id) values (new.id) on conflict (item_id) do nothing;
  return null;
end;
$$;


--
-- Name: create_quiz_for_item(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_quiz_for_item() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.quizzes (item_id) values (new.id) on conflict (item_id) do nothing;
  return null;
end;
$$;


--
-- Name: current_role_name(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_role_name() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case
    when auth.uid() is null then 'visitor'
    when public.jwt_is_anonymous() then 'anonymous'
    else coalesce(
      (select p.role from public.profiles p where p.id = auth.uid() and not p.disabled),
      -- Có phiên nhưng không có profile đang hoạt động (bị khoá, hoặc ẩn danh đã gắn email
      -- mà không qua mã mời): không có quyền gì hơn phiên ẩn danh.
      'anonymous'
    )
  end;
$$;


--
-- Name: FUNCTION current_role_name(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.current_role_name() IS '''visitor'' | ''anonymous'' | ''member'' | ''editor'' | ''admin''. Tài khoản bị khoá = anonymous.';


--
-- Name: delete_assets(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_assets(p_ids uuid[]) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_space uuid;
  v_item uuid;
  v_paths text[];
begin
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 200
     or array_position(p_ids, null) is not null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ids';
  end if;
  foreach v_id in array p_ids loop
    select a.space_id, a.item_id into v_space, v_item from public.assets a where a.id = v_id;
    if not found or not public.can_view_asset(v_space, v_item) then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    if not public.can_edit_space(v_space) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.space_live(v_space) or (v_item is not null and not public.item_live(v_item)) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end loop;
  with d as (
    delete from public.assets a where a.id = any (p_ids) returning a.storage_path
  )
  select coalesce(array_agg(d.storage_path order by d.storage_path), '{}') into v_paths from d;
  return v_paths;
end;
$$;


--
-- Name: delete_my_annotations(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_my_annotations(p_item_id uuid DEFAULT NULL::uuid, p_kinds text[] DEFAULT NULL::text[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: delete_my_progress(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_my_progress(p_item_id uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_attempts int;
  v_stats int;
  v_lessons int;
begin
  v_uid := public.progress_require_account();
  delete from public.exam_sessions e
  where e.user_id = v_uid and (p_item_id is null or e.quiz_id = p_item_id);
  delete from public.attempts a
  where a.user_id = v_uid and (p_item_id is null or a.quiz_id = p_item_id);
  get diagnostics v_attempts = row_count;
  delete from public.question_stats s
  where s.user_id = v_uid and (p_item_id is null or s.quiz_id = p_item_id);
  get diagnostics v_stats = row_count;
  delete from public.lesson_progress lp
  where lp.user_id = v_uid and (p_item_id is null or lp.item_id = p_item_id);
  get diagnostics v_lessons = row_count;
  -- Hình dạng giữ nguyên 010 (frontend cũ so khớp); số phiên thi đã xoá không trả về.
  return jsonb_build_object('attempts', v_attempts, 'question_stats', v_stats,
                            'lesson_progress', v_lessons);
end;
$$;


--
-- Name: delete_questions(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_questions(p_ids uuid[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, false);
  if v_quiz is null then
    return 0;
  end if;
  delete from public.questions x where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: delete_section(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_section(p_section_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  delete from public.quiz_sections s where s.id = p_section_id;
end;
$$;


--
-- Name: duplicate_asset_name(uuid, text, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_asset_name(p_space_id uuid, p_name text, p_avoid text[]) RETURNS text
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $_$
declare
  v_stem text := p_name;
  v_ext text := '';
  v_try text;
  v_k int := 2;
begin
  if p_name ~ '\.[a-z0-9]{1,10}$' then
    v_ext := substring(p_name from '(\.[a-z0-9]{1,10})$');
    v_stem := left(p_name, char_length(p_name) - char_length(v_ext));
  end if;
  loop
    v_try := rtrim(left(v_stem, 120 - char_length(v_ext) - char_length(v_k::text) - 1), '.')
             || '-' || v_k || v_ext;
    exit when not exists (select 1 from public.assets a
                          where a.space_id = p_space_id and a.name = v_try)
              and not (v_try = any (coalesce(p_avoid, '{}')));
    v_k := v_k + 1;
  end loop;
  return v_try;
end;
$_$;


--
-- Name: duplicate_file_segment(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_file_segment(p_path text) RETURNS text
    LANGUAGE sql
    SET search_path TO ''
    AS $$
  select gen_random_uuid()::text || left(
    case
      when x.seg ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
        then substr(x.seg, 37)
      else '-' || x.seg
    end, 400)
  from (select (string_to_array(p_path, '/'))[cardinality(string_to_array(p_path, '/'))] as seg) x;
$$;


--
-- Name: duplicate_item(uuid, uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_item(p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_src public.items;
  v_target uuid;
  v_slug text;
  v_title text;
  v_res jsonb;
begin
  select * into v_src from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- 025 (thay luật 022 "sang không gian khác cần can_manage_space"): cả trong cùng không gian lẫn
  -- sang không gian khác đều cần can_duplicate_from(nguồn) = người quản lý, hoặc người sửa được
  -- khi công tắc allow_duplicate bật.
  if not public.can_duplicate_from(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'duplicate_disabled';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_target := coalesce(p_target_space_id, v_src.space_id);
  -- Không gian không tồn tại: not_found trước (admin qua được can_edit_space với mọi uuid, rồi
  -- can_write_space sai sẽ thành in_trash nhầm).
  if not exists (select 1 from public.spaces s where s.id = v_target) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_target) then
    if public.can_view_space(v_target) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_write_space(v_target) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 72), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 189) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 1 and 80 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 200 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.items x
             where x.space_id = v_target and x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.items x where x.space_id = v_target and x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  begin
    v_res := public.duplicate_item_core(
      p_item_id, v_target, v_slug, v_title, 'draft',
      coalesce((select max(i.sort_order) + 10 from public.items i where i.space_id = v_target), 10),
      v_target <> v_src.space_id);
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  return v_res || jsonb_build_object('space_id', v_target, 'slug', v_slug);
end;
$_$;


--
-- Name: duplicate_item_core(uuid, uuid, text, text, text, integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_item_core(p_src_id uuid, p_target_space_id uuid, p_slug text, p_title text, p_status text, p_sort_order integer, p_copy_shared boolean) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_src public.items;
  v_new uuid;
  v_copies jsonb := '[]'::jsonb;
  v_body text;
  v_refs text[];
  v_conflicts text[] := '{}';
  v_rename jsonb := '{}'::jsonb;
  v_own_names text[];
  v_a record;
  v_t public.assets;
  v_name text;
  v_path text;
begin
  select * into v_src from public.items i where i.id = p_src_id;

  insert into public.items (space_id, type, slug, title, summary, group_label, sort_order, status,
                            created_by)
  values (p_target_space_id, v_src.type, p_slug, p_title, v_src.summary, v_src.group_label,
          p_sort_order, p_status, auth.uid())
  returning id into v_new;

  if v_src.type = 'link' then
    insert into public.links (item_id, url, note_md)
    select v_new, l.url, l.note_md from public.links l where l.item_id = p_src_id;

  elsif v_src.type = 'quiz' then
    -- Trigger items_create_quiz đã tạo dòng quizzes trống.
    update public.quizzes q
    set settings = s.settings,
        language = s.language,
        source = coalesce(s.source, '{}'::jsonb) || jsonb_build_object('duplicatedFrom', p_src_id)
    from public.quizzes s
    where q.item_id = v_new and s.item_id = p_src_id;

    insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
    select v_new, s.key, s.title, s.description, s.sort_order
    from public.quiz_sections s where s.quiz_id = p_src_id;

    -- Phần mới khớp phần cũ theo key (unique trong quiz). Câu: id mới, cùng số, bỏ cờ cảnh báo.
    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    select v_new, ns.id, q.number, q.type, q.stem_md, q.options, q.answer, q.explanation_md,
           q.lock_options, q.tags, q.difficulty, q.source_ref, q.sort_order, '{}'
    from public.questions q
    join public.quiz_sections os on os.id = q.section_id
    join public.quiz_sections ns on ns.quiz_id = v_new and ns.key = os.key
    where q.quiz_id = p_src_id
    order by os.sort_order, q.sort_order, q.number;

  elsif v_src.type = 'lesson' then
    select l.body_md into v_body from public.lessons l where l.item_id = p_src_id;
    -- Trigger items_create_lesson đã tạo dòng lessons trống.
    update public.lessons n
    set body_md = s.body_md,
        layout = s.layout,
        tags = s.tags,
        toc = s.toc,
        reading_minutes = s.reading_minutes,
        source = case when s.source is null then null
                      else s.source || jsonb_build_object('duplicatedFrom', p_src_id) end
    from public.lessons s
    where n.item_id = v_new and s.item_id = p_src_id;

  end if;

  -- File của mục pdf / html, đề PDF của quiz (024).
  if v_src.type in ('pdf', 'html', 'quiz') then
    for v_a in select f.* from public.item_files f where f.item_id = p_src_id loop
      v_path := p_target_space_id::text || '/' || v_new::text || '/'
                || public.duplicate_file_segment(v_a.storage_path);
      insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes,
                                     sha256, page_count, allow_download)
      values (v_new, v_path, v_a.original_name, v_a.mime, v_a.size_bytes, v_a.sha256,
              v_a.page_count, v_a.allow_download);
      v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                                 'area', 'content');
    end loop;
  end if;

  -- Ảnh dùng chung mà thân bài gọi tới (chép mục sang không gian khác). Kiểm trùng tên trước khi
  -- ghi gì: cùng tên + cùng sha256 ở _shared của đích thì dùng lại; khác thì asset_name_conflict
  -- để bài không bao giờ âm thầm hiện ảnh khác.
  -- Quiz (024): tên lấy từ question_asset_refs của quiz nguồn (đề, phương án, lời giải).
  if p_copy_shared and v_src.type in ('lesson', 'quiz') then
    if v_src.type = 'lesson' then
      v_refs := public.markdown_asset_refs(v_body);
    else
      select coalesce(array_agg(distinct r.name), '{}') into v_refs
      from public.question_asset_refs r where r.quiz_id = p_src_id;
    end if;
    for v_a in
      select a.* from public.assets a
      where a.space_id = v_src.space_id and a.item_id is null and a.name = any (v_refs)
      order by a.name
    loop
      select * into v_t from public.assets t
      where t.space_id = p_target_space_id and t.name = v_a.name;
      -- coalesce: sha256 thiếu ở nguồn hoặc đích (cột cho null) → so sánh ra null, phải tính là
      -- xung đột chứ không phải "cùng nội dung".
      if found and not coalesce(v_t.item_id is null and v_t.sha256 = v_a.sha256, false) then
        v_conflicts := v_conflicts || v_a.name;
      end if;
    end loop;
    if cardinality(v_conflicts) > 0 then
      raise exception 'asset_name_conflict' using errcode = 'P0001',
        detail = array_to_string(v_conflicts, ',');
    end if;
    for v_a in
      select a.* from public.assets a
      where a.space_id = v_src.space_id and a.item_id is null and a.name = any (v_refs)
        and not exists (select 1 from public.assets t
                        where t.space_id = p_target_space_id and t.name = a.name)
      order by a.name
    loop
      v_path := p_target_space_id::text || '/_shared/' || public.duplicate_file_segment(v_a.storage_path);
      insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                                 height, sha256)
      values (p_target_space_id, null, v_a.name, v_path, v_a.mime, v_a.size_bytes, v_a.width,
              v_a.height, v_a.sha256);
      v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                                 'area', 'content');
    end loop;
  end if;

  -- Ảnh riêng của mục: tên trùng trong không gian đích (luôn vậy khi chép trong cùng không gian)
  -- thì đặt tên mới và đổi `asset:` trong thân bài theo.
  select coalesce(array_agg(a.name), '{}') into v_own_names
  from public.assets a where a.item_id = p_src_id;
  for v_a in select a.* from public.assets a where a.item_id = p_src_id order by a.name loop
    v_name := v_a.name;
    if exists (select 1 from public.assets t
               where t.space_id = p_target_space_id and t.name = v_name) then
      v_name := public.duplicate_asset_name(p_target_space_id, v_a.name, v_own_names);
      v_rename := v_rename || jsonb_build_object(v_a.name, v_name);
    end if;
    v_path := p_target_space_id::text || '/' || v_new::text || '/'
              || public.duplicate_file_segment(v_a.storage_path);
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (p_target_space_id, v_new, v_name, v_path, v_a.mime, v_a.size_bytes, v_a.width,
            v_a.height, v_a.sha256);
    v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                               'area', 'content');
  end loop;

  if v_rename <> '{}'::jsonb and v_src.type = 'lesson' then
    update public.lessons l
    set body_md = public.duplicate_rename_asset_refs(l.body_md, v_rename)
    where l.item_id = v_new;
  end if;

  -- Quiz (024): đổi `asset:` trong đề, từng phương án và lời giải của các câu gọi tên bị đổi.
  if v_rename <> '{}'::jsonb and v_src.type = 'quiz' then
    update public.questions x
    set stem_md = public.duplicate_rename_asset_refs(x.stem_md, v_rename),
        options = coalesce((
          select jsonb_agg(case when jsonb_typeof(o.e -> 'md') = 'string'
                                then jsonb_set(o.e, '{md}', to_jsonb(
                                       public.duplicate_rename_asset_refs(o.e ->> 'md', v_rename)))
                                else o.e end
                           order by o.n)
          from jsonb_array_elements(x.options) with ordinality as o(e, n)), '[]'::jsonb),
        explanation_md = case when x.explanation_md is null then null
                              else public.duplicate_rename_asset_refs(x.explanation_md, v_rename) end
    where x.quiz_id = v_new
      and exists (select 1 from public.question_asset_refs r
                  where r.question_id = x.id
                    and r.name in (select jsonb_object_keys(v_rename)));
  end if;

  return jsonb_build_object('item_id', v_new, 'file_copies', v_copies);
end;
$$;


--
-- Name: duplicate_rename_asset_refs(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_rename_asset_refs(p_md text, p_map jsonb) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $_$
declare
  v_md text := coalesce(p_md, '');
  v_rec record;
  v_i int := 0;
  v_tags text[] := '{}';
  v_new text[] := '{}';
begin
  if p_map is null or jsonb_typeof(p_map) <> 'object' or p_map = '{}'::jsonb then
    return p_md;
  end if;
  for v_rec in select e.key, e.value from jsonb_each_text(p_map) as e(key, value) order by e.key loop
    v_i := v_i + 1;
    v_tags := v_tags || (chr(1) || 'svdup' || v_i || chr(1));
    v_new := v_new || v_rec.value;
    v_md := regexp_replace(
      v_md,
      '(?<![A-Za-z0-9_-])asset:' || regexp_replace(v_rec.key, '([.\-])', '\\\1', 'g')
        || '(?=[.,;:!?]*([\s()"''<>\[\]]|$))',
      'asset:' || v_tags[v_i],
      'g');
  end loop;
  for v_i in 1 .. cardinality(v_tags) loop
    v_md := replace(v_md, 'asset:' || v_tags[v_i], 'asset:' || v_new[v_i]);
  end loop;
  return v_md;
end;
$_$;


--
-- Name: duplicate_space(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.duplicate_space(p_space_id uuid, p_slug text, p_title text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_src public.spaces;
  v_new uuid;
  v_slug text;
  v_title text;
  v_items int;
  v_files int;
  v_copies jsonb := '[]'::jsonb;
  v_res jsonb;
  v_it record;
  v_a record;
  v_path text;
  v_cover text;
begin
  select * into v_src from public.spaces s where s.id = p_space_id;
  if not found or not (public.can_view_space(p_space_id) or public.can_edit_space(p_space_id)) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- Người không sửa được nguồn (người học, biên tập viên chỉ xem) hoặc không tạo được không gian:
  -- forbidden như trước. Người sửa được nhưng công tắc tắt (người cùng sửa): forbidden kèm detail
  -- duplicate_disabled (bản sao thuộc người gọi, nên chỉ khi người quản lý bật công tắc).
  if not public.can_edit_space(p_space_id) or not public.can_create_space() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.can_duplicate_from(p_space_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'duplicate_disabled';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 52), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 109) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 3 and 60 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 120 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  select count(*) into v_items
  from public.items i where i.space_id = p_space_id and i.deleted_at is null;
  select (select count(*) from public.item_files f join public.items i on i.id = f.item_id
          where i.space_id = p_space_id and i.deleted_at is null)
       + (select count(*) from public.assets a
          left join public.items i on i.id = a.item_id
          where a.space_id = p_space_id and (a.item_id is null or i.deleted_at is null))
       + (case when v_src.cover_path is not null then 1 else 0 end)
  into v_files;
  if v_items > 500 or v_files > 2000 then
    raise exception 'too_large' using errcode = 'P0001',
      detail = format('items=%s files=%s', v_items, v_files);
  end if;

  begin
    -- allow_duplicate không chép: bản sao luôn tắt công tắc.
    insert into public.spaces (slug, title, description_md, accent, icon, visibility,
                               members_skip_password, grant_ttl, listed, status, owner_id,
                               allow_duplicate)
    values (v_slug, v_title, v_src.description_md, v_src.accent, v_src.icon, 'private',
            v_src.members_skip_password, v_src.grant_ttl, v_src.listed, 'draft', auth.uid(),
            false)
    returning id into v_new;
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  -- Ảnh bìa dưới tiền tố của chính không gian nguồn: chép sang covers/<id mới>/. Bìa nằm chỗ khác
  -- (không thuộc riêng không gian nào) thì trỏ chung, không chép.
  if v_src.cover_path is not null then
    if v_src.cover_path like 'covers/' || p_space_id::text || '/%'
       and public.valid_file_path(v_src.cover_path) then
      v_cover := 'covers/' || v_new::text || '/' || public.duplicate_file_segment(v_src.cover_path);
      v_copies := v_copies || jsonb_build_object('from', v_src.cover_path, 'to', v_cover,
                                                 'area', 'public');
    else
      v_cover := v_src.cover_path;
    end if;
    update public.spaces set cover_path = v_cover where id = v_new;
  end if;

  -- Mọi ảnh dùng chung (cùng tên: không gian mới trống nên không trùng).
  for v_a in
    select a.* from public.assets a
    where a.space_id = p_space_id and a.item_id is null order by a.name
  loop
    v_path := v_new::text || '/_shared/' || public.duplicate_file_segment(v_a.storage_path);
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (v_new, null, v_a.name, v_path, v_a.mime, v_a.size_bytes, v_a.width, v_a.height,
            v_a.sha256);
    v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                               'area', 'content');
  end loop;

  for v_it in
    select i.id, i.slug, i.title, i.status, i.sort_order from public.items i
    where i.space_id = p_space_id and i.deleted_at is null
    order by i.sort_order, i.created_at, i.id
  loop
    v_res := public.duplicate_item_core(v_it.id, v_new, v_it.slug, v_it.title, v_it.status,
                                        v_it.sort_order, false);
    v_copies := v_copies || (v_res -> 'file_copies');
  end loop;

  return jsonb_build_object('space_id', v_new, 'slug', v_slug, 'item_count', v_items,
                            'file_copies', v_copies);
end;
$_$;


--
-- Name: exam_client_net(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_client_net(p_headers jsonb) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
declare
  v_cf text := nullif(btrim(coalesce(p_headers ->> 'cf-connecting-ip', '')), '');
  v_hops text[];
  v_hop inet;
  v inet;
begin
  if v_cf is not null then
    v := public.view_parse_ip(v_cf);
  else
    v_hops := string_to_array(coalesce(p_headers ->> 'x-forwarded-for', ''), ',');
    for i in reverse coalesce(array_length(v_hops, 1), 0) .. 1 loop
      v_hop := public.view_parse_ip(btrim(v_hops[i]));
      exit when v_hop is null;
      if not public.view_ip_internal(v_hop) then
        v := v_hop;
        exit;
      end if;
    end loop;
  end if;
  if v is null then
    return null;
  elsif family(v) = 4 then
    return host(v);
  end if;
  return host(network(set_masklen(v, 48))) || '/48';
end;
$$;


--
-- Name: exam_compact_choice(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_compact_choice(p_type text, p_c jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $_$
  select case
    when p_c is null or jsonb_typeof(p_c) = 'null' then 'null'::jsonb
    when jsonb_typeof(p_c) = 'string' and (p_c #>> '{}') ~
         '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$'
      then '""'::jsonb
    when p_type = 'short_text' then
      case when jsonb_typeof(p_c) <> 'array' then p_c
           when jsonb_array_length(p_c) = 0 then '[]'::jsonb
           else '["?"]'::jsonb end
    when jsonb_typeof(p_c) = 'string' then
      case when (p_c #>> '{}') ~ '^[a-j]$' then p_c else '"?"'::jsonb end
    when jsonb_typeof(p_c) = 'array' then
      (select coalesce(jsonb_agg(case when jsonb_typeof(b.v) = 'string' and (b.v #>> '{}') ~ '^[a-j]$'
                                      then b.v else '"?"'::jsonb end order by b.o), '[]'::jsonb)
       from jsonb_array_elements(p_c) with ordinality as b(v, o))
    else '"?"'::jsonb
  end;
$_$;


--
-- Name: exam_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_sessions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    quiz_id uuid NOT NULL,
    user_id uuid,
    secret_hash bytea,
    client_id uuid,
    question_ids uuid[] NOT NULL,
    choices jsonb DEFAULT '{}'::jsonb NOT NULL,
    config jsonb DEFAULT '{}'::jsonb NOT NULL,
    time_limit_s integer,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    deadline_at timestamp with time zone,
    time_unverified boolean DEFAULT false NOT NULL,
    saves integer DEFAULT 0 NOT NULL,
    submitted_at timestamp with time zone,
    late boolean DEFAULT false NOT NULL,
    duration_s integer,
    results jsonb,
    correct integer DEFAULT 0 NOT NULL,
    wrong integer DEFAULT 0 NOT NULL,
    blank integer DEFAULT 0 NOT NULL,
    total integer DEFAULT 0 NOT NULL,
    attempt_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    time_fixed boolean DEFAULT false NOT NULL,
    auto_submitted boolean DEFAULT false NOT NULL,
    CONSTRAINT exam_sessions_blank_check CHECK ((blank >= 0)),
    CONSTRAINT exam_sessions_check CHECK (((user_id IS NULL) <> (secret_hash IS NULL))),
    CONSTRAINT exam_sessions_check1 CHECK (((submitted_at IS NULL) = (results IS NULL))),
    CONSTRAINT exam_sessions_check2 CHECK (((user_id IS NULL) OR (client_id IS NOT NULL))),
    CONSTRAINT exam_sessions_check3 CHECK ((((correct + wrong) + blank) = total)),
    CONSTRAINT exam_sessions_choices_check CHECK ((jsonb_typeof(choices) = 'object'::text)),
    CONSTRAINT exam_sessions_config_check CHECK (((jsonb_typeof(config) = 'object'::text) AND (octet_length((config)::text) <= 4096))),
    CONSTRAINT exam_sessions_correct_check CHECK ((correct >= 0)),
    CONSTRAINT exam_sessions_duration_s_check CHECK (((duration_s >= 0) AND (duration_s <= 604800))),
    CONSTRAINT exam_sessions_question_ids_check CHECK (((cardinality(question_ids) >= 1) AND (cardinality(question_ids) <= 2000))),
    CONSTRAINT exam_sessions_results_check CHECK (((results IS NULL) OR (jsonb_typeof(results) = 'array'::text))),
    CONSTRAINT exam_sessions_saves_check CHECK ((saves >= 0)),
    CONSTRAINT exam_sessions_secret_hash_check CHECK (((secret_hash IS NULL) OR (octet_length(secret_hash) = 32))),
    CONSTRAINT exam_sessions_time_limit_s_check CHECK (((time_limit_s >= 60) AND (time_limit_s <= 36000))),
    CONSTRAINT exam_sessions_total_check CHECK ((total >= 0)),
    CONSTRAINT exam_sessions_wrong_check CHECK ((wrong >= 0))
);


--
-- Name: TABLE exam_sessions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_sessions IS 'Phiên thi chấm ở server (023, D-51). Không client nào đọc thẳng: start_exam / submit_exam / get_exam_review.';


--
-- Name: exam_create(jsonb, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_create(p_payload jsonb, p_lazy boolean) RETURNS public.exam_sessions
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_account boolean := public.is_account();
  v_uid uuid := case when public.is_account() then auth.uid() end;
  v_lim jsonb := public.exam_limits();
  v_quiz uuid;
  v_client uuid;
  v_hash bytea;
  v_ids uuid[];
  v_time_limit int;
  v_fixed int;
  v_config jsonb := '{}'::jsonb;
  v_started timestamptz := now();
  v_editor boolean;
  v_secret boolean;
  v_net text;
  v_row public.exam_sessions;
begin
  -- Dạng.
  if jsonb_typeof(p_payload -> 'quiz_id') is distinct from 'string'
     or (p_payload ->> 'quiz_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quiz_id';
  end if;
  v_quiz := (p_payload ->> 'quiz_id')::uuid;
  if v_account then
    if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
       or (p_payload ->> 'client_id') !~ c_uuid then
      raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
    end if;
    v_client := (p_payload ->> 'client_id')::uuid;
  else
    if jsonb_typeof(p_payload -> 'secret') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
    end if;
    v_hash := public.exam_secret_hash(p_payload ->> 'secret');
    if v_hash is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
    end if;
  end if;
  if jsonb_typeof(p_payload -> 'question_ids') is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  if jsonb_array_length(p_payload -> 'question_ids') > (v_lim ->> 'questions')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'question_ids';
  end if;
  if jsonb_array_length(p_payload -> 'question_ids') = 0
     or exists (select 1 from jsonb_array_elements(p_payload -> 'question_ids') as a(e)
                where jsonb_typeof(a.e) <> 'string' or (a.e #>> '{}') !~ c_uuid) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  v_ids := array(select (a.e #>> '{}')::uuid
                 from jsonb_array_elements(p_payload -> 'question_ids') with ordinality as a(e, o)
                 order by a.o);
  if cardinality(v_ids) <> (select count(distinct u.q) from unnest(v_ids) as u(q)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'time_limit_s'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'time_limit_s') <> 'number'
       or (p_payload ->> 'time_limit_s') !~ '^[0-9]{1,5}$'
       or (p_payload ->> 'time_limit_s')::int not between 60 and 36000 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'time_limit_s';
    end if;
    v_time_limit := (p_payload ->> 'time_limit_s')::int;
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'config'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'config') <> 'object' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'config';
    end if;
    v_config := p_payload -> 'config';
    if octet_length(v_config::text) > 4096 then
      raise exception 'too_large' using errcode = 'P0001', detail = 'config';
    end if;
  end if;
  if p_lazy and coalesce(jsonb_typeof(p_payload -> 'started_at'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'started_at') <> 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    begin
      v_started := (p_payload ->> 'started_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end;
    if v_started is null or not isfinite(v_started) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    v_started := least(greatest(v_started, now() - interval '7 days'), now());
  end if;

  -- Quyền.
  if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
     or not public.can_view_item(v_quiz)
     or not public.item_live(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  v_editor := public.can_edit_item(v_quiz);
  if not v_editor and not public.quiz_allows(v_quiz, 'exam') then
    raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:exam';
  end if;
  if not v_account and not public.quiz_guest_allowed(v_quiz) then
    raise exception 'forbidden' using errcode = '42501', detail = 'accounts_only';
  end if;

  -- Idempotent: gửi lại (mạng chập chờn, tạo muộn lúc nộp) trả phiên cũ.
  if v_account then
    select * into v_row from public.exam_sessions s
    where s.user_id = v_uid and s.client_id = v_client;
  else
    select * into v_row from public.exam_sessions s where s.secret_hash = v_hash;
  end if;
  if v_row.id is not null then
    if v_row.quiz_id <> v_quiz then
      raise exception 'invalid_input' using errcode = '22023',
        detail = case when v_account then 'client_id' else 'secret' end;
    end if;
    return v_row;
  end if;

  -- Quiz cố định thời gian (030): giờ lấy từ cài đặt quiz, bỏ qua số trình duyệt gửi. Không tạo
  -- muộn được: giờ bắt đầu phải do server ghi.
  v_fixed := public.quiz_fixed_time_s(v_quiz);
  if v_fixed is not null then
    if p_lazy then
      raise exception 'forbidden' using errcode = '42501', detail = 'online_start_required';
    end if;
    -- Trang bản cũ (tab / PWA chưa cập nhật) không gửi `strict`: nó không theo giờ server, không tự
    -- lưu, tới hạn sẽ bị chấm trắng. Từ chối bằng detail mà bản cũ đã có câu báo "Tải lại trang".
    if (p_payload -> 'strict') is distinct from 'true'::jsonb then
      raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
    end if;
    v_time_limit := v_fixed;
  end if;

  -- Giới hạn tạo phiên.
  v_secret := public.quiz_is_secret(v_quiz);
  if v_account then
    perform public.exam_rate_hit('user_min', public.exam_rate_key('u:' || v_uid::text, ''));
    if v_secret and not v_editor then
      perform public.exam_rate_hit('quiz_user',
                                   public.exam_rate_key('u:' || v_uid::text, v_quiz::text));
    end if;
  else
    -- Khách: một trần duy nhất, 10 phiên mỗi mạng trong 24 giờ trượt, mọi quiz (start_exam và
    -- phiên tạo muộn lúc nộp đều qua đây). Không có IP → chung thùng 'noip'.
    v_net := public.exam_client_net(public.exam_headers());
    perform public.exam_rate_hit_rolling('guest_net_24h',
                                         case when v_net is null then 'noip' else 'n:' || v_net end);
  end if;

  -- Id câu không thuộc quiz bị bỏ (giữ thứ tự).
  v_ids := array(select u.q from unnest(v_ids) with ordinality as u(q, o)
                 where exists (select 1 from public.questions x
                               where x.id = u.q and x.quiz_id = v_quiz)
                 order by u.o);
  if cardinality(v_ids) = 0 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;

  -- Tài khoản giữ tối đa 19 phiên dở cũ + phiên sắp tạo.
  if v_account then
    delete from public.exam_sessions s
    where s.id in (select o.id from public.exam_sessions o
                   where o.user_id = v_uid and o.submitted_at is null
                   order by o.created_at desc
                   offset (v_lim ->> 'open_account')::int - 1);
  end if;

  insert into public.exam_sessions (quiz_id, user_id, secret_hash, client_id, question_ids,
                                    config, time_limit_s, started_at, deadline_at, time_unverified,
                                    time_fixed)
  values (v_quiz, v_uid, v_hash, v_client, v_ids, v_config, v_time_limit, v_started,
          v_started + make_interval(secs => v_time_limit), p_lazy, v_fixed is not null)
  on conflict do nothing
  returning * into v_row;
  if v_row.id is null then
    -- Lần gửi song song cùng khoá đã tạo trước.
    if v_account then
      select * into v_row from public.exam_sessions s
      where s.user_id = v_uid and s.client_id = v_client;
    else
      select * into v_row from public.exam_sessions s where s.secret_hash = v_hash;
    end if;
    if v_row.id is null or v_row.quiz_id <> v_quiz then
      raise exception 'invalid_input' using errcode = '22023',
        detail = case when v_account then 'client_id' else 'secret' end;
    end if;
  end if;
  return v_row;
end;
$_$;


--
-- Name: exam_finalize(uuid, jsonb, integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_finalize(p_id uuid, p_choices jsonb, p_duration integer, p_auto boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_lim jsonb := public.exam_limits();
  s public.exam_sessions;
  v_at timestamptz := now();
  v_secret boolean;
  v_duration int;
  v_elapsed int;
  v_results jsonb;
  v_correct int;
  v_wrong int;
  v_blank int;
  v_total int;
  v_attempt uuid;
  v_attempt_client uuid;
  v_late boolean;
  v_attempt_config jsonb;
begin
  select * into s from public.exam_sessions x where x.id = p_id;
  if s.id is null or s.submitted_at is not null then
    return;
  end if;
  if p_auto then
    v_at := least(now(), s.deadline_at);
  end if;
  v_secret := public.quiz_is_secret(s.quiz_id);

  -- Chấm: mọi câu của phiên còn tồn tại, theo thứ tự phiên.
  select coalesce(jsonb_agg(jsonb_build_object(
           'q', x.id,
           'c', coalesce(p_choices -> x.id::text, 'null'::jsonb),
           'ok', public.progress_grade(x.type, x.answer, coalesce(p_choices -> x.id::text, 'null'::jsonb)))
         order by u.o), '[]'::jsonb)
  into v_results
  from unnest(s.question_ids) with ordinality as u(q, o)
  join public.questions x on x.id = u.q and x.quiz_id = s.quiz_id;

  select count(*) filter (where r.e -> 'ok' = 'true'::jsonb),
         count(*) filter (where r.e -> 'ok' = 'false'::jsonb),
         count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) = 'null'::jsonb),
         count(*)
  into v_correct, v_wrong, v_blank, v_total
  from jsonb_array_elements(v_results) as r(e);

  v_elapsed := least(greatest(extract(epoch from now() - s.started_at), 0), 604800)::int;
  v_duration := coalesce(p_duration, v_elapsed);
  if not s.time_unverified then
    v_duration := least(v_duration, v_elapsed);
  end if;
  -- Nộp trễ vẫn chấm (không từ chối: mất mạng lúc hết giờ không được mất bài), nhưng đánh dấu
  -- cho người soạn thấy (attempts.config + quiz_stats.exam_flags).
  v_late := not p_auto and s.deadline_at is not null
            and now() > s.deadline_at + make_interval(secs => (v_lim ->> 'late_grace_s')::int);
  if p_auto then
    v_duration := least(v_elapsed, s.time_limit_s);
  end if;
  v_attempt_config := s.config - 'late' - 'time_unverified';
  if v_late or s.time_unverified then
    v_attempt_config := v_attempt_config
      || jsonb_build_object('late', v_late, 'time_unverified', s.time_unverified);
    if octet_length(v_attempt_config::text) > 4096 then
      v_attempt_config := jsonb_build_object('late', v_late, 'time_unverified', s.time_unverified);
    end if;
  end if;

  -- Tài khoản: một lượt thi trong attempts (client_id = id phiên). Quiz kín: không lưu từng câu.
  -- Chỉ nhận lượt đã có với client_id đó khi đúng là lượt thi của quiz này; lượt khác (vd.
  -- submit_attempt của quiz khác gửi id phiên làm client_id) thì ghi lượt thi với client_id mới.
  if s.user_id is not null and v_total > 0 then
    v_attempt_client := s.id;
    if exists (select 1 from public.attempts a
               where a.user_id = s.user_id and a.client_id = s.id
                 and (a.quiz_id <> s.quiz_id or a.mode <> 'exam')) then
      v_attempt_client := pg_catalog.gen_random_uuid();
    end if;
    insert into public.attempts (user_id, quiz_id, client_id, mode, config, answers, correct, wrong,
                                 blank, total, duration_s, started_at, finished_at)
    values (s.user_id, s.quiz_id, v_attempt_client, 'exam', v_attempt_config,
            case when v_secret then '[]'::jsonb else v_results end,
            v_correct, v_wrong, v_blank, v_total, v_duration, s.started_at, v_at)
    on conflict (user_id, client_id) do nothing
    returning id into v_attempt;
    if v_attempt is null then
      select a.id into v_attempt from public.attempts a
      where a.user_id = s.user_id and a.client_id = v_attempt_client
        and a.quiz_id = s.quiz_id and a.mode = 'exam';
    end if;

    -- Thống kê từng câu như submit_attempt (D-32), không bao giờ cho quiz kín.
    if not v_secret then
      insert into public.question_stats as qs
        (user_id, question_id, quiz_id, seen, correct, wrong, last_answered_at, last_wrong_at, last_ok)
      select s.user_id, n.q, s.quiz_id, 1, n.ok::int, (not n.ok)::int, now(),
             case when not n.ok then now() end, n.ok
      from (select (r.e ->> 'q')::uuid as q, (r.e ->> 'ok')::boolean as ok
            from jsonb_array_elements(v_results) as r(e)) as n
      where n.ok is not null
      on conflict (user_id, question_id) do update
      set seen = qs.seen + 1,
          correct = qs.correct + excluded.correct,
          wrong = qs.wrong + excluded.wrong,
          last_answered_at = now(),
          last_wrong_at = coalesce(excluded.last_wrong_at, qs.last_wrong_at),
          last_ok = excluded.last_ok;
    end if;
  end if;

  update public.exam_sessions x
  set choices = '{}'::jsonb,
      submitted_at = v_at,
      auto_submitted = p_auto,
      results = v_results,
      correct = v_correct,
      wrong = v_wrong,
      blank = v_blank,
      total = v_total,
      late = v_late,
      duration_s = v_duration,
      attempt_id = v_attempt
  where x.id = s.id;
end;
$$;


--
-- Name: exam_headers(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_headers() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  v jsonb;
begin
  v := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  if jsonb_typeof(v) <> 'object' then
    return '{}'::jsonb;
  end if;
  return v;
exception when others then
  return '{}'::jsonb;
end;
$$;


--
-- Name: exam_limits(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_limits() RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select '{
    "user_min": {"window_s": 60, "limit": 30},
    "quiz_user": {"window_s": 86400, "limit": 20},
    "quiz_user_sub": {"window_s": 86400, "limit": 20},
    "guest_net_24h": {"window_s": 86400, "bucket_s": 3600, "limit": 10},
    "guest_keep_h": 12,
    "open_account": 20,
    "guest_choices_bytes": 262144,
    "saves": 20,
    "answers_per_call": 500,
    "questions": 2000,
    "max_age_days": 7,
    "late_grace_s": 120,
    "strict_grace_s": 60,
    "strict_saves": 4000,
    "embed_answers": 50
  }'::jsonb;
$$;


--
-- Name: exam_paper_json(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_paper_json(p_session_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', false,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title,
               -- Mô tả phần là chữ của đề: chỉ phần có câu trong phiên.
               'description', case when exists (
                 select 1 from public.questions y
                 where y.section_id = s.id and y.id = any (e.question_ids)) then s.description end,
               'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'answer', null,
               'explanation_md', null,
               'has_explanation', x.explanation_md is not null,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', '[]'::jsonb)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id and x.id = any (e.question_ids)), '[]'::jsonb),
    'assets', public.quiz_assets_json(q.item_id, public.quiz_asset_names(
                q.item_id, array['stem', 'option'], e.question_ids)),
    'paper', public.quiz_paper_json(q.item_id))
  from public.exam_sessions e
  join public.quizzes q on q.item_id = e.quiz_id
  where e.id = p_session_id;
$$;


--
-- Name: exam_rate_hit(text, bytea); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_rate_hit(p_scope text, p_key bytea) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_cfg jsonb := public.exam_limits() -> p_scope;
  v_window int := (v_cfg ->> 'window_s')::int;
  v_limit int := (v_cfg ->> 'limit')::int;
  v_start timestamptz;
  v_n int;
begin
  v_start := date_bin(make_interval(secs => v_window), now(), timestamptz '2000-01-01 00:00:00+00');
  insert into public.exam_rate as r (scope, key, window_start, n)
  values (p_scope, p_key, v_start, 1)
  on conflict (scope, key, window_start) do update set n = r.n + 1
  returning r.n into v_n;
  if v_n > v_limit then
    raise exception 'rate_limited' using errcode = 'P0001',
      detail = greatest(1, ceil(extract(epoch from
                 v_start + make_interval(secs => v_window) - now())))::int::text;
  end if;
end;
$$;


--
-- Name: exam_rate_hit_rolling(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_rate_hit_rolling(p_scope text, p_ident text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_cfg jsonb := public.exam_limits() -> p_scope;
  v_window int := (v_cfg ->> 'window_s')::int;
  v_bucket int := (v_cfg ->> 'bucket_s')::int;
  v_limit int := (v_cfg ->> 'limit')::int;
  v_day date := (now() at time zone 'utc')::date;
  v_key bytea := public.exam_rate_key_day(v_day, p_ident, '');
  v_next bytea := public.exam_rate_key_day(v_day + 1, p_ident, '');
  v_start timestamptz;
  v_n int;
  v_oldest timestamptz;
begin
  v_start := date_bin(make_interval(secs => v_bucket), now(), timestamptz '2000-01-01 00:00:00+00');
  insert into public.exam_rate as r (scope, key, window_start, n)
  values (p_scope, v_key, v_start, 1), (p_scope, v_next, v_start, 1)
  on conflict (scope, key, window_start) do update set n = r.n + 1;
  select coalesce(sum(r.n), 0)::int, min(r.window_start) into v_n, v_oldest
  from public.exam_rate r
  where r.scope = p_scope and r.key = v_key
    and r.window_start > v_start - make_interval(secs => v_window);
  if v_n > v_limit then
    raise exception 'rate_limited' using errcode = 'P0001',
      detail = greatest(1, ceil(extract(epoch from
                 v_oldest + make_interval(secs => v_window) - now())))::int::text;
  end if;
end;
$$;


--
-- Name: exam_rate_key(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_rate_key(p_ident text, p_extra text) RETURNS bytea
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.exam_rate_key_day((now() at time zone 'utc')::date, p_ident, p_extra);
$$;


--
-- Name: exam_rate_key_day(date, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_rate_key_day(p_day date, p_ident text, p_extra text) RETURNS bytea
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_day date := p_day;
  v_salt bytea;
begin
  insert into public.view_salts (day, salt)
  values (v_day, decode(replace(pg_catalog.gen_random_uuid()::text, '-', '')
                        || replace(pg_catalog.gen_random_uuid()::text, '-', ''), 'hex'))
  on conflict (day) do nothing;
  select s.salt into v_salt from public.view_salts s where s.day = v_day;
  return pg_catalog.sha256(v_salt || convert_to(
    'exam' || chr(10) || coalesce(p_ident, '') || chr(10) || coalesce(p_extra, ''), 'UTF8'));
end;
$$;


--
-- Name: exam_result(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_result(p_session_id uuid, p_replayed boolean) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.exam_sessions;
  v_reveal boolean;
  v_results jsonb;
  v_sections jsonb := '[]'::jsonb;
  v_assets jsonb := '[]'::jsonb;
begin
  select * into s from public.exam_sessions x where x.id = p_session_id;
  v_reveal := public.quiz_reveal(s.quiz_id);

  if v_reveal then
    select coalesce(jsonb_agg(jsonb_build_object(
             'q', r.e -> 'q',
             'c', coalesce(r.e -> 'c', 'null'::jsonb),
             'ok', coalesce(r.e -> 'ok', 'null'::jsonb),
             'answer', x.answer,
             'explanation_md', x.explanation_md)
           order by r.o), '[]'::jsonb)
    into v_results
    from jsonb_array_elements(s.results) with ordinality as r(e, o)
    left join public.questions x on x.id = (r.e ->> 'q')::uuid and x.quiz_id = s.quiz_id;

    select coalesce(jsonb_agg(jsonb_build_object(
             'section_id', t.section_id, 'correct', t.c, 'wrong', t.w, 'blank', t.b, 'total', t.n)
           order by t.sort_order, t.key), '[]'::jsonb)
    into v_sections
    from (
      select x.section_id, sec.sort_order, sec.key,
             count(*) filter (where r.e -> 'ok' = 'true'::jsonb)::int as c,
             count(*) filter (where r.e -> 'ok' = 'false'::jsonb)::int as w,
             count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) = 'null'::jsonb)::int as b,
             count(*)::int as n
      from jsonb_array_elements(s.results) as r(e)
      join public.questions x on x.id = (r.e ->> 'q')::uuid and x.quiz_id = s.quiz_id
      join public.quiz_sections sec on sec.id = x.section_id
      group by x.section_id, sec.sort_order, sec.key
    ) as t;

    v_assets := public.quiz_assets_json(s.quiz_id, public.quiz_asset_names(
      s.quiz_id, array['explanation'], public.exam_revealed_ids(s.id)));
  else
    select coalesce(jsonb_agg(jsonb_build_object(
             'q', r.e -> 'q', 'c', coalesce(r.e -> 'c', 'null'::jsonb))
           order by r.o), '[]'::jsonb)
    into v_results
    from jsonb_array_elements(s.results) with ordinality as r(e, o);
  end if;

  return jsonb_build_object(
    'session_id', s.id,
    'quiz_id', s.quiz_id,
    'attempt_id', s.attempt_id,
    'final', true,
    'replayed', p_replayed,
    'submitted_at', s.submitted_at,
    'late', s.late,
    'auto_submitted', s.auto_submitted,
    'time_unverified', s.time_unverified,
    'duration_s', s.duration_s,
    'correct', s.correct,
    'wrong', s.wrong,
    'blank', s.blank,
    'total', s.total,
    'score_pct', public.progress_score_pct(s.correct, s.total),
    'reveal', v_reveal,
    'results', v_results,
    'per_section', v_sections,
    'assets', v_assets);
end;
$$;


--
-- Name: exam_revealed_ids(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_revealed_ids(p_session_id uuid) RETURNS uuid[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((
    select array(select (r.e ->> 'q')::uuid from jsonb_array_elements(s.results) as r(e))
    from public.exam_sessions s
    where s.id = p_session_id and s.submitted_at is not null and public.quiz_reveal(s.quiz_id)),
    '{}'::uuid[]);
$$;


--
-- Name: exam_secret_hash(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_secret_hash(p_secret text) RETURNS bytea
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $_$
  select case when p_secret ~ '^[0-9a-fA-F]{64}$'
              then pg_catalog.sha256(decode(lower(p_secret), 'hex')) end;
$_$;


--
-- Name: exam_session_for(uuid, text, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_session_for(p_id uuid, p_secret text, p_lock boolean) RETURNS public.exam_sessions
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v public.exam_sessions;
  v_hash bytea := public.exam_secret_hash(p_secret);
  v_uid uuid := case when public.is_account() then auth.uid() end;
begin
  if p_lock then
    select * into v from public.exam_sessions s
    where s.id = p_id
      and ((v_uid is not null and s.user_id = v_uid)
           or (s.user_id is null and v_hash is not null and s.secret_hash = v_hash))
    for update;
  else
    select * into v from public.exam_sessions s
    where s.id = p_id
      and ((v_uid is not null and s.user_id = v_uid)
           or (s.user_id is null and v_hash is not null and s.secret_hash = v_hash));
  end if;
  if v.id is null or not public.can_view_item(v.quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return v;
end;
$$;


--
-- Name: exam_state(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_state(p_session_id uuid, p_secret text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.exam_sessions;
begin
  s := public.exam_session_for(p_session_id, p_secret, false);
  return jsonb_build_object(
    'session_id', s.id,
    'started_at', s.started_at,
    'deadline_at', s.deadline_at,
    'time_limit_s', s.time_limit_s,
    'server_now', now(),
    'strict', s.time_fixed,
    'submitted', s.submitted_at is not null);
end;
$$;


--
-- Name: exam_valid_choice(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.exam_valid_choice(p_c jsonb) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case
    when p_c is null or jsonb_typeof(p_c) = 'null' then true
    when jsonb_typeof(p_c) = 'string' then char_length(p_c #>> '{}') <= 500
    when jsonb_typeof(p_c) = 'array' then
      jsonb_array_length(p_c) <= 10
      and not exists (select 1 from jsonb_array_elements(p_c) as b(v)
                      where jsonb_typeof(b.v) <> 'string' or char_length(b.v #>> '{}') > 50)
    else false
  end;
$$;


--
-- Name: export_quiz(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.export_quiz(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- Bản xuất chứa đáp án: chỉ người sửa được. Quiz kín giữ detail secret_quiz của bước 1.
  if not public.can_edit_item(p_item_id) then
    if public.quiz_is_secret(p_item_id) then
      raise exception 'forbidden' using errcode = '42501', detail = 'secret_quiz';
    end if;
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select jsonb_build_object(
    'format', 'studyvault.quiz',
    'version', 1,
    'title', i.title,
    'language', q.language,
    'sections', coalesce((
      select jsonb_agg(
               jsonb_strip_nulls(jsonb_build_object(
                 'key', s.key, 'title', s.title, 'description', s.description))
               || jsonb_build_object('questions', coalesce((
                    select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                             'n', x.number,
                             'type', x.type,
                             'stem', x.stem_md,
                             'options', case when x.type in ('single', 'multiple') then (
                               select jsonb_agg(a.e -> 'md' order by a.o)
                               from jsonb_array_elements(x.options) with ordinality as a(e, o)) end,
                             'answer', case x.type
                               when 'single' then (
                                 select to_jsonb(chr(64 + a.o::int))
                                 from jsonb_array_elements(x.options) with ordinality as a(e, o)
                                 where (a.e ->> 'id') = (x.answer #>> '{}'))
                               when 'multiple' then (
                                 select jsonb_agg(chr(64 + a.o::int) order by a.o)
                                 from jsonb_array_elements(x.options) with ordinality as a(e, o)
                                 where x.answer ? (a.e ->> 'id'))
                               when 'true_false' then to_jsonb((x.answer #>> '{}') = 'a')
                               else x.answer end,
                             'explanation', x.explanation_md,
                             'lockOptions', case when x.lock_options then true end,
                             'tags', case when cardinality(x.tags) > 0 then to_jsonb(x.tags) end,
                             'difficulty', x.difficulty,
                             'source', x.source_ref))
                           order by x.sort_order, x.number)
                    from public.questions x where x.section_id = s.id), '[]'::jsonb))
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb)
  ) into v_result
  from public.quizzes q
  join public.items i on i.id = q.item_id
  where q.item_id = p_item_id;

  return v_result;
end;
$$;


--
-- Name: finalize_expired_exams(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.finalize_expired_exams(p_limit integer DEFAULT 200) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  r record;
  v_n int := 0;
begin
  for r in
    select x.id, x.choices from public.exam_sessions x
    where x.time_fixed and x.submitted_at is null
      and x.deadline_at < now() - make_interval(
            secs => (public.exam_limits() ->> 'strict_grace_s')::int)
      and public.item_live(x.quiz_id)
    order by x.deadline_at
    limit p_limit
    for update skip locked
  loop
    begin
      perform public.exam_finalize(r.id, r.choices, null, true);
      v_n := v_n + 1;
    exception when others then
      raise warning 'finalize_expired_exams %: %', r.id, sqlerrm;
    end;
  end loop;
  return v_n;
end;
$$;


--
-- Name: get_embedded_questions(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_space uuid;
  v_result jsonb;
begin
  if p_lesson_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_lesson_item_id)
     or not public.can_view_item(p_lesson_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  if p_refs is null or jsonb_typeof(p_refs) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'refs';
  end if;
  if jsonb_array_length(p_refs) > 50 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'too_many_refs';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_refs) as e
    where jsonb_typeof(e) <> 'object'
       or jsonb_typeof(e -> 'item') is distinct from 'string'
       or jsonb_typeof(e -> 'section') is distinct from 'string'
       or jsonb_typeof(e -> 'number') is distinct from 'number'
       or (e ->> 'number') !~ '^[0-9]{1,5}$'
       or char_length(e ->> 'item') > 80
       or char_length(e ->> 'section') > 32
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ref';
  end if;

  select i.space_id into v_space from public.items i where i.id = p_lesson_item_id;

  with refs as (
    select r.ord,
           lower(btrim(r.e ->> 'item')) as slug,
           lower(btrim(r.e ->> 'section')) as skey,
           (r.e ->> 'number')::int as num
    from jsonb_array_elements(p_refs) with ordinality as r (e, ord)
  ),
  -- can_view_item một lần mỗi slug (≤ 50), không phải mỗi dòng nối. Quiz kín chỉ người sửa được.
  quiz as materialized (
    select i.slug, i.id
    from public.items i
    where i.space_id = v_space
      and i.type = 'quiz'
      and i.deleted_at is null
      and i.slug in (select distinct refs.slug from refs)
      and public.can_view_item(i.id)
      and (public.quiz_allows(i.id, 'practice') or public.can_edit_item(i.id))
  )
  select coalesce(jsonb_agg(
           case
             when x.id is null then jsonb_build_object(
               'ref', jsonb_build_object('item', r.slug, 'section', r.skey, 'number', r.num),
               'missing', true)
             else jsonb_build_object(
               'ref', jsonb_build_object('item', r.slug, 'section', r.skey, 'number', r.num),
               'id', x.id,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'lock_options', x.lock_options,
               'answer', null,
               'explanation_md', null,
               'section_title', s.title,
               'number', x.number,
               'checkable', public.item_live(q.id),
               'learner_hidden', not public.quiz_allows(q.id, 'practice'),
               'assets', public.quiz_assets_json(q.id,
                 public.quiz_asset_names(q.id, array['stem', 'option'], array[x.id])))
           end
           order by r.ord), '[]'::jsonb)
  into v_result
  from refs r
  left join quiz q on q.slug = r.slug
  left join public.quiz_sections s on s.quiz_id = q.id and s.key = r.skey
  left join public.questions x on x.section_id = s.id and x.number = r.num;

  return v_result;
end;
$_$;


--
-- Name: FUNCTION get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) IS 'Câu hỏi :::quiz của một bài học (P6-16, D-46): cùng không gian, quiz xem được, kèm đáp án như get_quiz.';


--
-- Name: get_exam_paper(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_exam_paper(p_session_id uuid, p_secret text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.exam_sessions;
begin
  s := public.exam_session_for(p_session_id, p_secret, false);
  return public.exam_state(p_session_id, p_secret)
         || jsonb_build_object('content', public.exam_paper_json(s.id));
end;
$$;


--
-- Name: get_exam_review(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_exam_review(p_session_id uuid, p_secret text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.exam_sessions;
begin
  s := public.exam_session_for(p_session_id, p_secret, false);
  if s.submitted_at is null then
    raise exception 'not_submitted' using errcode = 'P0001';
  end if;
  return public.exam_result(s.id, false);
end;
$$;


--
-- Name: get_lesson(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_lesson(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select jsonb_build_object(
    'item_id', l.item_id,
    'space_id', i.space_id,
    'title', i.title,
    'summary', i.summary,
    'body_md', l.body_md,
    'layout', l.layout,
    'tags', to_jsonb(l.tags),
    'toc', l.toc,
    'reading_minutes', l.reading_minutes,
    'source', case when public.can_edit_item(l.item_id) then l.source end,
    'updated_at', l.updated_at,
    'assets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', a.id, 'name', a.name, 'item_id', a.item_id, 'storage_path', a.storage_path,
               'mime', a.mime, 'width', a.width, 'height', a.height)
             order by a.name)
      from public.assets a
      where a.space_id = i.space_id
        and a.name = any (public.markdown_asset_refs(l.body_md))
        and (a.item_id is null or a.item_id = l.item_id
             or (public.can_view_item(a.item_id) and public.quiz_asset_allowed(a.item_id, a.name)))),
      '[]'::jsonb)
  ) into v_result
  from public.lessons l
  join public.items i on i.id = l.item_id
  where l.item_id = p_item_id;

  return v_result;
end;
$$;


--
-- Name: get_quiz(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_quiz(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_edit boolean;
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  v_edit := public.can_edit_item(p_item_id);

  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title, 'description', s.description,
               'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'answer', case when v_edit then x.answer end,
               'explanation_md', case when v_edit then x.explanation_md end,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', case when v_edit then to_jsonb(x.flags) else '[]'::jsonb end)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb)
  ) into v_result
  from public.quizzes q
  where q.item_id = p_item_id;

  return v_result;
end;
$$;


--
-- Name: get_quiz_content(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_quiz_content(p_item_id uuid, p_mode text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if p_mode is null or p_mode not in ('edit', 'practice', 'questions', 'setup') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_mode = 'setup' then
    return public.quiz_setup_json(p_item_id);
  end if;
  if p_mode = 'edit' and not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_mode = 'practice' and not public.quiz_allows(p_item_id, 'practice')
     and not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:practice';
  end if;
  return public.quiz_payload(p_item_id, p_mode);
end;
$$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_user auth.users%rowtype;
  v_name text;
  v_role text := 'member';
  v_code text;
  v_invite public.invite_codes%rowtype;
  v_signup_enabled boolean;
begin
  -- Đọc bản mới nhất của dòng (NEW là bản lúc INSERT). User đã bị xoá trong cùng transaction: bỏ qua.
  select * into v_user from auth.users u where u.id = new.id;
  if not found or exists (select 1 from public.profiles p where p.id = new.id) then
    return null;
  end if;

  -- Phiên ẩn danh (mở khoá mật khẩu) không phải tài khoản: không tạo profile.
  if coalesce(v_user.is_anonymous, false) then
    return null;
  end if;

  -- raw_user_meta_data do client tự ghi: chỉ dùng cho tên hiển thị và mã mời,
  -- không bao giờ để quyết định vai trò.
  v_name := left(btrim(coalesce(v_user.raw_user_meta_data ->> 'display_name', '')), 80);
  if v_name = '' then
    v_name := left(split_part(coalesce(v_user.email, ''), '@', 1), 80);
  end if;
  if v_name = '' then
    v_name := 'Thành viên';
  end if;

  -- app_metadata chỉ service_role ghi được (Edge Function admin-users).
  if coalesce(v_user.raw_app_meta_data ->> 'provisioned_by', '') = 'admin' then
    if v_user.raw_app_meta_data ->> 'initial_role' in ('member', 'editor') then
      v_role := v_user.raw_app_meta_data ->> 'initial_role';
    end if;
    insert into public.profiles (id, email, display_name, role)
    values (v_user.id, v_user.email, v_name, v_role);
    return null;
  end if;

  v_code := regexp_replace(upper(coalesce(v_user.raw_user_meta_data ->> 'invite_code', '')),
                           '[^A-Z0-9]', '', 'g');
  if v_code = '' then
    raise exception 'invite_required' using errcode = 'P0001';
  end if;

  select s.signup_enabled into v_signup_enabled from public.site_settings s where s.id;
  if not coalesce(v_signup_enabled, true) then
    raise exception 'signup_disabled' using errcode = 'P0001';
  end if;

  -- Khoá dòng mã: hai người tranh lượt cuối thì người sau chờ, đọc lại used_count rồi bị từ chối.
  select * into v_invite from public.invite_codes c where c.code = v_code for update;
  if not found then
    raise exception 'invite_not_found' using errcode = 'P0001';
  elsif v_invite.revoked_at is not null then
    raise exception 'invite_revoked' using errcode = 'P0001';
  elsif v_invite.expires_at is not null and v_invite.expires_at <= now() then
    raise exception 'invite_expired' using errcode = 'P0001';
  elsif v_invite.used_count >= v_invite.max_uses then
    raise exception 'invite_used_up' using errcode = 'P0001';
  end if;

  update public.invite_codes set used_count = used_count + 1 where code = v_code;

  insert into public.profiles (id, email, display_name, role)
  values (v_user.id, v_user.email, v_name, v_invite.role);

  insert into public.invite_redemptions (user_id, code) values (v_user.id, v_code);

  return null;
end;
$$;


--
-- Name: handle_user_email_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_user_email_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update public.profiles set email = new.email where id = new.id;
  return new;
end;
$$;


--
-- Name: has_other_active_admin(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_other_active_admin(p_user_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.profiles p
    where p.role = 'admin' and not p.disabled and p.id <> p_user_id
  );
$$;


--
-- Name: import_guest_progress(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_guest_progress(p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_uid uuid;
  v_quizzes jsonb;
  v_elem jsonb;
  v_quiz uuid;
  v_wrong uuid[];
  v_flagged uuid[];
  v_wrong_ok uuid[];
  v_flagged_ok uuid[];
  v_n int;
  v_wrong_added int := 0;
  v_flagged_added int := 0;
  v_skipped_quizzes int := 0;
  v_skipped_ids int := 0;
  v_imported uuid[] := '{}';
begin
  v_uid := public.progress_require_account();

  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_quizzes := p_payload -> 'quizzes';
  if jsonb_typeof(v_quizzes) is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quizzes';
  end if;
  if jsonb_array_length(v_quizzes) > 200 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'quizzes';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_quizzes) as a(e)
    where case
      when jsonb_typeof(a.e) <> 'object' then true
      when jsonb_typeof(a.e -> 'quiz_id') is distinct from 'string' then true
      when (a.e ->> 'quiz_id') !~ c_uuid then true
      when jsonb_typeof(a.e -> 'wrong') is distinct from 'array' then true
      when coalesce(jsonb_typeof(a.e -> 'flagged'), 'null') not in ('null', 'array') then true
      else false
    end
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quizzes';
  end if;
  if (select coalesce(sum(jsonb_array_length(a.e -> 'wrong')
                          + case when jsonb_typeof(a.e -> 'flagged') = 'array'
                                 then jsonb_array_length(a.e -> 'flagged') else 0 end), 0)
      from jsonb_array_elements(v_quizzes) as a(e)) > 10000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'ids';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(v_quizzes) as a(e)
    cross join lateral jsonb_array_elements(
      a.e -> 'wrong'
      || case when jsonb_typeof(a.e -> 'flagged') = 'array' then a.e -> 'flagged'
              else '[]'::jsonb end) as i(v)
    where jsonb_typeof(i.v) <> 'string' or (i.v #>> '{}') !~ c_uuid
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ids';
  end if;

  for v_elem in select a.e from jsonb_array_elements(v_quizzes) as a(e) loop
    v_quiz := (v_elem ->> 'quiz_id')::uuid;
    if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
       or not public.can_view_item(v_quiz)
       or public.quiz_is_secret(v_quiz) then
      v_skipped_quizzes := v_skipped_quizzes + 1;
      continue;
    end if;
    if not (v_quiz = any (v_imported)) then
      v_imported := v_imported || v_quiz;
    end if;
    v_wrong := array(select distinct (i.v #>> '{}')::uuid
                     from jsonb_array_elements(v_elem -> 'wrong') as i(v));
    v_flagged := array(select distinct (i.v #>> '{}')::uuid
                       from jsonb_array_elements(coalesce(nullif(v_elem -> 'flagged', 'null'::jsonb),
                                                          '[]'::jsonb)) as i(v));
    v_wrong_ok := array(select x.id from public.questions x
                        where x.quiz_id = v_quiz and x.id = any (v_wrong));
    v_flagged_ok := array(select x.id from public.questions x
                          where x.quiz_id = v_quiz and x.id = any (v_flagged));
    v_skipped_ids := v_skipped_ids + (
      select count(*)::int from (select unnest(v_wrong) union select unnest(v_flagged)) as u(id)
      where not (u.id = any (v_wrong_ok)) and not (u.id = any (v_flagged_ok)));

    -- Câu sai: người dùng đã xác nhận, đánh dấu là "sai còn lại" kể cả khi server ghi đúng.
    select count(*)::int into v_n
    from unnest(v_wrong_ok) as u(id)
    where not exists (select 1 from public.question_stats s
                      where s.user_id = v_uid and s.question_id = u.id
                        and s.wrong > 0 and s.last_ok = false);
    v_wrong_added := v_wrong_added + v_n;
    insert into public.question_stats as qs
      (user_id, question_id, quiz_id, seen, wrong, last_ok, last_wrong_at, last_answered_at)
    select v_uid, u.id, v_quiz, 1, 1, false, now(), now()
    from unnest(v_wrong_ok) as u(id)
    on conflict (user_id, question_id) do update
    set seen = greatest(qs.seen, 1),
        wrong = greatest(qs.wrong, 1),
        last_ok = false,
        last_wrong_at = now(),
        last_answered_at = coalesce(qs.last_answered_at, now());

    select count(*)::int into v_n
    from unnest(v_flagged_ok) as u(id)
    where not exists (select 1 from public.question_stats s
                      where s.user_id = v_uid and s.question_id = u.id and s.flagged);
    v_flagged_added := v_flagged_added + v_n;
    insert into public.question_stats as qs (user_id, question_id, quiz_id, flagged)
    select v_uid, u.id, v_quiz, true
    from unnest(v_flagged_ok) as u(id)
    on conflict (user_id, question_id) do update set flagged = true;
  end loop;

  -- imported_quiz_ids: quiz đã nhận (client chỉ xoá câu sai của khách thuộc các quiz này; quiz bị
  -- bỏ qua vì tài khoản chưa xem được thì giữ lại trên trình duyệt).
  return jsonb_build_object('wrong_added', v_wrong_added, 'flagged_added', v_flagged_added,
                            'skipped_quizzes', v_skipped_quizzes, 'skipped_ids', v_skipped_ids,
                            'imported_quiz_ids', to_jsonb(v_imported));
end;
$_$;


--
-- Name: import_quiz(uuid, jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_result jsonb;
  v_src jsonb := p_payload -> 'source';
  v_extra jsonb;
  v_keys text[] := '{}';
  v_pre_q uuid[];
  v_pre_s uuid[];
  v_snapshot jsonb;
  v_bytes int;
  v_undoable boolean := true;
  v_base timestamptz;
  v_target timestamptz;
  v_space uuid;
  v_mode text := p_mode;
  v_run uuid;
begin
  -- Quyền như core (not_found / forbidden), khoá dòng quizzes: ảnh chụp và lần ghi nhất quán.
  perform public.quiz_guard(p_item_id, true);

  if jsonb_typeof(p_payload) = 'object' and jsonb_typeof(p_payload -> 'sections') = 'array' then
    v_keys := array(select t.s ->> 'key' from jsonb_array_elements(p_payload -> 'sections') as t(s)
                    where jsonb_typeof(t.s) = 'object' and jsonb_typeof(t.s -> 'key') = 'string');
  end if;

  select q.updated_at,
         jsonb_build_object('language', q.language, 'source', q.source)
  into v_base, v_snapshot
  from public.quizzes q where q.item_id = p_item_id;

  v_pre_q := array(select x.id from public.questions x where x.quiz_id = p_item_id);
  v_pre_s := array(select s.id from public.quiz_sections s where s.quiz_id = p_item_id);

  -- Ảnh chụp: replace_section = các phần trùng khoá với lô (khớp đúng như core: theo key) và câu
  -- của chúng; replace_all = mọi phần, mọi câu; append = chỉ ngôn ngữ / nguồn của quiz.
  v_snapshot := jsonb_build_object(
    'quiz', v_snapshot,
    'sections', coalesce((
      select jsonb_agg(to_jsonb(s) order by s.sort_order, s.id)
      from public.quiz_sections s
      where s.quiz_id = p_item_id
        and (p_mode = 'replace_all' or (p_mode = 'replace_section' and s.key = any (v_keys)))),
      '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(to_jsonb(x) order by x.section_id, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where s.quiz_id = p_item_id
        and (p_mode = 'replace_all' or (p_mode = 'replace_section' and s.key = any (v_keys)))),
      '[]'::jsonb));
  v_bytes := octet_length(v_snapshot::text);
  if v_bytes > public.import_snapshot_max_bytes() then
    v_snapshot := null;
    v_undoable := false;
  end if;

  v_result := public.import_quiz_core(p_item_id, p_payload, p_mode);

  -- Gộp nguồn vào quizzes.source (008 + override).
  v_extra := public.import_source_clean(v_src, array['ai-paste', 'file', 'legacy']);
  if v_extra <> '{}'::jsonb then
    update public.quizzes q
    set source = coalesce(q.source, '{}'::jsonb) || v_extra
    where q.item_id = p_item_id;
  end if;

  -- "Tạo phần mới" của wizard gọi append với khoá đã đổi; ghi đúng tên chế độ người dùng chọn.
  if p_mode = 'append' and jsonb_typeof(v_src) = 'object' and v_src ->> 'saveMode' = 'new_section' then
    v_mode := 'new_section';
  end if;

  select q.updated_at into v_target from public.quizzes q where q.item_id = p_item_id;
  select i.space_id into v_space from public.items i where i.id = p_item_id;

  insert into public.import_runs (item_id, space_id, kind, mode, actor_id, source, stats,
                                  inserted_question_ids, created_section_ids, deleted_question_ids,
                                  snapshot, snapshot_bytes, undoable, base_updated_at,
                                  target_updated_at, created_at)
  values (
    p_item_id, v_space, 'quiz', v_mode,
    (select p.id from public.profiles p where p.id = auth.uid()),
    v_extra, v_result,
    array(select x.id from public.questions x where x.quiz_id = p_item_id
          except select unnest(v_pre_q)),
    array(select s.id from public.quiz_sections s where s.quiz_id = p_item_id
          except select unnest(v_pre_s)),
    array(select unnest(v_pre_q)
          except select x.id from public.questions x where x.quiz_id = p_item_id),
    v_snapshot, v_bytes, v_undoable, v_base, v_target,
    -- clock_timestamp: nhiều lần nhập trong một transaction (test) vẫn có thứ tự.
    clock_timestamp())
  returning id into v_run;

  if jsonb_typeof(v_src -> 'returnRunId') = 'boolean' and (v_src ->> 'returnRunId')::boolean then
    return v_result || jsonb_build_object('run_id', v_run);
  end if;
  return v_result;
end;
$$;


--
-- Name: import_quiz_core(uuid, jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_quiz_core(p_item_id uuid, p_payload jsonb, p_mode text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_max_questions constant int := 2000;
  c_max_sections constant int := 50;
  v_sections jsonb;
  v_sec jsonb;
  v_ord bigint;
  v_qs jsonb;
  v_key text;
  v_title text;
  v_desc text;
  v_section_id uuid;
  v_keys text[];
  v_nums int[];
  v_dup text;
  v_max_number int;
  v_max_sort int;
  v_cnt int;
  v_inserted int := 0;
  v_updated int := 0;
  v_deleted int := 0;
  v_created int := 0;
begin
  perform public.quiz_guard(p_item_id, true);
  if p_mode is null or p_mode not in ('append', 'replace_section', 'replace_all') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object'
     or jsonb_typeof(p_payload -> 'sections') is distinct from 'array'
     or coalesce(jsonb_typeof(p_payload -> 'language'), 'null') not in ('null', 'string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_sections := p_payload -> 'sections';
  if jsonb_array_length(v_sections) > c_max_sections then
    raise exception 'too_large' using errcode = 'P0001', detail = 'sections';
  end if;
  if jsonb_array_length(v_sections) = 0 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sections';
  end if;

  -- Hình dạng phần.
  if exists (select 1 from jsonb_array_elements(v_sections) as t(s)
             where jsonb_typeof(t.s) <> 'object'
                or jsonb_typeof(t.s -> 'key') is distinct from 'string'
                or jsonb_typeof(t.s -> 'title') is distinct from 'string'
                or coalesce(jsonb_typeof(t.s -> 'description'), 'null') not in ('null', 'string')
                or jsonb_typeof(t.s -> 'questions') is distinct from 'array') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'section';
  end if;
  if exists (select 1 from jsonb_array_elements(v_sections) as t(s)
             where (t.s ->> 'key') !~ '^[a-z0-9_-]{1,32}$'
                or char_length(btrim(t.s ->> 'title')) not between 1 and 200
                or coalesce(char_length(t.s ->> 'description'), 0) > 2000) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'section';
  end if;
  v_keys := array(select t.s ->> 'key' from jsonb_array_elements(v_sections) as t(s));
  if cardinality(v_keys) <> (select count(distinct k.k) from unnest(v_keys) as k(k)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_section_key';
  end if;
  if (select sum(jsonb_array_length(t.s -> 'questions')) from jsonb_array_elements(v_sections) as t(s))
       > c_max_questions then
    raise exception 'too_large' using errcode = 'P0001', detail = 'questions';
  end if;

  -- Hình dạng câu: object, number null hoặc số nguyên ≥ 1. Phần còn lại do trigger kiểm.
  if exists (select 1
             from jsonb_array_elements(v_sections) as t(s)
             cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
             where jsonb_typeof(q.e) <> 'object'
                or coalesce(jsonb_typeof(q.e -> 'number'), 'null') not in ('null', 'number')) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question';
  end if;
  if exists (select 1
             from jsonb_array_elements(v_sections) as t(s)
             cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
             where jsonb_typeof(q.e -> 'number') = 'number'
               and (q.e ->> 'number') !~ '^[1-9][0-9]{0,8}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'number';
  end if;
  -- Trùng số trong cùng một phần của lô.
  select format('%s#%s', t.s ->> 'key', q.e ->> 'number') into v_dup
  from jsonb_array_elements(v_sections) as t(s)
  cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
  where jsonb_typeof(q.e -> 'number') = 'number'
  group by t.s ->> 'key', q.e ->> 'number'
  having count(*) > 1
  limit 1;
  if v_dup is not null then
    raise exception 'number_conflict' using errcode = 'P0001', detail = v_dup;
  end if;

  if p_mode = 'replace_all' then
    select count(*) into v_cnt
    from public.questions x
    join public.quiz_sections s on s.id = x.section_id
    where s.quiz_id = p_item_id and not (s.key = any (v_keys));
    delete from public.quiz_sections s where s.quiz_id = p_item_id and not (s.key = any (v_keys));
    v_deleted := v_deleted + v_cnt;
  end if;

  for v_sec, v_ord in
    select t.s, t.o from jsonb_array_elements(v_sections) with ordinality as t(s, o)
  loop
    v_key := v_sec ->> 'key';
    v_title := btrim(v_sec ->> 'title');
    v_desc := nullif(btrim(v_sec ->> 'description'), '');
    v_qs := v_sec -> 'questions';

    select s.id into v_section_id
    from public.quiz_sections s where s.quiz_id = p_item_id and s.key = v_key;
    if v_section_id is null then
      insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
      values (p_item_id, v_key, v_title, v_desc,
              case when p_mode = 'replace_all' then (v_ord * 10)::int
                   else (select coalesce(max(s.sort_order), 0) + 10 from public.quiz_sections s
                         where s.quiz_id = p_item_id) end)
      returning id into v_section_id;
      v_created := v_created + 1;
    elsif p_mode <> 'append' then
      update public.quiz_sections s
      set title = v_title,
          description = v_desc,
          sort_order = case when p_mode = 'replace_all' then (v_ord * 10)::int else s.sort_order end
      where s.id = v_section_id;
    end if;

    v_nums := array(select (q.e ->> 'number')::int from jsonb_array_elements(v_qs) as q(e)
                    where jsonb_typeof(q.e -> 'number') = 'number');

    if p_mode = 'append' then
      select x.number::text into v_dup
      from public.questions x
      where x.section_id = v_section_id and x.number = any (v_nums)
      order by x.number
      limit 1;
      if v_dup is not null then
        raise exception 'number_conflict' using errcode = 'P0001',
          detail = format('%s#%s', v_key, v_dup);
      end if;
      select coalesce(max(x.sort_order), 0) into v_max_sort
      from public.questions x where x.section_id = v_section_id;
    else
      delete from public.questions x
      where x.section_id = v_section_id and not (x.number = any (v_nums));
      get diagnostics v_cnt = row_count;
      v_deleted := v_deleted + v_cnt;

      -- Sửa tại chỗ (giữ id) câu trùng số.
      update public.questions x
      set type = q.e ->> 'type',
          stem_md = q.e ->> 'stem_md',
          options = coalesce(nullif(q.e -> 'options', 'null'::jsonb), '[]'::jsonb),
          answer = q.e -> 'answer',
          explanation_md = q.e ->> 'explanation_md',
          lock_options = coalesce((q.e ->> 'lock_options')::boolean, false),
          tags = public.quiz_text_array(q.e -> 'tags'),
          difficulty = (q.e ->> 'difficulty')::smallint,
          source_ref = q.e ->> 'source_ref',
          flags = public.quiz_text_array(q.e -> 'flags'),
          sort_order = (q.o * 10)::int
      from jsonb_array_elements(v_qs) with ordinality as q(e, o)
      where x.section_id = v_section_id
        and jsonb_typeof(q.e -> 'number') = 'number'
        and x.number = (q.e ->> 'number')::int;
      get diagnostics v_cnt = row_count;
      v_updated := v_updated + v_cnt;
      v_max_sort := 0;
    end if;

    select greatest(coalesce(max(x.number), 0),
                    coalesce((select max(n.n) from unnest(v_nums) as n(n)), 0))
    into v_max_number
    from public.questions x where x.section_id = v_section_id;

    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    select p_item_id, v_section_id,
           coalesce((q.e ->> 'number')::int,
                    v_max_number + (sum(case when jsonb_typeof(q.e -> 'number') = 'number' then 0 else 1 end)
                                      over (order by q.o))::int),
           q.e ->> 'type',
           q.e ->> 'stem_md',
           coalesce(nullif(q.e -> 'options', 'null'::jsonb), '[]'::jsonb),
           q.e -> 'answer',
           q.e ->> 'explanation_md',
           coalesce((q.e ->> 'lock_options')::boolean, false),
           public.quiz_text_array(q.e -> 'tags'),
           (q.e ->> 'difficulty')::smallint,
           q.e ->> 'source_ref',
           (v_max_sort + q.o * 10)::int,
           public.quiz_text_array(q.e -> 'flags')
    from jsonb_array_elements(v_qs) with ordinality as q(e, o)
    where jsonb_typeof(q.e -> 'number') is distinct from 'number'
       or not exists (select 1 from public.questions x
                      where x.section_id = v_section_id and x.number = (q.e ->> 'number')::int);
    get diagnostics v_cnt = row_count;
    v_inserted := v_inserted + v_cnt;
  end loop;

  update public.quizzes q
  set source = jsonb_build_object('format', 'svqf', 'version', 1, 'importedAt', now()),
      language = coalesce(nullif(btrim(p_payload ->> 'language'), ''), q.language)
  where q.item_id = p_item_id;

  return jsonb_build_object('inserted', v_inserted, 'updated', v_updated, 'deleted', v_deleted,
                            'sections_created', v_created);
end;
$_$;


--
-- Name: import_runs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.import_runs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    item_id uuid NOT NULL,
    space_id uuid NOT NULL,
    kind text NOT NULL,
    mode text NOT NULL,
    actor_id uuid,
    source jsonb DEFAULT '{}'::jsonb NOT NULL,
    stats jsonb DEFAULT '{}'::jsonb NOT NULL,
    inserted_question_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    created_section_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    deleted_question_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    snapshot jsonb,
    snapshot_bytes integer DEFAULT 0 NOT NULL,
    undoable boolean DEFAULT true NOT NULL,
    base_updated_at timestamp with time zone,
    target_updated_at timestamp with time zone,
    target_meta jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    undone_at timestamp with time zone,
    undone_by uuid,
    CONSTRAINT import_runs_kind_check CHECK ((kind = ANY (ARRAY['quiz'::text, 'lesson'::text]))),
    CONSTRAINT import_runs_mode_check CHECK ((mode = ANY (ARRAY['append'::text, 'replace_section'::text, 'replace_all'::text, 'new_section'::text, 'lesson'::text]))),
    CONSTRAINT import_runs_snapshot_bytes_check CHECK ((snapshot_bytes >= 0)),
    CONSTRAINT import_runs_snapshot_check CHECK (((snapshot IS NULL) OR (jsonb_typeof(snapshot) = 'object'::text))),
    CONSTRAINT import_runs_source_check CHECK ((jsonb_typeof(source) = 'object'::text)),
    CONSTRAINT import_runs_stats_check CHECK ((jsonb_typeof(stats) = 'object'::text)),
    CONSTRAINT import_runs_target_meta_check CHECK (((target_meta IS NULL) OR (jsonb_typeof(target_meta) = 'object'::text)))
);


--
-- Name: import_run_stale(public.import_runs); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_run_stale(p_run public.import_runs) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select p_run.target_updated_at is distinct from (
           case p_run.kind
             when 'quiz' then (select q.updated_at from public.quizzes q where q.item_id = p_run.item_id)
             else (select l.updated_at from public.lessons l where l.item_id = p_run.item_id)
           end)
      or (p_run.target_meta is not null and exists (
            select 1 from public.items i
            where i.id = p_run.item_id
              and (i.title, i.summary) is distinct from
                  (p_run.target_meta ->> 'title', p_run.target_meta ->> 'summary')));
$$;


--
-- Name: import_snapshot_max_bytes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_snapshot_max_bytes() RETURNS integer
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select 8 * 1024 * 1024;
$$;


--
-- Name: import_source_clean(jsonb, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.import_source_clean(p_src jsonb, p_vias text[]) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $_$
declare
  v jsonb := '{}'::jsonb;
begin
  if jsonb_typeof(p_src) is distinct from 'object' then
    return v;
  end if;
  if p_src ->> 'via' = any (p_vias) then
    v := v || jsonb_build_object('via', p_src ->> 'via');
  end if;
  if jsonb_typeof(p_src -> 'template') = 'string'
     and (p_src ->> 'template') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
     and char_length(p_src ->> 'template') <= 40 then
    v := v || jsonb_build_object('template', p_src ->> 'template');
  end if;
  if jsonb_typeof(p_src -> 'templateVersion') = 'number'
     and (p_src ->> 'templateVersion') ~ '^[1-9][0-9]{0,3}$' then
    v := v || jsonb_build_object('templateVersion', (p_src ->> 'templateVersion')::int);
  end if;
  if jsonb_typeof(p_src -> 'override') = 'boolean' then
    v := v || jsonb_build_object('override', (p_src ->> 'override')::boolean);
  end if;
  return v;
end;
$_$;


--
-- Name: is_account(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_account() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- "Đã đăng nhập thật": có profile, không bị khoá, không phải phiên ẩn danh.
  -- Đừng dùng auth.uid() is not null: phiên ẩn danh mở khoá mật khẩu cũng có uid.
  select exists (
    select 1 from public.profiles p where p.id = auth.uid() and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role = 'admin' and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;


--
-- Name: is_api_caller(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_api_caller() RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce(current_setting('role', true), 'none') in ('anon', 'authenticated');
$$;


--
-- Name: is_editor(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_editor() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role = 'editor' and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;


--
-- Name: item_live(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.item_live(p_item_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.items i
    join public.spaces s on s.id = i.space_id
    where i.id = p_item_id and i.deleted_at is null and s.deleted_at is null
  );
$$;


--
-- Name: join_invite_space(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.join_invite_space() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.space_members (space_id, user_id, role)
  select c.space_id, new.user_id, 'viewer'
  from public.invite_codes c
  where c.code = new.code and c.space_id is not null
  on conflict (space_id, user_id) do nothing;
  return null;
end;
$$;


--
-- Name: jwt_is_anonymous(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.jwt_is_anonymous() RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false);
$$;


--
-- Name: lesson_guard(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lesson_guard(p_item_id uuid, p_edit boolean) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if p_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.item_live(p_item_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
    perform 1 from public.lessons l where l.item_id = p_item_id for update;
  end if;
end;
$$;


--
-- Name: lessons_search_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lessons_search_sync() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_text text := normalize(public.search_lesson_text(new.body_md), NFC);
begin
  insert into public.lesson_search (item_id, body_text, tsv, updated_at)
  values (new.item_id, v_text, public.search_lesson_tsv(v_text), now())
  on conflict (item_id) do update
    set body_text = excluded.body_text, tsv = excluded.tsv, updated_at = excluded.updated_at;
  return null;
end;
$$;


--
-- Name: list_backups(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_backups(p_limit integer DEFAULT 10) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(public.backup_row(b) order by b.requested_at desc, b.id desc)
    from (
      select * from public.backup_requests
      order by requested_at desc, id desc
      limit least(greatest(coalesce(p_limit, 10), 1), 50)
    ) b
  ), '[]'::jsonb);
end;
$$;


--
-- Name: spaces; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.spaces (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    slug text NOT NULL,
    title text NOT NULL,
    description_md text,
    cover_path text,
    accent text,
    icon text,
    visibility text DEFAULT 'private'::text NOT NULL,
    members_skip_password boolean DEFAULT true NOT NULL,
    password_version integer DEFAULT 0 NOT NULL,
    grant_ttl interval NOT NULL,
    listed boolean DEFAULT true NOT NULL,
    status text DEFAULT 'draft'::text NOT NULL,
    published_at timestamp with time zone,
    sort_order integer DEFAULT 0 NOT NULL,
    owner_id uuid,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_by uuid,
    allow_duplicate boolean DEFAULT false NOT NULL,
    CONSTRAINT spaces_accent_check CHECK ((accent = ANY (ARRAY['indigo'::text, 'emerald'::text, 'rose'::text, 'amber'::text, 'sky'::text, 'violet'::text, 'teal'::text, 'orange'::text]))),
    CONSTRAINT spaces_description_md_check CHECK ((char_length(description_md) <= 20000)),
    CONSTRAINT spaces_grant_ttl_check CHECK (((grant_ttl >= '01:00:00'::interval) AND (grant_ttl <= '365 days'::interval))),
    CONSTRAINT spaces_icon_check CHECK ((char_length(icon) <= 40)),
    CONSTRAINT spaces_slug_check CHECK (((slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'::text) AND ((char_length(slug) >= 3) AND (char_length(slug) <= 60)))),
    CONSTRAINT spaces_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text]))),
    CONSTRAINT spaces_title_check CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 120))),
    CONSTRAINT spaces_visibility_check CHECK ((visibility = ANY (ARRAY['public'::text, 'password'::text, 'members'::text, 'restricted'::text, 'private'::text])))
);


--
-- Name: COLUMN spaces.deleted_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.spaces.deleted_by IS 'Người chuyển không gian vào thùng rác (trash_space).';


--
-- Name: COLUMN spaces.allow_duplicate; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.spaces.allow_duplicate IS 'Cho phép người cùng sửa (can_edit_space) nhân bản mục / cả không gian. Chỉ người quản lý đổi (025).';


--
-- Name: list_editable_spaces(boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_editable_spaces(p_include_trashed boolean DEFAULT false) RETURNS SETOF public.spaces
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select s.*
  from public.spaces s
  where public.can_edit_space(s.id)
    and (coalesce(p_include_trashed, false) or s.deleted_at is null)
  order by s.sort_order, s.created_at desc;
$$;


--
-- Name: list_import_runs(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_import_runs(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_latest uuid;
begin
  if p_item_id is null or not public.can_edit_item(p_item_id) then
    if p_item_id is not null and public.can_view_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select r.id into v_latest from public.import_runs r
  where r.item_id = p_item_id and r.undone_at is null
  order by r.created_at desc, r.id desc limit 1;

  return coalesce((
    select jsonb_agg(x.j order by x.created_at desc, x.id desc)
    from (
      select r.created_at, r.id, jsonb_build_object(
        'id', r.id,
        'kind', r.kind,
        'mode', r.mode,
        'actor_id', r.actor_id,
        'actor_name', a.display_name,
        'source', r.source,
        'stats', r.stats,
        'inserted_count', cardinality(r.inserted_question_ids),
        'sections_created_count', cardinality(r.created_section_ids),
        'deleted_count', cardinality(r.deleted_question_ids),
        'snapshot_bytes', r.snapshot_bytes,
        'undoable', r.undoable and r.snapshot is not null,
        'created_at', r.created_at,
        'undone_at', r.undone_at,
        'undone_by', r.undone_by,
        'undone_by_name', u.display_name,
        'latest', coalesce(r.id = v_latest, false),
        'stale', public.import_run_stale(r)) as j
      from public.import_runs r
      left join public.profiles a on a.id = r.actor_id
      left join public.profiles u on u.id = r.undone_by
      where r.item_id = p_item_id
      order by r.created_at desc, r.id desc
      limit 50) as x),
    '[]'::jsonb);
end;
$$;


--
-- Name: list_space_members(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_space_members(p_space_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_admin boolean := public.is_admin();
  v_owner uuid;
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.owner_id into v_owner from public.spaces s where s.id = p_space_id;

  return coalesce((
    select jsonb_agg(r.obj order by r.ord, r.created_at, r.display_name)
    from (
      select 0 as ord, p.created_at, p.display_name,
             jsonb_build_object('user_id', p.id, 'display_name', p.display_name,
                                'email', case when v_admin then p.email end,
                                'role', 'owner',
                                'account_role', case when v_admin then p.role end,
                                'disabled', case when v_admin then p.disabled end,
                                'created_at', null) as obj
      from public.profiles p
      where p.id = v_owner
      union all
      select 1, m.created_at, p.display_name,
             jsonb_build_object('user_id', p.id, 'display_name', p.display_name,
                                'email', case when v_admin then p.email end,
                                'role', m.role,
                                'account_role', case when v_admin then p.role end,
                                'disabled', case when v_admin then p.disabled end,
                                'created_at', m.created_at)
      from public.space_members m
      join public.profiles p on p.id = m.user_id
      where m.space_id = p_space_id and m.user_id is distinct from v_owner
    ) as r
  ), '[]'::jsonb);
end;
$$;


--
-- Name: list_trash(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_trash() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not (public.is_admin() or public.is_editor()) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'spaces', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'slug', s.slug, 'title', s.title, 'visibility', s.visibility,
               'status', s.status, 'deleted_at', s.deleted_at, 'deleted_by', s.deleted_by,
               'deleted_by_name', p.display_name,
               'purge_at', s.deleted_at + public.trash_retention(),
               'item_count', (select count(*) from public.items i
                              where i.space_id = s.id and i.deleted_at is null))
             order by s.deleted_at desc, s.id)
      from public.spaces s
      left join public.profiles p on p.id = s.deleted_by
      where s.deleted_at is not null and public.can_manage_space(s.id)), '[]'::jsonb),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', i.id, 'slug', i.slug, 'title', i.title, 'type', i.type,
               'status', i.status, 'space_id', s.id, 'space_slug', s.slug,
               'space_title', s.title, 'deleted_at', i.deleted_at, 'deleted_by', i.deleted_by,
               'deleted_by_name', p.display_name,
               'purge_at', i.deleted_at + public.trash_retention(),
               'question_count', q.question_count)
             order by i.deleted_at desc, i.id)
      from public.items i
      join public.spaces s on s.id = i.space_id
      left join public.profiles p on p.id = i.deleted_by
      left join public.quizzes q on q.item_id = i.id
      where i.deleted_at is not null and s.deleted_at is null
        and public.can_edit_space(s.id)), '[]'::jsonb)
  );
end;
$$;


--
-- Name: markdown_asset_refs(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.markdown_asset_refs(p_md text) RETURNS text[]
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(r.name order by r.first), '{}')
  from (
    select x.name, min(x.o) as first
    from (
      select rtrim(m.v[1], '.,;:!?') as name, m.o
      from regexp_matches(coalesce(p_md, ''), '(?<![A-Za-z0-9_-])asset:([^\s()"''<>\[\]]+)', 'g')
             with ordinality as m(v, o)
    ) x
    where x.name <> ''
    group by x.name
  ) r;
$$;


--
-- Name: move_questions(uuid[], uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.move_questions(p_ids uuid[], p_section_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
  v_max_number int;
  v_max_sort int;
  v_n int;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  if exists (select 1 from unnest(p_ids) as i(id)
             where not exists (select 1 from public.questions x
                               where x.id = i.id and x.quiz_id = v_quiz)) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;

  select coalesce(max(x.number), 0), coalesce(max(x.sort_order), 0)
  into v_max_number, v_max_sort
  from public.questions x where x.section_id = p_section_id;

  update public.questions q
  set section_id = p_section_id,
      number = v_max_number + m.rn,
      sort_order = v_max_sort + m.rn * 10
  from (select x.id, (row_number() over (order by s.sort_order, s.key, x.sort_order, x.number))::int as rn
        from public.questions x
        join public.quiz_sections s on s.id = x.section_id
        where x.id = any (p_ids) and x.section_id <> p_section_id) as m
  where q.id = m.id;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: my_annotations(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_annotations(p_item_id uuid DEFAULT NULL::uuid, p_kinds text[] DEFAULT NULL::text[]) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: my_bookmarks(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_bookmarks() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: my_due_questions(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_due_questions(p_quiz_id uuid, p_limit integer DEFAULT 200) RETURNS uuid[]
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_limit int := least(greatest(coalesce(p_limit, 200), 1), 2000);
begin
  v_uid := public.progress_require_account();
  if not public.srs_quiz_visible(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if public.quiz_is_secret(p_quiz_id) then
    return '{}'::uuid[];
  end if;
  return array(
    select s.question_id
    from public.question_stats s
    join public.questions x on x.id = s.question_id and x.quiz_id = p_quiz_id
    join public.quiz_sections sec on sec.id = x.section_id
    where s.user_id = v_uid and s.quiz_id = p_quiz_id
      and s.due_at is not null and s.due_at <= now()
    order by s.due_at, sec.sort_order, sec.key, x.sort_order, x.number, s.question_id
    limit v_limit);
end;
$$;


--
-- Name: my_due_summary(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_due_summary() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'quiz_id', r.quiz_id, 'item_id', r.quiz_id, 'title', r.title,
             'space_slug', r.space_slug, 'space_title', r.space_title, 'item_slug', r.item_slug,
             'due', r.due, 'oldest_due_at', r.oldest,
             'total_due', r.total_due, 'total_quizzes', r.total_quizzes)
           order by r.oldest, r.title, r.quiz_id)
    from (
      -- Tổng tính trên mọi quiz xem được (hàm cửa sổ chạy trước limit), không chỉ 50 dòng trả về.
      select d.quiz_id, i.title, i.slug as item_slug, sp.slug as space_slug,
             sp.title as space_title, d.due, d.oldest,
             (sum(d.due) over ())::int as total_due, (count(*) over ())::int as total_quizzes
      from (
        select s.quiz_id, count(*)::int as due, min(s.due_at) as oldest
        from public.question_stats s
        join public.questions x on x.id = s.question_id and x.quiz_id = s.quiz_id
        where s.user_id = v_uid and s.due_at is not null and s.due_at <= now()
        group by s.quiz_id
      ) as d
      join public.items i on i.id = d.quiz_id
      join public.spaces sp on sp.id = i.space_id
      where d.due > 0 and i.deleted_at is null and sp.deleted_at is null
        and public.can_view_item(i.id)
        and not public.quiz_is_secret(i.id)
      order by d.oldest, i.title, d.quiz_id
      limit 50
    ) as r), '[]'::jsonb);
end;
$$;


--
-- Name: my_lesson_progress(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_lesson_progress(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_result jsonb;
begin
  v_uid := public.progress_require_account();
  if p_item_id is null
     or not exists (select 1 from public.items i where i.id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  select jsonb_build_object('item_id', lp.item_id, 'position', lp.position,
                            'completed_at', lp.completed_at, 'updated_at', lp.updated_at)
  into v_result
  from public.lesson_progress lp
  where lp.user_id = v_uid and lp.item_id = p_item_id;
  return coalesce(v_result, 'null'::jsonb);
end;
$$;


--
-- Name: my_progress(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_progress() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  return public.progress_overview(v_uid);
end;
$$;


--
-- Name: my_quiz_summary(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_quiz_summary(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_last jsonb;
begin
  v_uid := public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select jsonb_build_object(
           'attempt_id', a.id, 'mode', a.mode, 'correct', a.correct, 'wrong', a.wrong,
           'blank', a.blank, 'total', a.total,
           'score_pct', public.progress_score_pct(a.correct, a.total),
           'finished_at', a.finished_at)
  into v_last
  from public.attempts a
  where a.user_id = v_uid and a.quiz_id = p_quiz_id and a.finished_at is not null
  order by a.finished_at desc, a.created_at desc
  limit 1;

  return jsonb_build_object(
    'quiz_id', p_quiz_id,
    'attempts', (select count(*)::int from public.attempts a
                 where a.user_id = v_uid and a.quiz_id = p_quiz_id and a.finished_at is not null),
    'best_score_pct', (select max(public.progress_score_pct(a.correct, a.total))
                       from public.attempts a
                       where a.user_id = v_uid and a.quiz_id = p_quiz_id
                         and a.finished_at is not null),
    'last', v_last,
    'seen_count', (select count(*)::int from public.question_stats s
                   where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.seen > 0),
    'wrong_ids', case when public.quiz_is_secret(p_quiz_id) then '[]'::jsonb
                      else public.progress_wrong_ids(v_uid, p_quiz_id) end,
    'flagged_ids', coalesce((
      select jsonb_agg(s.question_id order by sec.sort_order, sec.key, x.sort_order, x.number)
      from public.question_stats s
      join public.questions x on x.id = s.question_id
      join public.quiz_sections sec on sec.id = x.section_id
      where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.flagged), '[]'::jsonb));
end;
$$;


--
-- Name: my_revealed_answers(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_revealed_answers(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_ids uuid[];
begin
  v_uid := public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- 034: quiz chỉ thi không có kho đáp án (xem lại từng bài qua get_exam_review).
  if public.quiz_is_secret(p_quiz_id) or not public.quiz_reveal(p_quiz_id) then
    return jsonb_build_object('reveal', false, 'answers', '[]'::jsonb, 'assets', '[]'::jsonb);
  end if;

  v_ids := array(
    select distinct (r.e ->> 'q')::uuid
    from public.exam_sessions s
    cross join lateral jsonb_array_elements(s.results) as r(e)
    where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.submitted_at is not null);

  return jsonb_build_object(
    'reveal', true,
    'answers', coalesce((
      select jsonb_agg(jsonb_build_object('q', x.id, 'answer', x.answer,
                                          'explanation_md', x.explanation_md)
                       order by sec.sort_order, sec.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections sec on sec.id = x.section_id
      where x.quiz_id = p_quiz_id and x.id = any (v_ids)), '[]'::jsonb),
    'assets', public.quiz_assets_json(p_quiz_id,
                public.quiz_asset_names(p_quiz_id, array['explanation'], v_ids)));
end;
$$;


--
-- Name: my_review_status(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_review_status(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  if not public.srs_quiz_visible(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if public.quiz_is_secret(p_quiz_id) then
    return jsonb_build_object('quiz_id', p_quiz_id, 'due', 0, 'scheduled', 0, 'next_due_at', null);
  end if;
  return (
    select jsonb_build_object(
             'quiz_id', p_quiz_id,
             'due', count(*) filter (where s.due_at <= now())::int,
             'scheduled', count(*)::int,
             'next_due_at', min(s.due_at) filter (where s.due_at > now()))
    from public.question_stats s
    join public.questions x on x.id = s.question_id and x.quiz_id = p_quiz_id
    where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.due_at is not null);
end;
$$;


--
-- Name: my_space_progress(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_space_progress(p_space_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  return jsonb_build_object('items', coalesce((
    select jsonb_agg(r.obj order by r.sort_order, r.created_at)
    from (
      select i.sort_order, i.created_at, jsonb_build_object(
               'item_id', i.id, 'type', 'quiz',
               'attempts', (select count(*)::int from public.attempts a
                            where a.user_id = v_uid and a.quiz_id = i.id
                              and a.finished_at is not null),
               'last_score_pct', (select public.progress_score_pct(a.correct, a.total)
                                  from public.attempts a
                                  where a.user_id = v_uid and a.quiz_id = i.id
                                    and a.finished_at is not null
                                  order by a.finished_at desc, a.created_at desc limit 1),
               'best_score_pct', (select max(public.progress_score_pct(a.correct, a.total))
                                  from public.attempts a
                                  where a.user_id = v_uid and a.quiz_id = i.id
                                    and a.finished_at is not null),
               'wrong_remaining', (select count(*)::int from public.question_stats s
                                   where s.user_id = v_uid and s.quiz_id = i.id
                                     and s.wrong > 0 and s.last_ok = false),
               'seen_count', (select count(*)::int from public.question_stats s
                              where s.user_id = v_uid and s.quiz_id = i.id and s.seen > 0),
               'question_count', q.question_count) as obj
      from public.items i
      join public.quizzes q on q.item_id = i.id
      where i.space_id = p_space_id and i.deleted_at is null and public.can_view_item(i.id)
        and (exists (select 1 from public.attempts a where a.user_id = v_uid and a.quiz_id = i.id)
             or exists (select 1 from public.question_stats s
                        where s.user_id = v_uid and s.quiz_id = i.id))
      union all
      select i.sort_order, i.created_at, jsonb_build_object(
               'item_id', i.id, 'type', 'lesson',
               'ratio', case when jsonb_typeof(lp.position -> 'ratio') = 'number'
                             then lp.position -> 'ratio' else 'null'::jsonb end,
               'completed_at', lp.completed_at)
      from public.items i
      join public.lesson_progress lp on lp.item_id = i.id and lp.user_id = v_uid
      where i.space_id = p_space_id and i.type = 'lesson' and i.deleted_at is null
        and public.can_view_item(i.id)
    ) as r), '[]'::jsonb));
end;
$$;


--
-- Name: my_wrong_questions(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_wrong_questions(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if public.quiz_is_secret(p_quiz_id) then
    return '[]'::jsonb;
  end if;
  return public.progress_wrong_ids(v_uid, p_quiz_id);
end;
$$;


--
-- Name: ops_touch(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_touch(p_key text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if exists (select 1 from public.ops_status o
             where o.key = p_key and o.updated_at >= now() - interval '5 minutes') then
    return;
  end if;
  insert into public.ops_status (key, value, updated_at)
  values (p_key, '{}'::jsonb, now())
  on conflict (key) do update set updated_at = excluded.updated_at
  where public.ops_status.updated_at < now() - interval '5 minutes';
end;
$$;


--
-- Name: path_uuid(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.path_uuid(p_segment text) RETURNS uuid
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $_$
  select case
    when p_segment ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then p_segment::uuid
  end;
$_$;


--
-- Name: progress_grade(text, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_grade(p_type text, p_answer jsonb, p_choice jsonb) RETURNS boolean
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $_$
declare
  v_kind text := jsonb_typeof(p_choice);
  v_picked text[];
  v_expected text[];
  v_given text;
begin
  if v_kind is null or v_kind = 'null'
     or (v_kind = 'string' and (p_choice #>> '{}') ~
         '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$')
     or (v_kind = 'array' and jsonb_array_length(p_choice) = 0) then
    return null;
  end if;
  if v_kind not in ('string', 'array') then
    return false;
  end if;

  if p_type = 'short_text' then
    if v_kind <> 'string' then
      return false;
    end if;
    v_given := public.progress_normalize_text(p_choice #>> '{}');
    if v_given = '' then
      return false;
    end if;
    if jsonb_typeof(p_answer) = 'array' then
      return exists (select 1 from jsonb_array_elements_text(p_answer) as a(t)
                     where public.progress_normalize_text(a.t) = v_given);
    end if;
    return coalesce(public.progress_normalize_text(p_answer #>> '{}') = v_given, false);
  end if;

  if v_kind = 'string' then
    v_picked := array[p_choice #>> '{}'];
  else
    v_picked := array(select a.t from jsonb_array_elements_text(p_choice) as a(t));
  end if;
  if jsonb_typeof(p_answer) = 'array' then
    v_expected := array(select a.t from jsonb_array_elements_text(p_answer) as a(t));
  else
    v_expected := array[p_answer #>> '{}'];
  end if;

  if p_type in ('single', 'true_false') then
    if cardinality(v_picked) <> 1 then
      return false;
    end if;
    return coalesce(v_picked[1] = v_expected[1], false);
  elsif p_type = 'multiple' then
    -- Đúng khi chọn đủ và không thừa (so tập hợp).
    return v_picked <@ v_expected and v_expected <@ v_picked;
  end if;
  return false;
end;
$_$;


--
-- Name: progress_normalize_text(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_normalize_text(p text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select lower(btrim(regexp_replace(
    translate(
      regexp_replace(normalize(coalesce(p, ''), NFD),
                     '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]', '', 'g'),
      'đĐ', 'dD'),
    '[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+',
    ' ', 'g'), ' ') collate "und-x-icu");
$$;


--
-- Name: progress_overview(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_overview(p_user_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  with qa as (
    select a.quiz_id,
           count(*) filter (where a.finished_at is not null)::int as attempts,
           max(public.progress_score_pct(a.correct, a.total))
             filter (where a.finished_at is not null) as best,
           max(a.finished_at) as last_finished,
           max(a.updated_at) as last_upd
    from public.attempts a
    where a.user_id = p_user_id
    group by a.quiz_id
  ),
  ql as (
    select distinct on (a.quiz_id) a.quiz_id, public.progress_score_pct(a.correct, a.total) as pct
    from public.attempts a
    where a.user_id = p_user_id and a.finished_at is not null
    order by a.quiz_id, a.finished_at desc, a.created_at desc
  ),
  qs as (
    select s.quiz_id,
           count(*) filter (where s.wrong > 0 and s.last_ok = false)::int as wrong_remaining,
           count(*) filter (where s.flagged)::int as flagged,
           max(s.updated_at) as last_upd
    from public.question_stats s
    where s.user_id = p_user_id
    group by s.quiz_id
  ),
  quiz_rows as (
    select i.id as item_id, i.slug as item_slug, i.title, sp.id as space_id,
           sp.slug as space_slug, sp.title as space_title, q.question_count,
           coalesce(qa.attempts, 0) as attempts, ql.pct as last_pct, qa.best,
           qa.last_finished, greatest(qa.last_upd, qs.last_upd) as last_activity,
           coalesce(qs.wrong_remaining, 0) as wrong_remaining, coalesce(qs.flagged, 0) as flagged
    from (select qa.quiz_id from qa union select qs.quiz_id from qs) as ids
    join public.items i on i.id = ids.quiz_id
    join public.spaces sp on sp.id = i.space_id
    join public.quizzes q on q.item_id = i.id
    left join qa on qa.quiz_id = ids.quiz_id
    left join ql on ql.quiz_id = ids.quiz_id
    left join qs on qs.quiz_id = ids.quiz_id
    where i.deleted_at is null and sp.deleted_at is null and public.can_view_item(i.id)
    order by last_activity desc
    limit 500
  ),
  lesson_rows as (
    select i.id as item_id, i.slug as item_slug, i.title, sp.id as space_id,
           sp.slug as space_slug, sp.title as space_title, lp.position, lp.completed_at,
           lp.updated_at
    from public.lesson_progress lp
    join public.items i on i.id = lp.item_id
    join public.spaces sp on sp.id = i.space_id
    where lp.user_id = p_user_id
      and i.deleted_at is null and sp.deleted_at is null and public.can_view_item(i.id)
    order by lp.updated_at desc
    limit 500
  )
  select jsonb_build_object(
    'user_id', p_user_id,
    'quizzes', coalesce((
      select jsonb_agg(jsonb_build_object(
               'item_id', r.item_id, 'item_slug', r.item_slug, 'title', r.title,
               'space_id', r.space_id, 'space_slug', r.space_slug, 'space_title', r.space_title,
               'question_count', r.question_count, 'attempts', r.attempts,
               'last_score_pct', r.last_pct, 'best_score_pct', r.best,
               'last_finished_at', r.last_finished, 'last_activity_at', r.last_activity,
               'wrong_remaining', r.wrong_remaining, 'flagged', r.flagged)
             order by r.last_activity desc)
      from quiz_rows r), '[]'::jsonb),
    'lessons', coalesce((
      select jsonb_agg(jsonb_build_object(
               'item_id', r.item_id, 'item_slug', r.item_slug, 'title', r.title,
               'space_id', r.space_id, 'space_slug', r.space_slug, 'space_title', r.space_title,
               'position', r.position, 'completed_at', r.completed_at, 'updated_at', r.updated_at)
             order by r.updated_at desc)
      from lesson_rows r), '[]'::jsonb));
$$;


--
-- Name: progress_require_account(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_require_account() RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;


--
-- Name: progress_score_pct(integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_score_pct(p_correct integer, p_total integer) RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case
    when p_total is null or p_correct is null or p_total <= 0 or p_correct <= 0 then 0
    when p_correct >= p_total then 100
    else least(99, greatest(1, round(100.0 * p_correct / p_total)::int))
  end;
$$;


--
-- Name: progress_wrong_ids(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.progress_wrong_ids(p_user_id uuid, p_quiz_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(jsonb_agg(s.question_id order by sec.sort_order, sec.key, x.sort_order, x.number),
                  '[]'::jsonb)
  from public.question_stats s
  join public.questions x on x.id = s.question_id
  join public.quiz_sections sec on sec.id = x.section_id
  where s.user_id = p_user_id and s.quiz_id = p_quiz_id and s.wrong > 0 and s.last_ok = false;
$$;


--
-- Name: protect_profile_fields(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_profile_fields() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_last_admin boolean;
begin
  if tg_op = 'UPDATE' and current_user in ('anon', 'authenticated') and not public.is_admin() then
    if new.id is distinct from old.id
       or new.role is distinct from old.role
       or new.disabled is distinct from old.disabled
       or new.email is distinct from old.email then
      raise exception 'forbidden_profile_field' using errcode = '42501';
    end if;
  end if;

  if old.role = 'admin' and not old.disabled
     and (tg_op = 'DELETE' or new.role <> 'admin' or new.disabled) then
    -- Tuần tự hoá: hai lệnh hạ hai admin khác nhau chạy song song không được cùng lọt.
    perform pg_advisory_xact_lock(hashtext('studyvault.last_admin'));
    v_last_admin := not public.has_other_active_admin(old.id);
    if v_last_admin then
      raise exception 'last_admin' using errcode = 'P0001',
        hint = 'Phong admin khác trước khi hạ, khoá hoặc xoá admin này.';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;


--
-- Name: prune_audit_logs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prune_audit_logs() RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_deleted int;
begin
  delete from public.audit_logs where created_at < now() - public.audit_retention();
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;


--
-- Name: prune_exam_data(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prune_exam_data() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_rate int;
  v_guest int;
  v_account int;
begin
  delete from public.exam_rate where window_start < now() - interval '2 days';
  get diagnostics v_rate = row_count;
  delete from public.exam_sessions s
  where s.user_id is null
    and s.created_at < now() - make_interval(hours => (public.exam_limits() ->> 'guest_keep_h')::int);
  get diagnostics v_guest = row_count;
  delete from public.exam_sessions s
  where s.user_id is not null and s.submitted_at is null
    and s.created_at < now() - interval '30 days';
  get diagnostics v_account = row_count;
  return jsonb_build_object('rate', v_rate, 'guest', v_guest, 'account_open', v_account);
end;
$$;


--
-- Name: prune_import_runs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prune_import_runs() RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_deleted int;
  v_trimmed int;
begin
  delete from public.import_runs r
  using (select x.id,
                row_number() over (partition by x.item_id
                                   order by x.created_at desc, x.id desc) as rn,
                first_value(x.id) over (partition by x.item_id
                                        order by (x.undone_at is null) desc, x.created_at desc,
                                                 x.id desc) as keep
         from public.import_runs x) as k
  where r.id = k.id and k.rn > 20 and r.id <> k.keep;
  get diagnostics v_deleted = row_count;

  update public.import_runs r
  set snapshot = null, undoable = false
  where r.snapshot is not null and r.created_at < now() - interval '90 days';
  get diagnostics v_trimmed = row_count;

  return jsonb_build_object('deleted', v_deleted, 'trimmed', v_trimmed);
end;
$$;


--
-- Name: prune_job_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prune_job_log() RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_deleted int;
begin
  delete from cron.job_run_details d
  where coalesce(d.end_time, d.start_time) < now() - interval '7 days'
    and d.runid not in (
      select max(x.runid)
      from cron.job_run_details x
      join cron.job j on j.jobid = x.jobid
      group by x.jobid
    );
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;


--
-- Name: prune_view_stats(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prune_view_stats() RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_today date := (now() at time zone 'utc')::date;
  -- Mã băm: giữ hôm nay và hôm qua (ngày UTC).
  v_cut date := v_today - 1;
  v_salts int;
  v_seen int;
  v_ip int;
  v_daily int;
begin
  delete from public.view_salts where day < v_today;
  get diagnostics v_salts = row_count;
  delete from public.view_seen where day < v_cut;
  get diagnostics v_seen = row_count;
  delete from public.view_ip_day where day < v_cut;
  get diagnostics v_ip = row_count;
  delete from public.space_view_daily where day < v_today - 400;
  get diagnostics v_daily = row_count;
  return jsonb_build_object('salts', v_salts, 'seen', v_seen, 'ip', v_ip, 'daily', v_daily);
end;
$$;


--
-- Name: publish_space(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.publish_space(p_space_id uuid, p_publish boolean) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_status text;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  -- check_space_row chặn xuất bản không gian 'password' chưa có mật khẩu.
  update public.spaces
  set status = case when p_publish then 'published' else 'draft' end
  where id = p_space_id
  returning status into v_status;
  if v_status is null then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  return v_status;
end;
$$;


--
-- Name: purge_expired_trash(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purge_expired_trash() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_spaces int := 0;
  v_items int := 0;
begin
  for v_id in
    select s.id from public.spaces s
    where s.deleted_at is not null and s.deleted_at < now() - public.trash_retention()
  loop
    perform public.trash_purge_space_core(v_id);
    v_spaces := v_spaces + 1;
  end loop;
  for v_id in
    select i.id from public.items i
    where i.deleted_at is not null and i.deleted_at < now() - public.trash_retention()
  loop
    perform public.trash_purge_item_core(v_id);
    v_items := v_items + 1;
  end loop;
  return jsonb_build_object('spaces', v_spaces, 'items', v_items);
end;
$$;


--
-- Name: purge_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purge_item(p_item_id uuid) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_item public.items%rowtype;
begin
  select * into v_item from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_item.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Khoá dòng không gian (FOR SHARE): trash_space chạy song song không lọt giữa kiểm tra và xoá.
  perform 1 from public.spaces s where s.id = v_item.space_id for share;
  if not public.space_live(v_item.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  select * into v_item from public.items i where i.id = p_item_id for update;
  if v_item.deleted_at is null then
    raise exception 'not_in_trash' using errcode = 'P0001';
  end if;
  return public.trash_purge_item_core(p_item_id);
end;
$$;


--
-- Name: purge_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purge_space(p_space_id uuid) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_deleted timestamptz;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.deleted_at into v_deleted from public.spaces s where s.id = p_space_id for update;
  if v_deleted is null then
    raise exception 'not_in_trash' using errcode = 'P0001';
  end if;
  return public.trash_purge_space_core(p_space_id);
end;
$$;


--
-- Name: question_options_text(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.question_options_text(p_options jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE COST 1000 PARALLEL SAFE
    SET search_path TO ''
    AS $$
  select coalesce(string_agg(a.e ->> 'md', ' ' order by a.o), '')
  from jsonb_array_elements(case when jsonb_typeof(p_options) = 'array' then p_options
                                 else '[]'::jsonb end) with ordinality as a(e, o)
  where jsonb_typeof(a.e) = 'object';
$$;


--
-- Name: question_stats_srs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.question_stats_srs() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_dc int := new.correct - case when tg_op = 'UPDATE' then old.correct else 0 end;
  v_dw int := new.wrong - case when tg_op = 'UPDATE' then old.wrong else 0 end;
begin
  if v_dw > 0 then
    new.srs_reps := 0;
    new.srs_interval_days := 1;
    new.srs_ease := greatest(round(new.srs_ease::numeric - 0.2, 2), 1.3)::real;
    new.due_at := now() + interval '10 minutes';
  elsif v_dc > 0
        and (tg_op = 'INSERT' or old.due_at is null or now() >= old.due_at) then
    new.srs_reps := new.srs_reps + 1;
    new.srs_interval_days := case
      when new.srs_reps = 1 then 1
      when new.srs_reps = 2 then 6
      else least(3650,
                 ceil(greatest(new.srs_interval_days, 1) * least(greatest(new.srs_ease::numeric, 1.3), 3.0)))::int
    end;
    new.due_at := now() + make_interval(days => new.srs_interval_days);
  end if;
  return new;
end;
$$;


--
-- Name: questions_sync_asset_refs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.questions_sync_asset_refs() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'UPDATE' then
    delete from public.question_asset_refs r
    using new_rows n
    join old_rows o on o.id = n.id
    where r.question_id = n.id
      and (n.stem_md is distinct from o.stem_md
           or n.options is distinct from o.options
           or n.explanation_md is distinct from o.explanation_md
           or n.quiz_id is distinct from o.quiz_id);
    insert into public.question_asset_refs (question_id, quiz_id, name, part)
    select n.id, n.quiz_id, u.name, u.part
    from new_rows n
    join old_rows o on o.id = n.id
    cross join lateral (
      select unnest(public.markdown_asset_refs(n.stem_md)) as name, 'stem' as part
      union
      select unnest(public.markdown_asset_refs(
               (select string_agg(a.e ->> 'md', chr(10)) from jsonb_array_elements(n.options) as a(e)))),
             'option'
      union
      select unnest(public.markdown_asset_refs(n.explanation_md)), 'explanation'
    ) as u
    where n.stem_md is distinct from o.stem_md
       or n.options is distinct from o.options
       or n.explanation_md is distinct from o.explanation_md
       or n.quiz_id is distinct from o.quiz_id
    on conflict do nothing;
  else
    insert into public.question_asset_refs (question_id, quiz_id, name, part)
    select n.id, n.quiz_id, u.name, u.part
    from new_rows n
    cross join lateral (
      select unnest(public.markdown_asset_refs(n.stem_md)) as name, 'stem' as part
      union
      select unnest(public.markdown_asset_refs(
               (select string_agg(a.e ->> 'md', chr(10)) from jsonb_array_elements(n.options) as a(e)))),
             'option'
      union
      select unnest(public.markdown_asset_refs(n.explanation_md)), 'explanation'
    ) as u
    on conflict do nothing;
  end if;
  return null;
end;
$$;


--
-- Name: quiz_allows(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_allows(p_quiz_id uuid, p_mode text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((select p_mode = any (public.quiz_modes(q.settings))
                   from public.quizzes q where q.item_id = p_quiz_id), false);
$$;


--
-- Name: quiz_asset_allowed(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_asset_allowed(p_item_id uuid, p_name text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case
    when not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'quiz') then true
    when not public.quiz_is_secret(p_item_id) then true
    when public.can_edit_item(p_item_id) then true
    when p_name is null then false
    when exists (select 1 from public.question_asset_refs r
                 where r.quiz_id = p_item_id and r.name = p_name and r.part in ('stem', 'option'))
      then true
    when public.is_account() and public.quiz_reveal(p_item_id) and exists (
           select 1
           from public.question_asset_refs r
           join public.exam_sessions s
             on s.quiz_id = p_item_id
            and s.user_id = auth.uid()
            and s.submitted_at is not null
            and s.results @> jsonb_build_array(jsonb_build_object('q', r.question_id))
           where r.quiz_id = p_item_id and r.name = p_name and r.part = 'explanation')
      then true
    else false
  end;
$$;


--
-- Name: quiz_asset_names(uuid, text[], uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_asset_names(p_quiz_id uuid, p_parts text[], p_question_ids uuid[] DEFAULT NULL::uuid[]) RETURNS text[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(distinct r.name), '{}')
  from public.question_asset_refs r
  where r.quiz_id = p_quiz_id
    and r.part = any (p_parts)
    and (p_question_ids is null or r.question_id = any (p_question_ids));
$$;


--
-- Name: quiz_assets_json(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_assets_json(p_quiz_id uuid, p_names text[]) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', a.name, 'storage_path', a.storage_path, 'mime', a.mime,
           'width', a.width, 'height', a.height)
         order by a.name), '[]'::jsonb)
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = p_quiz_id
    and cardinality(p_names) > 0
    and a.name = any (p_names)
    and (a.item_id is null or a.item_id = p_quiz_id
         or (public.can_view_item(a.item_id) and public.quiz_asset_allowed(a.item_id, a.name)));
$$;


--
-- Name: quiz_fixed_time_s(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_fixed_time_s(p_quiz_id uuid) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case when (q.settings ->> 'timeLocked')::boolean
              then (q.settings ->> 'defaultTimeMin')::int * 60 end
  from public.quizzes q where q.item_id = p_quiz_id;
$$;


--
-- Name: quiz_guard(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_guard(p_item_id uuid, p_edit boolean) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.item_live(p_item_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
    perform 1 from public.quizzes q where q.item_id = p_item_id for update;
  end if;
end;
$$;


--
-- Name: quiz_guest_allowed(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_guest_allowed(p_quiz_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((
    select case
      when jsonb_typeof(q.settings -> 'examAccountsOnly') = 'boolean'
        then not (q.settings ->> 'examAccountsOnly')::boolean
      else 'practice' = any (public.quiz_modes(q.settings))
    end
    from public.quizzes q where q.item_id = p_quiz_id), false);
$$;


--
-- Name: quiz_is_secret(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_is_secret(p_quiz_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select not public.quiz_allows(p_quiz_id, 'practice');
$$;


--
-- Name: quiz_modes(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_modes(p_settings jsonb) RETURNS text[]
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case
    when jsonb_typeof(p_settings -> 'modes') = 'array' and jsonb_array_length(p_settings -> 'modes') > 0
      then array(select m.e from jsonb_array_elements_text(p_settings -> 'modes') as m(e))
    else array['practice', 'exam']
  end;
$$;


--
-- Name: quiz_object_allowed(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_object_allowed(p_item_id uuid, p_path text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case
    when not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'quiz') then true
    when exists (select 1 from public.item_files f
                 where f.item_id = p_item_id and f.storage_path = p_path) then true
    else coalesce(
      (select public.quiz_asset_allowed(p_item_id, a.name) from public.assets a
       where a.storage_path = p_path and a.item_id = p_item_id),
      public.quiz_asset_allowed(p_item_id, null))
  end;
$$;


--
-- Name: quiz_of_questions(uuid[], boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_of_questions(p_ids uuid[], p_strict boolean) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_quizzes uuid[];
  v_quiz uuid;
begin
  select array_agg(distinct x.quiz_id) into v_quizzes
  from public.questions x where x.id = any (p_ids);
  if v_quizzes is null then
    if p_strict and coalesce(cardinality(p_ids), 0) > 0 then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    return null;
  end if;
  foreach v_quiz in array v_quizzes loop
    perform public.quiz_guard(v_quiz, true);
  end loop;
  if cardinality(v_quizzes) > 1
     or (p_strict and exists (select 1 from unnest(p_ids) as i(id)
                              where not exists (select 1 from public.questions x where x.id = i.id))) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  return v_quizzes[1];
end;
$$;


--
-- Name: quiz_paper_json(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_paper_json(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select (select jsonb_build_object(
                   'storage_path', f.storage_path, 'original_name', f.original_name,
                   'size_bytes', f.size_bytes, 'page_count', f.page_count,
                   'allow_download', f.allow_download)
          from public.item_files f where f.item_id = p_quiz_id);
$$;


--
-- Name: quiz_payload(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_payload(p_item_id uuid, p_mode text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_full boolean := p_mode in ('practice', 'edit');
  v_flags boolean := p_mode = 'edit';
  v_result jsonb;
begin
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', v_full,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title, 'description', s.description,
               'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'answer', case when v_full then x.answer end,
               'explanation_md', case when v_full then x.explanation_md end,
               'has_explanation', x.explanation_md is not null,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', case when v_flags then to_jsonb(x.flags) else '[]'::jsonb end)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb),
    'assets', public.quiz_assets_json(q.item_id, public.quiz_asset_names(q.item_id,
                case when v_full then array['stem', 'option', 'explanation']
                     else array['stem', 'option'] end)),
    'paper', public.quiz_paper_json(q.item_id)
  ) into v_result
  from public.quizzes q
  where q.item_id = p_item_id;
  return v_result;
end;
$$;


--
-- Name: quiz_reveal(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_reveal(p_quiz_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((select (q.settings ->> 'showExplanationInExam')::boolean
                   from public.quizzes q where q.item_id = p_quiz_id), false);
$$;


--
-- Name: quiz_section_key(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_section_key(p_quiz_id uuid, p_title text) RETURNS text
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  v_base text;
  v_key text;
  v_i int := 1;
begin
  v_base := lower(translate(
    regexp_replace(normalize(coalesce(p_title, ''), NFD), '[\u0300-\u036f]', '', 'g'),
    'đĐ', 'dd'));
  v_base := btrim(regexp_replace(v_base, '[^a-z0-9]+', '-', 'g'), '-');
  v_base := rtrim(left(v_base, 28), '-');
  if v_base = '' then
    v_base := 'phan';
  end if;
  v_key := v_base;
  while exists (select 1 from public.quiz_sections s where s.quiz_id = p_quiz_id and s.key = v_key) loop
    v_i := v_i + 1;
    v_key := v_base || '-' || v_i;
  end loop;
  return v_key;
end;
$$;


--
-- Name: quiz_settings_clean(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_settings_clean(p_settings jsonb) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $_$
declare
  v_key text;
  v_value jsonb;
begin
  if jsonb_typeof(p_settings) is distinct from 'object' then
    raise exception 'invalid_settings' using errcode = 'P0001', detail = 'not_object';
  end if;
  for v_key, v_value in select e.key, e.value from jsonb_each(p_settings) as e loop
    if v_key = 'modes' then
      if jsonb_typeof(v_value) <> 'array' then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
      if jsonb_array_length(v_value) = 0
         or exists (select 1 from jsonb_array_elements(v_value) as m(e)
                    where m.e not in ('"practice"'::jsonb, '"exam"'::jsonb))
         or jsonb_array_length(v_value)
              <> (select count(distinct m.e) from jsonb_array_elements(v_value) as m(e)) then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
    elsif v_key in ('defaultTimeMin', 'defaultCount') then
      if jsonb_typeof(v_value) <> 'null' then
        if jsonb_typeof(v_value) <> 'number' or (v_value #>> '{}') !~ '^[0-9]{1,4}$' then
          raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
        end if;
        if (v_value #>> '{}')::int
             not between 1 and (case when v_key = 'defaultTimeMin' then 600 else 2000 end) then
          raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
        end if;
      end if;
    elsif v_key = 'examAccountsOnly' and jsonb_typeof(v_value) = 'null' then
      p_settings := p_settings - 'examAccountsOnly';
    elsif v_key in ('showExplanationInExam', 'examAccountsOnly', 'openBank', 'timeLocked') then
      if jsonb_typeof(v_value) <> 'boolean' then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
    else
      raise exception 'invalid_settings' using errcode = 'P0001', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  return p_settings;
end;
$_$;


--
-- Name: quiz_setup_json(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_setup_json(p_item_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', false,
    'paper_hidden', true,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title, 'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'sort_order', x.sort_order)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb),
    'has_paper', exists (select 1 from public.item_files f where f.item_id = q.item_id),
    'paper_pages', (select f.page_count from public.item_files f where f.item_id = q.item_id))
  from public.quizzes q
  where q.item_id = p_item_id;
$$;


--
-- Name: quiz_stats(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_stats(p_quiz_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_takers jsonb := '[]'::jsonb;
  v_top jsonb;
begin
  perform public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_quiz_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if public.is_admin() then
    with ua as (
      select a.user_id,
             count(*) filter (where a.finished_at is not null)::int as attempts,
             max(public.progress_score_pct(a.correct, a.total))
               filter (where a.finished_at is not null) as best,
             max(a.finished_at) as last_finished,
             max(a.updated_at) as last_upd
      from public.attempts a where a.quiz_id = p_quiz_id group by a.user_id
    ),
    ul as (
      select distinct on (a.user_id) a.user_id,
             public.progress_score_pct(a.correct, a.total) as pct
      from public.attempts a
      where a.quiz_id = p_quiz_id and a.finished_at is not null
      order by a.user_id, a.finished_at desc, a.created_at desc
    ),
    us as (
      select s.user_id,
             count(*) filter (where s.wrong > 0 and s.last_ok = false)::int as wrong_remaining,
             max(s.updated_at) as last_upd,
             bool_or(s.seen > 0) as any_seen
      from public.question_stats s where s.quiz_id = p_quiz_id group by s.user_id
    ),
    t as (
      select p.id as user_id, p.display_name, p.email, coalesce(ua.attempts, 0) as attempts,
             ul.pct as last_pct, ua.best, ua.last_finished,
             greatest(ua.last_upd, us.last_upd) as last_activity,
             coalesce(us.wrong_remaining, 0) as wrong_remaining
      from public.profiles p
      left join ua on ua.user_id = p.id
      left join ul on ul.user_id = p.id
      left join us on us.user_id = p.id
      where ua.user_id is not null or coalesce(us.any_seen, false)
      order by last_activity desc
      limit 500
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'user_id', t.user_id, 'display_name', t.display_name, 'email', t.email,
             'attempts', t.attempts, 'last_score_pct', t.last_pct, 'best_score_pct', t.best,
             'last_finished_at', t.last_finished, 'last_activity_at', t.last_activity,
             'wrong_remaining', t.wrong_remaining)
           order by t.last_activity desc), '[]'::jsonb)
    into v_takers
    from t;
  end if;

  if public.quiz_is_secret(p_quiz_id) then
    select coalesce(jsonb_agg(jsonb_build_object(
             'question_id', w.question_id, 'section_id', w.section_id, 'number', w.number,
             'stem_md', w.stem_md, 'wrong', w.wrong, 'seen', w.seen,
             'users_wrong_remaining', 0)
           order by w.wrong desc, w.seen desc, w.number), '[]'::jsonb)
    into v_top
    from (
      select x.id as question_id, x.section_id, x.number, left(x.stem_md, 200) as stem_md,
             e.wrong, e.seen
      from (
        select (r.e ->> 'q')::uuid as q,
               count(*) filter (where r.e -> 'ok' = 'false'::jsonb)::int as wrong,
               count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) <> 'null'::jsonb)::int
                 as seen
        from public.exam_sessions es
        cross join lateral jsonb_array_elements(es.results) as r(e)
        where es.quiz_id = p_quiz_id and es.submitted_at is not null
        group by 1
      ) as e
      join public.questions x on x.id = e.q and x.quiz_id = p_quiz_id
      where e.wrong > 0
      order by e.wrong desc, e.seen desc, x.number
      limit 20
    ) as w;
  else
    select coalesce(jsonb_agg(jsonb_build_object(
             'question_id', w.question_id, 'section_id', w.section_id, 'number', w.number,
             'stem_md', w.stem_md, 'wrong', w.wrong, 'seen', w.seen,
             'users_wrong_remaining', w.users_wrong_remaining)
           order by w.wrong desc, w.seen desc, w.number), '[]'::jsonb)
    into v_top
    from (
      select s.question_id, x.section_id, x.number, left(x.stem_md, 200) as stem_md,
             sum(s.wrong)::int as wrong, sum(s.seen)::int as seen,
             count(*) filter (where s.wrong > 0 and s.last_ok = false)::int
               as users_wrong_remaining
      from public.question_stats s
      join public.questions x on x.id = s.question_id
      where s.quiz_id = p_quiz_id
      group by s.question_id, x.section_id, x.number, x.stem_md
      having sum(s.wrong) > 0
      order by sum(s.wrong) desc, sum(s.seen) desc, x.number
      limit 20
    ) as w;
  end if;

  return jsonb_build_object(
    'quiz_id', p_quiz_id,
    'attempts', (select count(*)::int from public.attempts a
                 where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'users', (select count(distinct a.user_id)::int from public.attempts a
              where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'avg_score_pct', (select round(avg(public.progress_score_pct(a.correct, a.total)))::int
                      from public.attempts a
                      where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'top_wrong', v_top,
    'takers', v_takers,
    -- Lượt thi chấm ở server (cả khách, nhưng phiên khách chỉ còn 12 giờ) nộp quá giờ / làm
    -- offline không kiểm được giờ.
    'exam_flags', (select jsonb_build_object(
                     'submitted', count(*)::int,
                     'late', count(*) filter (where es.late)::int,
                     'time_unverified', count(*) filter (where es.time_unverified)::int)
                   from public.exam_sessions es
                   where es.quiz_id = p_quiz_id and es.submitted_at is not null));
end;
$$;


--
-- Name: quiz_text_array(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.quiz_text_array(p_value jsonb) RETURNS text[]
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    return '{}';
  end if;
  if jsonb_typeof(p_value) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'text_array';
  end if;
  if exists (select 1 from jsonb_array_elements(p_value) as a(e) where jsonb_typeof(a.e) <> 'string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'text_array';
  end if;
  return array(select a.e from jsonb_array_elements_text(p_value) with ordinality as a(e, o)
               order by a.o);
end;
$$;


--
-- Name: readable_content_objects(text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.readable_content_objects(p_paths text[]) RETURNS text[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(p), '{}')
  from (select distinct p from unnest(p_paths[1:200]) p) x
  where public.can_read_content_object(p);
$$;


--
-- Name: readable_exam_assets(uuid, text, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.exam_sessions;
  v_names text[];
  v_result text[];
  v_paper text;
begin
  if p_session_id is null or p_paths is null or cardinality(p_paths) = 0 then
    return '{}';
  end if;
  begin
    s := public.exam_session_for(p_session_id, p_secret, false);
  exception when sqlstate 'P0001' then
    return '{}';
  end;
  -- exam_revealed_ids rỗng khi chưa nộp / công tắc tắt.
  v_names := public.quiz_asset_names(s.quiz_id, array['stem', 'option'], s.question_ids)
             || public.quiz_asset_names(s.quiz_id, array['explanation'],
                                        public.exam_revealed_ids(s.id));
  select coalesce(array_agg(distinct a.storage_path), '{}') into v_result
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = s.quiz_id
    and a.name = any (v_names)
    and a.storage_path = any (p_paths[1:200])
    and (a.item_id = s.quiz_id
         or (a.item_id is null and public.can_view_space(a.space_id))
         or (a.item_id is not null and public.can_read_content_object(a.storage_path)));
  select f.storage_path into v_paper
  from public.item_files f
  where f.item_id = s.quiz_id and f.storage_path = any (p_paths[1:200]);
  if v_paper is not null and v_paper <> all (v_result) then
    v_result := v_result || v_paper;
  end if;
  return v_result;
end;
$$;


--
-- Name: record_view(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.record_view(p_space_id uuid, p_item_id uuid DEFAULT NULL::uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_day date := (now() at time zone 'utc')::date;
  v_key uuid := coalesce(p_item_id, public.view_space_key());
  v_headers jsonb := '{}'::jsonb;
  v_ua text;
  v_ip text;
  v_salt bytea;
  v_ip_hash bytea;
  v_hash bytea;
  v_n int;
  v_space_views int;
  v_new_visitor boolean;
begin
  if p_space_id is null then
    return;
  end if;
  if p_item_id is null then
    if not public.can_view_space(p_space_id) then
      return;
    end if;
  elsif not exists (select 1 from public.items i
                    where i.id = p_item_id and i.space_id = p_space_id)
        or not public.can_view_item(p_item_id) then
    return;
  end if;
  if public.can_edit_space(p_space_id) then
    return;
  end if;

  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
    if jsonb_typeof(v_headers) <> 'object' then
      v_headers := '{}'::jsonb;
    end if;
  exception when others then
    v_headers := '{}'::jsonb;
  end;
  v_ua := left(coalesce(v_headers ->> 'user-agent', ''), 512);
  if public.view_is_bot(v_ua) then
    return;
  end if;

  -- Trần của cả không gian trong ngày: chạm trần thì không ghi gì thêm.
  select d.views into v_space_views
  from public.space_view_daily d
  where d.space_id = p_space_id and d.item_key = public.view_space_key() and d.day = v_day;
  v_space_views := coalesce(v_space_views, 0);
  if v_space_views >= public.view_space_day_cap() then
    return;
  end if;

  v_ip := public.view_client_ip(v_headers);
  if v_ip is null then
    -- Không biết IP: chỉ cộng lượt xem (không người xem duy nhất, không chống trùng được), và chỉ
    -- khi không gian còn dưới trần lượt xem không IP. Trang tình trạng cảnh báo.
    perform public.ops_touch('views.no_ip');
    if v_space_views >= public.view_no_ip_cap() then
      return;
    end if;
    perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1, 0);
    if p_item_id is not null then
      perform public.view_bump(p_space_id, p_item_id, v_day, 1, 0);
    end if;
    return;
  end if;
  perform public.ops_touch('views.ip');

  -- Muối của hôm nay: tạo lần đầu cần tới (hai UUID v4 = 244 bit ngẫu nhiên).
  insert into public.view_salts (day, salt)
  values (v_day, decode(replace(pg_catalog.gen_random_uuid()::text, '-', '')
                        || replace(pg_catalog.gen_random_uuid()::text, '-', ''), 'hex'))
  on conflict (day) do nothing;
  select s.salt into v_salt from public.view_salts s where s.day = v_day;

  -- Trần theo IP: đếm cặp (người xem, trang) mới, kiểm trước khi ghi view_seen (đổi UA mỗi lần là
  -- người xem mới nên vẫn tính vào trần).
  v_ip_hash := pg_catalog.sha256(v_salt || convert_to(v_ip, 'UTF8'));
  -- Khoá theo IP tới cuối giao dịch: các beacon đồng thời của cùng một IP xếp hàng, nên kiểm trần
  -- rồi mới ghi không bị vượt (IP khác nhau không chờ nhau).
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('record_view:' || encode(v_ip_hash, 'hex'), 0));
  select d.n into v_n from public.view_ip_day d where d.day = v_day and d.ip_hash = v_ip_hash;
  if coalesce(v_n, 0) >= public.view_ip_cap() then
    return;
  end if;

  v_hash := pg_catalog.sha256(v_salt || convert_to(
    v_ip || chr(10) || v_ua || chr(10) || p_space_id::text, 'UTF8'));
  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, v_key)
  on conflict do nothing;
  if not found then
    return;  -- người này đã được đếm cho trang này hôm nay: không tốn lượt của IP
  end if;

  insert into public.view_ip_day as d (day, ip_hash, n)
  values (v_day, v_ip_hash, 1)
  on conflict (day, ip_hash) do update set n = d.n + 1;

  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, public.view_visitor_key())
  on conflict do nothing;
  v_new_visitor := found;

  perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1,
                           case when v_new_visitor then 1 else 0 end);
  if p_item_id is not null then
    perform public.view_bump(p_space_id, p_item_id, v_day, 1, 1);
  end if;
exception when others then
  return;
end;
$$;


--
-- Name: FUNCTION record_view(p_space_id uuid, p_item_id uuid); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.record_view(p_space_id uuid, p_item_id uuid) IS 'Beacon lượt xem không cookie (P6-24, D-47). Không bao giờ báo lỗi; chỉ đếm người xem được, không phải người sửa, không phải bot.';


--
-- Name: refresh_quiz_counts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.refresh_quiz_counts() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' then
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select n.quiz_id from new_rows n);
  elsif tg_op = 'DELETE' then
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select o.quiz_id from old_rows o);
  else
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select n.quiz_id from new_rows n union select o.quiz_id from old_rows o);
  end if;
  return null;
end;
$$;


--
-- Name: register_asset(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_asset(p_space_id uuid, p_asset jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_key text;
  v_item uuid;
  v_row public.assets;
  v_constraint text;
begin
  if p_space_id is null or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_asset) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_asset) loop
    if v_key not in ('name', 'storage_path', 'mime', 'size_bytes', 'item_id', 'width', 'height',
                     'sha256') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  if jsonb_typeof(p_asset -> 'name') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if jsonb_typeof(p_asset -> 'storage_path') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_asset -> 'mime') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_asset -> 'size_bytes') is distinct from 'number'
     or (p_asset ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') = 'string' then
    v_item := public.path_uuid(p_asset ->> 'item_id');
    if v_item is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
    end if;
    if exists (select 1 from public.items i where i.id = v_item and i.deleted_at is not null) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if jsonb_typeof(p_asset -> 'width') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'width') = 'number' and (p_asset ->> 'width') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'width';
  end if;
  if jsonb_typeof(p_asset -> 'height') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'height') = 'number' and (p_asset ->> 'height') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'height';
  end if;
  if jsonb_typeof(p_asset -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;

  if exists (select 1 from public.assets a
             where a.space_id = p_space_id and a.name = p_asset ->> 'name') then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;

  begin
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (p_space_id, v_item, p_asset ->> 'name', p_asset ->> 'storage_path',
            p_asset ->> 'mime', (p_asset ->> 'size_bytes')::bigint, (p_asset ->> 'width')::int,
            (p_asset ->> 'height')::int, p_asset ->> 'sha256')
    returning * into v_row;
  exception when unique_violation then
    -- Gửi song song cùng tên, hoặc đăng ký lại cùng một đường dẫn.
    get stacked diagnostics v_constraint = constraint_name;
    if v_constraint like '%storage_path%' then
      raise exception 'asset_path_taken' using errcode = 'P0001';
    end if;
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;

  return to_jsonb(v_row);
end;
$_$;


--
-- Name: remove_quiz_paper(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.remove_quiz_paper(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_type text;
  v_prev text;
begin
  if p_item_id is null or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type is distinct from 'quiz' then
    raise exception 'item_type_mismatch' using errcode = 'P0001';
  end if;
  delete from public.item_files f where f.item_id = p_item_id returning f.storage_path into v_prev;
  return jsonb_build_object('previous_path', v_prev);
end;
$$;


--
-- Name: remove_space_member(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.remove_space_member(p_space_id uuid, p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is not null) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.owner_id = p_user_id) then
    raise exception 'owner_implicit' using errcode = 'P0001';
  end if;
  delete from public.space_members where space_id = p_space_id and user_id = p_user_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
end;
$$;


--
-- Name: rename_asset(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rename_asset(p_asset_id uuid, p_name text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_old public.assets;
begin
  select * into v_old from public.assets a where a.id = p_asset_id;
  if v_old.id is null or not public.can_view_asset(v_old.space_id, v_old.item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_old.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_old.space_id)
     or (v_old.item_id is not null and not public.item_live(v_old.item_id)) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if p_name is null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if exists (select 1 from public.assets a
             where a.space_id = v_old.space_id and a.name = p_name and a.id <> p_asset_id) then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;
  begin
    update public.assets a set name = p_name where a.id = p_asset_id;
  exception when unique_violation then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;
  return jsonb_build_object('id', p_asset_id, 'name', p_name, 'old_name', v_old.name);
end;
$$;


--
-- Name: reorder_items(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reorder_items(p_space_id uuid, p_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x) from unnest(p_ids) x)
     or exists (select 1 from unnest(p_ids) x
                where not exists (select 1 from public.items i
                                  where i.id = x and i.space_id = p_space_id
                                    and i.deleted_at is null))
     or cardinality(p_ids) <> (select count(*) from public.items i
                               where i.space_id = p_space_id and i.deleted_at is null) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.items i set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where i.id = x.id and i.space_id = p_space_id;
end;
$$;


--
-- Name: reorder_questions(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reorder_questions(p_section_id uuid, p_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x.id) from unnest(p_ids) as x(id))
     or exists (select 1 from unnest(p_ids) as x(id)
                where not exists (select 1 from public.questions q
                                  where q.id = x.id and q.section_id = p_section_id))
     or coalesce(cardinality(p_ids), 0) <> (select count(*) from public.questions q
                                            where q.section_id = p_section_id) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.questions q set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where q.id = x.id and q.section_id = p_section_id;
end;
$$;


--
-- Name: reorder_sections(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reorder_sections(p_item_id uuid, p_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.quiz_guard(p_item_id, true);
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x.id) from unnest(p_ids) as x(id))
     or exists (select 1 from unnest(p_ids) as x(id)
                where not exists (select 1 from public.quiz_sections s
                                  where s.id = x.id and s.quiz_id = p_item_id))
     or coalesce(cardinality(p_ids), 0) <> (select count(*) from public.quiz_sections s
                                            where s.quiz_id = p_item_id) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.quiz_sections s set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where s.id = x.id and s.quiz_id = p_item_id;
end;
$$;


--
-- Name: reorder_spaces(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reorder_spaces(p_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x) from unnest(p_ids) x) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.spaces s set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where s.id = x.id;
end;
$$;


--
-- Name: request_backup(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.request_backup() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v public.backup_requests;
  v_wait int;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select * into v from public.backup_requests b
  where b.status in ('pending', 'running')
  order by b.requested_at
  limit 1;
  if found then
    return public.backup_row(v);
  end if;

  select ceil(extract(epoch from (max(b.requested_at) + interval '5 minutes' - now())))::int
    into v_wait
  from public.backup_requests b
  where b.requested_at > now() - interval '5 minutes';
  if v_wait is not null and v_wait > 0 then
    raise exception 'rate_limited' using errcode = 'P0001', detail = v_wait::text;
  end if;

  begin
    insert into public.backup_requests (requested_by) values (auth.uid()) returning * into v;
  exception when unique_violation then
    -- Hai lần bấm cùng lúc: lần sau nhận lại yêu cầu của lần trước.
    select * into v from public.backup_requests b
    where b.status in ('pending', 'running')
    limit 1;
  end;
  return public.backup_row(v);
end;
$$;


--
-- Name: reset_my_wrong(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reset_my_wrong(p_quiz_id uuid DEFAULT NULL::uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_n int;
begin
  v_uid := public.progress_require_account();
  update public.question_stats s
  set last_ok = null
  where s.user_id = v_uid and s.last_ok = false
    and (p_quiz_id is null or s.quiz_id = p_quiz_id);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: restore_admin_ok(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_admin_ok(p_user uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.profiles p
    where p.id = p_user and p.role = 'admin' and not p.disabled
  );
$$;


--
-- Name: restore_claim(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_claim() RETURNS TABLE(id bigint, object_key text, admin_email text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.restore_sweep();
  -- Người yêu cầu bị khoá / hạ quyền sau khi nhập mã thì không chạy.
  update public.restore_requests r
  set status = 'failed', finished_at = now(), error = 'forbidden'
  where r.status = 'pending' and not public.restore_admin_ok(r.requested_by);

  return query
  update public.restore_requests r
  set status = 'running', started_at = now()
  where r.status = 'pending'
  returning r.id, r.object_key, r.admin_email;
end;
$$;


--
-- Name: restore_code_cancel(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_code_cancel(p_id bigint) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update public.restore_requests
  set status = 'failed', code_hash = null, finished_at = now(), error = 'email_failed'
  where id = p_id and status = 'code_sent';
$$;


--
-- Name: restore_code_confirm(bigint, uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_code_confirm(p_id bigint, p_user uuid, p_email text, p_code_hash text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v public.restore_requests;
  c_max constant int := 5;
begin
  perform pg_advisory_xact_lock(hashtext('studyvault.restore'));
  if not public.restore_admin_ok(p_user) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.restore_sweep();

  select * into v from public.restore_requests r
  where r.id = p_id and r.requested_by = p_user and r.admin_email = lower(p_email)
  for update;
  if not found or v.status <> 'code_sent' then
    return jsonb_build_object('ok', false, 'error', 'code_expired');
  end if;

  if v.code_hash is distinct from p_code_hash then
    update public.restore_requests
    set code_attempts = code_attempts + 1,
        status = case when code_attempts + 1 >= c_max then 'expired' else status end,
        code_hash = case when code_attempts + 1 >= c_max then null else code_hash end,
        finished_at = case when code_attempts + 1 >= c_max then now() end,
        error = case when code_attempts + 1 >= c_max then 'too_many_attempts' end
    where id = v.id
    returning * into v;
    if v.status = 'expired' then
      return jsonb_build_object('ok', false, 'error', 'code_expired');
    end if;
    return jsonb_build_object('ok', false, 'error', 'code_wrong',
      'attempts_left', c_max - v.code_attempts);
  end if;

  update public.restore_requests
  set status = 'pending', code_hash = null, confirmed_at = now()
  where id = v.id;
  return jsonb_build_object('ok', true);
end;
$$;


--
-- Name: restore_code_create(uuid, text, text, bigint, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_code_create(p_user uuid, p_email text, p_object_key text, p_size_bytes bigint, p_code_hash text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v public.restore_requests;
  v_wait int;
begin
  perform pg_advisory_xact_lock(hashtext('studyvault.restore'));
  if not public.restore_admin_ok(p_user) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.restore_sweep();
  if exists (select 1 from public.restore_requests r where r.status in ('pending', 'running')) then
    raise exception 'restore_in_progress' using errcode = 'P0001';
  end if;

  -- Thư gửi hỏng (error = email_failed) không bắt đợi 60 giây, nhưng vẫn tính vào trần mỗi giờ.
  select ceil(extract(epoch from (greatest(
           (select max(r.requested_at) + interval '60 seconds' from public.restore_requests r
            where r.error is distinct from 'email_failed'),
           (select r.requested_at + interval '1 hour' from public.restore_requests r
            order by r.requested_at desc offset 4 limit 1)
         ) - now())))::int
    into v_wait;
  if v_wait > 0 then
    raise exception 'rate_limited' using errcode = 'P0001', detail = v_wait::text;
  end if;

  -- Mã mới làm mã cũ hết hiệu lực.
  update public.restore_requests
  set status = 'expired', code_hash = null, finished_at = now()
  where status = 'code_sent';

  insert into public.restore_requests
    (requested_by, admin_email, object_key, size_bytes, code_hash, code_expires_at)
  values
    (p_user, lower(p_email), p_object_key, p_size_bytes, p_code_hash, now() + interval '10 minutes')
  returning * into v;
  return jsonb_build_object('id', v.id, 'expires_at', v.code_expires_at);
end;
$$;


--
-- Name: restore_finish(bigint, boolean, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_finish(p_id bigint, p_ok boolean, p_safety text, p_error text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update public.restore_requests
  set status = case when p_ok then 'done' else 'failed' end,
      finished_at = now(),
      safety_backup = left(p_safety, 120),
      error = case when p_ok then null else left(coalesce(p_error, 'error'), 500) end
  where id = p_id and status = 'running';
$$;


--
-- Name: restore_item(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_item(p_item_id uuid, p_new_slug text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_slug text := nullif(lower(btrim(coalesce(p_new_slug, ''))), '');
  v_row public.items%rowtype;
begin
  select * into v_row from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_row.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_row.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  perform set_config('studyvault.trash_rpc', 'on', true);
  update public.items
  set deleted_at = null, deleted_by = null, slug = coalesce(v_slug, slug)
  where id = p_item_id
  returning * into v_row;
  perform set_config('studyvault.trash_rpc', 'off', true);
  return jsonb_build_object('id', v_row.id, 'slug', v_row.slug, 'space_id', v_row.space_id);
end;
$$;


--
-- Name: restore_list(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_list(p_limit integer DEFAULT 5) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.restore_sweep();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', r.id, 'object_key', r.object_key, 'status', r.status, 'admin_email', r.admin_email,
      'requested_at', r.requested_at, 'started_at', r.started_at, 'finished_at', r.finished_at,
      'safety_backup', r.safety_backup, 'error', r.error) order by r.requested_at desc, r.id desc)
    from (
      select * from public.restore_requests
      where status in ('pending', 'running', 'done', 'failed')
      order by requested_at desc, id desc
      limit least(greatest(coalesce(p_limit, 5), 1), 50)
    ) r
  ), '[]'::jsonb);
end;
$$;


--
-- Name: restore_log(text, text, bigint, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_log(p_email text, p_key text, p_size_bytes bigint, p_safety text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update public.restore_requests
  set status = 'expired', code_hash = null, finished_at = now()
  where status in ('code_sent', 'pending', 'running');
  if p_key is null then
    return;
  end if;
  insert into public.restore_requests
    (requested_by, admin_email, object_key, size_bytes, status, started_at, finished_at, safety_backup)
  values (
    (select u.id from auth.users u join public.profiles p on p.id = u.id
     where lower(u.email) = lower(p_email) limit 1),
    coalesce(lower(p_email), 'ssh'), p_key, p_size_bytes, 'done', now(), now(), left(p_safety, 120));
end;
$$;


--
-- Name: restore_space(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_space(p_space_id uuid, p_new_slug text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_slug text := nullif(lower(btrim(coalesce(p_new_slug, ''))), '');
  v_row public.spaces%rowtype;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform set_config('studyvault.trash_rpc', 'on', true);
  update public.spaces
  set deleted_at = null, deleted_by = null, slug = coalesce(v_slug, slug)
  where id = p_space_id
  returning * into v_row;
  perform set_config('studyvault.trash_rpc', 'off', true);
  return jsonb_build_object('id', v_row.id, 'slug', v_row.slug);
end;
$$;


--
-- Name: restore_sweep(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.restore_sweep() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update public.restore_requests
  set status = case when status = 'code_sent' then 'expired' else 'failed' end,
      code_hash = null,
      finished_at = now(),
      error = case status when 'pending' then 'not_picked_up' when 'running' then 'timeout' end
  where (status = 'code_sent' and code_expires_at <= now())
     or (status = 'pending' and confirmed_at < now() - interval '15 minutes')
     or (status = 'running' and started_at < now() - interval '60 minutes');
$$;


--
-- Name: revoke_invite(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.revoke_invite(p_code text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  update public.invite_codes set revoked_at = now()
  where code = p_code and revoked_at is null;
end;
$$;


--
-- Name: save_lesson(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_lesson(p_item_id uuid, p_lesson jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_src jsonb;
  v_prev public.lessons;
  v_title text;
  v_summary text;
  v_space uuid;
  v_snapshot jsonb;
  v_bytes int;
  v_undoable boolean := true;
  v_result jsonb;
  v_clean jsonb;
  v_target timestamptz;
  v_meta jsonb;
  v_run uuid;
begin
  if jsonb_typeof(p_lesson) is distinct from 'object'
     or jsonb_typeof(p_lesson -> 'source') is distinct from 'object'
     or (p_lesson -> 'source' ->> 'via') is distinct from 'ai-paste' then
    return public.save_lesson_core(p_item_id, p_lesson);
  end if;
  v_src := p_lesson -> 'source';

  -- Quyền như core (not_found / forbidden), khoá dòng lessons.
  perform public.lesson_guard(p_item_id, true);
  select * into v_prev from public.lessons l where l.item_id = p_item_id;
  select i.title, i.summary, i.space_id into v_title, v_summary, v_space
  from public.items i where i.id = p_item_id;

  v_snapshot := jsonb_build_object(
    'body_md', v_prev.body_md, 'toc', v_prev.toc, 'reading_minutes', v_prev.reading_minutes,
    'tags', to_jsonb(v_prev.tags), 'layout', v_prev.layout, 'title', v_title,
    'summary', v_summary, 'source', v_prev.source, 'updated_at', v_prev.updated_at);
  v_bytes := octet_length(v_snapshot::text);
  if v_bytes > public.import_snapshot_max_bytes() then
    v_snapshot := null;
    v_undoable := false;
  end if;

  -- Lỗi của lõi (unknown_key, edit_conflict, invalid_lesson…) đi thẳng ra, không ghi lịch sử.
  v_result := public.save_lesson_core(p_item_id, p_lesson);

  v_clean := public.import_source_clean(v_src, array['ai-paste', 'file', 'legacy', 'editor']);
  if v_clean ? 'override' then
    update public.lessons l
    set source = coalesce(l.source, '{}'::jsonb) || jsonb_build_object('override', v_clean -> 'override')
    where l.item_id = p_item_id and l.source is not null;
  end if;
  select l.updated_at into v_target from public.lessons l where l.item_id = p_item_id;
  select jsonb_build_object('title', i.title, 'summary', i.summary) into v_meta
  from public.items i where i.id = p_item_id;

  insert into public.import_runs (item_id, space_id, kind, mode, actor_id, source, stats, snapshot,
                                  snapshot_bytes, undoable, base_updated_at, target_updated_at,
                                  target_meta, created_at)
  values (
    p_item_id, v_space, 'lesson', 'lesson',
    (select p.id from public.profiles p where p.id = auth.uid()),
    v_clean,
    jsonb_build_object('body_chars', (select char_length(l.body_md) from public.lessons l
                                      where l.item_id = p_item_id),
                       'toc', jsonb_array_length(v_result -> 'toc')),
    v_snapshot, v_bytes, v_undoable, v_prev.updated_at, v_target, v_meta, clock_timestamp())
  returning id into v_run;

  if jsonb_typeof(v_src -> 'returnRunId') = 'boolean' and (v_src ->> 'returnRunId')::boolean then
    return v_result || jsonb_build_object('run_id', v_run);
  end if;
  return v_result;
end;
$$;


--
-- Name: save_lesson_core(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_lesson_core(p_item_id uuid, p_lesson jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_key text;
  v_row public.lessons;
  v_base timestamptz;
  v_title text;
  v_summary text;
  v_src jsonb;
  v_source jsonb;
begin
  perform public.lesson_guard(p_item_id, true);
  if jsonb_typeof(p_lesson) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_lesson) loop
    if v_key not in ('body_md', 'toc', 'reading_minutes', 'layout', 'tags', 'title', 'summary',
                     'source', 'base_updated_at') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;

  select * into v_row from public.lessons l where l.item_id = p_item_id;

  if p_lesson ? 'base_updated_at' then
    if jsonb_typeof(p_lesson -> 'base_updated_at') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'base_updated_at';
    end if;
    begin
      v_base := (p_lesson ->> 'base_updated_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'base_updated_at';
    end;
    if v_base is distinct from v_row.updated_at then
      raise exception 'edit_conflict' using errcode = 'P0001';
    end if;
  end if;

  if p_lesson ? 'body_md' then
    if jsonb_typeof(p_lesson -> 'body_md') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'body_md';
    end if;
    if not (p_lesson ? 'toc' and p_lesson ? 'reading_minutes') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'toc';
    end if;
    v_row.body_md := p_lesson ->> 'body_md';
  end if;

  if p_lesson ? 'toc' then
    if jsonb_typeof(p_lesson -> 'toc') is distinct from 'array' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'toc';
    end if;
    v_row.toc := p_lesson -> 'toc';
  end if;

  if p_lesson ? 'reading_minutes' then
    if jsonb_typeof(p_lesson -> 'reading_minutes') is distinct from 'number'
       or (p_lesson ->> 'reading_minutes') !~ '^[0-9]{1,5}$' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'reading_minutes';
    end if;
    v_row.reading_minutes := (p_lesson ->> 'reading_minutes')::int;
  end if;

  if p_lesson ? 'layout' then
    if jsonb_typeof(p_lesson -> 'layout') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'layout';
    end if;
    v_row.layout := p_lesson ->> 'layout';
  end if;

  if p_lesson ? 'tags' then
    if jsonb_typeof(p_lesson -> 'tags') is distinct from 'array'
       or exists (select 1 from jsonb_array_elements(p_lesson -> 'tags') as a(e)
                  where jsonb_typeof(a.e) <> 'string') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'tags';
    end if;
    v_row.tags := array(select a.e from jsonb_array_elements_text(p_lesson -> 'tags')
                          with ordinality as a(e, o) order by a.o);
  end if;

  if p_lesson ? 'title' then
    v_title := btrim(p_lesson ->> 'title');
    if jsonb_typeof(p_lesson -> 'title') is distinct from 'string'
       or v_title = '' or char_length(v_title) > 200 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'title';
    end if;
  end if;

  if p_lesson ? 'summary' then
    if jsonb_typeof(p_lesson -> 'summary') not in ('string', 'null') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'summary';
    end if;
    v_summary := nullif(btrim(p_lesson ->> 'summary'), '');
    if char_length(v_summary) > 500 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'summary';
    end if;
  end if;

  if p_lesson ? 'source' then
    v_src := p_lesson -> 'source';
    if jsonb_typeof(v_src) = 'null' then
      v_row.source := null;
    elsif jsonb_typeof(v_src) = 'object' then
      v_source := jsonb_build_object('format', 'svlf', 'version', 1, 'importedAt', now());
      if v_src ->> 'via' in ('ai-paste', 'file', 'legacy', 'editor') then
        v_source := v_source || jsonb_build_object('via', v_src ->> 'via');
      end if;
      if jsonb_typeof(v_src -> 'template') = 'string'
         and (v_src ->> 'template') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
         and char_length(v_src ->> 'template') <= 40 then
        v_source := v_source || jsonb_build_object('template', v_src ->> 'template');
      end if;
      if jsonb_typeof(v_src -> 'templateVersion') = 'number'
         and (v_src ->> 'templateVersion') ~ '^[1-9][0-9]{0,3}$' then
        v_source := v_source
          || jsonb_build_object('templateVersion', (v_src ->> 'templateVersion')::int);
      end if;
      v_row.source := v_source;
    else
      raise exception 'invalid_input' using errcode = '22023', detail = 'source';
    end if;
  end if;

  -- Trigger check_lesson_row kiểm độ dài thân bài, layout, thẻ, toc (invalid_lesson).
  update public.lessons l
  set body_md = v_row.body_md,
      toc = v_row.toc,
      reading_minutes = v_row.reading_minutes,
      layout = v_row.layout,
      tags = v_row.tags,
      source = v_row.source
  where l.item_id = p_item_id
  returning * into v_row;

  if p_lesson ? 'title' or p_lesson ? 'summary' then
    update public.items i
    set title = coalesce(v_title, i.title),
        summary = case when p_lesson ? 'summary' then v_summary else i.summary end
    where i.id = p_item_id;
  end if;

  return jsonb_build_object(
    'item_id', v_row.item_id,
    'updated_at', v_row.updated_at,
    'toc', v_row.toc,
    'reading_minutes', v_row.reading_minutes,
    'tags', to_jsonb(v_row.tags));
end;
$_$;


--
-- Name: save_lesson_progress(uuid, jsonb, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_lesson_progress(p_item_id uuid, p_position jsonb, p_completed boolean DEFAULT NULL::boolean) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_uid uuid;
  v_pos jsonb := p_position;
  v_row public.lesson_progress;
begin
  v_uid := public.progress_require_account();

  if v_pos is not null and jsonb_typeof(v_pos) = 'null' then
    v_pos := null;
  end if;
  if v_pos is not null then
    if jsonb_typeof(v_pos) <> 'object' or octet_length(v_pos::text) > 1024 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'position';
    end if;
    if exists (select 1 from jsonb_object_keys(v_pos) as k(k)
               where k.k not in ('heading', 'ratio', 'page')) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'position';
    end if;
    if v_pos ? 'heading' then
      if jsonb_typeof(v_pos -> 'heading') <> 'string'
         or char_length(v_pos ->> 'heading') not between 1 and 200 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
    if v_pos ? 'ratio' then
      if jsonb_typeof(v_pos -> 'ratio') <> 'number' then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
      if (v_pos ->> 'ratio')::numeric not between 0 and 1 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
    if v_pos ? 'page' then
      if jsonb_typeof(v_pos -> 'page') <> 'number' or (v_pos ->> 'page') !~ '^[0-9]{1,6}$' then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
      if (v_pos ->> 'page')::int not between 1 and 100000 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
  end if;

  if not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'lesson')
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  insert into public.lesson_progress as lp (user_id, item_id, position, completed_at, updated_at)
  values (v_uid, p_item_id, coalesce(v_pos, '{}'::jsonb),
          case when p_completed then now() end, now())
  on conflict (user_id, item_id) do update
  set position = coalesce(v_pos, lp.position),
      completed_at = case p_completed when true then coalesce(lp.completed_at, now())
                                      when false then null
                                      else lp.completed_at end,
      updated_at = now()
  returning lp.* into v_row;

  return jsonb_build_object('item_id', v_row.item_id, 'position', v_row.position,
                            'completed_at', v_row.completed_at, 'updated_at', v_row.updated_at);
end;
$_$;


--
-- Name: save_link_item(uuid, uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid := p_item_id;
  v_status text := coalesce(p_data ->> 'status', 'draft');
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id)
     or (v_id is not null and exists (select 1 from public.items i
                                      where i.id = v_id and i.space_id = p_space_id
                                        and i.deleted_at is not null)) then
    raise exception 'in_trash' using errcode = 'P0001';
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


--
-- Name: save_question(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_question(p_question jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_section uuid;
  v_quiz uuid;
  v_old public.questions%rowtype;
  v_number int;
  v_sort int;
begin
  if jsonb_typeof(p_question) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023';
  end if;
  v_id := (p_question ->> 'id')::uuid;
  v_section := (p_question ->> 'section_id')::uuid;
  if v_section is null and v_id is not null then
    select x.section_id into v_section from public.questions x where x.id = v_id;
  end if;
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = v_section;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  v_number := (p_question ->> 'number')::int;

  if v_id is not null then
    select * into v_old from public.questions x where x.id = v_id and x.quiz_id = v_quiz;
    if not found then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    if v_section <> v_old.section_id then
      select coalesce(v_number, coalesce(max(x.number), 0) + 1), coalesce(max(x.sort_order), 0) + 10
      into v_number, v_sort
      from public.questions x where x.section_id = v_section;
    else
      v_number := coalesce(v_number, v_old.number);
      v_sort := v_old.sort_order;
    end if;
    if exists (select 1 from public.questions x
               where x.section_id = v_section and x.number = v_number and x.id <> v_id) then
      raise exception 'number_conflict' using errcode = 'P0001', detail = v_number::text;
    end if;

    update public.questions x set
      section_id = v_section,
      number = v_number,
      sort_order = v_sort,
      type = case when p_question ? 'type' then p_question ->> 'type' else x.type end,
      stem_md = case when p_question ? 'stem_md' then p_question ->> 'stem_md' else x.stem_md end,
      options = case when p_question ? 'options'
                     then coalesce(nullif(p_question -> 'options', 'null'::jsonb), '[]'::jsonb)
                     else x.options end,
      answer = case when p_question ? 'answer' then p_question -> 'answer' else x.answer end,
      explanation_md = case when p_question ? 'explanation_md'
                            then p_question ->> 'explanation_md' else x.explanation_md end,
      lock_options = case when p_question ? 'lock_options'
                          then coalesce((p_question ->> 'lock_options')::boolean, false)
                          else x.lock_options end,
      tags = case when p_question ? 'tags'
                  then public.quiz_text_array(p_question -> 'tags') else x.tags end,
      difficulty = case when p_question ? 'difficulty'
                        then (p_question ->> 'difficulty')::smallint else x.difficulty end,
      source_ref = case when p_question ? 'source_ref'
                        then p_question ->> 'source_ref' else x.source_ref end,
      flags = case when p_question ? 'flags'
                   then public.quiz_text_array(p_question -> 'flags') else x.flags end
    where x.id = v_id;
  else
    select coalesce(v_number, coalesce(max(x.number), 0) + 1), coalesce(max(x.sort_order), 0) + 10
    into v_number, v_sort
    from public.questions x where x.section_id = v_section;
    if exists (select 1 from public.questions x
               where x.section_id = v_section and x.number = v_number) then
      raise exception 'number_conflict' using errcode = 'P0001', detail = v_number::text;
    end if;

    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    values (v_quiz, v_section, v_number, p_question ->> 'type', p_question ->> 'stem_md',
            coalesce(nullif(p_question -> 'options', 'null'::jsonb), '[]'::jsonb),
            p_question -> 'answer',
            p_question ->> 'explanation_md',
            coalesce((p_question ->> 'lock_options')::boolean, false),
            public.quiz_text_array(p_question -> 'tags'),
            (p_question ->> 'difficulty')::smallint,
            p_question ->> 'source_ref',
            v_sort,
            public.quiz_text_array(p_question -> 'flags'))
    returning id into v_id;
  end if;
  return v_id;
end;
$$;


--
-- Name: save_quiz_settings(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_quiz_settings(p_item_id uuid, p_settings jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_settings jsonb;
begin
  perform public.quiz_guard(p_item_id, true);
  if jsonb_typeof(p_settings) is distinct from 'object' then
    raise exception 'invalid_settings' using errcode = 'P0001', detail = 'not_object';
  end if;
  -- Trigger check_quiz_row kiểm.
  update public.quizzes q set settings = q.settings || p_settings
  where q.item_id = p_item_id
  returning q.settings into v_settings;
  return '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
           "showExplanationInExam": false}'::jsonb || v_settings;
end;
$$;


--
-- Name: save_section(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_section(p_item_id uuid, p_section jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_id uuid;
  v_key text;
  v_title text;
  v_desc text;
begin
  perform public.quiz_guard(p_item_id, true);
  if jsonb_typeof(p_section) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023';
  end if;
  v_id := (p_section ->> 'id')::uuid;
  v_key := nullif(btrim(p_section ->> 'key'), '');
  v_title := btrim(p_section ->> 'title');
  v_desc := nullif(btrim(p_section ->> 'description'), '');

  if (v_id is null or p_section ? 'title')
     and (v_title is null or v_title = '' or char_length(v_title) > 200) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if char_length(v_desc) > 2000 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'description';
  end if;
  if v_key is not null and v_key !~ '^[a-z0-9_-]{1,32}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'key';
  end if;
  if v_key is not null and exists (select 1 from public.quiz_sections s
                                   where s.quiz_id = p_item_id and s.key = v_key
                                     and s.id is distinct from v_id) then
    raise exception 'section_key_taken' using errcode = 'P0001';
  end if;

  if v_id is null then
    insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
    values (p_item_id, coalesce(v_key, public.quiz_section_key(p_item_id, v_title)), v_title, v_desc,
            (select coalesce(max(s.sort_order), 0) + 10 from public.quiz_sections s
             where s.quiz_id = p_item_id))
    returning id into v_id;
  else
    update public.quiz_sections s
    set key = coalesce(v_key, s.key),
        title = case when p_section ? 'title' then v_title else s.title end,
        description = case when p_section ? 'description' then v_desc else s.description end
    where s.id = v_id and s.quiz_id = p_item_id;
    if not found then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
  end if;
  return v_id;
end;
$_$;


--
-- Name: search_content(text, uuid, text[], integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_content(p_q text, p_space_id uuid DEFAULT NULL::uuid, p_types text[] DEFAULT NULL::text[], p_limit integer DEFAULT 20, p_offset integer DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_kinds constant text[] := array['space', 'lesson', 'quiz', 'question', 'pdf', 'html', 'link'];
  v_q text;
  v_types text[];
  v_limit int := coalesce(p_limit, 20);
  v_offset int := coalesce(p_offset, 0);
  v_tsq tsquery;
  v_last text;
  v_head text;
  v_terms text[];
  v_result jsonb;
begin
  if p_q is null or char_length(p_q) > 1000 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'q';
  end if;
  v_q := public.search_normalize(p_q);
  if char_length(v_q) not between 2 and 200 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'q';
  end if;
  if v_limit not between 1 and 50 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'limit';
  end if;
  if v_offset not between 0 and 500 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'offset';
  end if;
  if p_types is null then
    v_types := c_kinds;
  else
    v_types := array(select distinct t.k from unnest(p_types) as t(k));
    if cardinality(v_types) = 0 or not (v_types <@ c_kinds) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'types';
    end if;
  end if;

  -- Từ cuối là chữ / số đứng riêng (không có '-' phía trước, không trong cặp ngoặc kép dở) → tiền tố.
  v_last := substring(v_q from '(?:^| )([[:alnum:]]+)$');
  if v_last is not null
     and (char_length(v_q) - char_length(replace(v_q, '"', ''))) % 2 = 0 then
    v_tsq := to_tsquery('simple'::regconfig, quote_literal(v_last) || ':*');
    v_head := btrim(left(v_q, char_length(v_q) - char_length(v_last)));
    if v_head <> '' and numnode(websearch_to_tsquery('simple'::regconfig, v_head)) > 0 then
      v_tsq := websearch_to_tsquery('simple'::regconfig, v_head) && v_tsq;
    end if;
  else
    v_tsq := websearch_to_tsquery('simple'::regconfig, v_q);
  end if;
  -- Không còn từ nào (chỉ dấu câu), hoặc chỉ có vế loại trừ ("-abc": querytree = 'T', không dùng
  -- được index, sẽ quét và trả gần như mọi thứ) → không có kết quả.
  if v_tsq is null or numnode(v_tsq) = 0 or querytree(v_tsq) = 'T' then
    return jsonb_build_object('hits', '[]'::jsonb, 'total_estimate', 0);
  end if;

  -- Từ dùng để đặt đoạn trích (bỏ toán tử "or").
  v_terms := array(
    select t.w from regexp_split_to_table(v_q, '[^[:alnum:]]+') with ordinality as t(w, n)
    where t.w <> '' and t.w <> 'or'
    group by t.w order by min(t.n) limit 10);

  with sp as (
    select s.id, s.slug, s.title
    from public.spaces s
    where s.status = 'published' and s.deleted_at is null
      and (p_space_id is null or s.id = p_space_id)
      and public.search_space_visible(s.id)
  ),
  -- S2: mục xuất bản, không trong thùng rác, của không gian thấy được (sp đã qua can_view_space).
  -- Đúng bằng nhánh người học của can_view_item (i.status = 'published' and i.deleted_at is null
  -- and can_view_space(i.space_id)); nhánh can_edit_space chỉ thêm bản nháp / thùng rác mà S1 đã
  -- loại. Không gọi can_view_item (security definer, ~4 ms mỗi lần: 200 bài khớp = 0,8 s).
  it as (
    select i.id, i.space_id, i.type, i.slug, i.title, sp.slug as space_slug, sp.title as space_title
    from public.items i
    join sp on sp.id = i.space_id
    where i.status = 'published' and i.deleted_at is null
  ),
  hits as (
    select 'space'::text as kind, 0 as ord, s.id as space_id, s.slug as space_slug,
           s.title as space_title, null::uuid as item_id, null::text as item_slug,
           null::text as item_title, null::text as item_type, null::uuid as question_id,
           null::int as number, null::text as section_key, null::boolean as body_match,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(s.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(s.description_md, ''))), 'C'),
             v_tsq, 1) as rank
    from public.spaces s
    join sp on sp.id = s.id
    where 'space' = any (v_types)
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(s.title)), 'A')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(coalesce(s.description_md, ''))), 'C'))
          @@ v_tsq

    union all

    select i.type, 1, it.space_id, it.space_slug, it.space_title, i.id, i.slug, i.title, i.type,
           null::uuid, null::int, null::text, null::boolean,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(i.summary, '') || ' '
                                                              || coalesce(i.group_label, ''))), 'B'),
             v_tsq, 1)
    from public.items i
    join it on it.id = i.id
    where i.type <> 'lesson' and i.type = any (v_types)
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(coalesce(i.summary, '') || ' '
                                                            || coalesce(i.group_label, ''))), 'B'))
          @@ v_tsq

    union all

    -- Bài học: khớp tiêu đề / tóm tắt (index items) HOẶC thân bài (lesson_search, tsvector đã
    -- tính sẵn). Hạng = hạng tiêu đề / tóm tắt + hạng thân bài (không ghép hai tsvector: thân bài
    -- gần 1 MB ghép thêm có thể vượt giới hạn; không tách từ lại thân bài lúc tìm).
    select 'lesson', 1, it.space_id, it.space_slug, it.space_title, it.id, it.slug, it.title,
           'lesson', null::uuid, null::int, null::text, coalesce(ls.tsv @@ v_tsq, false),
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(i.summary, '') || ' '
                                                              || coalesce(i.group_label, ''))), 'B'),
             v_tsq, 1)
           + coalesce(ts_rank_cd(ls.tsv, v_tsq, 1), 0)
    from (
      select x.id
      from public.items x
      where x.type = 'lesson'
        and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(x.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(x.summary, '') || ' '
                                                              || coalesce(x.group_label, ''))), 'B'))
            @@ v_tsq
      union
      select y.item_id
      from public.lesson_search y
      where y.tsv @@ v_tsq
    ) as m
    join it on it.id = m.id and it.type = 'lesson'
    join public.items i on i.id = m.id
    left join public.lesson_search ls on ls.item_id = m.id
    where 'lesson' = any (v_types)

    union all

    select 'question', 2, it.space_id, it.space_slug, it.space_title, it.id, it.slug, it.title,
           'quiz', q.id, q.number, sec.key, null::boolean,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(public.question_options_text(q.options))),
                          'C'),
             v_tsq, 1)
    from public.questions q
    join it on it.id = q.quiz_id and it.type = 'quiz'
    join public.quiz_sections sec on sec.id = q.section_id
    where 'question' = any (v_types)
      -- 024: quiz có đề PDF chỉ có câu giữ chỗ ("Câu N"), không tìm trong đó.
      and not exists (select 1 from public.item_files pf where pf.item_id = q.quiz_id)
      -- 034: quiz chỉ thi không có kho đáp án để mở câu, và đề không lộ ra ngoài bài thi.
      and exists (select 1 from public.quizzes qz
                  where qz.item_id = q.quiz_id
                    and 'practice' = any (public.quiz_modes(qz.settings)))
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(public.question_options_text(q.options))),
                        'C'))
          @@ v_tsq
  ),
  ranked as (
    select h.*,
           row_number() over (order by h.rank desc, h.ord, coalesce(h.item_title, h.space_title),
                              h.space_slug, h.item_slug nulls first, h.number nulls first,
                              h.question_id) as rn
    from hits h
  )
  select jsonb_build_object(
    'total_estimate', (select count(*)::int from ranked),
    'hits', coalesce((
      select jsonb_agg(jsonb_build_object(
               'kind', r.kind,
               'space_id', r.space_id,
               'space_slug', r.space_slug,
               'space_title', r.space_title,
               'item_id', r.item_id,
               'item_slug', r.item_slug,
               'item_title', r.item_title,
               'item_type', r.item_type,
               'question_id', r.question_id,
               'number', r.number,
               'section_key', r.section_key,
               'heading', e.x -> 'heading',
               'heading_n', coalesce((e.x ->> 'heading_n')::int, 0),
               'excerpt', coalesce(e.x ->> 'excerpt', ''),
               'rank', round(r.rank::numeric, 6)) order by r.rn)
      from ranked r
      cross join lateral (
        select case r.kind
          when 'space' then public.search_excerpt(
            (select normalize(coalesce(s.description_md, ''), NFC) from public.spaces s
             where s.id = r.space_id), v_terms, 200, false)
          when 'question' then public.search_excerpt(
            (select normalize(q.stem_md, NFC) from public.questions q where q.id = r.question_id),
            v_terms, 200, false)
          -- Thân bài không khớp (chỉ khớp tiêu đề / tóm tắt): trích từ đầu, khỏi tìm cả bài.
          when 'lesson' then public.search_excerpt(
            (select ls.body_text from public.lesson_search ls where ls.item_id = r.item_id),
            case when r.body_match then v_terms else '{}'::text[] end, 200, true)
          else public.search_excerpt(
            (select normalize(coalesce(i.summary, ''), NFC) from public.items i where i.id = r.item_id),
            v_terms, 200, false)
        end as x
        -- offset 0: không cho planner kéo phẳng subquery (nếu kéo phẳng, e.x được thay bằng cả biểu
        -- thức ở ba chỗ dùng bên trên → search_excerpt chạy ba lần mỗi hit).
        offset 0
      ) as e
      where r.rn > v_offset and r.rn <= v_offset + v_limit
    ), '[]'::jsonb))
  into v_result;

  return v_result;
end;
$_$;


--
-- Name: search_excerpt(text, text[], integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_excerpt(p_text text, p_terms text[], p_width integer, p_heading boolean) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE COST 1000 PARALLEL SAFE
    SET search_path TO ''
    AS $_$
declare
  c_chunk constant int := 4096;
  v_src text := coalesce(p_text, '');
  v_len int;
  v_width int := least(greatest(coalesce(p_width, 200), 40), 1000);
  v_terms text[];
  v_off int := 1;
  v_piece text;
  v_fold text;
  v_best int;
  v_pos int := 0;
  v_p int;
  v_term text;
  v_start int;
  v_end int;
  v_raw text;
  v_snip text;
  v_heads text[];
  v_heading text;
  v_dup int := 0;
begin
  v_len := char_length(v_src);
  if v_len = 0 then
    return jsonb_build_object('excerpt', '', 'heading', null, 'heading_n', 0);
  end if;

  v_terms := array(select t from unnest(coalesce(p_terms, '{}'::text[])) as t
                   where t ~ '^[[:alnum:]]{1,100}$');
  while cardinality(v_terms) > 0 and v_pos = 0 and v_off <= v_len loop
    -- Khúc dư 100 ký tự để từ nằm vắt qua ranh giới khúc vẫn khớp.
    v_piece := substr(v_src, v_off, c_chunk + 100);
    v_fold := translate(lower(regexp_replace(normalize(v_piece, NFD),
                    '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]', '', 'g')),
                        'đ', 'd');
    if char_length(v_fold) = char_length(v_piece) then
      v_best := 0;
      foreach v_term in array v_terms loop
        -- Ưu tiên đầu từ; không có thì bất cứ đâu.
        v_p := regexp_instr(v_fold, '(?:^|[^[:alnum:]])(' || v_term || ')', 1, 1, 0, '', 1);
        if v_p = 0 then
          v_p := strpos(v_fold, v_term);
        end if;
        if v_p > 0 and (v_best = 0 or v_p < v_best) then
          v_best := v_p;
        end if;
      end loop;
      if v_best > 0 then
        v_pos := v_off + v_best - 1;
      end if;
    end if;
    v_off := v_off + c_chunk;
  end loop;
  v_pos := least(greatest(v_pos, 1), v_len);

  -- Bắt đầu khoảng 1/3 bề rộng trước chỗ khớp, lùi tới sau một khoảng trắng để khỏi cắt giữa chữ.
  v_start := greatest(1, v_pos - v_width / 3);
  if v_start > 1 then
    v_p := regexp_instr(substr(v_src, v_start, greatest(v_pos - v_start, 0)), '\s');
    if v_p > 0 then
      v_start := v_start + v_p;
    end if;
  end if;
  v_start := least(greatest(v_start, 1), v_len);

  -- Lấy dư gấp đôi (bỏ Markdown làm ngắn đi) rồi cắt lại theo bề rộng, ở ranh giới từ.
  v_raw := substr(v_src, v_start, v_width * 2);
  v_snip := public.search_strip_md(v_raw);
  if char_length(v_snip) > v_width then
    v_snip := left(v_snip, v_width);
    v_p := char_length(v_snip) - strpos(reverse(v_snip), ' ') + 1;
    if strpos(v_snip, ' ') > 0 and v_p > v_width / 2 then
      v_snip := left(v_snip, v_p - 1);
    end if;
    v_snip := rtrim(v_snip) || ' …';
  elsif v_start + v_width * 2 <= v_len then
    v_snip := v_snip || ' …';
  end if;
  if v_start > 1 and v_snip <> '' then
    v_snip := '… ' || v_snip;
  end if;

  if p_heading then
    -- Tới hết dòng chứa chỗ khớp (chỗ khớp nằm ngay trong heading thì heading là chính nó). Chỉ
    -- xét 1000 ký tự sau chỗ khớp (dòng heading không dài hơn), khỏi chép cả phần còn lại.
    v_p := strpos(substr(v_src, v_pos, 1000), E'\n');
    v_end := case when v_p = 0 then least(v_pos + 999, v_len) else v_pos + v_p - 2 end;
    v_end := least(greatest(v_end, 0), v_len);
    v_heads := array(
      select btrim(regexp_replace(r.m[2], '[ \t]+#+[ \t]*$', ''), E' \t\r')
      from regexp_matches(left(v_src, v_end), '(?:^|\n) {0,3}(#{1,6})[ \t]+([^\n]+)', 'g')
           with ordinality as r(m, n)
      order by r.n);
    if cardinality(v_heads) > 0 then
      v_heading := nullif(v_heads[cardinality(v_heads)], '');
      if v_heading is not null then
        select count(*)::int - 1 into v_dup from unnest(v_heads) as h(t) where h.t = v_heading;
        v_heading := left(v_heading, 200);
      end if;
    end if;
  end if;

  return jsonb_build_object('excerpt', v_snip, 'heading', v_heading,
                            'heading_n', case when v_heading is null then 0 else v_dup end);
end;
$_$;


--
-- Name: search_lesson_text(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_lesson_text(p_body text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE COST 10000 PARALLEL SAFE
    SET search_path TO ''
    AS $_$
declare
  v_lines text[];
  v_out text[] := '{}';
  v_n int;
  i int := 1;
  v_line text;
  v_rest text;
  v_m text[];
  v_fence text;          -- null: ngoài fence; không thì chuỗi mở fence (``` / ~~~…)
  v_quiz boolean := false;
  v_para boolean := false;  -- dòng ra cuối cùng là dòng đoạn văn (ghép được heading setext)
begin
  if p_body is null or p_body = '' then
    return '';
  end if;
  v_lines := string_to_array(replace(replace(p_body, E'\r\n', E'\n'), E'\r', E'\n'), E'\n');
  v_n := cardinality(v_lines);
  while i <= v_n loop
    v_line := v_lines[i];
    v_rest := regexp_replace(v_line, '^(?: {0,3}>[ \t]?)*', '');

    if v_fence is not null then
      v_m := regexp_match(v_rest, '^ {0,3}(`{3,}|~{3,})[ \t]*$');
      if v_m is not null and left(v_m[1], 1) = left(v_fence, 1)
         and char_length(v_m[1]) >= char_length(v_fence) then
        v_fence := null;
        v_out := v_out || v_line;
      else
        v_out := v_out || ('    ' || v_line);
      end if;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    if v_quiz then
      if v_rest ~ '^[ \t]*:::[ \t]*$' then
        v_quiz := false;
        i := i + 1;
      elsif v_rest ~* '^ {0,3}:::quiz([ \t]|$)' or v_rest ~ '^ {0,3}#{1,6}([ \t]|$)' then
        v_quiz := false;          -- khối chưa đóng; xét lại dòng này như thường
      else
        i := i + 1;
      end if;
      continue;
    end if;

    v_m := regexp_match(v_rest, '^ {0,3}:::quiz([ \t].*)?$', 'i');
    if v_m is not null then
      if btrim(coalesce(v_m[1], ''), E' \t') = '' then
        v_quiz := true;
      elsif i < v_n
            and regexp_replace(v_lines[i + 1], '^(?: {0,3}>[ \t]?)*', '') ~ '^[ \t]*:::[ \t]*$' then
        i := i + 1;
      end if;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    v_m := regexp_match(v_rest, '^ {0,3}(`{3,}|~{3,})(.*)$');
    if v_m is not null and not (left(v_m[1], 1) = '`' and strpos(v_m[2], '`') > 0) then
      v_fence := v_m[1];
      v_out := v_out || v_line;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    if v_para and v_line ~ '^ {0,3}(=+|-+)[ \t]*$' then
      v_out[cardinality(v_out)] := case when strpos(v_line, '=') > 0 then '# ' else '## ' end
                                   || btrim(v_out[cardinality(v_out)], E' \t');
      v_para := false;
      i := i + 1;
      continue;
    end if;

    v_out := v_out || v_line;
    v_para := v_line !~ '^[ \t]*$'
              and v_line !~ '^( {4}|\t)'
              and v_line !~ '^ {0,3}(#{1,6}([ \t]|$)|>|[-+*]([ \t]|$)|[0-9]{1,9}[.)]([ \t]|$)|:::|<|\|)';
    i := i + 1;
  end loop;
  return array_to_string(v_out, E'\n');
end;
$_$;


--
-- Name: search_lesson_tsv(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_lesson_tsv(p_text text) RETURNS tsvector
    LANGUAGE plpgsql IMMUTABLE COST 10000
    SET search_path TO ''
    AS $$
declare
  v_text text := public.search_normalize(p_text);
  v_cap int := char_length(v_text);
begin
  loop
    begin
      return to_tsvector('simple'::regconfig, left(v_text, v_cap));
    exception when program_limit_exceeded then
      v_cap := v_cap / 2;
      if v_cap < 1000 then
        return ''::tsvector;
      end if;
    end;
  end loop;
end;
$$;


--
-- Name: search_normalize(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_normalize(p text) RETURNS text
    LANGUAGE sql IMMUTABLE COST 10000 PARALLEL SAFE
    SET search_path TO ''
    AS $$
  select lower(btrim(regexp_replace(
    translate(
      regexp_replace(normalize(coalesce(p, ''), NFD),
                     '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]', '', 'g'),
      'đĐ', 'dD'),
    '[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+',
    ' ', 'g'), ' ') collate "und-x-icu");
$$;


--
-- Name: search_space_visible(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_space_visible(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.spaces s
    where s.id = p_space_id
      and s.status = 'published' and s.deleted_at is null
      and public.can_view_space(s.id)
      and (s.listed
           or public.can_edit_space(s.id)
           or exists (select 1 from public.space_members m
                      where m.space_id = s.id and m.user_id = auth.uid())
           or exists (select 1 from public.space_grants g
                      where g.space_id = s.id and g.user_id = auth.uid()
                        and g.password_version = s.password_version and g.expires_at > now()))
  );
$$;


--
-- Name: search_strip_md(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_strip_md(p text) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
  select btrim(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      coalesce(p, ''),
      '(```|~~~)[^\n]*', ' ', 'g'),
      '!?\[([^]\n]*)\]\([^)\n]*\)', '\1', 'g'),
      '\]\([^)\s]*\)', ' ', 'g'),
      '<[^>\n]*>', ' ', 'g'),
      '(^|\n)[ \t]*:::[^\n]*', '\1', 'g'),
      '(^|\n)[ \t]{0,3}#{1,6}[ \t]+', '\1', 'g'),
      '(^|\n)[ \t]*>+[ \t]?', '\1', 'g'),
      '(^|\n)[ \t]*([-+*]|[0-9]+[.)])[ \t]+', '\1', 'g'),
      '(\*\*|__|~~|[*`])', '', 'g'),
      '\||-{3,}', ' ', 'g'),
    '\s+', ' ', 'g'));
$$;


--
-- Name: set_item_file(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_item_file(p_item_id uuid, p_file jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_type text;
  v_key text;
  v_old public.item_files;
  v_row public.item_files;
  v_prev text;
begin
  if p_item_id is null or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  -- Khoá mục: các lần gắn file cùng mục chạy tuần tự.
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type not in ('pdf', 'html', 'quiz') then
    raise exception 'item_type_mismatch' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_file) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_file) loop
    if v_key not in ('storage_path', 'mime', 'size_bytes', 'original_name', 'sha256',
                     'page_count', 'allow_download') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  -- Kiểu JSON của từng khoá (giá trị do trigger check_item_file_row kiểm).
  if jsonb_typeof(p_file -> 'storage_path') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_file -> 'mime') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_file -> 'size_bytes') not in ('number')
     or (p_file ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_file -> 'original_name') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'original_name';
  end if;
  if jsonb_typeof(p_file -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;
  if jsonb_typeof(p_file -> 'page_count') not in ('number', 'null')
     or (jsonb_typeof(p_file -> 'page_count') = 'number'
         and (p_file ->> 'page_count') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'page_count';
  end if;
  if jsonb_typeof(p_file -> 'allow_download') not in ('boolean') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'allow_download';
  end if;

  select * into v_old from public.item_files f where f.item_id = p_item_id;

  if p_file ? 'storage_path' then
    if not (p_file ? 'mime') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
    end if;
    if not (p_file ? 'size_bytes') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
    end if;
    insert into public.item_files as f (item_id, storage_path, original_name, mime, size_bytes,
                                        sha256, page_count, allow_download)
    values (p_item_id, p_file ->> 'storage_path', p_file ->> 'original_name', p_file ->> 'mime',
            (p_file ->> 'size_bytes')::bigint, p_file ->> 'sha256',
            (p_file ->> 'page_count')::int,
            coalesce((p_file ->> 'allow_download')::boolean, v_old.allow_download, true))
    on conflict (item_id) do update
      set storage_path = excluded.storage_path,
          original_name = excluded.original_name,
          mime = excluded.mime,
          size_bytes = excluded.size_bytes,
          sha256 = excluded.sha256,
          page_count = excluded.page_count,
          allow_download = excluded.allow_download
    returning * into v_row;
    if v_old.storage_path is distinct from v_row.storage_path then
      v_prev := v_old.storage_path;
    end if;
    -- Đề PDF mặc định là quiz kín (chủ dự án chốt 2026-12-21): quiz chưa từng chọn chế độ thì ghi
    -- modes ["exam"], nên chỉ thi và (examAccountsOnly chưa ghi) chỉ tài khoản theo
    -- quiz_guest_allowed. Chế độ đã chọn rõ thì giữ; người soạn đổi lại bằng save_quiz_settings.
    if v_type = 'quiz' then
      update public.quizzes q set settings = q.settings || '{"modes": ["exam"]}'::jsonb
      where q.item_id = p_item_id and not (q.settings ? 'modes');
    end if;
  else
    if v_old.item_id is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    if p_file ? 'mime' or p_file ? 'size_bytes' or p_file ? 'sha256' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    update public.item_files f
    set allow_download = coalesce((p_file ->> 'allow_download')::boolean, f.allow_download),
        original_name = case when p_file ? 'original_name' then p_file ->> 'original_name'
                             else f.original_name end,
        page_count = case when p_file ? 'page_count' then (p_file ->> 'page_count')::int
                          else f.page_count end
    where f.item_id = p_item_id
    returning * into v_row;
  end if;

  return jsonb_build_object('item_file', to_jsonb(v_row), 'previous_path', v_prev);
end;
$_$;


--
-- Name: set_prompt_override_meta(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_prompt_override_meta() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_by := auth.uid();
  new.updated_at := now();
  return new;
end;
$$;


--
-- Name: set_question_tags(uuid[], text[], text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_question_tags(p_ids uuid[], p_add text[], p_remove text[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_quiz uuid;
  v_remove text[];
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, true);
  if v_quiz is null then
    return 0;
  end if;
  -- Bỏ phần tử null / rỗng: null trong v_remove làm "= any" ra null và gỡ sạch thẻ.
  v_remove := array(select btrim(r.t) from unnest(coalesce(p_remove, '{}')) as r(t)
                    where btrim(r.t) <> '');
  update public.questions x
  set tags = array(
    select d.t from (
      select u.t, min(u.o) as o from (
        select a.t, a.o from unnest(x.tags) with ordinality as a(t, o)
        where not (a.t = any (v_remove))
        union all
        select btrim(b.t), 100000 + b.o from unnest(coalesce(p_add, '{}')) with ordinality as b(t, o)
        where btrim(b.t) <> ''
      ) as u
      group by u.t
    ) as d
    order by d.o)
  where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


--
-- Name: set_space_member_role(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_space_member_role(p_space_id uuid, p_user_id uuid, p_role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is not null) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if p_role is null or p_role not in ('viewer', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if not exists (select 1 from public.space_members m
                 where m.space_id = p_space_id and m.user_id = p_user_id) then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if p_role = 'editor' and not exists (select 1 from public.profiles p
                                       where p.id = p_user_id and p.role in ('editor', 'admin')
                                         and not p.disabled) then
    raise exception 'not_editor_account' using errcode = 'P0001';
  end if;
  update public.space_members set role = p_role
  where space_id = p_space_id and user_id = p_user_id;
end;
$$;


--
-- Name: set_space_password(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_space_password(p_space_id uuid, p_password text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_version int;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  if p_password is null then
    if exists (select 1 from public.spaces s where s.id = p_space_id
               and s.visibility = 'password' and s.status = 'published') then
      raise exception 'password_required' using errcode = 'P0001',
        hint = 'Đổi mức truy cập hoặc gỡ xuất bản trước khi gỡ mật khẩu.';
    end if;
    delete from public.space_secrets where space_id = p_space_id;
  else
    -- bcrypt chỉ dùng 72 byte đầu.
    if char_length(p_password) < 4 or octet_length(p_password) > 72 then
      raise exception 'invalid_password_length' using errcode = '22023';
    end if;
    insert into public.space_secrets (space_id, password_hash)
    values (p_space_id, extensions.crypt(p_password, extensions.gen_salt('bf', 10)))
    on conflict (space_id) do update set password_hash = excluded.password_hash;
  end if;

  perform set_config('studyvault.password_rpc', 'on', true);
  update public.spaces set password_version = password_version + 1
  where id = p_space_id
  returning password_version into v_version;
  perform set_config('studyvault.password_rpc', 'off', true);
  return v_version;
end;
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


--
-- Name: FUNCTION set_updated_at(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.set_updated_at() IS 'Trigger before update: đặt cột updated_at = now().';


--
-- Name: site_view_top(integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.site_view_top(p_days integer DEFAULT 30, p_limit integer DEFAULT 10) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_to date := (now() at time zone 'utc')::date;
  v_from date := v_to - (least(greatest(coalesce(p_days, 30), 1), 400) - 1);
  v jsonb;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'space_id', x.space_id,
           'slug', sp.slug,
           'title', sp.title,
           'deleted', sp.deleted_at is not null,
           'views', x.views,
           'visitors', x.visitors) order by x.views desc, sp.title), '[]'::jsonb)
  into v
  from (
    select s.space_id, sum(s.views)::int as views, sum(s.visitors)::int as visitors
    from public.space_view_daily s
    where s.item_key = public.view_space_key() and s.day >= v_from
    group by s.space_id
    order by sum(s.views) desc
    limit least(greatest(coalesce(p_limit, 10), 1), 50)
  ) x
  join public.spaces sp on sp.id = x.space_id;
  return v;
end;
$$;


--
-- Name: space_access(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.space_access(p_slug text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: space_has_password(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.space_has_password(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.can_edit_space(p_space_id)
     and exists (select 1 from public.space_secrets x where x.space_id = p_space_id);
$$;


--
-- Name: space_live(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.space_live(p_space_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is null);
$$;


--
-- Name: space_view_stats(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.space_view_stats(p_space_id uuid, p_days integer DEFAULT 30) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_to date := (now() at time zone 'utc')::date;
  v_days int := least(greatest(coalesce(p_days, 30), 1), 400);
  v_from date;
  v_series jsonb;
  v_items jsonb;
  v_totals jsonb;
begin
  if p_space_id is null or not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_from := v_to - (v_days - 1);

  select coalesce(jsonb_agg(jsonb_build_object(
           'day', g.d::date,
           'views', coalesce(s.views, 0),
           'visitors', coalesce(s.visitors, 0)) order by g.d), '[]'::jsonb)
  into v_series
  from generate_series(v_from::timestamp, v_to::timestamp, interval '1 day') as g(d)
  left join public.space_view_daily s
    on s.space_id = p_space_id and s.item_key = public.view_space_key() and s.day = g.d::date;

  select jsonb_build_object('views', coalesce(sum(s.views), 0),
                            'visitors', coalesce(sum(s.visitors), 0))
  into v_totals
  from public.space_view_daily s
  where s.space_id = p_space_id and s.item_key = public.view_space_key() and s.day >= v_from;

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_id', x.item_key,
           'slug', i.slug,
           'title', i.title,
           'type', i.type,
           'deleted', i.id is null or i.deleted_at is not null,
           'views', x.views,
           'last_day', x.last_day) order by x.views desc, i.title nulls last), '[]'::jsonb)
  into v_items
  from (
    select s.item_key, sum(s.views)::int as views, max(s.day) as last_day
    from public.space_view_daily s
    where s.space_id = p_space_id and s.item_key <> public.view_space_key() and s.day >= v_from
    group by s.item_key
  ) x
  left join public.items i on i.id = x.item_key and i.space_id = p_space_id;

  return jsonb_build_object('from', v_from, 'to', v_to, 'days', v_series, 'items', v_items,
                            'totals', v_totals);
end;
$$;


--
-- Name: srs_quiz_visible(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.srs_quiz_visible(p_quiz_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select p_quiz_id is not null
    and exists (
      select 1
      from public.quizzes q
      join public.items i on i.id = q.item_id
      join public.spaces sp on sp.id = i.space_id
      where q.item_id = p_quiz_id and i.deleted_at is null and sp.deleted_at is null)
    and public.can_view_item(p_quiz_id);
$$;


--
-- Name: start_exam(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.start_exam(p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_row public.exam_sessions;
  v_result jsonb;
begin
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_row := public.exam_create(p_payload, false);
  v_result := jsonb_build_object(
    'session_id', v_row.id,
    'quiz_id', v_row.quiz_id,
    'started_at', v_row.started_at,
    'deadline_at', v_row.deadline_at,
    'time_limit_s', v_row.time_limit_s,
    'server_now', now(),
    'question_ids', to_jsonb(v_row.question_ids),
    'time_unverified', v_row.time_unverified,
    'strict', v_row.time_fixed,
    'submitted', v_row.submitted_at is not null);
  if (p_payload -> 'paper') is not distinct from 'true'::jsonb then
    v_result := v_result || jsonb_build_object('content', public.exam_paper_json(v_row.id));
  end if;
  return v_result;
end;
$$;


--
-- Name: storage_gc_max_attempts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.storage_gc_max_attempts() RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 10;
$$;


--
-- Name: submit_attempt(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_attempt(p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_uid uuid;
  v_quiz uuid;
  v_client uuid;
  v_mode text;
  v_final boolean;
  v_config jsonb;
  v_answers jsonb;
  v_started timestamptz;
  v_duration int;
  v_row public.attempts;
  v_calc jsonb;
  v_merged jsonb;
  v_results jsonb;
  v_correct int;
  v_wrong int;
  v_blank int;
  v_total int;
  v_secret boolean;
begin
  v_uid := public.progress_require_account();

  -- Dạng payload.
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload -> 'quiz_id') is distinct from 'string'
     or (p_payload ->> 'quiz_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quiz_id';
  end if;
  v_quiz := (p_payload ->> 'quiz_id')::uuid;
  if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
     or (p_payload ->> 'client_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
  end if;
  v_client := (p_payload ->> 'client_id')::uuid;
  if jsonb_typeof(p_payload -> 'mode') is distinct from 'string'
     or (p_payload ->> 'mode') not in ('practice', 'exam') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  v_mode := p_payload ->> 'mode';
  if coalesce(jsonb_typeof(p_payload -> 'final'), 'null') = 'null' then
    v_final := true;
  elsif jsonb_typeof(p_payload -> 'final') = 'boolean' then
    v_final := (p_payload ->> 'final')::boolean;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'final';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'config'), 'null') = 'null' then
    v_config := '{}'::jsonb;
  elsif jsonb_typeof(p_payload -> 'config') = 'object' then
    v_config := p_payload -> 'config';
    if octet_length(v_config::text) > 4096 then
      raise exception 'too_large' using errcode = 'P0001', detail = 'config';
    end if;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'config';
  end if;
  if jsonb_typeof(p_payload -> 'answers') is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  v_answers := p_payload -> 'answers';
  if jsonb_array_length(v_answers) > 2000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_answers) as a(e)
    where case
      when jsonb_typeof(a.e) <> 'object' then true
      when jsonb_typeof(a.e -> 'q') is distinct from 'string' then true
      when (a.e ->> 'q') !~ c_uuid then true
      when coalesce(jsonb_typeof(a.e -> 'f'), 'null') not in ('null', 'boolean') then true
      when coalesce(jsonb_typeof(a.e -> 'c'), 'null') = 'null' then false
      when jsonb_typeof(a.e -> 'c') = 'string' then char_length(a.e ->> 'c') > 500
      when jsonb_typeof(a.e -> 'c') = 'array' then
        jsonb_array_length(a.e -> 'c') > 10
        or exists (select 1 from jsonb_array_elements(a.e -> 'c') as b(v)
                   where jsonb_typeof(b.v) <> 'string' or char_length(b.v #>> '{}') > 50)
      else true
    end
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;
  if (select count(*) from jsonb_array_elements(v_answers))
     <> (select count(distinct lower(a.e ->> 'q')) from jsonb_array_elements(v_answers) as a(e)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_q';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'started_at'), 'null') = 'null' then
    v_started := now();
  elsif jsonb_typeof(p_payload -> 'started_at') = 'string' then
    begin
      v_started := (p_payload ->> 'started_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end;
    if v_started is null or not isfinite(v_started) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    v_started := least(greatest(v_started, now() - interval '7 days'), now());
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'duration_s'), 'null') = 'null' then
    v_duration := least(greatest(extract(epoch from now() - v_started), 0), 604800)::int;
  elsif jsonb_typeof(p_payload -> 'duration_s') = 'number' then
    -- Kẹp vào 0…7 ngày thay vì từ chối (tab luyện tập để mở lâu vẫn ghi được).
    v_duration := least(greatest(round((p_payload ->> 'duration_s')::numeric), 0), 604800)::int;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'duration_s';
  end if;

  -- Quiz phải xem được.
  if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
     or not public.can_view_item(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  -- Chế độ quiz (023, 026): forbidden kèm lý do (outbox cũ bỏ forbidden, không kẹt hàng đợi). Thi
  -- của người không sửa được chỉ qua start_exam / submit_exam, trên mọi quiz.
  v_secret := public.quiz_is_secret(v_quiz);
  if not public.can_edit_item(v_quiz) then
    if v_mode = 'exam' then
      raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
    elsif not public.quiz_allows(v_quiz, v_mode) then
      raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:' || v_mode;
    end if;
  end if;

  -- Lượt mới (client_id chưa có): giới hạn số lượt tạo mỗi phút và số lượt dở còn giữ, để một
  -- tài khoản không làm phình bảng hay thổi phồng thống kê của người soạn.
  if not exists (select 1 from public.attempts a where a.user_id = v_uid and a.client_id = v_client)
  then
    if (select count(*) from public.attempts a
        where a.user_id = v_uid and a.created_at > now() - interval '1 minute') >= 30 then
      raise exception 'rate_limited' using errcode = 'P0001', detail = 'attempts';
    end if;
    -- Giữ tối đa 19 lượt dở cũ + lượt sắp tạo = 20.
    delete from public.attempts a
    where a.id in (select o.id from public.attempts o
                   where o.user_id = v_uid and o.finished_at is null
                   order by o.updated_at desc, o.created_at desc
                   offset 19);
  end if;

  -- Một dòng mỗi (người, client_id); khoá dòng để các lần gửi song song của cùng lượt chạy tuần tự.
  insert into public.attempts (user_id, quiz_id, client_id, mode, config, started_at, duration_s)
  values (v_uid, v_quiz, v_client, v_mode, v_config, v_started, v_duration)
  on conflict (user_id, client_id) do nothing;
  select * into v_row from public.attempts a
  where a.user_id = v_uid and a.client_id = v_client
  for update;
  if v_row.quiz_id <> v_quiz or v_row.mode <> v_mode then
    raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
  end if;

  -- Gửi lại sau khi đã nộp: không đổi gì, trả kết quả đã lưu.
  if v_row.finished_at is not null then
    select coalesce(jsonb_agg(jsonb_build_object('q', s.e -> 'q', 'ok', s.e -> 'ok') order by p.o),
                    '[]'::jsonb)
    into v_results
    from jsonb_array_elements(v_answers) with ordinality as p(e, o)
    join jsonb_array_elements(v_row.answers) as s(e) on (s.e ->> 'q')::uuid = (p.e ->> 'q')::uuid;
    return jsonb_build_object(
      'attempt_id', v_row.id, 'final', true, 'replayed', true,
      'correct', v_row.correct, 'wrong', v_row.wrong, 'blank', v_row.blank, 'total', v_row.total,
      'score_pct', public.progress_score_pct(v_row.correct, v_row.total),
      'results', v_results);
  end if;

  -- Câu của lần gửi này có trong quiz: câu đã ghi giữ nguyên (lần đầu thắng), câu mới chấm lại.
  with p as (
    select (a.e ->> 'q')::uuid as q, coalesce(a.e -> 'c', 'null'::jsonb) as c,
           coalesce((a.e ->> 'f')::boolean, false) as f, a.o
    from jsonb_array_elements(v_answers) with ordinality as a(e, o)
  ),
  s as (
    select (a.e ->> 'q')::uuid as q, a.e as entry
    from jsonb_array_elements(v_row.answers) as a(e)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'entry', coalesce(s.entry, jsonb_build_object(
                      'q', x.id, 'c', p.c, 'ok', public.progress_grade(x.type, x.answer, p.c),
                      'f', p.f)),
           'new', s.entry is null)
         order by p.o), '[]'::jsonb)
  into v_calc
  from p
  join public.questions x on x.id = p.q and x.quiz_id = v_quiz
  left join s on s.q = p.q;

  -- Thống kê từng câu: chỉ câu mới ghi và không bỏ trống; quiz kín không bao giờ ghi.
  if not v_secret then
    insert into public.question_stats as qs
      (user_id, question_id, quiz_id, seen, correct, wrong, last_answered_at, last_wrong_at, last_ok)
    select v_uid, n.q, v_quiz, 1, n.ok::int, (not n.ok)::int, now(),
           case when not n.ok then now() end, n.ok
    from (select (c.e #>> '{entry,q}')::uuid as q, (c.e #>> '{entry,ok}')::boolean as ok
          from jsonb_array_elements(v_calc) as c(e)
          where (c.e ->> 'new')::boolean) as n
    where n.ok is not null
    on conflict (user_id, question_id) do update
    set seen = qs.seen + 1,
        correct = qs.correct + excluded.correct,
        wrong = qs.wrong + excluded.wrong,
        last_answered_at = now(),
        last_wrong_at = coalesce(excluded.last_wrong_at, qs.last_wrong_at),
        last_ok = excluded.last_ok;
  end if;

  -- Gộp: câu đã ghi trước mà lần này không gửi (giữ ở đầu) + câu của lần này theo thứ tự gửi.
  select coalesce(jsonb_agg(m.entry order by m.grp, m.o), '[]'::jsonb)
  into v_merged
  from (
    select 0 as grp, a.o, a.e as entry
    from jsonb_array_elements(v_row.answers) with ordinality as a(e, o)
    where not exists (select 1 from jsonb_array_elements(v_calc) as c(e)
                      where (c.e #>> '{entry,q}')::uuid = (a.e ->> 'q')::uuid)
    union all
    select 1, c.o, c.e -> 'entry'
    from jsonb_array_elements(v_calc) with ordinality as c(e, o)
  ) as m;

  select count(*) filter (where m.e -> 'ok' = 'true'::jsonb),
         count(*) filter (where m.e -> 'ok' = 'false'::jsonb),
         count(*) filter (where coalesce(m.e -> 'ok', 'null'::jsonb) = 'null'::jsonb),
         count(*)
  into v_correct, v_wrong, v_blank, v_total
  from jsonb_array_elements(v_merged) as m(e);

  -- Một lượt giữ tối đa 2000 câu (gửi nhiều phần cũng vậy). raise huỷ cả lần gọi, kể cả
  -- question_stats vừa ghi ở trên.
  if v_total > 2000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  -- Nộp mà không có câu nào được chấm (gửi rỗng, mọi câu đã bị xoá): không tính là một lượt
  -- 0%, để lượt ở trạng thái dở (không vào số lượt / điểm, được dọn như lượt dở khác).
  if v_final and v_total = 0 then
    v_final := false;
  end if;

  update public.attempts a
  set answers = v_merged,
      correct = v_correct,
      wrong = v_wrong,
      blank = v_blank,
      total = v_total,
      finished_at = case when v_final then now() else a.finished_at end,
      duration_s = case when v_final then v_duration else a.duration_s end,
      config = case when v_final then v_config else a.config end
  where a.id = v_row.id;

  select coalesce(jsonb_agg(jsonb_build_object('q', c.e #> '{entry,q}', 'ok', c.e #> '{entry,ok}')
                            order by c.o), '[]'::jsonb)
  into v_results
  from jsonb_array_elements(v_calc) with ordinality as c(e, o);

  return jsonb_build_object(
    'attempt_id', v_row.id, 'final', v_final, 'replayed', false,
    'correct', v_correct, 'wrong', v_wrong, 'blank', v_blank, 'total', v_total,
    'score_pct', public.progress_score_pct(v_correct, v_total),
    'results', v_results);
end;
$_$;


--
-- Name: submit_exam(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_exam(p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_lim jsonb := public.exam_limits();
  v_account boolean := public.is_account();
  v_uid uuid := case when public.is_account() then auth.uid() end;
  v_final boolean;
  v_answers jsonb;
  v_duration int;
  v_hash bytea;
  v_id uuid;
  s public.exam_sessions;
  v_created boolean := false;
  v_choices jsonb;
  v_secret boolean;
begin
  -- Dạng.
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'final'), 'null') = 'null' then
    v_final := true;
  elsif jsonb_typeof(p_payload -> 'final') = 'boolean' then
    v_final := (p_payload ->> 'final')::boolean;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'final';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'answers'), 'null') = 'null' then
    v_answers := '[]'::jsonb;
  elsif jsonb_typeof(p_payload -> 'answers') = 'array' then
    v_answers := p_payload -> 'answers';
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  if jsonb_array_length(v_answers) > (v_lim ->> 'answers_per_call')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_answers) as a(e)
    where jsonb_typeof(a.e) <> 'object'
       or jsonb_typeof(a.e -> 'q') is distinct from 'string'
       or (a.e ->> 'q') !~ c_uuid
       or not public.exam_valid_choice(a.e -> 'c')
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;
  if (select count(*) from jsonb_array_elements(v_answers))
     <> (select count(distinct lower(a.e ->> 'q')) from jsonb_array_elements(v_answers) as a(e)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_q';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'duration_s'), 'null') = 'null' then
    v_duration := null;
  elsif jsonb_typeof(p_payload -> 'duration_s') = 'number' then
    v_duration := least(greatest(round((p_payload ->> 'duration_s')::numeric), 0), 604800)::int;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'duration_s';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'session_id'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'session_id') <> 'string'
       or (p_payload ->> 'session_id') !~ c_uuid then
      raise exception 'invalid_input' using errcode = '22023', detail = 'session_id';
    end if;
    v_id := (p_payload ->> 'session_id')::uuid;
  end if;

  -- Tìm phiên (khoá dòng: các lần gửi song song của cùng phiên chạy tuần tự).
  if v_id is not null then
    s := public.exam_session_for(v_id, p_payload ->> 'secret', true);
  else
    if v_account then
      if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
         or (p_payload ->> 'client_id') !~ c_uuid then
        raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
      end if;
      select * into s from public.exam_sessions x
      where x.user_id = v_uid and x.client_id = (p_payload ->> 'client_id')::uuid
      for update;
    else
      v_hash := public.exam_secret_hash(p_payload ->> 'secret');
      if v_hash is null then
        raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
      end if;
      select * into s from public.exam_sessions x where x.secret_hash = v_hash for update;
    end if;
    if s.id is null then
      s := public.exam_create(p_payload, true);
      v_created := true;
      select * into s from public.exam_sessions x where x.id = s.id for update;
    elsif not public.can_view_item(s.quiz_id) then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
  end if;

  if s.submitted_at is not null then
    return public.exam_result(s.id, true);
  end if;
  -- Cố định thời gian, quá hạn (kể cả khoảng chờ mạng): chỉ chấm câu đã lưu trước hạn, bỏ câu
  -- trả lời vừa gửi. Thường job studyvault-finalize-exams đã nộp trước.
  if s.time_fixed and public.item_live(s.quiz_id)
     and now() > s.deadline_at + make_interval(secs => (v_lim ->> 'strict_grace_s')::int) then
    perform public.exam_finalize(s.id, s.choices, null, true);
    return public.exam_result(s.id, false);
  end if;
  if s.started_at < now() - make_interval(days => (v_lim ->> 'max_age_days')::int) then
    raise exception 'expired' using errcode = 'P0001';
  end if;
  if not public.item_live(s.quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  -- Gộp lựa chọn: chỉ câu thuộc phiên (và còn trong quiz), thu gọn theo kiểu câu; lần sau ghi
  -- đè lần trước. Phiên khách có trần dung lượng.
  select s.choices || coalesce(jsonb_object_agg(x.id::text,
                                                public.exam_compact_choice(x.type, a.e -> 'c')),
                               '{}'::jsonb)
  into v_choices
  from jsonb_array_elements(v_answers) as a(e)
  join public.questions x on x.id = (a.e ->> 'q')::uuid and x.quiz_id = s.quiz_id
  where (a.e ->> 'q')::uuid = any (s.question_ids);
  if s.user_id is null
     and octet_length(v_choices::text) > (v_lim ->> 'guest_choices_bytes')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'choices';
  end if;

  if not v_final then
    if s.saves >= (v_lim ->> case when s.time_fixed then 'strict_saves' else 'saves' end)::int then
      raise exception 'too_large' using errcode = 'P0001', detail = 'saves';
    end if;
    update public.exam_sessions x
    set choices = v_choices, saves = x.saves + 1
    where x.id = s.id;
    return jsonb_build_object(
      'session_id', s.id, 'final', false,
      'saved', (select count(*)::int from jsonb_object_keys(v_choices)),
      'saves', s.saves + 1,
      'deadline_at', s.deadline_at,
      'server_now', now());
  end if;

  -- Tài khoản: trần lượt nộp quiz kín trong một ngày UTC, đếm lúc nộp (trần lúc mở phiên không
  -- đủ: phiên mở hôm trước vẫn nộp được tới 7 ngày). Người sửa được bỏ qua như lúc mở. Khách
  -- không có trần lúc nộp: mỗi phiên khách đã tính vào guest_net_24h lúc tạo và bị xoá sau 12 giờ.
  v_secret := public.quiz_is_secret(s.quiz_id);
  if v_secret and s.user_id is not null and not public.can_edit_item(s.quiz_id) then
    perform public.exam_rate_hit('quiz_user_sub',
                                 public.exam_rate_key('u:' || s.user_id::text, s.quiz_id::text));
  end if;

  perform public.exam_finalize(s.id, v_choices, v_duration, false);
  return public.exam_result(s.id, false);
end;
$_$;


--
-- Name: toggle_flag(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.toggle_flag(p_question_id uuid, p_flagged boolean DEFAULT NULL::boolean) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
  v_quiz uuid;
  v_flagged boolean;
begin
  v_uid := public.progress_require_account();
  select x.quiz_id into v_quiz from public.questions x where x.id = p_question_id;
  if v_quiz is null or not public.can_view_item(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  insert into public.question_stats as qs (user_id, question_id, quiz_id, flagged)
  values (v_uid, p_question_id, v_quiz, coalesce(p_flagged, true))
  on conflict (user_id, question_id) do update
  set flagged = coalesce(p_flagged, not qs.flagged)
  returning qs.flagged into v_flagged;
  return v_flagged;
end;
$$;


--
-- Name: touch_last_seen(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.touch_last_seen() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update public.profiles set last_seen_at = now()
  where id = auth.uid()
    and not public.jwt_is_anonymous()
    and (last_seen_at is null or last_seen_at < now() - interval '1 hour');
$$;


--
-- Name: trash_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trash_item(p_item_id uuid) RETURNS timestamp with time zone
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_item public.items%rowtype;
begin
  select * into v_item from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_item.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_item.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  select * into v_item from public.items i where i.id = p_item_id for update;
  if v_item.deleted_at is null then
    perform set_config('studyvault.trash_rpc', 'on', true);
    update public.items set deleted_at = now(), deleted_by = auth.uid()
    where id = p_item_id
    returning * into v_item;
    perform set_config('studyvault.trash_rpc', 'off', true);
  end if;
  return v_item.deleted_at + public.trash_retention();
end;
$$;


--
-- Name: trash_purge_item_core(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trash_purge_item_core(p_item_id uuid) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_space uuid;
  v_paths text[];
begin
  select i.space_id into v_space from public.items i where i.id = p_item_id;
  if v_space is null then
    return '{}';
  end if;
  with p as (
    select f.storage_path as path from public.item_files f where f.item_id = p_item_id
    union
    select a.storage_path from public.assets a where a.item_id = p_item_id
  ), q as (
    insert into public.storage_gc_queue (area, path, space_id)
    select 'content', p.path, v_space from p
    on conflict (area, path) do nothing
    returning path
  )
  select coalesce(array_agg(p.path order by p.path), '{}') into v_paths from p;
  delete from public.items where id = p_item_id;
  return v_paths;
end;
$$;


--
-- Name: trash_purge_space_core(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trash_purge_space_core(p_space_id uuid) RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_cover text;
  v_paths text[];
begin
  select s.cover_path into v_cover from public.spaces s where s.id = p_space_id;
  if not found then
    return '{}';
  end if;
  with p as (
    select 'content'::text as area, f.storage_path as path
    from public.item_files f join public.items i on i.id = f.item_id
    where i.space_id = p_space_id
    union
    select 'content', a.storage_path from public.assets a where a.space_id = p_space_id
    union
    -- Chỉ ảnh bìa nằm dưới tiền tố của chính không gian này.
    select 'public', v_cover
    where v_cover like 'covers/' || p_space_id::text || '/%' and public.valid_file_path(v_cover)
  ), q as (
    insert into public.storage_gc_queue (area, path, space_id)
    select p.area, p.path, p_space_id from p
    on conflict (area, path) do nothing
    returning path
  )
  select coalesce(array_agg(p.path order by p.area, p.path), '{}') into v_paths from p;
  delete from public.spaces where id = p_space_id;
  return v_paths;
end;
$$;


--
-- Name: trash_retention(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trash_retention() RETURNS interval
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select interval '30 days';
$$;


--
-- Name: trash_space(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trash_space(p_space_id uuid) RETURNS timestamp with time zone
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_deleted timestamptz;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.deleted_at into v_deleted from public.spaces s where s.id = p_space_id for update;
  if v_deleted is null then
    perform set_config('studyvault.trash_rpc', 'on', true);
    update public.spaces set deleted_at = now(), deleted_by = auth.uid()
    where id = p_space_id
    returning deleted_at into v_deleted;
    perform set_config('studyvault.trash_rpc', 'off', true);
  end if;
  return v_deleted + public.trash_retention();
end;
$$;


--
-- Name: undo_import_run(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.undo_import_run(p_run_id uuid, p_force boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_run public.import_runs;
  v_item uuid;
  v_snap jsonb;
  v_after timestamptz;
  v_restored int := 0;
  v_deleted int := 0;
  v_reinserted int := 0;
  v_cnt int;
begin
  select * into v_run from public.import_runs r where r.id = p_run_id;
  if not found or not public.can_view_item(v_run.item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(v_run.item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_item := v_run.item_id;

  -- Khoá quiz / bài học (mọi lần ghi khác chờ), rồi đọc lại lần nhập dưới khoá.
  if v_run.kind = 'quiz' then
    perform public.quiz_guard(v_item, true);
  else
    perform public.lesson_guard(v_item, true);
  end if;
  select * into v_run from public.import_runs r where r.id = p_run_id for update;

  if v_run.undone_at is not null then
    raise exception 'already_undone' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.import_runs r
             where r.item_id = v_item and r.undone_at is null and r.id <> v_run.id
               and (r.created_at, r.id) > (v_run.created_at, v_run.id)) then
    raise exception 'not_latest' using errcode = 'P0001';
  end if;
  if not v_run.undoable or v_run.snapshot is null then
    raise exception 'not_undoable' using errcode = 'P0001';
  end if;
  if public.import_run_stale(v_run) and not coalesce(p_force, false) then
    raise exception 'stale' using errcode = 'P0001';
  end if;
  v_snap := v_run.snapshot;

  if v_run.kind = 'lesson' then
    perform public.save_lesson_core(v_item, jsonb_build_object(
      'body_md', v_snap -> 'body_md', 'toc', v_snap -> 'toc',
      'reading_minutes', v_snap -> 'reading_minutes', 'layout', v_snap -> 'layout',
      'tags', v_snap -> 'tags', 'title', v_snap -> 'title', 'summary', v_snap -> 'summary'));
    update public.lessons l
    set source = nullif(v_snap -> 'source', 'null'::jsonb)
    where l.item_id = v_item;
    v_restored := 1;
    select l.updated_at into v_after from public.lessons l where l.item_id = v_item;
  else
    begin
      -- Số câu trùng giữa lúc trả về: kiểm ở cuối (constraint deferrable của 007).
      set constraints public.questions_section_number_key deferred;

      -- (1) Câu lần nhập thêm.
      delete from public.questions x
      where x.quiz_id = v_item and x.id = any (v_run.inserted_question_ids);
      get diagnostics v_deleted = row_count;

      -- (2) Phần lần nhập tạo, nếu đã rỗng (người soạn có thể đã chuyển câu vào sau đó).
      delete from public.quiz_sections s
      where s.quiz_id = v_item and s.id = any (v_run.created_section_ids)
        and not exists (select 1 from public.questions x where x.section_id = s.id);

      -- (3) Phần trong ảnh chụp: còn thì trả giá trị cũ, mất thì chèn lại với id gốc.
      update public.quiz_sections s
      set key = r.key, title = r.title, description = r.description, sort_order = r.sort_order
      from jsonb_populate_recordset(null::public.quiz_sections, v_snap -> 'sections') as r
      where s.id = r.id and s.quiz_id = v_item
        and (s.key, s.title, s.description, s.sort_order)
            is distinct from (r.key, r.title, r.description, r.sort_order);
      insert into public.quiz_sections (id, quiz_id, key, title, description, sort_order,
                                        created_at, updated_at)
      select r.id, v_item, r.key, r.title, r.description, r.sort_order, r.created_at, r.updated_at
      from jsonb_populate_recordset(null::public.quiz_sections, v_snap -> 'sections') as r
      where not exists (select 1 from public.quiz_sections s where s.id = r.id);

      -- (4) Câu trong ảnh chụp: sửa tại chỗ theo id (giữ thống kê học), mất thì chèn lại id gốc.
      update public.questions x
      set section_id = r.section_id, number = r.number, type = r.type, stem_md = r.stem_md,
          options = r.options, answer = r.answer, explanation_md = r.explanation_md,
          lock_options = r.lock_options, tags = r.tags, difficulty = r.difficulty,
          source_ref = r.source_ref, sort_order = r.sort_order, flags = r.flags
      from jsonb_populate_recordset(null::public.questions, v_snap -> 'questions') as r
      where x.id = r.id and x.quiz_id = v_item
        and (x.section_id, x.number, x.type, x.stem_md, x.options, x.answer, x.explanation_md,
             x.lock_options, x.tags, x.difficulty, x.source_ref, x.sort_order, x.flags)
            is distinct from
            (r.section_id, r.number, r.type, r.stem_md, r.options, r.answer, r.explanation_md,
             r.lock_options, r.tags, r.difficulty, r.source_ref, r.sort_order, r.flags);
      get diagnostics v_restored = row_count;
      insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer,
                                    explanation_md, lock_options, tags, difficulty, source_ref,
                                    sort_order, flags, created_at, updated_at)
      select r.id, v_item, r.section_id, r.number, r.type, r.stem_md, r.options, r.answer,
             r.explanation_md, r.lock_options, r.tags, r.difficulty, r.source_ref, r.sort_order,
             r.flags, r.created_at, r.updated_at
      from jsonb_populate_recordset(null::public.questions, v_snap -> 'questions') as r
      where not exists (select 1 from public.questions x where x.id = r.id);
      get diagnostics v_reinserted = row_count;

      set constraints public.questions_section_number_key immediate;
    exception when unique_violation then
      raise exception 'undo_conflict' using errcode = 'P0001';
    end;

    -- (5) Ngôn ngữ và nguồn của quiz như trước lần nhập.
    update public.quizzes q
    set language = coalesce(v_snap #>> '{quiz,language}', q.language),
        source = nullif(v_snap #> '{quiz,source}', 'null'::jsonb)
    where q.item_id = v_item;
    select q.updated_at into v_after from public.quizzes q where q.item_id = v_item;
  end if;

  update public.import_runs r
  set undone_at = now(), undone_by = (select p.id from public.profiles p where p.id = auth.uid())
  where r.id = v_run.id;

  -- Hoàn tác không cưỡng bức đưa mục về đúng trạng thái sau lần nhập trước (nếu giữa hai lần không
  -- ai sửa): lần trước hoàn tác tiếp được mà không bị coi là "đã đổi".
  if not coalesce(p_force, false) then
    update public.import_runs r
    set target_updated_at = v_after
    where r.id = (select p.id from public.import_runs p
                  where p.item_id = v_item and p.undone_at is null
                  order by p.created_at desc, p.id desc limit 1)
      and r.target_updated_at is not distinct from v_run.base_updated_at;
  end if;

  return jsonb_build_object('restored', v_restored, 'deleted', v_deleted,
                            'reinserted', v_reinserted);
end;
$$;


--
-- Name: unlock_space(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.unlock_space(p_space_id uuid, p_password text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  c_max_failures constant int := 10;
  c_window constant interval := interval '15 minutes';
  v_uid uuid := auth.uid();
  v_space public.spaces%rowtype;
  v_hash text;
  v_failures int;
  v_oldest timestamptz;
  v_ok boolean;
  v_expires timestamptz;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;

  select * into v_space from public.spaces s
  where s.id = p_space_id and s.visibility = 'password'
    and ((s.status = 'published' and s.deleted_at is null) or public.can_edit_space(s.id));
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;

  -- Tuần tự hoá theo (người, không gian): gửi song song nhiều lượt không vượt được giới hạn.
  perform pg_advisory_xact_lock(hashtextextended(v_uid::text || ':' || p_space_id::text, 0));

  select count(*), min(a.created_at) into v_failures, v_oldest
  from public.unlock_attempts a
  where a.user_id = v_uid and a.space_id = p_space_id and not a.success
    and a.created_at > now() - c_window;
  if v_failures >= c_max_failures then
    return jsonb_build_object('ok', false, 'reason', 'rate_limited',
                              'retry_at', v_oldest + c_window);
  end if;

  select x.password_hash into v_hash from public.space_secrets x where x.space_id = p_space_id;
  v_ok := v_hash is not null and p_password is not null
          and extensions.crypt(p_password, v_hash) = v_hash;

  insert into public.unlock_attempts (space_id, user_id, success)
  values (p_space_id, v_uid, v_ok);

  if not v_ok then
    return jsonb_build_object('ok', false, 'reason', 'wrong_password',
                              'remaining', greatest(c_max_failures - v_failures - 1, 0));
  end if;

  v_expires := now() + v_space.grant_ttl;
  insert into public.space_grants (space_id, user_id, password_version, granted_at, expires_at)
  values (p_space_id, v_uid, v_space.password_version, now(), v_expires)
  on conflict (space_id, user_id) do update
    set password_version = excluded.password_version,
        granted_at = excluded.granted_at,
        expires_at = excluded.expires_at;

  return jsonb_build_object('ok', true, 'reason', 'ok', 'expires_at', v_expires);
end;
$$;


--
-- Name: user_progress(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.user_progress(p_user_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  if p_user_id is null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'user_id';
  end if;
  -- Kiểm quyền trước khi tra profile: người không phải admin không dò được id nào tồn tại.
  if p_user_id <> v_uid and not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_user_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return public.progress_overview(p_user_id);
end;
$$;


--
-- Name: valid_file_path(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.valid_file_path(p_path text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $_$
  select p_path is not null
     and char_length(p_path) between 3 and 512
     and p_path ~ '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$'
     and not exists (select 1 from unnest(string_to_array(p_path, '/')) s where s in ('.', '..'));
$_$;


--
-- Name: view_bump(uuid, uuid, date, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_bump(p_space_id uuid, p_item_key uuid, p_day date, p_views integer, p_visitors integer) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  insert into public.space_view_daily as d (space_id, item_key, day, views, visitors)
  values (p_space_id, p_item_key, p_day, p_views, p_visitors)
  on conflict (space_id, item_key, day) do update
    set views = d.views + excluded.views,
        visitors = d.visitors + excluded.visitors;
$$;


--
-- Name: view_client_ip(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_client_ip(p_headers jsonb) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
declare
  v_cf text := nullif(btrim(coalesce(p_headers ->> 'cf-connecting-ip', '')), '');
  v_hops text[];
  v_hop inet;
  v inet;
begin
  if v_cf is not null then
    v := public.view_parse_ip(v_cf);
  else
    v_hops := string_to_array(coalesce(p_headers ->> 'x-forwarded-for', ''), ',');
    for i in reverse coalesce(array_length(v_hops, 1), 0) .. 1 loop
      v_hop := public.view_parse_ip(btrim(v_hops[i]));
      exit when v_hop is null;
      if not public.view_ip_internal(v_hop) then
        v := v_hop;
        exit;
      end if;
    end loop;
  end if;
  if v is null then
    return null;
  elsif family(v) = 4 then
    return host(v);
  end if;
  return host(network(set_masklen(v, 64))) || '/64';
end;
$$;


--
-- Name: view_ip_cap(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_ip_cap() RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 1000;
$$;


--
-- Name: view_ip_internal(inet); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_ip_internal(p inet) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select p <<= any (array['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8',
                          '169.254.0.0/16', '100.64.0.0/10', '0.0.0.0/8', '::1/128', '::/128',
                          'fc00::/7', 'fe80::/10']::inet[]);
$$;


--
-- Name: view_is_bot(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_is_bot(p_ua text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select coalesce(btrim(p_ua), '') = ''
      or p_ua ~* '((?<!cu)bot|crawl|spider|slurp|archiver|facebookexternalhit|embedly|preview|headless|phantomjs|lighthouse|pagespeed|playwright|puppeteer|selenium|curl|wget|httpie|python|java/|okhttp|go-http|axios|node-fetch|undici|libwww|scrapy|feedfetcher|monitor|uptime)';
$$;


--
-- Name: view_no_ip_cap(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_no_ip_cap() RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 1000;
$$;


--
-- Name: view_parse_ip(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_parse_ip(p text) RETURNS inet
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $_$
declare
  v inet;
begin
  if p is null or char_length(p) > 45 or p !~ '^[0-9A-Fa-f:.]+$' then
    return null;
  end if;
  v := p::inet;
  if family(v) = 6 and v <<= '::ffff:0.0.0.0/96'::inet then
    v := '0.0.0.0'::inet + (v - '::ffff:0.0.0.0'::inet);
  end if;
  return v;
exception when others then
  return null;
end;
$_$;


--
-- Name: view_space_day_cap(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_space_day_cap() RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 20000;
$$;


--
-- Name: view_space_key(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_space_key() RETURNS uuid
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select '00000000-0000-0000-0000-000000000000'::uuid;
$$;


--
-- Name: view_visitor_key(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.view_visitor_key() RETURNS uuid
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid;
$$;


--
-- Name: annotations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.annotations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid DEFAULT auth.uid() NOT NULL,
    item_id uuid NOT NULL,
    kind text NOT NULL,
    anchor jsonb DEFAULT '{}'::jsonb NOT NULL,
    color text,
    label text,
    note_md text,
    ink jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT annotations_anchor_check CHECK (((jsonb_typeof(anchor) = 'object'::text) AND (octet_length((anchor)::text) <= 4096))),
    CONSTRAINT annotations_color_check CHECK ((color = ANY (ARRAY['yellow'::text, 'green'::text, 'blue'::text, 'pink'::text, 'purple'::text]))),
    CONSTRAINT annotations_ink_check CHECK ((octet_length((ink)::text) <= 65536)),
    CONSTRAINT annotations_kind_check CHECK ((kind = ANY (ARRAY['bookmark'::text, 'highlight'::text, 'note'::text, 'ink'::text]))),
    CONSTRAINT annotations_label_check CHECK ((char_length(label) <= 120)),
    CONSTRAINT annotations_note_md_check CHECK ((char_length(note_md) <= 5000))
);


--
-- Name: TABLE annotations; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.annotations IS 'Dấu trang / tô sáng / ghi chú / nét vẽ của người học. Chỉ chính chủ đọc (cả admin không, D-39); mất quyền xem mục thì dòng bị ẩn. Xoá dòng đã ẩn qua RPC delete_my_annotations.';


--
-- Name: app_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_migrations (
    id text NOT NULL,
    applied_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE app_migrations; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.app_migrations IS 'File migration nào đã chạy. Mỗi file tự ghi dòng của mình ở cuối. Chỉ đọc trong SQL Editor.';


--
-- Name: assets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.assets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    space_id uuid NOT NULL,
    item_id uuid,
    name text NOT NULL,
    storage_path text NOT NULL,
    mime text NOT NULL,
    size_bytes bigint NOT NULL,
    width integer,
    height integer,
    sha256 text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT assets_height_check CHECK (((height >= 1) AND (height <= 20000))),
    CONSTRAINT assets_mime_check CHECK ((mime = ANY (ARRAY['image/png'::text, 'image/jpeg'::text, 'image/webp'::text, 'image/gif'::text, 'image/avif'::text, 'application/pdf'::text]))),
    CONSTRAINT assets_name_check CHECK (((name ~ '^[a-z0-9]([a-z0-9._-]*[a-z0-9_-])?$'::text) AND (char_length(name) <= 120))),
    CONSTRAINT assets_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT assets_size_bytes_check CHECK (((size_bytes >= 1) AND (size_bytes <= 10485760))),
    CONSTRAINT assets_storage_path_check CHECK ((char_length(storage_path) <= 512)),
    CONSTRAINT assets_width_check CHECK (((width >= 1) AND (width <= 20000)))
);


--
-- Name: attempts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attempts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    quiz_id uuid NOT NULL,
    client_id uuid NOT NULL,
    mode text NOT NULL,
    config jsonb DEFAULT '{}'::jsonb NOT NULL,
    answers jsonb DEFAULT '[]'::jsonb NOT NULL,
    correct integer DEFAULT 0 NOT NULL,
    wrong integer DEFAULT 0 NOT NULL,
    blank integer DEFAULT 0 NOT NULL,
    total integer DEFAULT 0 NOT NULL,
    duration_s integer DEFAULT 0 NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT attempts_answers_check CHECK (((jsonb_typeof(answers) = 'array'::text) AND (jsonb_array_length(answers) <= 2000))),
    CONSTRAINT attempts_blank_check CHECK ((blank >= 0)),
    CONSTRAINT attempts_check CHECK ((((correct + wrong) + blank) = total)),
    CONSTRAINT attempts_config_check CHECK (((jsonb_typeof(config) = 'object'::text) AND (octet_length((config)::text) <= 4096))),
    CONSTRAINT attempts_correct_check CHECK ((correct >= 0)),
    CONSTRAINT attempts_duration_s_check CHECK (((duration_s >= 0) AND (duration_s <= 604800))),
    CONSTRAINT attempts_mode_check CHECK ((mode = ANY (ARRAY['practice'::text, 'exam'::text]))),
    CONSTRAINT attempts_total_check CHECK ((total >= 0)),
    CONSTRAINT attempts_wrong_check CHECK ((wrong >= 0))
);


--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs (
    id bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_id uuid,
    actor_name text,
    actor_role text DEFAULT 'system'::text NOT NULL,
    action text NOT NULL,
    entity text NOT NULL,
    entity_id text,
    entity_label text,
    space_id uuid,
    item_id uuid,
    diff jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT audit_logs_action_check CHECK ((action = ANY (ARRAY['insert'::text, 'update'::text, 'delete'::text, 'trash'::text, 'restore'::text, 'publish'::text, 'unpublish'::text, 'password_change'::text, 'bulk_insert'::text, 'bulk_update'::text, 'bulk_delete'::text, 'undo'::text]))),
    CONSTRAINT audit_logs_actor_name_check CHECK ((char_length(actor_name) <= 80)),
    CONSTRAINT audit_logs_actor_role_check CHECK ((actor_role = ANY (ARRAY['system'::text, 'visitor'::text, 'anonymous'::text, 'member'::text, 'editor'::text, 'admin'::text]))),
    CONSTRAINT audit_logs_diff_check CHECK (((jsonb_typeof(diff) = 'object'::text) AND (octet_length((diff)::text) <= 16384))),
    CONSTRAINT audit_logs_entity_check CHECK (((char_length(entity) >= 1) AND (char_length(entity) <= 40))),
    CONSTRAINT audit_logs_entity_id_check CHECK ((char_length(entity_id) <= 200)),
    CONSTRAINT audit_logs_entity_label_check CHECK ((char_length(entity_label) <= 200))
);


--
-- Name: TABLE audit_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.audit_logs IS 'Nhật ký thao tác (P6-03, D-43). Chỉ trigger ghi; admin đọc hết, biên tập viên đọc dòng của không gian sửa được.';


--
-- Name: audit_logs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.audit_logs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.audit_logs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: backup_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.backup_requests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.backup_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: exam_rate; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_rate (
    scope text NOT NULL,
    key bytea NOT NULL,
    window_start timestamp with time zone NOT NULL,
    n integer DEFAULT 0 NOT NULL,
    CONSTRAINT exam_rate_n_check CHECK ((n >= 0)),
    CONSTRAINT exam_rate_scope_check CHECK ((scope = ANY (ARRAY['user_min'::text, 'quiz_user'::text, 'quiz_user_sub'::text, 'guest_net_24h'::text])))
);


--
-- Name: TABLE exam_rate; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_rate IS 'Bộ đếm giới hạn thi (023, D-51): khoá sha256(muối ngày || danh tính || phụ). Job prune_exam_data giữ 2 ngày.';


--
-- Name: invite_codes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.invite_codes (
    code text NOT NULL,
    note text,
    role text DEFAULT 'member'::text NOT NULL,
    max_uses integer DEFAULT 1 NOT NULL,
    used_count integer DEFAULT 0 NOT NULL,
    expires_at timestamp with time zone,
    revoked_at timestamp with time zone,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    space_id uuid,
    CONSTRAINT invite_codes_code_check CHECK ((code ~ '^[A-Z2-7]{12}$'::text)),
    CONSTRAINT invite_codes_max_uses_check CHECK (((max_uses >= 1) AND (max_uses <= 1000))),
    CONSTRAINT invite_codes_note_check CHECK ((char_length(note) <= 200)),
    CONSTRAINT invite_codes_role_check CHECK ((role = ANY (ARRAY['member'::text, 'editor'::text]))),
    CONSTRAINT invite_codes_used_count_check CHECK ((used_count >= 0))
);


--
-- Name: TABLE invite_codes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.invite_codes IS 'Mã mời đăng ký (D-18). Chỉ admin đọc; tạo / thu hồi qua RPC; used_count chỉ trigger tăng.';


--
-- Name: COLUMN invite_codes.space_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.invite_codes.space_id IS 'Không gian người đăng ký bằng mã này tự được thêm vào (space_members, vai trò viewer).';


--
-- Name: invite_redemptions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.invite_redemptions (
    user_id uuid NOT NULL,
    code text NOT NULL,
    redeemed_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: item_files; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.item_files (
    item_id uuid NOT NULL,
    storage_path text NOT NULL,
    original_name text,
    mime text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text,
    page_count integer,
    allow_download boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT item_files_mime_check CHECK ((mime = ANY (ARRAY['application/pdf'::text, 'text/html'::text]))),
    CONSTRAINT item_files_original_name_check CHECK (((char_length(original_name) >= 1) AND (char_length(original_name) <= 255))),
    CONSTRAINT item_files_page_count_check CHECK (((page_count >= 1) AND (page_count <= 100000))),
    CONSTRAINT item_files_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT item_files_size_bytes_check CHECK (((size_bytes >= 1) AND (size_bytes <= 52428800))),
    CONSTRAINT item_files_storage_path_check CHECK ((char_length(storage_path) <= 512))
);


--
-- Name: items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    space_id uuid NOT NULL,
    type text NOT NULL,
    slug text NOT NULL,
    title text NOT NULL,
    summary text,
    group_label text,
    sort_order integer DEFAULT 0 NOT NULL,
    status text DEFAULT 'draft'::text NOT NULL,
    created_by uuid,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_by uuid,
    CONSTRAINT items_group_label_check CHECK ((char_length(group_label) <= 80)),
    CONSTRAINT items_slug_check CHECK (((slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'::text) AND ((char_length(slug) >= 1) AND (char_length(slug) <= 80)))),
    CONSTRAINT items_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text]))),
    CONSTRAINT items_summary_check CHECK ((char_length(summary) <= 500)),
    CONSTRAINT items_title_check CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 200))),
    CONSTRAINT items_type_check CHECK ((type = ANY (ARRAY['quiz'::text, 'lesson'::text, 'pdf'::text, 'html'::text, 'link'::text])))
);


--
-- Name: COLUMN items.deleted_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.items.deleted_by IS 'Người chuyển mục vào thùng rác (trash_item).';


--
-- Name: lesson_progress; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lesson_progress (
    user_id uuid NOT NULL,
    item_id uuid NOT NULL,
    "position" jsonb DEFAULT '{}'::jsonb NOT NULL,
    completed_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lesson_progress_position_check CHECK (((jsonb_typeof("position") = 'object'::text) AND (octet_length(("position")::text) <= 1024)))
);


--
-- Name: lesson_search; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lesson_search (
    item_id uuid NOT NULL,
    body_text text DEFAULT ''::text NOT NULL,
    tsv tsvector DEFAULT ''::tsvector NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: lessons; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lessons (
    item_id uuid NOT NULL,
    body_md text DEFAULT ''::text NOT NULL,
    layout text DEFAULT 'flow'::text NOT NULL,
    tags text[] DEFAULT '{}'::text[] NOT NULL,
    toc jsonb DEFAULT '[]'::jsonb NOT NULL,
    reading_minutes integer DEFAULT 0 NOT NULL,
    source jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lessons_body_md_check CHECK ((char_length(body_md) <= 500000)),
    CONSTRAINT lessons_layout_check CHECK ((layout = ANY (ARRAY['flow'::text, 'paged'::text]))),
    CONSTRAINT lessons_reading_minutes_check CHECK (((reading_minutes >= 0) AND (reading_minutes <= 10000))),
    CONSTRAINT lessons_source_check CHECK (((source IS NULL) OR (jsonb_typeof(source) = 'object'::text))),
    CONSTRAINT lessons_tags_check CHECK ((cardinality(tags) <= 20)),
    CONSTRAINT lessons_toc_check CHECK ((jsonb_typeof(toc) = 'array'::text))
);


--
-- Name: links; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.links (
    item_id uuid NOT NULL,
    url text NOT NULL,
    note_md text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT links_note_md_check CHECK ((char_length(note_md) <= 20000)),
    CONSTRAINT links_url_check CHECK (((url ~ '^https?://'::text) AND (char_length(url) <= 2000)))
);


--
-- Name: ops_status; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_status (
    key text NOT NULL,
    value jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ops_status_key_check CHECK ((key ~ '^[a-z0-9_.-]{1,60}$'::text)),
    CONSTRAINT ops_status_value_check CHECK (((jsonb_typeof(value) = 'object'::text) AND (octet_length((value)::text) <= 16384)))
);


--
-- Name: TABLE ops_status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_status IS 'Trạng thái vận hành (P6-23, D-47): backup.sh trên VPS ghi bằng postgres; admin đọc qua admin_status().';


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    email text,
    display_name text NOT NULL,
    role text DEFAULT 'member'::text NOT NULL,
    disabled boolean DEFAULT false NOT NULL,
    last_seen_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT profiles_display_name_check CHECK (((char_length(btrim(display_name)) >= 1) AND (char_length(btrim(display_name)) <= 80))),
    CONSTRAINT profiles_role_check CHECK ((role = ANY (ARRAY['member'::text, 'editor'::text, 'admin'::text])))
);


--
-- Name: TABLE profiles; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.profiles IS 'Một dòng cho mỗi tài khoản thật (phiên ẩn danh không có). role / disabled chỉ admin đổi.';


--
-- Name: prompt_overrides; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.prompt_overrides (
    template_id text NOT NULL,
    body text NOT NULL,
    based_on_version integer NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT prompt_overrides_based_on_version_check CHECK (((based_on_version >= 1) AND (based_on_version <= 9999))),
    CONSTRAINT prompt_overrides_body_check CHECK ((((char_length(body) >= 1) AND (char_length(body) <= 50000)) AND (body ~ '\S'::text))),
    CONSTRAINT prompt_overrides_template_id_check CHECK (((template_id ~ '^[a-z0-9]+(-[a-z0-9]+)*$'::text) AND (char_length(template_id) <= 40)))
);


--
-- Name: question_asset_refs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.question_asset_refs (
    question_id uuid NOT NULL,
    quiz_id uuid NOT NULL,
    name text NOT NULL,
    part text NOT NULL,
    CONSTRAINT question_asset_refs_name_check CHECK (((char_length(name) >= 1) AND (char_length(name) <= 200))),
    CONSTRAINT question_asset_refs_part_check CHECK ((part = ANY (ARRAY['stem'::text, 'option'::text, 'explanation'::text])))
);


--
-- Name: TABLE question_asset_refs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.question_asset_refs IS 'Ảnh asset: mà câu hỏi tham chiếu theo phần (023, D-52). Trigger duy trì; không client nào đọc.';


--
-- Name: question_stats; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.question_stats (
    user_id uuid NOT NULL,
    question_id uuid NOT NULL,
    quiz_id uuid NOT NULL,
    seen integer DEFAULT 0 NOT NULL,
    correct integer DEFAULT 0 NOT NULL,
    wrong integer DEFAULT 0 NOT NULL,
    last_answered_at timestamp with time zone,
    last_wrong_at timestamp with time zone,
    last_ok boolean,
    flagged boolean DEFAULT false NOT NULL,
    due_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    srs_ease real DEFAULT 2.5 NOT NULL,
    srs_interval_days integer DEFAULT 0 NOT NULL,
    srs_reps integer DEFAULT 0 NOT NULL,
    CONSTRAINT question_stats_correct_check CHECK ((correct >= 0)),
    CONSTRAINT question_stats_seen_check CHECK ((seen >= 0)),
    CONSTRAINT question_stats_srs_ease_check CHECK (((srs_ease >= (1.3)::real) AND (srs_ease <= (3.0)::real))),
    CONSTRAINT question_stats_srs_interval_check CHECK (((srs_interval_days >= 0) AND (srs_interval_days <= 3650))),
    CONSTRAINT question_stats_srs_reps_check CHECK ((srs_reps >= 0)),
    CONSTRAINT question_stats_wrong_check CHECK ((wrong >= 0))
);


--
-- Name: COLUMN question_stats.due_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.question_stats.due_at IS 'Lần ôn tới (013_srs, trigger question_stats_srs). null = chưa có lịch.';


--
-- Name: COLUMN question_stats.srs_ease; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.question_stats.srs_ease IS 'Hệ số dễ SM-2 (1.3..3.0, mặc định 2.5).';


--
-- Name: COLUMN question_stats.srs_interval_days; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.question_stats.srs_interval_days IS 'Khoảng ôn hiện tại (ngày, 0..3650).';


--
-- Name: COLUMN question_stats.srs_reps; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.question_stats.srs_reps IS 'Số lần ôn đúng liên tiếp đúng hạn.';


--
-- Name: questions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.questions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    quiz_id uuid NOT NULL,
    section_id uuid NOT NULL,
    number integer NOT NULL,
    type text NOT NULL,
    stem_md text NOT NULL,
    options jsonb DEFAULT '[]'::jsonb NOT NULL,
    answer jsonb NOT NULL,
    explanation_md text,
    lock_options boolean DEFAULT false NOT NULL,
    tags text[] DEFAULT '{}'::text[] NOT NULL,
    difficulty smallint,
    source_ref text,
    sort_order integer DEFAULT 0 NOT NULL,
    flags text[] DEFAULT '{}'::text[] NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT questions_difficulty_check CHECK (((difficulty >= 1) AND (difficulty <= 3))),
    CONSTRAINT questions_explanation_md_check CHECK ((char_length(explanation_md) <= 10000)),
    CONSTRAINT questions_flags_check CHECK ((cardinality(flags) <= 20)),
    CONSTRAINT questions_number_check CHECK ((number >= 1)),
    CONSTRAINT questions_options_check CHECK ((jsonb_typeof(options) = 'array'::text)),
    CONSTRAINT questions_source_ref_check CHECK ((char_length(source_ref) <= 200)),
    CONSTRAINT questions_stem_md_check CHECK (((char_length(stem_md) >= 1) AND (char_length(stem_md) <= 5000))),
    CONSTRAINT questions_tags_check CHECK ((cardinality(tags) <= 20)),
    CONSTRAINT questions_type_check CHECK ((type = ANY (ARRAY['single'::text, 'multiple'::text, 'true_false'::text, 'short_text'::text])))
);


--
-- Name: quiz_sections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.quiz_sections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    quiz_id uuid NOT NULL,
    key text NOT NULL,
    title text NOT NULL,
    description text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT quiz_sections_description_check CHECK ((char_length(description) <= 2000)),
    CONSTRAINT quiz_sections_key_check CHECK ((key ~ '^[a-z0-9_-]{1,32}$'::text)),
    CONSTRAINT quiz_sections_title_check CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 200)))
);


--
-- Name: quizzes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.quizzes (
    item_id uuid NOT NULL,
    settings jsonb DEFAULT '{}'::jsonb NOT NULL,
    language text DEFAULT 'vi'::text NOT NULL,
    source jsonb,
    question_count integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT quizzes_language_check CHECK ((language ~ '^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$'::text)),
    CONSTRAINT quizzes_question_count_check CHECK ((question_count >= 0)),
    CONSTRAINT quizzes_settings_check CHECK ((jsonb_typeof(settings) = 'object'::text)),
    CONSTRAINT quizzes_source_check CHECK (((source IS NULL) OR (jsonb_typeof(source) = 'object'::text)))
);


--
-- Name: restore_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.restore_requests (
    id bigint NOT NULL,
    requested_by uuid,
    admin_email text NOT NULL,
    object_key text NOT NULL,
    size_bytes bigint,
    status text DEFAULT 'code_sent'::text NOT NULL,
    code_hash text,
    code_expires_at timestamp with time zone,
    code_attempts integer DEFAULT 0 NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    confirmed_at timestamp with time zone,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    safety_backup text,
    error text,
    CONSTRAINT restore_requests_admin_email_check CHECK (((char_length(admin_email) >= 3) AND (char_length(admin_email) <= 254))),
    CONSTRAINT restore_requests_check CHECK (((status = 'code_sent'::text) OR (code_hash IS NULL))),
    CONSTRAINT restore_requests_code_hash_check CHECK (((code_hash IS NULL) OR (code_hash ~ '^[0-9a-f]{64}$'::text))),
    CONSTRAINT restore_requests_error_check CHECK (((error IS NULL) OR (char_length(error) <= 500))),
    CONSTRAINT restore_requests_object_key_check CHECK ((object_key ~ '^studyvault/backups/studyvault-[0-9]{8}-[0-9]{6}\.tar\.enc$'::text)),
    CONSTRAINT restore_requests_safety_backup_check CHECK (((safety_backup IS NULL) OR (char_length(safety_backup) <= 120))),
    CONSTRAINT restore_requests_size_bytes_check CHECK (((size_bytes IS NULL) OR (size_bytes >= 0))),
    CONSTRAINT restore_requests_status_check CHECK ((status = ANY (ARRAY['code_sent'::text, 'pending'::text, 'running'::text, 'done'::text, 'failed'::text, 'expired'::text])))
);


--
-- Name: TABLE restore_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.restore_requests IS 'Yêu cầu khôi phục từ bản sao lưu R2 (P6-35, D-67): Edge Function restore tạo + xác nhận bằng OTP, restore-r2.sh trên VPS thực hiện.';


--
-- Name: restore_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.restore_requests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.restore_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: site_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.site_settings (
    id boolean DEFAULT true NOT NULL,
    site_name text DEFAULT 'StudyVault'::text NOT NULL,
    tagline text,
    og_image_path text,
    default_grant_ttl interval DEFAULT '30 days'::interval NOT NULL,
    signup_enabled boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT site_settings_default_grant_ttl_check CHECK (((default_grant_ttl >= '01:00:00'::interval) AND (default_grant_ttl <= '365 days'::interval))),
    CONSTRAINT site_settings_id_check CHECK (id),
    CONSTRAINT site_settings_site_name_check CHECK (((char_length(site_name) >= 1) AND (char_length(site_name) <= 60))),
    CONSTRAINT site_settings_tagline_check CHECK ((char_length(tagline) <= 200))
);


--
-- Name: TABLE site_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.site_settings IS 'Đúng một dòng. Ai cũng đọc được; chỉ admin sửa. signup_enabled = false tạm ngừng mọi mã mời.';


--
-- Name: space_grants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.space_grants (
    space_id uuid NOT NULL,
    user_id uuid NOT NULL,
    password_version integer NOT NULL,
    granted_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: space_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.space_members (
    space_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text DEFAULT 'viewer'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT space_members_role_check CHECK ((role = ANY (ARRAY['viewer'::text, 'editor'::text])))
);


--
-- Name: space_secrets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.space_secrets (
    space_id uuid NOT NULL,
    password_hash text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: space_view_daily; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.space_view_daily (
    space_id uuid NOT NULL,
    item_key uuid DEFAULT '00000000-0000-0000-0000-000000000000'::uuid NOT NULL,
    day date NOT NULL,
    views integer DEFAULT 0 NOT NULL,
    visitors integer DEFAULT 0 NOT NULL,
    CONSTRAINT space_view_daily_views_check CHECK ((views >= 0)),
    CONSTRAINT space_view_daily_visitors_check CHECK ((visitors >= 0))
);


--
-- Name: TABLE space_view_daily; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.space_view_daily IS 'Lượt xem theo ngày UTC (P6-24, D-47): item_key toàn 0 = cả không gian. Job 021b giữ 400 ngày.';


--
-- Name: storage_gc_queue; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.storage_gc_queue (
    id bigint NOT NULL,
    area text NOT NULL,
    path text NOT NULL,
    space_id uuid,
    enqueued_at timestamp with time zone DEFAULT now() NOT NULL,
    claimed_at timestamp with time zone,
    attempts integer DEFAULT 0 NOT NULL,
    CONSTRAINT storage_gc_queue_area_check CHECK ((area = ANY (ARRAY['content'::text, 'public'::text]))),
    CONSTRAINT storage_gc_queue_path_check CHECK (((char_length(path) >= 3) AND (char_length(path) <= 512)))
);


--
-- Name: storage_gc_queue_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.storage_gc_queue ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.storage_gc_queue_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: unlock_attempts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.unlock_attempts (
    id bigint NOT NULL,
    space_id uuid NOT NULL,
    user_id uuid NOT NULL,
    success boolean NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: unlock_attempts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.unlock_attempts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.unlock_attempts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: view_ip_day; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.view_ip_day (
    day date NOT NULL,
    ip_hash bytea NOT NULL,
    n integer DEFAULT 0 NOT NULL
);


--
-- Name: TABLE view_ip_day; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.view_ip_day IS 'Số lượt đã đếm theo IP đã băm (IPv6: /64) trong ngày (P6-24, D-47). Job 021b giữ 2 ngày.';


--
-- Name: view_salts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.view_salts (
    day date NOT NULL,
    salt bytea NOT NULL,
    CONSTRAINT view_salts_salt_check CHECK ((octet_length(salt) >= 16))
);


--
-- Name: TABLE view_salts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.view_salts IS 'Muối băm IP theo ngày UTC (P6-24, D-47). Không client nào đọc được; job 021b xoá khi hết ngày.';


--
-- Name: view_seen; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.view_seen (
    day date NOT NULL,
    hash bytea NOT NULL,
    space_id uuid NOT NULL,
    item_key uuid NOT NULL
);


--
-- Name: TABLE view_seen; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.view_seen IS 'Mã người xem đã đếm trong ngày (P6-24, D-47): chống trùng. Job 021b giữ 2 ngày.';


--
-- Name: annotations annotations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.annotations
    ADD CONSTRAINT annotations_pkey PRIMARY KEY (id);


--
-- Name: app_migrations app_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_migrations
    ADD CONSTRAINT app_migrations_pkey PRIMARY KEY (id);


--
-- Name: assets assets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_pkey PRIMARY KEY (id);


--
-- Name: assets assets_space_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_space_id_name_key UNIQUE (space_id, name);


--
-- Name: assets assets_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_storage_path_key UNIQUE (storage_path);


--
-- Name: attempts attempts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempts
    ADD CONSTRAINT attempts_pkey PRIMARY KEY (id);


--
-- Name: attempts attempts_user_client_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempts
    ADD CONSTRAINT attempts_user_client_key UNIQUE (user_id, client_id);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (id);


--
-- Name: backup_requests backup_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.backup_requests
    ADD CONSTRAINT backup_requests_pkey PRIMARY KEY (id);


--
-- Name: exam_rate exam_rate_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_rate
    ADD CONSTRAINT exam_rate_pkey PRIMARY KEY (scope, key, window_start);


--
-- Name: exam_sessions exam_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_sessions
    ADD CONSTRAINT exam_sessions_pkey PRIMARY KEY (id);


--
-- Name: exam_sessions exam_sessions_secret_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_sessions
    ADD CONSTRAINT exam_sessions_secret_hash_key UNIQUE (secret_hash);


--
-- Name: import_runs import_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.import_runs
    ADD CONSTRAINT import_runs_pkey PRIMARY KEY (id);


--
-- Name: invite_codes invite_codes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_codes
    ADD CONSTRAINT invite_codes_pkey PRIMARY KEY (code);


--
-- Name: invite_redemptions invite_redemptions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_redemptions
    ADD CONSTRAINT invite_redemptions_pkey PRIMARY KEY (user_id);


--
-- Name: item_files item_files_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.item_files
    ADD CONSTRAINT item_files_pkey PRIMARY KEY (item_id);


--
-- Name: item_files item_files_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.item_files
    ADD CONSTRAINT item_files_storage_path_key UNIQUE (storage_path);


--
-- Name: items items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_pkey PRIMARY KEY (id);


--
-- Name: items items_space_id_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_space_id_slug_key UNIQUE (space_id, slug);


--
-- Name: lesson_progress lesson_progress_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_pkey PRIMARY KEY (user_id, item_id);


--
-- Name: lesson_search lesson_search_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_search
    ADD CONSTRAINT lesson_search_pkey PRIMARY KEY (item_id);


--
-- Name: lessons lessons_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lessons
    ADD CONSTRAINT lessons_pkey PRIMARY KEY (item_id);


--
-- Name: links links_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.links
    ADD CONSTRAINT links_pkey PRIMARY KEY (item_id);


--
-- Name: ops_status ops_status_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_status
    ADD CONSTRAINT ops_status_pkey PRIMARY KEY (key);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: prompt_overrides prompt_overrides_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.prompt_overrides
    ADD CONSTRAINT prompt_overrides_pkey PRIMARY KEY (template_id);


--
-- Name: question_asset_refs question_asset_refs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_asset_refs
    ADD CONSTRAINT question_asset_refs_pkey PRIMARY KEY (question_id, name, part);


--
-- Name: question_stats question_stats_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_stats
    ADD CONSTRAINT question_stats_pkey PRIMARY KEY (user_id, question_id);


--
-- Name: questions questions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_pkey PRIMARY KEY (id);


--
-- Name: questions questions_section_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_section_number_key UNIQUE (section_id, number) DEFERRABLE;


--
-- Name: quiz_sections quiz_sections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quiz_sections
    ADD CONSTRAINT quiz_sections_pkey PRIMARY KEY (id);


--
-- Name: quiz_sections quiz_sections_quiz_id_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quiz_sections
    ADD CONSTRAINT quiz_sections_quiz_id_key_key UNIQUE (quiz_id, key);


--
-- Name: quizzes quizzes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quizzes
    ADD CONSTRAINT quizzes_pkey PRIMARY KEY (item_id);


--
-- Name: restore_requests restore_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restore_requests
    ADD CONSTRAINT restore_requests_pkey PRIMARY KEY (id);


--
-- Name: site_settings site_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.site_settings
    ADD CONSTRAINT site_settings_pkey PRIMARY KEY (id);


--
-- Name: space_grants space_grants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_grants
    ADD CONSTRAINT space_grants_pkey PRIMARY KEY (space_id, user_id);


--
-- Name: space_members space_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_members
    ADD CONSTRAINT space_members_pkey PRIMARY KEY (space_id, user_id);


--
-- Name: space_secrets space_secrets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_secrets
    ADD CONSTRAINT space_secrets_pkey PRIMARY KEY (space_id);


--
-- Name: space_view_daily space_view_daily_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_view_daily
    ADD CONSTRAINT space_view_daily_pkey PRIMARY KEY (space_id, item_key, day);


--
-- Name: spaces spaces_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.spaces
    ADD CONSTRAINT spaces_pkey PRIMARY KEY (id);


--
-- Name: spaces spaces_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.spaces
    ADD CONSTRAINT spaces_slug_key UNIQUE (slug);


--
-- Name: storage_gc_queue storage_gc_queue_area_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_gc_queue
    ADD CONSTRAINT storage_gc_queue_area_path_key UNIQUE (area, path);


--
-- Name: storage_gc_queue storage_gc_queue_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_gc_queue
    ADD CONSTRAINT storage_gc_queue_pkey PRIMARY KEY (id);


--
-- Name: unlock_attempts unlock_attempts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unlock_attempts
    ADD CONSTRAINT unlock_attempts_pkey PRIMARY KEY (id);


--
-- Name: view_ip_day view_ip_day_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.view_ip_day
    ADD CONSTRAINT view_ip_day_pkey PRIMARY KEY (day, ip_hash);


--
-- Name: view_salts view_salts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.view_salts
    ADD CONSTRAINT view_salts_pkey PRIMARY KEY (day);


--
-- Name: view_seen view_seen_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.view_seen
    ADD CONSTRAINT view_seen_pkey PRIMARY KEY (day, hash, space_id, item_key);


--
-- Name: annotations_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX annotations_item_idx ON public.annotations USING btree (item_id);


--
-- Name: annotations_user_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX annotations_user_item_idx ON public.annotations USING btree (user_id, item_id);


--
-- Name: assets_created_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assets_created_by_idx ON public.assets USING btree (created_by);


--
-- Name: assets_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assets_item_idx ON public.assets USING btree (item_id) WHERE (item_id IS NOT NULL);


--
-- Name: assets_sha256_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assets_sha256_idx ON public.assets USING btree (space_id, sha256) WHERE (sha256 IS NOT NULL);


--
-- Name: attempts_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attempts_quiz_idx ON public.attempts USING btree (quiz_id, finished_at DESC);


--
-- Name: attempts_user_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attempts_user_quiz_idx ON public.attempts USING btree (user_id, quiz_id, finished_at DESC);


--
-- Name: audit_logs_actor_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_actor_idx ON public.audit_logs USING btree (actor_id, created_at DESC) WHERE (actor_id IS NOT NULL);


--
-- Name: audit_logs_created_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_created_idx ON public.audit_logs USING btree (created_at DESC, id DESC);


--
-- Name: audit_logs_space_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_space_idx ON public.audit_logs USING btree (space_id, created_at DESC) WHERE (space_id IS NOT NULL);


--
-- Name: backup_requests_one_open; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX backup_requests_one_open ON public.backup_requests USING btree ((true)) WHERE (status = ANY (ARRAY['pending'::text, 'running'::text]));


--
-- Name: backup_requests_requested_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX backup_requests_requested_at_idx ON public.backup_requests USING btree (requested_at DESC);


--
-- Name: exam_rate_window_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_rate_window_idx ON public.exam_rate USING btree (window_start);


--
-- Name: exam_sessions_attempt_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_attempt_idx ON public.exam_sessions USING btree (attempt_id) WHERE (attempt_id IS NOT NULL);


--
-- Name: exam_sessions_guest_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_guest_idx ON public.exam_sessions USING btree (created_at) WHERE (user_id IS NULL);


--
-- Name: exam_sessions_open_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_open_idx ON public.exam_sessions USING btree (created_at) WHERE (submitted_at IS NULL);


--
-- Name: exam_sessions_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_quiz_idx ON public.exam_sessions USING btree (quiz_id, submitted_at);


--
-- Name: exam_sessions_strict_due_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_strict_due_idx ON public.exam_sessions USING btree (deadline_at) WHERE (time_fixed AND (submitted_at IS NULL));


--
-- Name: exam_sessions_user_client_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX exam_sessions_user_client_key ON public.exam_sessions USING btree (user_id, client_id) WHERE ((user_id IS NOT NULL) AND (client_id IS NOT NULL));


--
-- Name: exam_sessions_user_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_sessions_user_quiz_idx ON public.exam_sessions USING btree (user_id, quiz_id, created_at DESC);


--
-- Name: import_runs_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX import_runs_item_idx ON public.import_runs USING btree (item_id, created_at DESC);


--
-- Name: import_runs_space_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX import_runs_space_idx ON public.import_runs USING btree (space_id);


--
-- Name: invite_codes_space_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invite_codes_space_idx ON public.invite_codes USING btree (space_id) WHERE (space_id IS NOT NULL);


--
-- Name: invite_redemptions_code_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invite_redemptions_code_idx ON public.invite_redemptions USING btree (code);


--
-- Name: item_files_sha256_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX item_files_sha256_idx ON public.item_files USING btree (sha256) WHERE (sha256 IS NOT NULL);


--
-- Name: items_created_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_created_by_idx ON public.items USING btree (created_by);


--
-- Name: items_deleted_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_deleted_by_idx ON public.items USING btree (deleted_by) WHERE (deleted_by IS NOT NULL);


--
-- Name: items_search_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_search_idx ON public.items USING gin (((setweight(to_tsvector('simple'::regconfig, public.search_normalize(title)), 'A'::"char") || setweight(to_tsvector('simple'::regconfig, public.search_normalize(((COALESCE(summary, ''::text) || ' '::text) || COALESCE(group_label, ''::text)))), 'B'::"char"))));


--
-- Name: items_space_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_space_idx ON public.items USING btree (space_id, sort_order);


--
-- Name: items_trash_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_trash_idx ON public.items USING btree (deleted_at) WHERE (deleted_at IS NOT NULL);


--
-- Name: lesson_progress_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lesson_progress_item_idx ON public.lesson_progress USING btree (item_id);


--
-- Name: lesson_search_tsv_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lesson_search_tsv_idx ON public.lesson_search USING gin (tsv);


--
-- Name: profiles_role_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX profiles_role_idx ON public.profiles USING btree (role) WHERE (role = 'admin'::text);


--
-- Name: question_asset_refs_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_asset_refs_quiz_idx ON public.question_asset_refs USING btree (quiz_id, name);


--
-- Name: question_stats_question_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_stats_question_idx ON public.question_stats USING btree (question_id);


--
-- Name: question_stats_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_stats_quiz_idx ON public.question_stats USING btree (quiz_id);


--
-- Name: question_stats_user_due_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_stats_user_due_idx ON public.question_stats USING btree (user_id, due_at) WHERE (due_at IS NOT NULL);


--
-- Name: question_stats_user_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_stats_user_quiz_idx ON public.question_stats USING btree (user_id, quiz_id);


--
-- Name: questions_quiz_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX questions_quiz_idx ON public.questions USING btree (quiz_id, section_id, sort_order);


--
-- Name: questions_search_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX questions_search_idx ON public.questions USING gin (((setweight(to_tsvector('simple'::regconfig, public.search_normalize(stem_md)), 'B'::"char") || setweight(to_tsvector('simple'::regconfig, public.search_normalize(public.question_options_text(options))), 'C'::"char"))));


--
-- Name: restore_requests_one_open; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX restore_requests_one_open ON public.restore_requests USING btree ((true)) WHERE (status = ANY (ARRAY['pending'::text, 'running'::text]));


--
-- Name: restore_requests_requested_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX restore_requests_requested_at_idx ON public.restore_requests USING btree (requested_at DESC);


--
-- Name: space_grants_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX space_grants_user_idx ON public.space_grants USING btree (user_id, space_id);


--
-- Name: space_members_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX space_members_user_idx ON public.space_members USING btree (user_id, space_id);


--
-- Name: space_view_daily_day_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX space_view_daily_day_idx ON public.space_view_daily USING btree (day, space_id) WHERE (item_key = '00000000-0000-0000-0000-000000000000'::uuid);


--
-- Name: spaces_deleted_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX spaces_deleted_by_idx ON public.spaces USING btree (deleted_by) WHERE (deleted_by IS NOT NULL);


--
-- Name: spaces_home_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX spaces_home_idx ON public.spaces USING btree (sort_order, created_at) WHERE ((status = 'published'::text) AND (deleted_at IS NULL));


--
-- Name: spaces_owner_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX spaces_owner_idx ON public.spaces USING btree (owner_id);


--
-- Name: spaces_search_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX spaces_search_idx ON public.spaces USING gin (((setweight(to_tsvector('simple'::regconfig, public.search_normalize(title)), 'A'::"char") || setweight(to_tsvector('simple'::regconfig, public.search_normalize(COALESCE(description_md, ''::text))), 'C'::"char"))));


--
-- Name: spaces_trash_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX spaces_trash_idx ON public.spaces USING btree (deleted_at) WHERE (deleted_at IS NOT NULL);


--
-- Name: storage_gc_queue_claim_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX storage_gc_queue_claim_idx ON public.storage_gc_queue USING btree (claimed_at NULLS FIRST, id);


--
-- Name: unlock_attempts_created_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX unlock_attempts_created_idx ON public.unlock_attempts USING btree (created_at);


--
-- Name: unlock_attempts_lookup_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX unlock_attempts_lookup_idx ON public.unlock_attempts USING btree (user_id, space_id, created_at DESC);


--
-- Name: unlock_attempts_space_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX unlock_attempts_space_idx ON public.unlock_attempts USING btree (space_id);


--
-- Name: annotations annotations_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER annotations_check BEFORE INSERT OR UPDATE ON public.annotations FOR EACH ROW EXECUTE FUNCTION public.check_annotation_row();


--
-- Name: annotations annotations_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER annotations_set_updated_at BEFORE UPDATE ON public.annotations FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: assets assets_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER assets_audit AFTER INSERT OR DELETE OR UPDATE ON public.assets FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: assets assets_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER assets_check_row BEFORE INSERT OR UPDATE ON public.assets FOR EACH ROW EXECUTE FUNCTION public.check_asset_row();


--
-- Name: assets assets_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER assets_set_updated_at BEFORE UPDATE ON public.assets FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: attempts attempts_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER attempts_set_updated_at BEFORE UPDATE ON public.attempts FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: exam_sessions exam_sessions_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER exam_sessions_set_updated_at BEFORE UPDATE ON public.exam_sessions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: import_runs import_runs_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER import_runs_audit AFTER UPDATE OF undone_at ON public.import_runs FOR EACH ROW WHEN (((old.undone_at IS NULL) AND (new.undone_at IS NOT NULL))) EXECUTE FUNCTION public.audit_row();


--
-- Name: invite_codes invite_codes_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER invite_codes_audit AFTER INSERT OR DELETE OR UPDATE ON public.invite_codes FOR EACH ROW EXECUTE FUNCTION public.audit_row('used_count');


--
-- Name: invite_redemptions invite_redemptions_join_space; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER invite_redemptions_join_space AFTER INSERT ON public.invite_redemptions FOR EACH ROW EXECUTE FUNCTION public.join_invite_space();


--
-- Name: item_files item_files_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER item_files_audit AFTER INSERT OR DELETE OR UPDATE ON public.item_files FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: item_files item_files_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER item_files_check_row BEFORE INSERT OR UPDATE ON public.item_files FOR EACH ROW EXECUTE FUNCTION public.check_item_file_row();


--
-- Name: item_files item_files_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER item_files_set_updated_at BEFORE UPDATE ON public.item_files FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: items items_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER items_audit AFTER INSERT OR DELETE OR UPDATE ON public.items FOR EACH ROW EXECUTE FUNCTION public.audit_row('sort_order');


--
-- Name: items items_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER items_check_row BEFORE INSERT OR UPDATE ON public.items FOR EACH ROW EXECUTE FUNCTION public.check_item_row();


--
-- Name: items items_create_lesson; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER items_create_lesson AFTER INSERT ON public.items FOR EACH ROW WHEN ((new.type = 'lesson'::text)) EXECUTE FUNCTION public.create_lesson_for_item();


--
-- Name: items items_create_quiz; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER items_create_quiz AFTER INSERT ON public.items FOR EACH ROW WHEN ((new.type = 'quiz'::text)) EXECUTE FUNCTION public.create_quiz_for_item();


--
-- Name: items items_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER items_set_updated_at BEFORE UPDATE ON public.items FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: lessons lessons_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_audit AFTER UPDATE ON public.lessons FOR EACH ROW EXECUTE FUNCTION public.audit_row('toc', 'reading_minutes');


--
-- Name: lessons lessons_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_check_row BEFORE INSERT OR UPDATE ON public.lessons FOR EACH ROW EXECUTE FUNCTION public.check_lesson_row();


--
-- Name: lessons lessons_check_type; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_check_type BEFORE INSERT OR UPDATE OF item_id ON public.lessons FOR EACH ROW EXECUTE FUNCTION public.check_item_child_type('lesson');


--
-- Name: lessons lessons_search_sync_ins; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_search_sync_ins AFTER INSERT ON public.lessons FOR EACH ROW EXECUTE FUNCTION public.lessons_search_sync();


--
-- Name: lessons lessons_search_sync_upd; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_search_sync_upd AFTER UPDATE OF body_md ON public.lessons FOR EACH ROW WHEN ((old.body_md IS DISTINCT FROM new.body_md)) EXECUTE FUNCTION public.lessons_search_sync();


--
-- Name: lessons lessons_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER lessons_set_updated_at BEFORE UPDATE ON public.lessons FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: links links_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER links_audit AFTER INSERT OR DELETE OR UPDATE ON public.links FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: links links_check_type; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER links_check_type BEFORE INSERT OR UPDATE ON public.links FOR EACH ROW EXECUTE FUNCTION public.check_item_child_type('link');


--
-- Name: links links_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER links_set_updated_at BEFORE UPDATE ON public.links FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: profiles profiles_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER profiles_audit AFTER UPDATE ON public.profiles FOR EACH ROW WHEN (((old.role IS DISTINCT FROM new.role) OR (old.disabled IS DISTINCT FROM new.disabled) OR (old.display_name IS DISTINCT FROM new.display_name))) EXECUTE FUNCTION public.audit_row('last_seen_at', 'email');


--
-- Name: profiles profiles_audit_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER profiles_audit_delete AFTER DELETE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.audit_row('+cascade', 'last_seen_at', 'email');


--
-- Name: profiles profiles_protect_fields; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER profiles_protect_fields BEFORE DELETE OR UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.protect_profile_fields();


--
-- Name: profiles profiles_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER profiles_set_updated_at BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: prompt_overrides prompt_overrides_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER prompt_overrides_audit AFTER INSERT OR DELETE OR UPDATE ON public.prompt_overrides FOR EACH ROW EXECUTE FUNCTION public.audit_row('updated_by');


--
-- Name: prompt_overrides prompt_overrides_set_meta; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER prompt_overrides_set_meta BEFORE INSERT OR UPDATE ON public.prompt_overrides FOR EACH ROW EXECUTE FUNCTION public.set_prompt_override_meta();


--
-- Name: question_stats question_stats_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_stats_set_updated_at BEFORE UPDATE ON public.question_stats FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: question_stats question_stats_srs; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_stats_srs BEFORE INSERT OR UPDATE OF correct, wrong ON public.question_stats FOR EACH ROW EXECUTE FUNCTION public.question_stats_srs();


--
-- Name: questions questions_asset_refs_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_asset_refs_insert AFTER INSERT ON public.questions REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.questions_sync_asset_refs();


--
-- Name: questions questions_asset_refs_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_asset_refs_update AFTER UPDATE ON public.questions REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.questions_sync_asset_refs();


--
-- Name: questions questions_audit_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_audit_delete AFTER DELETE ON public.questions REFERENCING OLD TABLE AS audit_old FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: questions questions_audit_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_audit_insert AFTER INSERT ON public.questions REFERENCING NEW TABLE AS audit_new FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: questions questions_audit_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_audit_update AFTER UPDATE ON public.questions REFERENCING OLD TABLE AS audit_old NEW TABLE AS audit_new FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: questions questions_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_check_row BEFORE INSERT OR UPDATE OF quiz_id, section_id, number, type, stem_md, options, answer, explanation_md, lock_options, tags, difficulty, source_ref, flags ON public.questions FOR EACH ROW EXECUTE FUNCTION public.check_question_row();


--
-- Name: questions questions_count_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_count_delete AFTER DELETE ON public.questions REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: questions questions_count_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_count_insert AFTER INSERT ON public.questions REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: questions questions_count_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_count_update AFTER UPDATE ON public.questions REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: questions questions_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_set_updated_at BEFORE UPDATE ON public.questions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: questions questions_short_text_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER questions_short_text_check BEFORE INSERT OR UPDATE OF type, answer ON public.questions FOR EACH ROW EXECUTE FUNCTION public.check_short_text_answer();


--
-- Name: quiz_sections quiz_sections_audit_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_audit_delete AFTER DELETE ON public.quiz_sections REFERENCING OLD TABLE AS audit_old FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: quiz_sections quiz_sections_audit_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_audit_insert AFTER INSERT ON public.quiz_sections REFERENCING NEW TABLE AS audit_new FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: quiz_sections quiz_sections_audit_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_audit_update AFTER UPDATE ON public.quiz_sections REFERENCING OLD TABLE AS audit_old NEW TABLE AS audit_new FOR EACH STATEMENT EXECUTE FUNCTION public.audit_stmt('sort_order');


--
-- Name: quiz_sections quiz_sections_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_check_row BEFORE INSERT OR UPDATE ON public.quiz_sections FOR EACH ROW EXECUTE FUNCTION public.check_quiz_section_row();


--
-- Name: quiz_sections quiz_sections_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_set_updated_at BEFORE UPDATE ON public.quiz_sections FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: quiz_sections quiz_sections_touch_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_touch_delete AFTER DELETE ON public.quiz_sections REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: quiz_sections quiz_sections_touch_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_touch_insert AFTER INSERT ON public.quiz_sections REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: quiz_sections quiz_sections_touch_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quiz_sections_touch_update AFTER UPDATE ON public.quiz_sections REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.refresh_quiz_counts();


--
-- Name: quizzes quizzes_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quizzes_audit AFTER UPDATE ON public.quizzes FOR EACH ROW EXECUTE FUNCTION public.audit_row('question_count');


--
-- Name: quizzes quizzes_check_settings; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quizzes_check_settings BEFORE INSERT OR UPDATE OF settings ON public.quizzes FOR EACH ROW EXECUTE FUNCTION public.check_quiz_row();


--
-- Name: quizzes quizzes_check_type; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quizzes_check_type BEFORE INSERT OR UPDATE OF item_id ON public.quizzes FOR EACH ROW EXECUTE FUNCTION public.check_item_child_type('quiz');


--
-- Name: quizzes quizzes_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER quizzes_set_updated_at BEFORE UPDATE ON public.quizzes FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: site_settings site_settings_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER site_settings_audit AFTER UPDATE ON public.site_settings FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: site_settings site_settings_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER site_settings_set_updated_at BEFORE UPDATE ON public.site_settings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: space_members space_members_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER space_members_audit AFTER INSERT OR DELETE OR UPDATE ON public.space_members FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: space_secrets space_secrets_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER space_secrets_audit AFTER INSERT OR DELETE OR UPDATE ON public.space_secrets FOR EACH ROW EXECUTE FUNCTION public.audit_row();


--
-- Name: space_secrets space_secrets_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER space_secrets_set_updated_at BEFORE UPDATE ON public.space_secrets FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: spaces spaces_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER spaces_audit AFTER INSERT OR DELETE OR UPDATE ON public.spaces FOR EACH ROW EXECUTE FUNCTION public.audit_row('sort_order', 'password_version');


--
-- Name: spaces spaces_check_row; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER spaces_check_row BEFORE INSERT OR UPDATE ON public.spaces FOR EACH ROW EXECUTE FUNCTION public.check_space_row();


--
-- Name: spaces spaces_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER spaces_set_updated_at BEFORE UPDATE ON public.spaces FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: spaces spaces_trash_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER spaces_trash_guard BEFORE INSERT OR UPDATE ON public.spaces FOR EACH ROW EXECUTE FUNCTION public.check_space_trash();


--
-- Name: annotations annotations_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.annotations
    ADD CONSTRAINT annotations_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: annotations annotations_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.annotations
    ADD CONSTRAINT annotations_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: assets assets_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: assets assets_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: assets assets_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assets
    ADD CONSTRAINT assets_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: attempts attempts_quiz_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempts
    ADD CONSTRAINT attempts_quiz_id_fkey FOREIGN KEY (quiz_id) REFERENCES public.quizzes(item_id) ON DELETE CASCADE;


--
-- Name: attempts attempts_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempts
    ADD CONSTRAINT attempts_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: backup_requests backup_requests_requested_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.backup_requests
    ADD CONSTRAINT backup_requests_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: exam_sessions exam_sessions_attempt_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_sessions
    ADD CONSTRAINT exam_sessions_attempt_id_fkey FOREIGN KEY (attempt_id) REFERENCES public.attempts(id) ON DELETE SET NULL;


--
-- Name: exam_sessions exam_sessions_quiz_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_sessions
    ADD CONSTRAINT exam_sessions_quiz_id_fkey FOREIGN KEY (quiz_id) REFERENCES public.quizzes(item_id) ON DELETE CASCADE;


--
-- Name: exam_sessions exam_sessions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_sessions
    ADD CONSTRAINT exam_sessions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: import_runs import_runs_actor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.import_runs
    ADD CONSTRAINT import_runs_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: import_runs import_runs_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.import_runs
    ADD CONSTRAINT import_runs_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: import_runs import_runs_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.import_runs
    ADD CONSTRAINT import_runs_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: import_runs import_runs_undone_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.import_runs
    ADD CONSTRAINT import_runs_undone_by_fkey FOREIGN KEY (undone_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: invite_codes invite_codes_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_codes
    ADD CONSTRAINT invite_codes_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: invite_codes invite_codes_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_codes
    ADD CONSTRAINT invite_codes_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE SET NULL;


--
-- Name: invite_redemptions invite_redemptions_code_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_redemptions
    ADD CONSTRAINT invite_redemptions_code_fkey FOREIGN KEY (code) REFERENCES public.invite_codes(code) ON DELETE CASCADE;


--
-- Name: invite_redemptions invite_redemptions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invite_redemptions
    ADD CONSTRAINT invite_redemptions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: item_files item_files_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.item_files
    ADD CONSTRAINT item_files_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: items items_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: items items_deleted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_deleted_by_fkey FOREIGN KEY (deleted_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: items items_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: lesson_progress lesson_progress_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: lesson_progress lesson_progress_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: lesson_search lesson_search_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_search
    ADD CONSTRAINT lesson_search_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.lessons(item_id) ON UPDATE CASCADE ON DELETE CASCADE;


--
-- Name: lessons lessons_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lessons
    ADD CONSTRAINT lessons_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: links links_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.links
    ADD CONSTRAINT links_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: prompt_overrides prompt_overrides_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.prompt_overrides
    ADD CONSTRAINT prompt_overrides_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: question_asset_refs question_asset_refs_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_asset_refs
    ADD CONSTRAINT question_asset_refs_question_id_fkey FOREIGN KEY (question_id) REFERENCES public.questions(id) ON DELETE CASCADE;


--
-- Name: question_stats question_stats_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_stats
    ADD CONSTRAINT question_stats_question_id_fkey FOREIGN KEY (question_id) REFERENCES public.questions(id) ON DELETE CASCADE;


--
-- Name: question_stats question_stats_quiz_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_stats
    ADD CONSTRAINT question_stats_quiz_id_fkey FOREIGN KEY (quiz_id) REFERENCES public.quizzes(item_id) ON DELETE CASCADE;


--
-- Name: question_stats question_stats_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_stats
    ADD CONSTRAINT question_stats_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: questions questions_quiz_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_quiz_id_fkey FOREIGN KEY (quiz_id) REFERENCES public.quizzes(item_id) ON DELETE CASCADE;


--
-- Name: questions questions_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.quiz_sections(id) ON DELETE CASCADE;


--
-- Name: quiz_sections quiz_sections_quiz_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quiz_sections
    ADD CONSTRAINT quiz_sections_quiz_id_fkey FOREIGN KEY (quiz_id) REFERENCES public.quizzes(item_id) ON DELETE CASCADE;


--
-- Name: quizzes quizzes_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quizzes
    ADD CONSTRAINT quizzes_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id) ON DELETE CASCADE;


--
-- Name: restore_requests restore_requests_requested_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restore_requests
    ADD CONSTRAINT restore_requests_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: space_grants space_grants_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_grants
    ADD CONSTRAINT space_grants_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: space_grants space_grants_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_grants
    ADD CONSTRAINT space_grants_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: space_members space_members_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_members
    ADD CONSTRAINT space_members_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: space_members space_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_members
    ADD CONSTRAINT space_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: space_secrets space_secrets_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_secrets
    ADD CONSTRAINT space_secrets_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: space_view_daily space_view_daily_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.space_view_daily
    ADD CONSTRAINT space_view_daily_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: spaces spaces_deleted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.spaces
    ADD CONSTRAINT spaces_deleted_by_fkey FOREIGN KEY (deleted_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: spaces spaces_owner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.spaces
    ADD CONSTRAINT spaces_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: unlock_attempts unlock_attempts_space_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unlock_attempts
    ADD CONSTRAINT unlock_attempts_space_id_fkey FOREIGN KEY (space_id) REFERENCES public.spaces(id) ON DELETE CASCADE;


--
-- Name: unlock_attempts unlock_attempts_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unlock_attempts
    ADD CONSTRAINT unlock_attempts_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: annotations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.annotations ENABLE ROW LEVEL SECURITY;

--
-- Name: annotations annotations_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY annotations_delete ON public.annotations FOR DELETE TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account)));


--
-- Name: annotations annotations_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY annotations_insert ON public.annotations FOR INSERT TO authenticated WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account) AND public.can_view_item(item_id)));


--
-- Name: annotations annotations_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY annotations_select ON public.annotations FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account) AND public.can_view_item(item_id)));


--
-- Name: annotations annotations_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY annotations_update ON public.annotations FOR UPDATE TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account) AND public.can_view_item(item_id))) WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account) AND public.can_view_item(item_id)));


--
-- Name: app_migrations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_migrations ENABLE ROW LEVEL SECURITY;

--
-- Name: assets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.assets ENABLE ROW LEVEL SECURITY;

--
-- Name: assets assets_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY assets_select ON public.assets FOR SELECT TO authenticated, anon USING (public.can_view_asset_row(space_id, item_id, name));


--
-- Name: attempts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.attempts ENABLE ROW LEVEL SECURITY;

--
-- Name: attempts attempts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY attempts_select ON public.attempts FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin)));


--
-- Name: audit_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs audit_logs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY audit_logs_select ON public.audit_logs FOR SELECT TO authenticated USING ((( SELECT public.is_admin() AS is_admin) OR ((space_id IS NOT NULL) AND public.can_edit_space(space_id))));


--
-- Name: backup_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.backup_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_rate; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_rate ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_sessions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: import_runs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.import_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: import_runs import_runs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY import_runs_select ON public.import_runs FOR SELECT TO authenticated USING (public.can_edit_item(item_id));


--
-- Name: invite_codes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.invite_codes ENABLE ROW LEVEL SECURITY;

--
-- Name: invite_codes invite_codes_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY invite_codes_select ON public.invite_codes FOR SELECT TO authenticated USING (( SELECT public.is_admin() AS is_admin));


--
-- Name: invite_redemptions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.invite_redemptions ENABLE ROW LEVEL SECURITY;

--
-- Name: invite_redemptions invite_redemptions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY invite_redemptions_select ON public.invite_redemptions FOR SELECT TO authenticated USING (( SELECT public.is_admin() AS is_admin));


--
-- Name: item_files; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.item_files ENABLE ROW LEVEL SECURITY;

--
-- Name: item_files item_files_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY item_files_select ON public.item_files FOR SELECT TO authenticated, anon USING (public.can_view_item(item_id));


--
-- Name: items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.items ENABLE ROW LEVEL SECURITY;

--
-- Name: items items_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY items_insert ON public.items FOR INSERT TO authenticated WITH CHECK (public.can_write_space(space_id));


--
-- Name: items items_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY items_select ON public.items FOR SELECT TO authenticated, anon USING ((( SELECT public.is_admin() AS is_admin) OR ((status = 'published'::text) AND (deleted_at IS NULL) AND public.can_view_space(space_id)) OR (( SELECT public.is_editor() AS is_editor) AND public.can_edit_space(space_id))));


--
-- Name: items items_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY items_update ON public.items FOR UPDATE TO authenticated USING (public.can_edit_space(space_id)) WITH CHECK (public.can_write_space(space_id));


--
-- Name: lesson_progress; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lesson_progress ENABLE ROW LEVEL SECURITY;

--
-- Name: lesson_progress lesson_progress_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lesson_progress_select ON public.lesson_progress FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin)));


--
-- Name: lesson_search; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lesson_search ENABLE ROW LEVEL SECURITY;

--
-- Name: lessons; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lessons ENABLE ROW LEVEL SECURITY;

--
-- Name: lessons lessons_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lessons_select ON public.lessons FOR SELECT TO authenticated, anon USING (public.can_view_item(item_id));


--
-- Name: links; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.links ENABLE ROW LEVEL SECURITY;

--
-- Name: links links_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY links_select ON public.links FOR SELECT TO authenticated, anon USING (public.can_view_item(item_id));


--
-- Name: links links_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY links_write ON public.links TO authenticated USING (public.can_write_item(item_id)) WITH CHECK (public.can_write_item(item_id));


--
-- Name: ops_status; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_status ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles profiles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_select ON public.profiles FOR SELECT TO authenticated USING (((id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin)));


--
-- Name: profiles profiles_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_update ON public.profiles FOR UPDATE TO authenticated USING ((((id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account)) OR ( SELECT public.is_admin() AS is_admin))) WITH CHECK ((((id = ( SELECT auth.uid() AS uid)) AND ( SELECT public.is_account() AS is_account)) OR ( SELECT public.is_admin() AS is_admin)));


--
-- Name: prompt_overrides; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.prompt_overrides ENABLE ROW LEVEL SECURITY;

--
-- Name: prompt_overrides prompt_overrides_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY prompt_overrides_delete ON public.prompt_overrides FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: prompt_overrides prompt_overrides_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY prompt_overrides_insert ON public.prompt_overrides FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: prompt_overrides prompt_overrides_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY prompt_overrides_select ON public.prompt_overrides FOR SELECT TO authenticated USING (public.can_create_space());


--
-- Name: prompt_overrides prompt_overrides_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY prompt_overrides_update ON public.prompt_overrides FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: question_asset_refs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.question_asset_refs ENABLE ROW LEVEL SECURITY;

--
-- Name: question_stats; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.question_stats ENABLE ROW LEVEL SECURITY;

--
-- Name: question_stats question_stats_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY question_stats_select ON public.question_stats FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin)));


--
-- Name: questions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.questions ENABLE ROW LEVEL SECURITY;

--
-- Name: questions questions_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY questions_delete ON public.questions FOR DELETE TO authenticated USING (public.can_write_item(quiz_id));


--
-- Name: questions questions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY questions_insert ON public.questions FOR INSERT TO authenticated WITH CHECK (public.can_write_item(quiz_id));


--
-- Name: questions questions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY questions_select ON public.questions FOR SELECT TO authenticated, anon USING (public.can_view_item(quiz_id));


--
-- Name: questions questions_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY questions_update ON public.questions FOR UPDATE TO authenticated USING (public.can_write_item(quiz_id)) WITH CHECK (public.can_write_item(quiz_id));


--
-- Name: quiz_sections; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.quiz_sections ENABLE ROW LEVEL SECURITY;

--
-- Name: quiz_sections quiz_sections_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quiz_sections_delete ON public.quiz_sections FOR DELETE TO authenticated USING (public.can_write_item(quiz_id));


--
-- Name: quiz_sections quiz_sections_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quiz_sections_insert ON public.quiz_sections FOR INSERT TO authenticated WITH CHECK (public.can_write_item(quiz_id));


--
-- Name: quiz_sections quiz_sections_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quiz_sections_select ON public.quiz_sections FOR SELECT TO authenticated, anon USING (public.can_view_item(quiz_id));


--
-- Name: quiz_sections quiz_sections_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quiz_sections_update ON public.quiz_sections FOR UPDATE TO authenticated USING (public.can_write_item(quiz_id)) WITH CHECK (public.can_write_item(quiz_id));


--
-- Name: quizzes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.quizzes ENABLE ROW LEVEL SECURITY;

--
-- Name: quizzes quizzes_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quizzes_select ON public.quizzes FOR SELECT TO authenticated, anon USING (public.can_view_item(item_id));


--
-- Name: quizzes quizzes_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY quizzes_update ON public.quizzes FOR UPDATE TO authenticated USING (public.can_write_item(item_id)) WITH CHECK (public.can_write_item(item_id));


--
-- Name: restore_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.restore_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: site_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.site_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: site_settings site_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY site_settings_select ON public.site_settings FOR SELECT TO authenticated, anon USING (true);


--
-- Name: site_settings site_settings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY site_settings_update ON public.site_settings FOR UPDATE TO authenticated USING (( SELECT public.is_admin() AS is_admin)) WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: space_grants; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.space_grants ENABLE ROW LEVEL SECURITY;

--
-- Name: space_grants space_grants_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY space_grants_delete ON public.space_grants FOR DELETE TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin) OR (( SELECT public.is_editor() AS is_editor) AND public.can_manage_space(space_id))));


--
-- Name: space_grants space_grants_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY space_grants_select ON public.space_grants FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.is_admin() AS is_admin) OR (( SELECT public.is_editor() AS is_editor) AND public.can_manage_space(space_id))));


--
-- Name: space_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.space_members ENABLE ROW LEVEL SECURITY;

--
-- Name: space_members space_members_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY space_members_select ON public.space_members FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.can_edit_space(space_id)));


--
-- Name: space_members space_members_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY space_members_write ON public.space_members TO authenticated USING (( SELECT public.is_admin() AS is_admin)) WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: space_secrets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.space_secrets ENABLE ROW LEVEL SECURITY;

--
-- Name: space_view_daily; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.space_view_daily ENABLE ROW LEVEL SECURITY;

--
-- Name: spaces; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.spaces ENABLE ROW LEVEL SECURITY;

--
-- Name: spaces spaces_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY spaces_insert ON public.spaces FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_create_space() AS can_create_space));


--
-- Name: spaces spaces_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY spaces_select ON public.spaces FOR SELECT TO authenticated, anon USING ((( SELECT public.is_admin() AS is_admin) OR ((status = 'published'::text) AND (deleted_at IS NULL) AND (visibility <> 'private'::text)) OR (( SELECT public.is_editor() AS is_editor) AND ((owner_id = ( SELECT auth.uid() AS uid)) OR public.can_edit_space(id)))));


--
-- Name: spaces spaces_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY spaces_update ON public.spaces FOR UPDATE TO authenticated USING (public.can_edit_space(id)) WITH CHECK (public.can_edit_space(id));


--
-- Name: storage_gc_queue; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.storage_gc_queue ENABLE ROW LEVEL SECURITY;

--
-- Name: unlock_attempts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.unlock_attempts ENABLE ROW LEVEL SECURITY;

--
-- Name: view_ip_day; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.view_ip_day ENABLE ROW LEVEL SECURITY;

--
-- Name: view_salts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.view_salts ENABLE ROW LEVEL SECURITY;

--
-- Name: view_seen; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.view_seen ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION ack_storage_gc(p_ids bigint[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ack_storage_gc(p_ids bigint[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ack_storage_gc(p_ids bigint[]) TO service_role;
GRANT ALL ON FUNCTION public.ack_storage_gc(p_ids bigint[]) TO authenticated;


--
-- Name: FUNCTION add_space_member(p_space_id uuid, p_email text, p_role text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.add_space_member(p_space_id uuid, p_email text, p_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.add_space_member(p_space_id uuid, p_email text, p_role text) TO authenticated;
GRANT ALL ON FUNCTION public.add_space_member(p_space_id uuid, p_email text, p_role text) TO service_role;


--
-- Name: FUNCTION admin_status(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_status() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_status() TO authenticated;
GRANT ALL ON FUNCTION public.admin_status() TO service_role;


--
-- Name: FUNCTION annotation_anchor_reason(p_type text, p_anchor jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.annotation_anchor_reason(p_type text, p_anchor jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.annotation_anchor_reason(p_type text, p_anchor jsonb) TO service_role;


--
-- Name: FUNCTION annotation_user_ink_cap(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.annotation_user_ink_cap() FROM PUBLIC;
GRANT ALL ON FUNCTION public.annotation_user_ink_cap() TO service_role;


--
-- Name: FUNCTION annotation_user_row_cap(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.annotation_user_row_cap() FROM PUBLIC;
GRANT ALL ON FUNCTION public.annotation_user_row_cap() TO service_role;


--
-- Name: FUNCTION audit_account_event(p_user uuid, p_event text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_account_event(p_user uuid, p_event text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_account_event(p_user uuid, p_event text) TO service_role;


--
-- Name: FUNCTION audit_actor(OUT o_id uuid, OUT o_name text, OUT o_role text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_actor(OUT o_id uuid, OUT o_name text, OUT o_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_actor(OUT o_id uuid, OUT o_name text, OUT o_role text) TO service_role;


--
-- Name: FUNCTION audit_attribute_account_delete(p_actor uuid, p_user uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_attribute_account_delete(p_actor uuid, p_user uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_attribute_account_delete(p_actor uuid, p_user uuid) TO service_role;


--
-- Name: FUNCTION audit_cap(p_diff jsonb, p_keys text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_cap(p_diff jsonb, p_keys text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_cap(p_diff jsonb, p_keys text[]) TO service_role;


--
-- Name: FUNCTION audit_clean(p_row jsonb, p_drop text[], p_strip boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_clean(p_row jsonb, p_drop text[], p_strip boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_clean(p_row jsonb, p_drop text[], p_strip boolean) TO service_role;


--
-- Name: FUNCTION audit_pick(p_row jsonb, p_keys text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_pick(p_row jsonb, p_keys text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_pick(p_row jsonb, p_keys text[]) TO service_role;


--
-- Name: FUNCTION audit_retention(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_retention() FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_retention() TO service_role;


--
-- Name: FUNCTION audit_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_row() TO service_role;


--
-- Name: FUNCTION audit_stmt(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.audit_stmt() FROM PUBLIC;
GRANT ALL ON FUNCTION public.audit_stmt() TO service_role;


--
-- Name: FUNCTION backup_claim(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_claim() FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_claim() TO service_role;


--
-- Name: FUNCTION backup_finish(p_id bigint, p_ok boolean, p_object_key text, p_size_bytes bigint, p_error text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_finish(p_id bigint, p_ok boolean, p_object_key text, p_size_bytes bigint, p_error text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_finish(p_id bigint, p_ok boolean, p_object_key text, p_size_bytes bigint, p_error text) TO service_role;


--
-- Name: TABLE backup_requests; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.backup_requests TO service_role;


--
-- Name: FUNCTION backup_row(p public.backup_requests); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_row(p public.backup_requests) FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_row(p public.backup_requests) TO service_role;


--
-- Name: FUNCTION block_anonymous_upgrade(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.block_anonymous_upgrade() FROM PUBLIC;
GRANT ALL ON FUNCTION public.block_anonymous_upgrade() TO service_role;


--
-- Name: FUNCTION can_create_space(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_create_space() TO anon;
GRANT ALL ON FUNCTION public.can_create_space() TO authenticated;
GRANT ALL ON FUNCTION public.can_create_space() TO service_role;


--
-- Name: FUNCTION can_delete_content_object(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_delete_content_object(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_delete_content_object(p_path text) TO service_role;
GRANT ALL ON FUNCTION public.can_delete_content_object(p_path text) TO authenticated;


--
-- Name: FUNCTION can_duplicate_from(p_space uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_duplicate_from(p_space uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_duplicate_from(p_space uuid) TO service_role;


--
-- Name: FUNCTION can_duplicate_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_duplicate_space(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_duplicate_space(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.can_duplicate_space(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION can_edit_item(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_edit_item(p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_edit_item(p_item_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_edit_item(p_item_id uuid) TO service_role;


--
-- Name: FUNCTION can_edit_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_edit_space(p_space_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_edit_space(p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_edit_space(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION can_manage_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_manage_space(p_space_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_manage_space(p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_manage_space(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION can_read_content_object(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_read_content_object(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_read_content_object(p_path text) TO service_role;
GRANT ALL ON FUNCTION public.can_read_content_object(p_path text) TO anon;
GRANT ALL ON FUNCTION public.can_read_content_object(p_path text) TO authenticated;


--
-- Name: FUNCTION can_view_asset(p_space_id uuid, p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_view_asset(p_space_id uuid, p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_view_asset(p_space_id uuid, p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.can_view_asset(p_space_id uuid, p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_view_asset(p_space_id uuid, p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text) TO service_role;
GRANT ALL ON FUNCTION public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text) TO anon;
GRANT ALL ON FUNCTION public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text) TO authenticated;


--
-- Name: FUNCTION can_view_item(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_view_item(p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_view_item(p_item_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_view_item(p_item_id uuid) TO service_role;


--
-- Name: FUNCTION can_view_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_view_space(p_space_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_view_space(p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_view_space(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION can_write_content_object(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_write_content_object(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_write_content_object(p_path text) TO service_role;
GRANT ALL ON FUNCTION public.can_write_content_object(p_path text) TO authenticated;


--
-- Name: FUNCTION can_write_item(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_write_item(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_write_item(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.can_write_item(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION can_write_public_media(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_write_public_media(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_write_public_media(p_path text) TO service_role;
GRANT ALL ON FUNCTION public.can_write_public_media(p_path text) TO authenticated;


--
-- Name: FUNCTION can_write_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_write_space(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_write_space(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.can_write_space(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION check_annotation_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_annotation_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_annotation_row() TO service_role;


--
-- Name: FUNCTION check_asset_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_asset_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_asset_row() TO service_role;


--
-- Name: FUNCTION check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb) TO service_role;
GRANT ALL ON FUNCTION public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb) TO anon;
GRANT ALL ON FUNCTION public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb) TO authenticated;


--
-- Name: FUNCTION check_invite(p_code text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_invite(p_code text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_invite(p_code text) TO anon;
GRANT ALL ON FUNCTION public.check_invite(p_code text) TO authenticated;
GRANT ALL ON FUNCTION public.check_invite(p_code text) TO service_role;


--
-- Name: FUNCTION check_item_child_type(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_item_child_type() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_item_child_type() TO service_role;


--
-- Name: FUNCTION check_item_file_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_item_file_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_item_file_row() TO service_role;


--
-- Name: FUNCTION check_item_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_item_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_item_row() TO authenticated;
GRANT ALL ON FUNCTION public.check_item_row() TO service_role;


--
-- Name: FUNCTION check_lesson_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_lesson_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_lesson_row() TO service_role;


--
-- Name: FUNCTION check_question_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_question_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_question_row() TO service_role;


--
-- Name: FUNCTION check_quiz_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_quiz_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_quiz_row() TO service_role;


--
-- Name: FUNCTION check_quiz_section_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_quiz_section_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_quiz_section_row() TO service_role;


--
-- Name: FUNCTION check_short_text_answer(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_short_text_answer() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_short_text_answer() TO service_role;


--
-- Name: FUNCTION check_space_row(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_space_row() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_space_row() TO service_role;


--
-- Name: FUNCTION check_space_trash(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_space_trash() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_space_trash() TO service_role;


--
-- Name: FUNCTION claim_storage_gc(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_storage_gc(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_storage_gc(p_limit integer) TO service_role;
GRANT ALL ON FUNCTION public.claim_storage_gc(p_limit integer) TO authenticated;


--
-- Name: FUNCTION cleanup_access_data(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cleanup_access_data() FROM PUBLIC;
GRANT ALL ON FUNCTION public.cleanup_access_data() TO service_role;


--
-- Name: FUNCTION cleanup_progress_data(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cleanup_progress_data() FROM PUBLIC;
GRANT ALL ON FUNCTION public.cleanup_progress_data() TO service_role;


--
-- Name: FUNCTION clear_question_flags(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.clear_question_flags(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.clear_question_flags(p_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.clear_question_flags(p_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION content_path_matches(p_path text, p_space_id uuid, p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.content_path_matches(p_path text, p_space_id uuid, p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.content_path_matches(p_path text, p_space_id uuid, p_item_id uuid) TO service_role;


--
-- Name: FUNCTION create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text) TO authenticated;
GRANT ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text) TO service_role;


--
-- Name: FUNCTION create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text, p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text, p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text, p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.create_invite(p_note text, p_max_uses integer, p_expires_at timestamp with time zone, p_role text, p_space_id uuid) TO service_role;


--
-- Name: FUNCTION create_lesson_for_item(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_lesson_for_item() FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_lesson_for_item() TO service_role;


--
-- Name: FUNCTION create_quiz_for_item(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_quiz_for_item() FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_quiz_for_item() TO service_role;


--
-- Name: FUNCTION current_role_name(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.current_role_name() TO anon;
GRANT ALL ON FUNCTION public.current_role_name() TO authenticated;
GRANT ALL ON FUNCTION public.current_role_name() TO service_role;


--
-- Name: FUNCTION delete_assets(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_assets(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_assets(p_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.delete_assets(p_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION delete_my_annotations(p_item_id uuid, p_kinds text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_my_annotations(p_item_id uuid, p_kinds text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_my_annotations(p_item_id uuid, p_kinds text[]) TO service_role;
GRANT ALL ON FUNCTION public.delete_my_annotations(p_item_id uuid, p_kinds text[]) TO authenticated;


--
-- Name: FUNCTION delete_my_progress(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_my_progress(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_my_progress(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.delete_my_progress(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION delete_questions(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_questions(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_questions(p_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.delete_questions(p_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION delete_section(p_section_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_section(p_section_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_section(p_section_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.delete_section(p_section_id uuid) TO authenticated;


--
-- Name: FUNCTION duplicate_asset_name(p_space_id uuid, p_name text, p_avoid text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_asset_name(p_space_id uuid, p_name text, p_avoid text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_asset_name(p_space_id uuid, p_name text, p_avoid text[]) TO service_role;


--
-- Name: FUNCTION duplicate_file_segment(p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_file_segment(p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_file_segment(p_path text) TO service_role;


--
-- Name: FUNCTION duplicate_item(p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_item(p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_item(p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text) TO service_role;
GRANT ALL ON FUNCTION public.duplicate_item(p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text) TO authenticated;


--
-- Name: FUNCTION duplicate_item_core(p_src_id uuid, p_target_space_id uuid, p_slug text, p_title text, p_status text, p_sort_order integer, p_copy_shared boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_item_core(p_src_id uuid, p_target_space_id uuid, p_slug text, p_title text, p_status text, p_sort_order integer, p_copy_shared boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_item_core(p_src_id uuid, p_target_space_id uuid, p_slug text, p_title text, p_status text, p_sort_order integer, p_copy_shared boolean) TO service_role;


--
-- Name: FUNCTION duplicate_rename_asset_refs(p_md text, p_map jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_rename_asset_refs(p_md text, p_map jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_rename_asset_refs(p_md text, p_map jsonb) TO service_role;


--
-- Name: FUNCTION duplicate_space(p_space_id uuid, p_slug text, p_title text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.duplicate_space(p_space_id uuid, p_slug text, p_title text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.duplicate_space(p_space_id uuid, p_slug text, p_title text) TO service_role;
GRANT ALL ON FUNCTION public.duplicate_space(p_space_id uuid, p_slug text, p_title text) TO authenticated;


--
-- Name: FUNCTION exam_client_net(p_headers jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_client_net(p_headers jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_client_net(p_headers jsonb) TO service_role;


--
-- Name: FUNCTION exam_compact_choice(p_type text, p_c jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_compact_choice(p_type text, p_c jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_compact_choice(p_type text, p_c jsonb) TO service_role;


--
-- Name: TABLE exam_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.exam_sessions TO service_role;


--
-- Name: FUNCTION exam_create(p_payload jsonb, p_lazy boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_create(p_payload jsonb, p_lazy boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_create(p_payload jsonb, p_lazy boolean) TO service_role;


--
-- Name: FUNCTION exam_finalize(p_id uuid, p_choices jsonb, p_duration integer, p_auto boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_finalize(p_id uuid, p_choices jsonb, p_duration integer, p_auto boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_finalize(p_id uuid, p_choices jsonb, p_duration integer, p_auto boolean) TO service_role;


--
-- Name: FUNCTION exam_headers(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_headers() FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_headers() TO service_role;


--
-- Name: FUNCTION exam_limits(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_limits() FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_limits() TO service_role;


--
-- Name: FUNCTION exam_paper_json(p_session_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_paper_json(p_session_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_paper_json(p_session_id uuid) TO service_role;


--
-- Name: FUNCTION exam_rate_hit(p_scope text, p_key bytea); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_rate_hit(p_scope text, p_key bytea) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_rate_hit(p_scope text, p_key bytea) TO service_role;


--
-- Name: FUNCTION exam_rate_hit_rolling(p_scope text, p_ident text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_rate_hit_rolling(p_scope text, p_ident text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_rate_hit_rolling(p_scope text, p_ident text) TO service_role;


--
-- Name: FUNCTION exam_rate_key(p_ident text, p_extra text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_rate_key(p_ident text, p_extra text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_rate_key(p_ident text, p_extra text) TO service_role;


--
-- Name: FUNCTION exam_rate_key_day(p_day date, p_ident text, p_extra text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_rate_key_day(p_day date, p_ident text, p_extra text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_rate_key_day(p_day date, p_ident text, p_extra text) TO service_role;


--
-- Name: FUNCTION exam_result(p_session_id uuid, p_replayed boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_result(p_session_id uuid, p_replayed boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_result(p_session_id uuid, p_replayed boolean) TO service_role;


--
-- Name: FUNCTION exam_revealed_ids(p_session_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_revealed_ids(p_session_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_revealed_ids(p_session_id uuid) TO service_role;


--
-- Name: FUNCTION exam_secret_hash(p_secret text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_secret_hash(p_secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_secret_hash(p_secret text) TO service_role;


--
-- Name: FUNCTION exam_session_for(p_id uuid, p_secret text, p_lock boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_session_for(p_id uuid, p_secret text, p_lock boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_session_for(p_id uuid, p_secret text, p_lock boolean) TO service_role;


--
-- Name: FUNCTION exam_state(p_session_id uuid, p_secret text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_state(p_session_id uuid, p_secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_state(p_session_id uuid, p_secret text) TO service_role;
GRANT ALL ON FUNCTION public.exam_state(p_session_id uuid, p_secret text) TO anon;
GRANT ALL ON FUNCTION public.exam_state(p_session_id uuid, p_secret text) TO authenticated;


--
-- Name: FUNCTION exam_valid_choice(p_c jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.exam_valid_choice(p_c jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.exam_valid_choice(p_c jsonb) TO service_role;


--
-- Name: FUNCTION export_quiz(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.export_quiz(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.export_quiz(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.export_quiz(p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.export_quiz(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION finalize_expired_exams(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.finalize_expired_exams(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.finalize_expired_exams(p_limit integer) TO service_role;


--
-- Name: FUNCTION get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) TO service_role;
GRANT ALL ON FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) TO anon;
GRANT ALL ON FUNCTION public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb) TO authenticated;


--
-- Name: FUNCTION get_exam_paper(p_session_id uuid, p_secret text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_exam_paper(p_session_id uuid, p_secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_exam_paper(p_session_id uuid, p_secret text) TO service_role;
GRANT ALL ON FUNCTION public.get_exam_paper(p_session_id uuid, p_secret text) TO anon;
GRANT ALL ON FUNCTION public.get_exam_paper(p_session_id uuid, p_secret text) TO authenticated;


--
-- Name: FUNCTION get_exam_review(p_session_id uuid, p_secret text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_exam_review(p_session_id uuid, p_secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_exam_review(p_session_id uuid, p_secret text) TO service_role;
GRANT ALL ON FUNCTION public.get_exam_review(p_session_id uuid, p_secret text) TO anon;
GRANT ALL ON FUNCTION public.get_exam_review(p_session_id uuid, p_secret text) TO authenticated;


--
-- Name: FUNCTION get_lesson(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_lesson(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_lesson(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.get_lesson(p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_lesson(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION get_quiz(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_quiz(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_quiz(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.get_quiz(p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_quiz(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION get_quiz_content(p_item_id uuid, p_mode text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_quiz_content(p_item_id uuid, p_mode text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_quiz_content(p_item_id uuid, p_mode text) TO service_role;
GRANT ALL ON FUNCTION public.get_quiz_content(p_item_id uuid, p_mode text) TO anon;
GRANT ALL ON FUNCTION public.get_quiz_content(p_item_id uuid, p_mode text) TO authenticated;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;
GRANT ALL ON FUNCTION public.handle_new_user() TO service_role;


--
-- Name: FUNCTION handle_user_email_change(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.handle_user_email_change() FROM PUBLIC;
GRANT ALL ON FUNCTION public.handle_user_email_change() TO service_role;


--
-- Name: FUNCTION has_other_active_admin(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.has_other_active_admin(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.has_other_active_admin(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION import_guest_progress(p_payload jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_guest_progress(p_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_guest_progress(p_payload jsonb) TO service_role;
GRANT ALL ON FUNCTION public.import_guest_progress(p_payload jsonb) TO authenticated;


--
-- Name: FUNCTION import_quiz(p_item_id uuid, p_payload jsonb, p_mode text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text) TO service_role;
GRANT ALL ON FUNCTION public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text) TO authenticated;


--
-- Name: FUNCTION import_quiz_core(p_item_id uuid, p_payload jsonb, p_mode text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_quiz_core(p_item_id uuid, p_payload jsonb, p_mode text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_quiz_core(p_item_id uuid, p_payload jsonb, p_mode text) TO service_role;


--
-- Name: TABLE import_runs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.import_runs TO service_role;


--
-- Name: COLUMN import_runs.id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(id) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.item_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(item_id) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.space_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(space_id) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.kind; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(kind) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.mode; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(mode) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.actor_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(actor_id) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.source; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(source) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.stats; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(stats) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.inserted_question_ids; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(inserted_question_ids) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.created_section_ids; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(created_section_ids) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.deleted_question_ids; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(deleted_question_ids) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.snapshot_bytes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(snapshot_bytes) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.undoable; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(undoable) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.base_updated_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(base_updated_at) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.target_updated_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(target_updated_at) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.target_meta; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(target_meta) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.created_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(created_at) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.undone_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(undone_at) ON TABLE public.import_runs TO authenticated;


--
-- Name: COLUMN import_runs.undone_by; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(undone_by) ON TABLE public.import_runs TO authenticated;


--
-- Name: FUNCTION import_run_stale(p_run public.import_runs); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_run_stale(p_run public.import_runs) FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_run_stale(p_run public.import_runs) TO service_role;


--
-- Name: FUNCTION import_snapshot_max_bytes(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_snapshot_max_bytes() FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_snapshot_max_bytes() TO service_role;


--
-- Name: FUNCTION import_source_clean(p_src jsonb, p_vias text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.import_source_clean(p_src jsonb, p_vias text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.import_source_clean(p_src jsonb, p_vias text[]) TO service_role;


--
-- Name: FUNCTION is_account(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_account() TO anon;
GRANT ALL ON FUNCTION public.is_account() TO authenticated;
GRANT ALL ON FUNCTION public.is_account() TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_admin() TO anon;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;


--
-- Name: FUNCTION is_api_caller(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_api_caller() TO anon;
GRANT ALL ON FUNCTION public.is_api_caller() TO authenticated;
GRANT ALL ON FUNCTION public.is_api_caller() TO service_role;


--
-- Name: FUNCTION is_editor(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_editor() TO anon;
GRANT ALL ON FUNCTION public.is_editor() TO authenticated;
GRANT ALL ON FUNCTION public.is_editor() TO service_role;


--
-- Name: FUNCTION item_live(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.item_live(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.item_live(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.item_live(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION join_invite_space(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.join_invite_space() FROM PUBLIC;
GRANT ALL ON FUNCTION public.join_invite_space() TO service_role;


--
-- Name: FUNCTION jwt_is_anonymous(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.jwt_is_anonymous() FROM PUBLIC;
GRANT ALL ON FUNCTION public.jwt_is_anonymous() TO anon;
GRANT ALL ON FUNCTION public.jwt_is_anonymous() TO authenticated;
GRANT ALL ON FUNCTION public.jwt_is_anonymous() TO service_role;


--
-- Name: FUNCTION lesson_guard(p_item_id uuid, p_edit boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lesson_guard(p_item_id uuid, p_edit boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lesson_guard(p_item_id uuid, p_edit boolean) TO service_role;


--
-- Name: FUNCTION lessons_search_sync(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lessons_search_sync() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lessons_search_sync() TO service_role;


--
-- Name: FUNCTION list_backups(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_backups(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_backups(p_limit integer) TO service_role;
GRANT ALL ON FUNCTION public.list_backups(p_limit integer) TO authenticated;


--
-- Name: TABLE spaces; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.spaces TO service_role;
GRANT SELECT ON TABLE public.spaces TO anon;
GRANT SELECT,INSERT,UPDATE ON TABLE public.spaces TO authenticated;


--
-- Name: FUNCTION list_editable_spaces(p_include_trashed boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_editable_spaces(p_include_trashed boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_editable_spaces(p_include_trashed boolean) TO authenticated;
GRANT ALL ON FUNCTION public.list_editable_spaces(p_include_trashed boolean) TO service_role;


--
-- Name: FUNCTION list_import_runs(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_import_runs(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_import_runs(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.list_import_runs(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION list_space_members(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_space_members(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_space_members(p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.list_space_members(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION list_trash(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_trash() FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_trash() TO service_role;
GRANT ALL ON FUNCTION public.list_trash() TO authenticated;


--
-- Name: FUNCTION markdown_asset_refs(p_md text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.markdown_asset_refs(p_md text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.markdown_asset_refs(p_md text) TO service_role;


--
-- Name: FUNCTION move_questions(p_ids uuid[], p_section_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.move_questions(p_ids uuid[], p_section_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.move_questions(p_ids uuid[], p_section_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.move_questions(p_ids uuid[], p_section_id uuid) TO authenticated;


--
-- Name: FUNCTION my_annotations(p_item_id uuid, p_kinds text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_annotations(p_item_id uuid, p_kinds text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_annotations(p_item_id uuid, p_kinds text[]) TO service_role;
GRANT ALL ON FUNCTION public.my_annotations(p_item_id uuid, p_kinds text[]) TO authenticated;


--
-- Name: FUNCTION my_bookmarks(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_bookmarks() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_bookmarks() TO service_role;
GRANT ALL ON FUNCTION public.my_bookmarks() TO authenticated;


--
-- Name: FUNCTION my_due_questions(p_quiz_id uuid, p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_due_questions(p_quiz_id uuid, p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_due_questions(p_quiz_id uuid, p_limit integer) TO service_role;
GRANT ALL ON FUNCTION public.my_due_questions(p_quiz_id uuid, p_limit integer) TO authenticated;


--
-- Name: FUNCTION my_due_summary(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_due_summary() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_due_summary() TO service_role;
GRANT ALL ON FUNCTION public.my_due_summary() TO authenticated;


--
-- Name: FUNCTION my_lesson_progress(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_lesson_progress(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_lesson_progress(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_lesson_progress(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION my_progress(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_progress() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_progress() TO service_role;
GRANT ALL ON FUNCTION public.my_progress() TO authenticated;


--
-- Name: FUNCTION my_quiz_summary(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_quiz_summary(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_quiz_summary(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_quiz_summary(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION my_revealed_answers(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_revealed_answers(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_revealed_answers(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_revealed_answers(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION my_review_status(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_review_status(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_review_status(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_review_status(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION my_space_progress(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_space_progress(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_space_progress(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_space_progress(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION my_wrong_questions(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_wrong_questions(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_wrong_questions(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.my_wrong_questions(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION ops_touch(p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_touch(p_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_touch(p_key text) TO service_role;


--
-- Name: FUNCTION path_uuid(p_segment text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.path_uuid(p_segment text) TO anon;
GRANT ALL ON FUNCTION public.path_uuid(p_segment text) TO authenticated;
GRANT ALL ON FUNCTION public.path_uuid(p_segment text) TO service_role;


--
-- Name: FUNCTION progress_grade(p_type text, p_answer jsonb, p_choice jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_grade(p_type text, p_answer jsonb, p_choice jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_grade(p_type text, p_answer jsonb, p_choice jsonb) TO service_role;


--
-- Name: FUNCTION progress_normalize_text(p text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_normalize_text(p text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_normalize_text(p text) TO service_role;


--
-- Name: FUNCTION progress_overview(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_overview(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_overview(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION progress_require_account(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_require_account() FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_require_account() TO service_role;


--
-- Name: FUNCTION progress_score_pct(p_correct integer, p_total integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_score_pct(p_correct integer, p_total integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_score_pct(p_correct integer, p_total integer) TO service_role;


--
-- Name: FUNCTION progress_wrong_ids(p_user_id uuid, p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.progress_wrong_ids(p_user_id uuid, p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.progress_wrong_ids(p_user_id uuid, p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION protect_profile_fields(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.protect_profile_fields() FROM PUBLIC;
GRANT ALL ON FUNCTION public.protect_profile_fields() TO authenticated;
GRANT ALL ON FUNCTION public.protect_profile_fields() TO service_role;


--
-- Name: FUNCTION prune_audit_logs(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.prune_audit_logs() FROM PUBLIC;
GRANT ALL ON FUNCTION public.prune_audit_logs() TO service_role;


--
-- Name: FUNCTION prune_exam_data(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.prune_exam_data() FROM PUBLIC;
GRANT ALL ON FUNCTION public.prune_exam_data() TO service_role;


--
-- Name: FUNCTION prune_import_runs(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.prune_import_runs() FROM PUBLIC;
GRANT ALL ON FUNCTION public.prune_import_runs() TO service_role;


--
-- Name: FUNCTION prune_job_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.prune_job_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.prune_job_log() TO service_role;


--
-- Name: FUNCTION prune_view_stats(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.prune_view_stats() FROM PUBLIC;
GRANT ALL ON FUNCTION public.prune_view_stats() TO service_role;


--
-- Name: FUNCTION publish_space(p_space_id uuid, p_publish boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.publish_space(p_space_id uuid, p_publish boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.publish_space(p_space_id uuid, p_publish boolean) TO authenticated;
GRANT ALL ON FUNCTION public.publish_space(p_space_id uuid, p_publish boolean) TO service_role;


--
-- Name: FUNCTION purge_expired_trash(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purge_expired_trash() FROM PUBLIC;
GRANT ALL ON FUNCTION public.purge_expired_trash() TO service_role;


--
-- Name: FUNCTION purge_item(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purge_item(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.purge_item(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.purge_item(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION purge_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purge_space(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.purge_space(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.purge_space(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION question_options_text(p_options jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.question_options_text(p_options jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.question_options_text(p_options jsonb) TO anon;
GRANT ALL ON FUNCTION public.question_options_text(p_options jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.question_options_text(p_options jsonb) TO service_role;


--
-- Name: FUNCTION question_stats_srs(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.question_stats_srs() FROM PUBLIC;
GRANT ALL ON FUNCTION public.question_stats_srs() TO service_role;


--
-- Name: FUNCTION questions_sync_asset_refs(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.questions_sync_asset_refs() FROM PUBLIC;
GRANT ALL ON FUNCTION public.questions_sync_asset_refs() TO service_role;


--
-- Name: FUNCTION quiz_allows(p_quiz_id uuid, p_mode text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_allows(p_quiz_id uuid, p_mode text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_allows(p_quiz_id uuid, p_mode text) TO service_role;


--
-- Name: FUNCTION quiz_asset_allowed(p_item_id uuid, p_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_asset_allowed(p_item_id uuid, p_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_asset_allowed(p_item_id uuid, p_name text) TO service_role;


--
-- Name: FUNCTION quiz_asset_names(p_quiz_id uuid, p_parts text[], p_question_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_asset_names(p_quiz_id uuid, p_parts text[], p_question_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_asset_names(p_quiz_id uuid, p_parts text[], p_question_ids uuid[]) TO service_role;


--
-- Name: FUNCTION quiz_assets_json(p_quiz_id uuid, p_names text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_assets_json(p_quiz_id uuid, p_names text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_assets_json(p_quiz_id uuid, p_names text[]) TO service_role;


--
-- Name: FUNCTION quiz_fixed_time_s(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_fixed_time_s(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_fixed_time_s(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_guard(p_item_id uuid, p_edit boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_guard(p_item_id uuid, p_edit boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_guard(p_item_id uuid, p_edit boolean) TO service_role;


--
-- Name: FUNCTION quiz_guest_allowed(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_guest_allowed(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_guest_allowed(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_is_secret(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_is_secret(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_is_secret(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_modes(p_settings jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_modes(p_settings jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_modes(p_settings jsonb) TO service_role;


--
-- Name: FUNCTION quiz_object_allowed(p_item_id uuid, p_path text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_object_allowed(p_item_id uuid, p_path text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_object_allowed(p_item_id uuid, p_path text) TO service_role;


--
-- Name: FUNCTION quiz_of_questions(p_ids uuid[], p_strict boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_of_questions(p_ids uuid[], p_strict boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_of_questions(p_ids uuid[], p_strict boolean) TO service_role;


--
-- Name: FUNCTION quiz_paper_json(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_paper_json(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_paper_json(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_payload(p_item_id uuid, p_mode text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_payload(p_item_id uuid, p_mode text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_payload(p_item_id uuid, p_mode text) TO service_role;


--
-- Name: FUNCTION quiz_reveal(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_reveal(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_reveal(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_section_key(p_quiz_id uuid, p_title text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_section_key(p_quiz_id uuid, p_title text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_section_key(p_quiz_id uuid, p_title text) TO service_role;


--
-- Name: FUNCTION quiz_settings_clean(p_settings jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_settings_clean(p_settings jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_settings_clean(p_settings jsonb) TO service_role;


--
-- Name: FUNCTION quiz_setup_json(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_setup_json(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_setup_json(p_item_id uuid) TO service_role;


--
-- Name: FUNCTION quiz_stats(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_stats(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_stats(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.quiz_stats(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION quiz_text_array(p_value jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.quiz_text_array(p_value jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quiz_text_array(p_value jsonb) TO service_role;


--
-- Name: FUNCTION readable_content_objects(p_paths text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.readable_content_objects(p_paths text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.readable_content_objects(p_paths text[]) TO service_role;
GRANT ALL ON FUNCTION public.readable_content_objects(p_paths text[]) TO anon;
GRANT ALL ON FUNCTION public.readable_content_objects(p_paths text[]) TO authenticated;


--
-- Name: FUNCTION readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]) TO service_role;
GRANT ALL ON FUNCTION public.readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]) TO anon;
GRANT ALL ON FUNCTION public.readable_exam_assets(p_session_id uuid, p_secret text, p_paths text[]) TO authenticated;


--
-- Name: FUNCTION record_view(p_space_id uuid, p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.record_view(p_space_id uuid, p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.record_view(p_space_id uuid, p_item_id uuid) TO anon;
GRANT ALL ON FUNCTION public.record_view(p_space_id uuid, p_item_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.record_view(p_space_id uuid, p_item_id uuid) TO service_role;


--
-- Name: FUNCTION refresh_quiz_counts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.refresh_quiz_counts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.refresh_quiz_counts() TO service_role;


--
-- Name: FUNCTION register_asset(p_space_id uuid, p_asset jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.register_asset(p_space_id uuid, p_asset jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.register_asset(p_space_id uuid, p_asset jsonb) TO service_role;
GRANT ALL ON FUNCTION public.register_asset(p_space_id uuid, p_asset jsonb) TO authenticated;


--
-- Name: FUNCTION remove_quiz_paper(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.remove_quiz_paper(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.remove_quiz_paper(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.remove_quiz_paper(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION remove_space_member(p_space_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.remove_space_member(p_space_id uuid, p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.remove_space_member(p_space_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.remove_space_member(p_space_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION rename_asset(p_asset_id uuid, p_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rename_asset(p_asset_id uuid, p_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.rename_asset(p_asset_id uuid, p_name text) TO service_role;
GRANT ALL ON FUNCTION public.rename_asset(p_asset_id uuid, p_name text) TO authenticated;


--
-- Name: FUNCTION reorder_items(p_space_id uuid, p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reorder_items(p_space_id uuid, p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reorder_items(p_space_id uuid, p_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.reorder_items(p_space_id uuid, p_ids uuid[]) TO service_role;


--
-- Name: FUNCTION reorder_questions(p_section_id uuid, p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reorder_questions(p_section_id uuid, p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reorder_questions(p_section_id uuid, p_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.reorder_questions(p_section_id uuid, p_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION reorder_sections(p_item_id uuid, p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reorder_sections(p_item_id uuid, p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reorder_sections(p_item_id uuid, p_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.reorder_sections(p_item_id uuid, p_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION reorder_spaces(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reorder_spaces(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reorder_spaces(p_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.reorder_spaces(p_ids uuid[]) TO service_role;


--
-- Name: FUNCTION request_backup(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.request_backup() FROM PUBLIC;
GRANT ALL ON FUNCTION public.request_backup() TO service_role;
GRANT ALL ON FUNCTION public.request_backup() TO authenticated;


--
-- Name: FUNCTION reset_my_wrong(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reset_my_wrong(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reset_my_wrong(p_quiz_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.reset_my_wrong(p_quiz_id uuid) TO authenticated;


--
-- Name: FUNCTION restore_admin_ok(p_user uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_admin_ok(p_user uuid) FROM PUBLIC;


--
-- Name: FUNCTION restore_claim(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_claim() FROM PUBLIC;


--
-- Name: FUNCTION restore_code_cancel(p_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_code_cancel(p_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_code_cancel(p_id bigint) TO service_role;


--
-- Name: FUNCTION restore_code_confirm(p_id bigint, p_user uuid, p_email text, p_code_hash text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_code_confirm(p_id bigint, p_user uuid, p_email text, p_code_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_code_confirm(p_id bigint, p_user uuid, p_email text, p_code_hash text) TO service_role;


--
-- Name: FUNCTION restore_code_create(p_user uuid, p_email text, p_object_key text, p_size_bytes bigint, p_code_hash text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_code_create(p_user uuid, p_email text, p_object_key text, p_size_bytes bigint, p_code_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_code_create(p_user uuid, p_email text, p_object_key text, p_size_bytes bigint, p_code_hash text) TO service_role;


--
-- Name: FUNCTION restore_finish(p_id bigint, p_ok boolean, p_safety text, p_error text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_finish(p_id bigint, p_ok boolean, p_safety text, p_error text) FROM PUBLIC;


--
-- Name: FUNCTION restore_item(p_item_id uuid, p_new_slug text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_item(p_item_id uuid, p_new_slug text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_item(p_item_id uuid, p_new_slug text) TO service_role;
GRANT ALL ON FUNCTION public.restore_item(p_item_id uuid, p_new_slug text) TO authenticated;


--
-- Name: FUNCTION restore_list(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_list(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_list(p_limit integer) TO service_role;


--
-- Name: FUNCTION restore_log(p_email text, p_key text, p_size_bytes bigint, p_safety text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_log(p_email text, p_key text, p_size_bytes bigint, p_safety text) FROM PUBLIC;


--
-- Name: FUNCTION restore_space(p_space_id uuid, p_new_slug text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_space(p_space_id uuid, p_new_slug text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.restore_space(p_space_id uuid, p_new_slug text) TO service_role;
GRANT ALL ON FUNCTION public.restore_space(p_space_id uuid, p_new_slug text) TO authenticated;


--
-- Name: FUNCTION restore_sweep(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.restore_sweep() FROM PUBLIC;


--
-- Name: FUNCTION revoke_invite(p_code text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.revoke_invite(p_code text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.revoke_invite(p_code text) TO authenticated;
GRANT ALL ON FUNCTION public.revoke_invite(p_code text) TO service_role;


--
-- Name: FUNCTION save_lesson(p_item_id uuid, p_lesson jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_lesson(p_item_id uuid, p_lesson jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_lesson(p_item_id uuid, p_lesson jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_lesson(p_item_id uuid, p_lesson jsonb) TO authenticated;


--
-- Name: FUNCTION save_lesson_core(p_item_id uuid, p_lesson jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_lesson_core(p_item_id uuid, p_lesson jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_lesson_core(p_item_id uuid, p_lesson jsonb) TO service_role;


--
-- Name: FUNCTION save_lesson_progress(p_item_id uuid, p_position jsonb, p_completed boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_lesson_progress(p_item_id uuid, p_position jsonb, p_completed boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_lesson_progress(p_item_id uuid, p_position jsonb, p_completed boolean) TO service_role;
GRANT ALL ON FUNCTION public.save_lesson_progress(p_item_id uuid, p_position jsonb, p_completed boolean) TO authenticated;


--
-- Name: FUNCTION save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb) TO authenticated;


--
-- Name: FUNCTION save_question(p_question jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_question(p_question jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_question(p_question jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_question(p_question jsonb) TO authenticated;


--
-- Name: FUNCTION save_quiz_settings(p_item_id uuid, p_settings jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_quiz_settings(p_item_id uuid, p_settings jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_quiz_settings(p_item_id uuid, p_settings jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_quiz_settings(p_item_id uuid, p_settings jsonb) TO authenticated;


--
-- Name: FUNCTION save_section(p_item_id uuid, p_section jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_section(p_item_id uuid, p_section jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_section(p_item_id uuid, p_section jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_section(p_item_id uuid, p_section jsonb) TO authenticated;


--
-- Name: FUNCTION search_content(p_q text, p_space_id uuid, p_types text[], p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_content(p_q text, p_space_id uuid, p_types text[], p_limit integer, p_offset integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_content(p_q text, p_space_id uuid, p_types text[], p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.search_content(p_q text, p_space_id uuid, p_types text[], p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.search_content(p_q text, p_space_id uuid, p_types text[], p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION search_excerpt(p_text text, p_terms text[], p_width integer, p_heading boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_excerpt(p_text text, p_terms text[], p_width integer, p_heading boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_excerpt(p_text text, p_terms text[], p_width integer, p_heading boolean) TO service_role;


--
-- Name: FUNCTION search_lesson_text(p_body text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_lesson_text(p_body text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_lesson_text(p_body text) TO service_role;


--
-- Name: FUNCTION search_lesson_tsv(p_text text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_lesson_tsv(p_text text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_lesson_tsv(p_text text) TO service_role;


--
-- Name: FUNCTION search_normalize(p text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_normalize(p text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_normalize(p text) TO anon;
GRANT ALL ON FUNCTION public.search_normalize(p text) TO authenticated;
GRANT ALL ON FUNCTION public.search_normalize(p text) TO service_role;


--
-- Name: FUNCTION search_space_visible(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_space_visible(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_space_visible(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION search_strip_md(p text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.search_strip_md(p text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.search_strip_md(p text) TO service_role;


--
-- Name: FUNCTION set_item_file(p_item_id uuid, p_file jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_item_file(p_item_id uuid, p_file jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_item_file(p_item_id uuid, p_file jsonb) TO service_role;
GRANT ALL ON FUNCTION public.set_item_file(p_item_id uuid, p_file jsonb) TO authenticated;


--
-- Name: FUNCTION set_prompt_override_meta(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_prompt_override_meta() FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_prompt_override_meta() TO service_role;


--
-- Name: FUNCTION set_question_tags(p_ids uuid[], p_add text[], p_remove text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_question_tags(p_ids uuid[], p_add text[], p_remove text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_question_tags(p_ids uuid[], p_add text[], p_remove text[]) TO service_role;
GRANT ALL ON FUNCTION public.set_question_tags(p_ids uuid[], p_add text[], p_remove text[]) TO authenticated;


--
-- Name: FUNCTION set_space_member_role(p_space_id uuid, p_user_id uuid, p_role text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_space_member_role(p_space_id uuid, p_user_id uuid, p_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_space_member_role(p_space_id uuid, p_user_id uuid, p_role text) TO authenticated;
GRANT ALL ON FUNCTION public.set_space_member_role(p_space_id uuid, p_user_id uuid, p_role text) TO service_role;


--
-- Name: FUNCTION set_space_password(p_space_id uuid, p_password text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_space_password(p_space_id uuid, p_password text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_space_password(p_space_id uuid, p_password text) TO authenticated;
GRANT ALL ON FUNCTION public.set_space_password(p_space_id uuid, p_password text) TO service_role;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_updated_at() TO service_role;


--
-- Name: FUNCTION site_view_top(p_days integer, p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.site_view_top(p_days integer, p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.site_view_top(p_days integer, p_limit integer) TO authenticated;
GRANT ALL ON FUNCTION public.site_view_top(p_days integer, p_limit integer) TO service_role;


--
-- Name: FUNCTION space_access(p_slug text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.space_access(p_slug text) TO anon;
GRANT ALL ON FUNCTION public.space_access(p_slug text) TO authenticated;
GRANT ALL ON FUNCTION public.space_access(p_slug text) TO service_role;


--
-- Name: FUNCTION space_has_password(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.space_has_password(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.space_has_password(p_space_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.space_has_password(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION space_live(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.space_live(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.space_live(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.space_live(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION space_view_stats(p_space_id uuid, p_days integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.space_view_stats(p_space_id uuid, p_days integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.space_view_stats(p_space_id uuid, p_days integer) TO authenticated;
GRANT ALL ON FUNCTION public.space_view_stats(p_space_id uuid, p_days integer) TO service_role;


--
-- Name: FUNCTION srs_quiz_visible(p_quiz_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.srs_quiz_visible(p_quiz_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.srs_quiz_visible(p_quiz_id uuid) TO service_role;


--
-- Name: FUNCTION start_exam(p_payload jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.start_exam(p_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.start_exam(p_payload jsonb) TO service_role;
GRANT ALL ON FUNCTION public.start_exam(p_payload jsonb) TO anon;
GRANT ALL ON FUNCTION public.start_exam(p_payload jsonb) TO authenticated;


--
-- Name: FUNCTION storage_gc_max_attempts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.storage_gc_max_attempts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.storage_gc_max_attempts() TO service_role;


--
-- Name: FUNCTION submit_attempt(p_payload jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.submit_attempt(p_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.submit_attempt(p_payload jsonb) TO service_role;
GRANT ALL ON FUNCTION public.submit_attempt(p_payload jsonb) TO authenticated;


--
-- Name: FUNCTION submit_exam(p_payload jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.submit_exam(p_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.submit_exam(p_payload jsonb) TO service_role;
GRANT ALL ON FUNCTION public.submit_exam(p_payload jsonb) TO anon;
GRANT ALL ON FUNCTION public.submit_exam(p_payload jsonb) TO authenticated;


--
-- Name: FUNCTION toggle_flag(p_question_id uuid, p_flagged boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.toggle_flag(p_question_id uuid, p_flagged boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.toggle_flag(p_question_id uuid, p_flagged boolean) TO service_role;
GRANT ALL ON FUNCTION public.toggle_flag(p_question_id uuid, p_flagged boolean) TO authenticated;


--
-- Name: FUNCTION touch_last_seen(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.touch_last_seen() FROM PUBLIC;
GRANT ALL ON FUNCTION public.touch_last_seen() TO authenticated;
GRANT ALL ON FUNCTION public.touch_last_seen() TO service_role;


--
-- Name: FUNCTION trash_item(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trash_item(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.trash_item(p_item_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.trash_item(p_item_id uuid) TO authenticated;


--
-- Name: FUNCTION trash_purge_item_core(p_item_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trash_purge_item_core(p_item_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.trash_purge_item_core(p_item_id uuid) TO service_role;


--
-- Name: FUNCTION trash_purge_space_core(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trash_purge_space_core(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.trash_purge_space_core(p_space_id uuid) TO service_role;


--
-- Name: FUNCTION trash_retention(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trash_retention() FROM PUBLIC;
GRANT ALL ON FUNCTION public.trash_retention() TO service_role;


--
-- Name: FUNCTION trash_space(p_space_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trash_space(p_space_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.trash_space(p_space_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.trash_space(p_space_id uuid) TO authenticated;


--
-- Name: FUNCTION undo_import_run(p_run_id uuid, p_force boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.undo_import_run(p_run_id uuid, p_force boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.undo_import_run(p_run_id uuid, p_force boolean) TO service_role;
GRANT ALL ON FUNCTION public.undo_import_run(p_run_id uuid, p_force boolean) TO authenticated;


--
-- Name: FUNCTION unlock_space(p_space_id uuid, p_password text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.unlock_space(p_space_id uuid, p_password text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.unlock_space(p_space_id uuid, p_password text) TO authenticated;
GRANT ALL ON FUNCTION public.unlock_space(p_space_id uuid, p_password text) TO service_role;


--
-- Name: FUNCTION user_progress(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.user_progress(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.user_progress(p_user_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.user_progress(p_user_id uuid) TO authenticated;


--
-- Name: FUNCTION valid_file_path(p_path text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.valid_file_path(p_path text) TO anon;
GRANT ALL ON FUNCTION public.valid_file_path(p_path text) TO authenticated;
GRANT ALL ON FUNCTION public.valid_file_path(p_path text) TO service_role;


--
-- Name: FUNCTION view_bump(p_space_id uuid, p_item_key uuid, p_day date, p_views integer, p_visitors integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_bump(p_space_id uuid, p_item_key uuid, p_day date, p_views integer, p_visitors integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_bump(p_space_id uuid, p_item_key uuid, p_day date, p_views integer, p_visitors integer) TO service_role;


--
-- Name: FUNCTION view_client_ip(p_headers jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_client_ip(p_headers jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_client_ip(p_headers jsonb) TO service_role;


--
-- Name: FUNCTION view_ip_cap(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_ip_cap() FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_ip_cap() TO service_role;


--
-- Name: FUNCTION view_ip_internal(p inet); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_ip_internal(p inet) FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_ip_internal(p inet) TO service_role;


--
-- Name: FUNCTION view_is_bot(p_ua text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_is_bot(p_ua text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_is_bot(p_ua text) TO service_role;


--
-- Name: FUNCTION view_no_ip_cap(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_no_ip_cap() FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_no_ip_cap() TO service_role;


--
-- Name: FUNCTION view_parse_ip(p text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_parse_ip(p text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_parse_ip(p text) TO service_role;


--
-- Name: FUNCTION view_space_day_cap(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_space_day_cap() FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_space_day_cap() TO service_role;


--
-- Name: FUNCTION view_space_key(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_space_key() FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_space_key() TO service_role;


--
-- Name: FUNCTION view_visitor_key(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.view_visitor_key() FROM PUBLIC;
GRANT ALL ON FUNCTION public.view_visitor_key() TO service_role;


--
-- Name: TABLE annotations; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.annotations TO service_role;
GRANT SELECT,DELETE ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(id) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.user_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(user_id) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.item_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(item_id) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.kind; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(kind),UPDATE(kind) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.anchor; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(anchor),UPDATE(anchor) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.color; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(color),UPDATE(color) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.label; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(label),UPDATE(label) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.note_md; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(note_md),UPDATE(note_md) ON TABLE public.annotations TO authenticated;


--
-- Name: COLUMN annotations.ink; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(ink),UPDATE(ink) ON TABLE public.annotations TO authenticated;


--
-- Name: TABLE app_migrations; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_migrations TO service_role;


--
-- Name: TABLE assets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.assets TO service_role;
GRANT SELECT ON TABLE public.assets TO anon;
GRANT SELECT ON TABLE public.assets TO authenticated;


--
-- Name: TABLE attempts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.attempts TO service_role;
GRANT SELECT ON TABLE public.attempts TO authenticated;


--
-- Name: TABLE audit_logs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.audit_logs TO service_role;
GRANT SELECT ON TABLE public.audit_logs TO authenticated;


--
-- Name: SEQUENCE audit_logs_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.audit_logs_id_seq TO anon;
GRANT ALL ON SEQUENCE public.audit_logs_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.audit_logs_id_seq TO service_role;


--
-- Name: SEQUENCE backup_requests_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.backup_requests_id_seq TO anon;
GRANT ALL ON SEQUENCE public.backup_requests_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.backup_requests_id_seq TO service_role;


--
-- Name: TABLE exam_rate; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.exam_rate TO service_role;


--
-- Name: TABLE invite_codes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.invite_codes TO service_role;
GRANT SELECT ON TABLE public.invite_codes TO authenticated;


--
-- Name: TABLE invite_redemptions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.invite_redemptions TO service_role;
GRANT SELECT ON TABLE public.invite_redemptions TO authenticated;


--
-- Name: TABLE item_files; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.item_files TO service_role;
GRANT SELECT ON TABLE public.item_files TO anon;
GRANT SELECT ON TABLE public.item_files TO authenticated;


--
-- Name: TABLE items; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.items TO service_role;
GRANT SELECT ON TABLE public.items TO anon;
GRANT SELECT,INSERT,UPDATE ON TABLE public.items TO authenticated;


--
-- Name: TABLE lesson_progress; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.lesson_progress TO service_role;
GRANT SELECT ON TABLE public.lesson_progress TO authenticated;


--
-- Name: TABLE lesson_search; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.lesson_search TO service_role;


--
-- Name: TABLE lessons; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.lessons TO service_role;
GRANT SELECT ON TABLE public.lessons TO anon;
GRANT SELECT ON TABLE public.lessons TO authenticated;


--
-- Name: TABLE links; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.links TO service_role;
GRANT SELECT ON TABLE public.links TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.links TO authenticated;


--
-- Name: TABLE ops_status; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.ops_status TO service_role;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.profiles TO service_role;
GRANT SELECT ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.display_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(display_name) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.last_seen_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(last_seen_at) ON TABLE public.profiles TO authenticated;


--
-- Name: TABLE prompt_overrides; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.prompt_overrides TO service_role;
GRANT SELECT,DELETE ON TABLE public.prompt_overrides TO authenticated;


--
-- Name: COLUMN prompt_overrides.template_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(template_id),UPDATE(template_id) ON TABLE public.prompt_overrides TO authenticated;


--
-- Name: COLUMN prompt_overrides.body; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(body),UPDATE(body) ON TABLE public.prompt_overrides TO authenticated;


--
-- Name: COLUMN prompt_overrides.based_on_version; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(based_on_version),UPDATE(based_on_version) ON TABLE public.prompt_overrides TO authenticated;


--
-- Name: TABLE question_asset_refs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.question_asset_refs TO service_role;


--
-- Name: TABLE question_stats; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.question_stats TO service_role;
GRANT SELECT ON TABLE public.question_stats TO authenticated;


--
-- Name: TABLE questions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.questions TO service_role;
GRANT INSERT,DELETE,UPDATE ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(id) ON TABLE public.questions TO anon;
GRANT SELECT(id) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.quiz_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(quiz_id) ON TABLE public.questions TO anon;
GRANT SELECT(quiz_id) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.section_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(section_id) ON TABLE public.questions TO anon;
GRANT SELECT(section_id) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.number; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(number) ON TABLE public.questions TO anon;
GRANT SELECT(number) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.type; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(type) ON TABLE public.questions TO anon;
GRANT SELECT(type) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.stem_md; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(stem_md) ON TABLE public.questions TO anon;
GRANT SELECT(stem_md) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.options; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(options) ON TABLE public.questions TO anon;
GRANT SELECT(options) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.lock_options; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(lock_options) ON TABLE public.questions TO anon;
GRANT SELECT(lock_options) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.tags; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(tags) ON TABLE public.questions TO anon;
GRANT SELECT(tags) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.difficulty; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(difficulty) ON TABLE public.questions TO anon;
GRANT SELECT(difficulty) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.source_ref; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(source_ref) ON TABLE public.questions TO anon;
GRANT SELECT(source_ref) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.sort_order; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(sort_order) ON TABLE public.questions TO anon;
GRANT SELECT(sort_order) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.created_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(created_at) ON TABLE public.questions TO anon;
GRANT SELECT(created_at) ON TABLE public.questions TO authenticated;


--
-- Name: COLUMN questions.updated_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(updated_at) ON TABLE public.questions TO anon;
GRANT SELECT(updated_at) ON TABLE public.questions TO authenticated;


--
-- Name: TABLE quiz_sections; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.quiz_sections TO service_role;
GRANT SELECT ON TABLE public.quiz_sections TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.quiz_sections TO authenticated;


--
-- Name: TABLE quizzes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.quizzes TO service_role;
GRANT SELECT ON TABLE public.quizzes TO anon;
GRANT SELECT ON TABLE public.quizzes TO authenticated;


--
-- Name: COLUMN quizzes.settings; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(settings) ON TABLE public.quizzes TO authenticated;


--
-- Name: COLUMN quizzes.language; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(language) ON TABLE public.quizzes TO authenticated;


--
-- Name: SEQUENCE restore_requests_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.restore_requests_id_seq TO anon;
GRANT ALL ON SEQUENCE public.restore_requests_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.restore_requests_id_seq TO service_role;


--
-- Name: TABLE site_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.site_settings TO service_role;
GRANT SELECT ON TABLE public.site_settings TO anon;
GRANT SELECT ON TABLE public.site_settings TO authenticated;


--
-- Name: COLUMN site_settings.site_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(site_name) ON TABLE public.site_settings TO authenticated;


--
-- Name: COLUMN site_settings.tagline; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(tagline) ON TABLE public.site_settings TO authenticated;


--
-- Name: COLUMN site_settings.og_image_path; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(og_image_path) ON TABLE public.site_settings TO authenticated;


--
-- Name: COLUMN site_settings.default_grant_ttl; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(default_grant_ttl) ON TABLE public.site_settings TO authenticated;


--
-- Name: COLUMN site_settings.signup_enabled; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(signup_enabled) ON TABLE public.site_settings TO authenticated;


--
-- Name: TABLE space_grants; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.space_grants TO service_role;
GRANT SELECT,DELETE ON TABLE public.space_grants TO authenticated;


--
-- Name: TABLE space_members; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.space_members TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.space_members TO authenticated;


--
-- Name: TABLE space_secrets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.space_secrets TO service_role;


--
-- Name: TABLE space_view_daily; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.space_view_daily TO service_role;


--
-- Name: TABLE storage_gc_queue; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.storage_gc_queue TO service_role;


--
-- Name: SEQUENCE storage_gc_queue_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.storage_gc_queue_id_seq TO anon;
GRANT ALL ON SEQUENCE public.storage_gc_queue_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.storage_gc_queue_id_seq TO service_role;


--
-- Name: TABLE unlock_attempts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.unlock_attempts TO service_role;


--
-- Name: SEQUENCE unlock_attempts_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.unlock_attempts_id_seq TO anon;
GRANT ALL ON SEQUENCE public.unlock_attempts_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.unlock_attempts_id_seq TO service_role;


--
-- Name: TABLE view_ip_day; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.view_ip_day TO service_role;


--
-- Name: TABLE view_salts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.view_salts TO service_role;


--
-- Name: TABLE view_seen; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.view_seen TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

-- ===== Trigger trên auth.users =====
CREATE TRIGGER on_auth_user_anonymous_upgrade BEFORE UPDATE OF is_anonymous ON auth.users FOR EACH ROW EXECUTE FUNCTION block_anonymous_upgrade();
CREATE CONSTRAINT TRIGGER on_auth_user_created AFTER INSERT ON auth.users DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION handle_new_user();
CREATE TRIGGER on_auth_user_email_changed AFTER UPDATE OF email ON auth.users FOR EACH ROW WHEN (((old.email)::text IS DISTINCT FROM (new.email)::text)) EXECUTE FUNCTION handle_user_email_change();

-- ===== Job pg_cron =====
select cron.schedule('studyvault-cleanup-access', '40 3 * * 0', 'select public.cleanup_access_data()');
select cron.schedule('studyvault-cleanup-progress', '50 3 * * 0', 'select public.cleanup_progress_data()');
select cron.schedule('studyvault-finalize-exams', '* * * * *', 'select public.finalize_expired_exams()');
select cron.schedule('studyvault-prune-exams', '40 * * * *', 'select public.prune_exam_data()');
select cron.schedule('studyvault-prune-imports', '10 4 * * *', 'select public.prune_import_runs()');
select cron.schedule('studyvault-prune-job-log', '30 4 * * *', 'select public.prune_job_log()');
select cron.schedule('studyvault-prune-views', '20 0 * * *', 'select public.prune_view_stats()');
select cron.schedule('studyvault-purge-trash', '20 4 * * *', 'select public.purge_expired_trash()');
