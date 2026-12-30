-- 위젯 주소 · 타이머 주소도 다른 기기에서 다시 볼 수 있게 한다 (캘린더 구독 · AI 앱용 주소와 같은 방식).
-- 열쇠 원문을 Vault에 암호화해 두고 보드 코드로 읽는다. 이 마이그레이션 전에 만든 주소는 원문이 없어 다시 볼 수 없다
-- (새로 만들면 그때부터 볼 수 있음). 위젯 열쇠 = 일정 · 공부 읽기, 타이머 열쇠 = 타이머 켜고 끄기(쓰기).

alter table app.boards
  add column if not exists widget_key_secret uuid,
  add column if not exists timer_key_secret uuid;

create or replace function public.dday_widget_key(p_code text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.board_for(p_code);
  v_key text;
  v_secret uuid;
begin
  v_key := translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  select widget_key_secret into v_secret from app.boards where id = v_board;
  update app.boards
     set widget_key_hash   = encode(extensions.digest(v_key, 'sha256'), 'hex'),
         widget_key_secret = app.store_feed_key(v_board, 'dday_widget_key', v_secret, v_key)
   where id = v_board;
  return v_key;
end $$;

create or replace function public.dday_widget_show(p_code text)
returns text language sql stable security definer set search_path = '' as $$
  select nullif((select s.decrypted_secret from vault.decrypted_secrets s where s.id = b.widget_key_secret), '')
    from app.boards b
   where b.id = app.board_for(p_code) and b.widget_key_hash is not null;
$$;

create or replace function public.dday_timer_key(p_code text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_board uuid := app.board_for(p_code);
  v_key text;
  v_secret uuid;
begin
  v_key := translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  select timer_key_secret into v_secret from app.boards where id = v_board;
  update app.boards
     set timer_key_hash   = encode(extensions.digest(v_key, 'sha256'), 'hex'),
         timer_key_secret = app.store_feed_key(v_board, 'dday_timer_key', v_secret, v_key)
   where id = v_board;
  return v_key;
end $$;

create or replace function public.dday_timer_show(p_code text)
returns text language sql stable security definer set search_path = '' as $$
  select nullif((select s.decrypted_secret from vault.decrypted_secrets s where s.id = b.timer_key_secret), '')
    from app.boards b
   where b.id = app.board_for(p_code) and b.timer_key_hash is not null;
$$;

revoke execute on function public.dday_widget_show(text), public.dday_timer_show(text) from public;
grant execute on function public.dday_widget_show(text), public.dday_timer_show(text) to anon, authenticated;
