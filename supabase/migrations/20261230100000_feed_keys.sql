-- 읽기 전용 주소(캘린더 구독 · AI 앱용)를 다른 기기에서도 다시 볼 수 있게 하고, AI 앱용 열쇠를 따로 둔다.
--
-- 1) 지금까지는 열쇠의 해시만 저장해서 주소를 만든 직후에만 볼 수 있었다. 다른 기기에서 주소가 필요하면
--    "새로 만들기"를 누르게 되고, 그러면 이미 쓰던 곳(구글 캘린더 등)이 끊겼다.
--    이제 열쇠 원문도 Vault에 암호화해 두고, 보드 코드로 언제든 다시 본다.
--    (보드 코드가 있으면 이미 일정 전체를 읽고 고칠 수 있어서, 읽기 전용 주소를 볼 수 있게 되어도 권한이 늘지는 않는다)
-- 2) AI 앱(피클 등)용 열쇠를 캘린더 구독과 따로 둔다. 서로 새로 만들어도 상대가 끊기지 않고, 각각 끊을 수 있다.
--    두 열쇠 모두 같은 읽기 전용 피드(calendar-feed)를 연다.
-- 이 마이그레이션 이전에 만든 캘린더 주소는 원문이 없어서 다시 볼 수 없다(새로 만들면 그때부터 다시 볼 수 있음).

alter table app.boards
  add column if not exists calendar_key_secret uuid,        -- vault.secrets.id (캘린더 구독 열쇠 원문)
  add column if not exists ai_key_hash text unique,         -- AI 앱용 열쇠의 SHA-256
  add column if not exists ai_key_secret uuid;              -- vault.secrets.id (AI 앱용 열쇠 원문)

-- 내부: 열쇠 원문을 Vault에 두고 id를 돌려준다 (이미 있으면 값만 바꿈)
create or replace function app.store_feed_key(p_board uuid, p_name text, p_secret uuid, p_key text)
returns uuid language plpgsql security definer set search_path = '' as $$
begin
  if p_secret is null then
    return vault.create_secret(p_key, p_name || '_' || p_board::text, 'S-DAY 보드 읽기 전용 주소 열쇠');
  end if;
  perform vault.update_secret(p_secret, p_key);
  return p_secret;
end $$;
revoke all on function app.store_feed_key(uuid, text, uuid, text) from public, anon, authenticated;

/* ───── 캘린더 구독 열쇠 ───── */
create or replace function public.dday_calendar_key(p_code text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.board_for(p_code);
  v_key text;
  v_secret uuid;
begin
  v_key := translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  select calendar_key_secret into v_secret from app.boards where id = v_board;
  update app.boards
     set calendar_key_hash   = encode(extensions.digest(v_key, 'sha256'), 'hex'),
         calendar_key_secret = app.store_feed_key(v_board, 'dday_calendar_key', v_secret, v_key)
   where id = v_board;
  return v_key;
end $$;

-- 만든 열쇠를 다시 본다 (예전에 만들어 원문이 없으면 null)
create or replace function public.dday_calendar_show(p_code text)
returns text language sql stable security definer set search_path = '' as $$
  select nullif((select s.decrypted_secret from vault.decrypted_secrets s where s.id = b.calendar_key_secret), '')
    from app.boards b
   where b.id = app.board_for(p_code) and b.calendar_key_hash is not null;
$$;

/* ───── AI 앱용 열쇠 ───── */
create or replace function public.dday_ai_key(p_code text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.board_for(p_code);
  v_key text;
  v_secret uuid;
begin
  v_key := translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  select ai_key_secret into v_secret from app.boards where id = v_board;
  update app.boards
     set ai_key_hash   = encode(extensions.digest(v_key, 'sha256'), 'hex'),
         ai_key_secret = app.store_feed_key(v_board, 'dday_ai_key', v_secret, v_key)
   where id = v_board;
  return v_key;
end $$;

create or replace function public.dday_ai_key_status(p_code text)
returns boolean language sql stable security definer set search_path = '' as $$
  select ai_key_hash is not null from app.boards where id = app.board_for(p_code);
$$;

create or replace function public.dday_ai_key_show(p_code text)
returns text language sql stable security definer set search_path = '' as $$
  select nullif((select s.decrypted_secret from vault.decrypted_secrets s where s.id = b.ai_key_secret), '')
    from app.boards b
   where b.id = app.board_for(p_code) and b.ai_key_hash is not null;
$$;

-- 연결 끊기: 열쇠를 막고 Vault의 원문도 비운다
create or replace function public.dday_ai_key_revoke(p_code text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.board_for(p_code);
  v_secret uuid;
begin
  select ai_key_secret into v_secret from app.boards where id = v_board;
  update app.boards set ai_key_hash = null where id = v_board;
  if v_secret is not null then perform vault.update_secret(v_secret, ''); end if;
end $$;

revoke execute on function public.dday_calendar_show(text), public.dday_ai_key(text), public.dday_ai_key_status(text),
                           public.dday_ai_key_show(text), public.dday_ai_key_revoke(text) from public;
grant execute on function public.dday_calendar_show(text), public.dday_ai_key(text), public.dday_ai_key_status(text),
                          public.dday_ai_key_show(text), public.dday_ai_key_revoke(text) to anon, authenticated;

/* ───── 읽기 피드: 캘린더 구독 열쇠와 AI 앱용 열쇠 모두 연다 ───── */
create or replace function public.dday_svc_calendar(p_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_board uuid;
  v_hash text := encode(extensions.digest(coalesce(p_key, ''), 'sha256'), 'hex');
begin
  select id into v_board from app.boards
   where calendar_key_hash = v_hash or ai_key_hash = v_hash;
  if v_board is null then return null; end if;
  return coalesce((
    select jsonb_agg(app.task_json(t) order by t.due)
      from app.tasks t
     where t.board_id = v_board and not t.hidden
       and t.due > now() - interval '60 days'
  ), '[]'::jsonb);
end $$;
