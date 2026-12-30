-- AI 앱(피클 등)이 주소 열쇠로 일정을 읽고 · 추가 · 수정 · 삭제할 수 있게 한다 (Edge Function ai-tasks가 호출).
-- - 열쇠는 20261230100000_feed_keys.sql의 AI 앱용 열쇠(ai_key_hash)를 그대로 쓴다. 이제 이 열쇠는 읽기 + 쓰기다.
-- - 저장은 앱과 같은 코드를 쓰도록 dday_upsert의 본문을 app.upsert_task(보드 id, 일정)로 옮기고 dday_upsert는 그것을 부른다.

/* ───── dday_upsert 본문을 보드 id를 받는 내부 함수로 ───── */
create or replace function app.upsert_task(p_board uuid, p_task jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := p_board;
  v_row app.tasks;
  v_done boolean := coalesce((p_task->>'done')::boolean, false);
  v_kind text := case when p_task->>'kind' in ('exam', 'etc') then p_task->>'kind'
                      when p_task->>'kind' = 'todo' then 'etc' else 'assignment' end;
  v_end timestamptz := case when coalesce((p_task->>'allDay')::boolean, false) then null else nullif(p_task->>'endAt', '')::timestamptz end;
  v_etc text := case when p_task->>'kind' = 'todo' then 'todo'
                     when v_kind = 'etc' then left(nullif(btrim(coalesce(p_task->>'etcType', '')), ''), 20) end;
begin
  if (select count(*) from app.tasks where board_id = v_board) >= 500
     and not exists (select 1 from app.tasks where board_id = v_board and id = p_task->>'id') then
    raise exception 'too_many_tasks' using errcode = 'P0001';
  end if;

  insert into app.tasks as t (board_id, id, kind, subject, title, due, end_at, location,
                              done, memo, starred, done_at, etc_type, all_day)
  values (v_board, p_task->>'id', v_kind,
          coalesce(trim(p_task->>'subject'), ''), trim(p_task->>'title'),
          (p_task->>'due')::timestamptz, v_end,
          left(coalesce(trim(p_task->>'location'), ''), 100),
          v_done,
          left(coalesce(p_task->>'memo', ''), 2000),
          coalesce((p_task->>'starred')::boolean, false),
          case when v_done then now() end,
          v_etc,
          coalesce((p_task->>'allDay')::boolean, false))
  on conflict (board_id, id) do update
    set subject        = excluded.subject,
        title          = excluded.title,
        due            = excluded.due,
        done           = excluded.done,
        kind           = case when p_task ? 'kind'     and not (t.source = 'canvas' and t.kind = 'todo') then excluded.kind     else t.kind     end,
        etc_type       = case when p_task ? 'kind'     and not (t.source = 'canvas' and t.kind = 'todo') then excluded.etc_type else t.etc_type end,
        all_day        = case when p_task ? 'allDay'   then excluded.all_day  else t.all_day  end,
        end_at         = case when coalesce((p_task->>'allDay')::boolean, false) then null
                              when p_task ? 'endAt'    then excluded.end_at   else t.end_at   end,
        location       = case when p_task ? 'location' then excluded.location else t.location end,
        memo           = case when p_task ? 'memo'     then excluded.memo     else t.memo     end,
        starred        = case when p_task ? 'starred'  then excluded.starred  else t.starred  end,
        done_at        = case when excluded.done and not t.done then now()
                              when not excluded.done then null
                              else t.done_at end,
        title_custom   = t.title_custom   or (t.source = 'canvas' and excluded.title   is distinct from t.title),
        subject_custom = t.subject_custom or (t.source = 'canvas' and excluded.subject is distinct from t.subject),
        due_custom     = t.due_custom     or (t.source = 'canvas' and excluded.due     is distinct from t.due),
        updated_at     = now()
  returning * into v_row;

  return app.task_json(v_row);
end $$;
revoke all on function app.upsert_task(uuid, jsonb) from public, anon, authenticated;

create or replace function public.dday_upsert(p_code text, p_task jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  return app.upsert_task(app.board_for(p_code), p_task);
end $$;

/* ───── AI 앱용 열쇠로 보드 찾기 ───── */
create or replace function app.ai_board(p_key text)
returns uuid language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  select id into v from app.boards
   where ai_key_hash = encode(extensions.digest(coalesce(p_key, ''), 'sha256'), 'hex');
  if v is null then raise exception 'invalid_key' using errcode = 'P0001'; end if;
  return v;
end $$;
revoke all on function app.ai_board(text) from public, anon, authenticated;

/* ───── Edge Function(service_role) 전용 ───── */
-- 일정 전체(숨긴 것 제외)와 기타 종류 목록
create or replace function public.dday_svc_ai_list(p_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_board uuid := app.ai_board(p_key);
begin
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(app.task_json(t) order by t.due)
                         from app.tasks t where t.board_id = v_board and not t.hidden), '[]'::jsonb),
    'etcTypes', coalesce((select etc_types from app.boards where id = v_board), '[]'::jsonb));
end $$;

-- 추가(p_create) 또는 수정: 수정은 보낸 항목만 바꾸고 나머지는 그대로 둔다
create or replace function public.dday_svc_ai_upsert(p_key text, p_task jsonb, p_create boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.ai_board(p_key);
  v_row app.tasks;
  v_task jsonb := p_task;
begin
  if coalesce(p_task->>'id', '') = '' then raise exception 'missing_id' using errcode = 'P0001'; end if;
  if p_create then
    if exists (select 1 from app.tasks where board_id = v_board and id = p_task->>'id') then
      raise exception 'exists' using errcode = 'P0001';
    end if;
  else
    select * into v_row from app.tasks where board_id = v_board and id = p_task->>'id' and not hidden;
    if v_row.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
    v_task := app.task_json(v_row) || p_task;
  end if;
  return app.upsert_task(v_board, v_task);
end $$;

-- 삭제: 직접 만든 일정만 (스마트캠퍼스에서 가져온 것은 앱에서)
create or replace function public.dday_svc_ai_delete(p_key text, p_id text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.ai_board(p_key);
  v_src text;
begin
  select source into v_src from app.tasks where board_id = v_board and id = p_id and not hidden;
  if v_src is null then return 'not_found'; end if;
  if v_src = 'canvas' then return 'canvas'; end if;
  delete from app.tasks where board_id = v_board and id = p_id and source <> 'canvas';
  return 'deleted';
end $$;

revoke execute on function public.dday_svc_ai_list(text), public.dday_svc_ai_upsert(text, jsonb, boolean),
                           public.dday_svc_ai_delete(text, text) from public, anon, authenticated;
grant execute on function public.dday_svc_ai_list(text), public.dday_svc_ai_upsert(text, jsonb, boolean),
                          public.dday_svc_ai_delete(text, text) to service_role;
