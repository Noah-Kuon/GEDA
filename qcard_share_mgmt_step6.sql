-- ============================================================================
-- Qcard 共有の管理機能（フェーズ1）  ステップ6：テーブルへの「直接アクセス」を停止
--
-- 内容 : shared_cards / shared_scenarios への匿名ユーザーの直接操作（読み取り・書き込み・削除）をすべて止める。
--        以降、共有の登録・取得・統計・削除は、ステップ1で作ったDB関数（RPC）とEdge Function経由だけになる。
-- 効果 : ・一覧の取得（全件読み取り）、他人の共有の上書き・削除、期限の延長、平文データの書き込み、がすべてできなくなる。
--        ・DB関数は SECURITY DEFINER（所有者権限）で動くため、止めた後も正常に動く。
-- 前提 : ステップ1〜5 が適用・デプロイ済みで、本番のアプリ（index.html）が最新であること。
-- 影響 : 古いバージョンの index.html（ブラウザに残っている古い画面）は、共有の作成・受信ができなくなる → 再読み込みで解消。
-- 検証 : 実際の PostgreSQL 16 で、停止後も 登録・取得・統計・即時削除・掃除 が動き、直接操作が拒否されることを確認済み。
--        Supabase 本番では未実行。末尾の「ロールバック」で、すぐに元に戻せる。
-- ============================================================================

-- ───── A. 実行前の確認（読み取りのみ）─────
select schemaname, tablename, policyname, cmd, roles from pg_policies
 where tablename in ('shared_cards', 'shared_scenarios');
-- 期待：「Allow all operations on …」の2件だけ

-- ───── B. 直接アクセスの停止 ─────
-- 1) 「全操作を許可」のポリシーを削除。RLS は有効のままなので、ポリシーが無い＝匿名ユーザーは何もできない。
drop policy if exists "Allow all operations on shared_cards"     on public.shared_cards;
drop policy if exists "Allow all operations on shared_scenarios" on public.shared_scenarios;

-- 2) RLS を有効のまま確実に（念のため）。強制(FORCE)はしない＝所有者権限のDB関数は、これまでどおり動く。
alter table public.shared_cards     enable row level security;
alter table public.shared_scenarios enable row level security;

-- 3) 二重の安全策：テーブルへの権限そのものも外す（API 経由で触れないようにする）。
--    ※ service_role（Edge Function／掃除ジョブ）と、所有者(postgres)の権限は残す。
revoke all on table public.shared_cards, public.shared_scenarios from anon, authenticated;

-- ───── C. 実行後の確認（読み取りのみ）─────
-- C-1) ポリシーが0件で、RLS が有効
select c.relname, c.relrowsecurity as rls_on,
       has_table_privilege('anon', c.oid, 'select') as anon_select,
       has_table_privilege('anon', c.oid, 'insert') as anon_insert,
       has_table_privilege('anon', c.oid, 'update') as anon_update,
       has_table_privilege('anon', c.oid, 'delete') as anon_delete
  from pg_class c where c.relname in ('shared_cards', 'shared_scenarios');
-- 期待：rls_on = true、anon_* はすべて false

select count(*) as remaining_policies from pg_policies where tablename in ('shared_cards', 'shared_scenarios');
-- 期待：0

-- ───── 動作確認チェックリスト（B の実行後、必ず）─────
--  1. 文字だけのカードの共有URLを作る → 別端末で開いて取り込める
--  2. 画像・音声つきカード／シナリオでも同じことを行う
--  3. 共有履歴で、DL数が表示され、「今すぐ削除」ができる
--  4. （確認）匿名で直接テーブルを読めない：PowerShell で
--       Invoke-RestMethod -Uri "https://<PROJECT_REF>.supabase.co/rest/v1/shared_cards?select=uri&limit=1" -Headers @{ apikey = "<アプリのキー>" }
--     → 「permission denied」系のエラー（または空）になる。共有データの一覧が返ってこなければ OK。
--  → どれか失敗したら、すぐに下の「ロールバック」を実行し、状況を共有してください。

-- ───── ロールバック（元の状態＝全操作を誰でも許可 に戻す）─────
-- grant select, insert, update, delete on table public.shared_cards, public.shared_scenarios to anon, authenticated;
-- create policy "Allow all operations on shared_cards"     on public.shared_cards     for all to public using (true) with check (true);
-- create policy "Allow all operations on shared_scenarios" on public.shared_scenarios for all to public using (true) with check (true);
