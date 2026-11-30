-- ============================================================================
-- Qcard 共有の管理機能（フェーズ1）  ステップ1：DBの下準備
--   ・作成者トークン（owner_token）の「ハッシュ」だけを保存する管理テーブル
--   ・DL回数／推定ユニーク人数の記録（匿名の閲覧者ハッシュ。個人情報・IPは使わない）
--   ・共有の登録／取得（＋回数加算）／統計照会／即時削除 を、データベース関数(RPC)として用意
--
-- 重要：このステップでは、既存の shared_cards / shared_scenarios のポリシーや既存クライアントの動作は変えない。
--       新しいテーブルと関数を「足すだけ」なので、適用しても現在の共有は壊れない（ロールバックは末尾）。
--       匿名ユーザーによる既存テーブルの直接操作を閉じるのは、クライアント切り替え後の最終ステップ（ステップ6）。
-- 検証：実際の PostgreSQL 16 で、anon / service_role の権限分離を含めて動作確認済み。Supabase 本番では未実行。
-- ============================================================================

-- ───── 0. 前提の確認（読み取りのみ）─────
-- uri の一意制約があるか（upsert の onConflict:'uri' が動いている以上あるはずだが念のため）
select tablename, indexdef from pg_indexes
 where schemaname = 'public' and tablename in ('shared_cards', 'shared_scenarios');

-- ───── 1. 管理テーブル ─────
create table if not exists public.share_meta (
  share_id          text primary key,                       -- 共有ID（uri の 'fig://' を除いた部分＝ULID）
  kind              text not null check (kind in ('card', 'scenario')),
  owner_token_hash  text not null check (owner_token_hash ~ '^[0-9a-f]{64}$'),   -- SHA-256(owner_token)。生トークンは保存しない
  created_at        timestamptz not null default now(),
  expires_at        timestamptz not null,                   -- 現行は24時間。将来 7日・30日に延ばせる
  deleted_at        timestamptz,                            -- 作成者が即時削除した時刻
  storage_paths     jsonb not null default '[]'::jsonb,     -- 削除対象のファイル [{"bucket":"qcard-media","path":"..."}]
  view_count        integer not null default 0,             -- DL（取得）回数
  unique_viewers    integer not null default 0,             -- 推定ユニーク人数
  last_viewed_at    timestamptz,
  tier              text not null default 'free'            -- 将来の無料／有料の区別（保持期間・表示範囲の出し分け用）
);
create index if not exists share_meta_expires_idx on public.share_meta (expires_at);

create table if not exists public.share_views (             -- 匿名の閲覧者ハッシュ（共有ごとに値が変わる＝共有をまたいで追跡できない）
  share_id     text not null references public.share_meta (share_id) on delete cascade,
  viewer_hash  text not null check (viewer_hash ~ '^[0-9a-f]{64}$'),
  first_seen   timestamptz not null default now(),
  primary key (share_id, viewer_hash)
);

create table if not exists public.share_view_daily (         -- 日別の取得回数（将来の「直近分／詳細表示」用。今は記録のみ）
  share_id  text not null references public.share_meta (share_id) on delete cascade,
  day       date not null,
  views     integer not null default 0,
  primary key (share_id, day)
);

-- 管理テーブルは RLS 有効＋ポリシーなし＝匿名ユーザーは直接読み書きできない（関数経由のみ）
alter table public.share_meta       enable row level security;
alter table public.share_views      enable row level security;
alter table public.share_view_daily enable row level security;
revoke all on table public.share_meta, public.share_views, public.share_view_daily from public, anon, authenticated;

-- ───── 2. 内部ヘルパー（外部から直接呼べない）─────
create or replace function public.qcard_sha256_hex(p text) returns text
language sql immutable set search_path = public, pg_temp as
$$ select encode(sha256(convert_to(p, 'UTF8')), 'hex') $$;

-- 保存先パスの検証：配列／最大2000件／許可バケットのみ／共有IDで始まるファイル名のみ。
-- 「他人のファイルのパスを自分の共有に登録して、削除でまとめて消す」ことを防ぐ。
create or replace function public.qcard_valid_paths(p jsonb, p_share_id text) returns boolean
language plpgsql immutable set search_path = public, pg_temp as $$
declare e jsonb; pth text;
begin
  if jsonb_typeof(p) is distinct from 'array' or jsonb_array_length(p) > 2000 then return false; end if;
  for e in select * from jsonb_array_elements(p) loop
    if jsonb_typeof(e) is distinct from 'object' then return false; end if;
    if (e->>'bucket') is null or (e->>'bucket') not in ('qcard-media', 'qcard-audio') then return false; end if;
    pth := e->>'path';
    if pth is null or pth !~ '^[0-9A-Za-z._/-]{1,200}$' or pth like '%..%' or pth like '/%' then return false; end if;
    if left(pth, length(p_share_id)) <> p_share_id then return false; end if;
  end loop;
  return true;
end $$;

-- 取得の記録（回数・ユニーク・日別）。fetch_* からのみ呼ぶ。
create or replace function public.qcard_count_view(p_id text, p_viewer_hash text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int := 0;
begin
  update public.share_meta
     set view_count = view_count + 1, last_viewed_at = now()
   where share_id = p_id and deleted_at is null;
  if not found then return; end if;

  insert into public.share_view_daily (share_id, day, views)
  values (p_id, (now() at time zone 'utc')::date, 1)
  on conflict (share_id, day) do update set views = public.share_view_daily.views + 1;

  if p_viewer_hash is not null and p_viewer_hash ~ '^[0-9a-f]{64}$' then
    -- 1共有あたり最大10000人まで（なりすましによる肥大化の防止）
    if (select unique_viewers from public.share_meta where share_id = p_id) < 10000 then
      insert into public.share_views (share_id, viewer_hash) values (p_id, p_viewer_hash) on conflict do nothing;
      get diagnostics n = row_count;
      if n > 0 then update public.share_meta set unique_viewers = unique_viewers + 1 where share_id = p_id; end if;
    end if;
  end if;
end $$;

-- ───── 3. 公開用 RPC（匿名ユーザーが呼べる）─────

-- 3-1) カード共有の登録（共有データ＋管理情報を1トランザクションで）
create or replace function public.publish_shared_card(
  p_uri text, p_card_json jsonb, p_media_url text, p_audio_url text,
  p_expires_at timestamptz, p_owner_token_hash text, p_storage_paths jsonb
) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_id text;
begin
  if p_uri is null or p_uri !~ '^fig://[0-9A-Za-z_-]{10,64}$' then raise exception 'invalid_uri'; end if;
  v_id := substr(p_uri, 7);
  if p_owner_token_hash is null or p_owner_token_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token_hash'; end if;
  if p_expires_at is null or p_expires_at <= now() or p_expires_at > now() + interval '31 days' then raise exception 'invalid_expires_at'; end if;
  if (p_card_json->>'encrypted') is distinct from 'true' or pg_column_size(p_card_json) > 5242880 then raise exception 'invalid_card_json'; end if;
  if not public.qcard_valid_paths(coalesce(p_storage_paths, '[]'::jsonb), v_id) then raise exception 'invalid_storage_paths'; end if;

  -- 同じIDの「期限切れ」だけは掃除してから登録（有効な共有は上書きさせない）
  delete from public.shared_cards where uri = p_uri and expires_at is not null and expires_at <= now();
  delete from public.share_meta   where share_id = v_id and expires_at <= now();
  if exists (select 1 from public.shared_cards where uri = p_uri) or exists (select 1 from public.share_meta where share_id = v_id) then
    raise exception 'share_exists';
  end if;

  insert into public.shared_cards (uri, card_json, media_url, audio_url, expires_at, access_count)
  values (p_uri, p_card_json, p_media_url, p_audio_url, p_expires_at, 0);
  insert into public.share_meta (share_id, kind, owner_token_hash, expires_at, storage_paths)
  values (v_id, 'card', p_owner_token_hash, p_expires_at, coalesce(p_storage_paths, '[]'::jsonb));
end $$;

-- 3-2) シナリオ共有の登録
create or replace function public.publish_shared_scenario(
  p_uri text, p_scenario_json jsonb,
  p_expires_at timestamptz, p_owner_token_hash text, p_storage_paths jsonb
) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_id text;
begin
  if p_uri is null or p_uri !~ '^fig://[0-9A-Za-z_-]{10,64}$' then raise exception 'invalid_uri'; end if;
  v_id := substr(p_uri, 7);
  if p_owner_token_hash is null or p_owner_token_hash !~ '^[0-9a-f]{64}$' then raise exception 'invalid_owner_token_hash'; end if;
  if p_expires_at is null or p_expires_at <= now() or p_expires_at > now() + interval '31 days' then raise exception 'invalid_expires_at'; end if;
  if (p_scenario_json->>'encrypted') is distinct from 'true' or pg_column_size(p_scenario_json) > 10485760 then raise exception 'invalid_scenario_json'; end if;
  if not public.qcard_valid_paths(coalesce(p_storage_paths, '[]'::jsonb), v_id) then raise exception 'invalid_storage_paths'; end if;

  delete from public.shared_scenarios where uri = p_uri and expires_at is not null and expires_at <= now();
  delete from public.share_meta       where share_id = v_id and expires_at <= now();
  if exists (select 1 from public.shared_scenarios where uri = p_uri) or exists (select 1 from public.share_meta where share_id = v_id) then
    raise exception 'share_exists';
  end if;

  insert into public.shared_scenarios (uri, scenario_json, expires_at, access_count)
  values (p_uri, p_scenario_json, p_expires_at, 0);
  insert into public.share_meta (share_id, kind, owner_token_hash, expires_at, storage_paths)
  values (v_id, 'scenario', p_owner_token_hash, p_expires_at, coalesce(p_storage_paths, '[]'::jsonb));
end $$;

-- 3-3) 取得（＋回数加算）。期限切れ・削除済みは null を返す。戻り値は従来クライアントが期待する行の形。
--      p_viewer_hash = SHA-256(端末の匿名ID + ':' + 共有ID)。null ならユニーク人数は数えない。
create or replace function public.fetch_shared_card(p_uri text, p_viewer_hash text default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.shared_cards;
begin
  if p_uri is null or p_uri !~ '^fig://[0-9A-Za-z_-]{10,64}$' then return null; end if;
  select * into r from public.shared_cards where uri = p_uri and (expires_at is null or expires_at > now()) limit 1;
  if not found then return null; end if;
  update public.shared_cards set access_count = coalesce(access_count, 0) + 1 where uri = p_uri;   -- 既存列との互換
  perform public.qcard_count_view(substr(p_uri, 7), p_viewer_hash);
  return jsonb_build_object('uri', r.uri, 'card_json', r.card_json, 'media_url', r.media_url, 'audio_url', r.audio_url,
                            'expires_at', r.expires_at, 'access_count', coalesce(r.access_count, 0) + 1);
end $$;

create or replace function public.fetch_shared_scenario(p_uri text, p_viewer_hash text default null) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.shared_scenarios;
begin
  if p_uri is null or p_uri !~ '^fig://[0-9A-Za-z_-]{10,64}$' then return null; end if;
  select * into r from public.shared_scenarios where uri = p_uri and (expires_at is null or expires_at > now()) limit 1;
  if not found then return null; end if;
  update public.shared_scenarios set access_count = coalesce(access_count, 0) + 1 where uri = p_uri;
  perform public.qcard_count_view(substr(p_uri, 7), p_viewer_hash);
  return jsonb_build_object('uri', r.uri, 'scenario_json', r.scenario_json,
                            'expires_at', r.expires_at, 'access_count', coalesce(r.access_count, 0) + 1);
end $$;

-- 3-4) 統計の照会（作成者トークン検証つき・最大100件まとめて）
--      p_items = [{"share_id":"…","token":"…"}, …]。トークンが合わない／存在しない場合は ok:false（区別して教えない）。
--      p_detail = true で日別の取得回数も返す（将来の有料表示用。現状クライアントは false で呼ぶ）。
create or replace function public.get_share_stats(p_items jsonb, p_detail boolean default false) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare out jsonb := '[]'::jsonb; it jsonb; m public.share_meta; d jsonb;
begin
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) > 100 then raise exception 'invalid_items'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    select * into m from public.share_meta
     where share_id = (it->>'share_id') and owner_token_hash = public.qcard_sha256_hex(coalesce(it->>'token', ''));
    if found then
      d := jsonb_build_object('share_id', m.share_id, 'ok', true, 'kind', m.kind, 'created_at', m.created_at,
             'expires_at', m.expires_at, 'deleted', m.deleted_at is not null, 'view_count', m.view_count,
             'unique_viewers', m.unique_viewers, 'last_viewed_at', m.last_viewed_at, 'tier', m.tier);
      if p_detail then
        d := d || jsonb_build_object('daily', coalesce((select jsonb_agg(jsonb_build_object('day', day, 'views', views) order by day)
                                                          from public.share_view_daily where share_id = m.share_id), '[]'::jsonb));
      end if;
      out := out || jsonb_build_array(d);
    else
      out := out || jsonb_build_array(jsonb_build_object('share_id', it->>'share_id', 'ok', false));
    end if;
  end loop;
  return out;
end $$;

-- ───── 4. 即時削除（service_role だけが呼べる。Edge Function から呼ぶ）─────
--   トークンを検証し、共有データの行を削除、管理情報に削除済みを記録して、削除すべきファイルのパスを返す。
--   ファイルの削除は Edge Function が API で行う（失敗しても、同じトークンで再実行すれば同じパスが返る＝やり直せる）。
create or replace function public.owner_delete_share(p_share_id text, p_owner_token text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.share_meta;
begin
  select * into m from public.share_meta
   where share_id = p_share_id and owner_token_hash = public.qcard_sha256_hex(coalesce(p_owner_token, '')) for update;
  if not found then return jsonb_build_object('ok', false); end if;

  if m.kind = 'card' then delete from public.shared_cards     where uri = 'fig://' || m.share_id;
  else                    delete from public.shared_scenarios where uri = 'fig://' || m.share_id;
  end if;
  update public.share_meta set deleted_at = coalesce(deleted_at, now()) where share_id = m.share_id;
  return jsonb_build_object('ok', true, 'kind', m.kind, 'paths', m.storage_paths);
end $$;

-- ───── 5. 権限（既定では誰でも実行できてしまうため、明示的に絞る）─────
revoke all on function public.qcard_sha256_hex(text)                     from public, anon, authenticated;
revoke all on function public.qcard_valid_paths(jsonb, text)             from public, anon, authenticated;
revoke all on function public.qcard_count_view(text, text)               from public, anon, authenticated;
revoke all on function public.owner_delete_share(text, text)             from public, anon, authenticated;
revoke all on function public.publish_shared_card(text, jsonb, text, text, timestamptz, text, jsonb)  from public;
revoke all on function public.publish_shared_scenario(text, jsonb, timestamptz, text, jsonb)          from public;
revoke all on function public.fetch_shared_card(text, text)              from public;
revoke all on function public.fetch_shared_scenario(text, text)          from public;
revoke all on function public.get_share_stats(jsonb, boolean)            from public;

grant execute on function public.publish_shared_card(text, jsonb, text, text, timestamptz, text, jsonb)  to anon, authenticated;
grant execute on function public.publish_shared_scenario(text, jsonb, timestamptz, text, jsonb)          to anon, authenticated;
grant execute on function public.fetch_shared_card(text, text)           to anon, authenticated;
grant execute on function public.fetch_shared_scenario(text, text)       to anon, authenticated;
grant execute on function public.get_share_stats(jsonb, boolean)         to anon, authenticated;
grant execute on function public.owner_delete_share(text, text)          to service_role;

-- ───── 6. 期限切れの掃除に管理テーブルを加える（既存の cleanup_expired_shares を、署名・戻り値はそのままに拡張）─────
--   管理情報は、共有の期限から1日後に削除（閲覧者ハッシュ・日別カウントは ON DELETE CASCADE で同時に消える）。
--   ※ Storage のファイル削除は、従来どおり smart-service が担当（現状は「24時間経過したファイル」を削除する方式）。
create or replace function public.cleanup_expired_shares()
 returns table(deleted_cards_count integer, deleted_scenarios_count integer)
 language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_cards int := 0;
  v_scenarios int := 0;
begin
  with del_cards as (
    delete from public.shared_cards
    where expires_at is not null and expires_at < now()
    returning 1
  )
  select count(*) into v_cards from del_cards;

  with del_scenarios as (
    delete from public.shared_scenarios
    where expires_at is not null and expires_at < now()
    returning 1
  )
  select count(*) into v_scenarios from del_scenarios;

  delete from public.share_meta where expires_at < now() - interval '1 day';   -- [NEW]

  return query select v_cards, v_scenarios;
end;
$function$;

-- ───── 動作確認（読み取りのみ）─────
-- select count(*) from public.share_meta;        -- 0 から始まる
-- select proname from pg_proc where proname in ('publish_shared_card','fetch_shared_card','get_share_stats','owner_delete_share');

-- ───── ロールバック（このステップで足したものを取り除く）─────
-- drop function if exists public.owner_delete_share(text, text);
-- drop function if exists public.get_share_stats(jsonb, boolean);
-- drop function if exists public.fetch_shared_scenario(text, text);
-- drop function if exists public.fetch_shared_card(text, text);
-- drop function if exists public.publish_shared_scenario(text, jsonb, timestamptz, text, jsonb);
-- drop function if exists public.publish_shared_card(text, jsonb, text, text, timestamptz, text, jsonb);
-- drop function if exists public.qcard_count_view(text, text);
-- drop function if exists public.qcard_valid_paths(jsonb, text);
-- drop function if exists public.qcard_sha256_hex(text);
-- drop table if exists public.share_view_daily, public.share_views, public.share_meta;
-- （cleanup_expired_shares は、元の定義（share_meta の削除行なし）で create or replace し直す）
