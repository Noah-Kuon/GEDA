-- ============================================================================
-- Qcard ストレージ（画像・音声の保管場所）の権限を絞る
--
-- 順番（重要）:
--   ① 先に、更新した index.html（アップロードを「上書きなし」に変更）を本番へデプロイし、共有が動くことを確認する
--   ② その後に、このSQLを実行する
--   ※ 先にSQLを実行すると、古い画面（上書きあり）のアップロードが失敗する場合があります。
--
-- 変更点:
--   ・匿名ユーザーの「上書き(UPDATE)」を許可しない（共有ごとに新しいファイル名になったため不要）
--   ・「登録(INSERT)」は、共有ID（ULID・大文字英数字26桁）で始まる名前のファイルだけ
--   ・「読み取り(SELECT)」は、25時間以内に作られたファイルだけ（署名付きURLの発行に必要。古いファイルの閲覧・一覧を止める）
--   ・バケットに、ファイルサイズの上限と、種類（画像・音声）の制限を設定
--   ・削除(DELETE)は、もともと匿名には許可していない（削除は Edge Function／掃除ジョブ＝サービスロール）
-- 検証: ポリシーは、実際の PostgreSQL 16 で、storage.objects を模した表で確認済み（許可／拒否の動作）。
--       バケット設定の更新(C)と、Supabase本番での実行は未検証。末尾の「ロールバック」で元に戻せる。
-- 注意: 将来、共有の期限を7日・30日に延ばすときは、読み取り(SELECT)の「25時間」を、その期間に合わせて広げること。
-- ============================================================================

-- ───── A. 実行前の確認（読み取りのみ）─────
select policyname, cmd, roles from pg_policies
 where schemaname = 'storage' and tablename = 'objects' and policyname ilike '%qcard%';
-- 期待：「Allow anon select/update/insert on qcard-audio / qcard-media」の6件

select bucket_id, count(*) as files, min(created_at) as oldest, max(created_at) as newest
  from storage.objects where bucket_id in ('qcard-media', 'qcard-audio') group by bucket_id;
-- oldest が25時間より古いファイルが多い場合は、掃除ジョブ（smart-service）が動いているか確認

-- ───── B. ポリシーの差し替え ─────
drop policy if exists "Allow anon select on qcard-audio"  on storage.objects;
drop policy if exists "Allow anon update on qcard-audio"  on storage.objects;
drop policy if exists "Allow anon insert on qcard-audio"  on storage.objects;
drop policy if exists "Allow anon select on qcard-media"  on storage.objects;
drop policy if exists "Allow anon update on qcard-media"  on storage.objects;
drop policy if exists "Allow anon insert on qcard-media"  on storage.objects;

create policy qcard_storage_insert on storage.objects
  for insert to anon
  with check (
    bucket_id in ('qcard-media', 'qcard-audio')
    and name ~ '^[0-9A-Z]{26}[0-9A-Za-z._-]{0,150}$'      -- 共有ID(ULID)で始まり、フォルダなし・200文字以内
  );

create policy qcard_storage_select on storage.objects
  for select to anon
  using (
    bucket_id in ('qcard-media', 'qcard-audio')
    and created_at > now() - interval '25 hours'
  );
-- UPDATE / DELETE のポリシーは作らない＝匿名ユーザーは、既存ファイルの上書き・削除ができない

-- ───── C. バケットの制限（ファイルサイズ・種類）─────
-- ※ 上限は用途に合わせて調整（ここでは1ファイル50MB）。音声は MediaRecorder の形式（webm/mp4）も許可。
update storage.buckets
   set file_size_limit = 52428800,
       allowed_mime_types = array['image/*', 'audio/*', 'video/webm', 'video/mp4']
 where id in ('qcard-media', 'qcard-audio');

-- ───── D. 実行後の確認（読み取りのみ）─────
select policyname, cmd from pg_policies
 where schemaname = 'storage' and tablename = 'objects' and policyname ilike 'qcard_storage%';
-- 期待：qcard_storage_insert（INSERT）と qcard_storage_select（SELECT）の2件

select id, public, file_size_limit, allowed_mime_types from storage.buckets where id in ('qcard-media', 'qcard-audio');

-- ───── 動作確認チェックリスト（B・C の実行後、必ず）─────
--  1. 文字だけのカードの共有URLを作る → 別端末で受け取れる
--  2. 画像つきカード、音声つきカード、画像つきシナリオを共有 → 別端末で、画像・音声が表示・保存できる
--  3. 共有履歴から「今すぐ削除」→ 成功し、Storageのファイルが消える
--  → どれか失敗したら、すぐに下の「ロールバック」を実行し、画面のエラー表示を共有してください。

-- ───── ロールバック（元の広い権限に戻す）─────
-- drop policy if exists qcard_storage_insert on storage.objects;
-- drop policy if exists qcard_storage_select on storage.objects;
-- create policy "Allow anon select on qcard-audio" on storage.objects for select to anon using (bucket_id = 'qcard-audio');
-- create policy "Allow anon update on qcard-audio" on storage.objects for update to anon using (bucket_id = 'qcard-audio') with check (bucket_id = 'qcard-audio');
-- create policy "Allow anon insert on qcard-audio" on storage.objects for insert to anon with check (bucket_id = 'qcard-audio');
-- create policy "Allow anon select on qcard-media" on storage.objects for select to anon using (bucket_id = 'qcard-media');
-- create policy "Allow anon update on qcard-media" on storage.objects for update to anon using (bucket_id = 'qcard-media') with check (bucket_id = 'qcard-media');
-- create policy "Allow anon insert on qcard-media" on storage.objects for insert to anon with check (bucket_id = 'qcard-media');
-- update storage.buckets set file_size_limit = null, allowed_mime_types = null where id in ('qcard-media', 'qcard-audio');
