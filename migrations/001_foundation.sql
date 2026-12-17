-- =====================================================================
-- 001_foundation.sql  代理店管理 フェーズ0「土台」
--   ・電話番号/住所の正規化関数   kouji.norm_phone / kouji.norm_address
--   ・営業担当マスタ               kouji.sales_reps(森さんの初期データつき)
--   ・承認テーブル                 kouji.approvals
--   ・店主用RPC                    kj_admin_sales_reps / kj_admin_save_sales_rep
--                                  kj_admin_approvals / kj_admin_decide_approval
--
-- 方針(既存と同じ)
--   ・データは kouji スキーマ(API非公開)。ブラウザからは public.kj_* 関数だけを通る
--   ・店主用関数はすべて最初に public.is_owner() を確認し、違えば 42501 を返す
--   ・既存のテーブル・関数は一切変更しない(追加のみ)
--   ・このDBは DELETE を含む変更が取り消されるため、削除はせず状態で管理する
--
-- 実行: Supabase(pos-system)の SQL Editor で 001 → 002 → 003 の順に実行。
--       何度実行しても壊れないように if not exists / on conflict を使っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 正規化関数(重複チェック用。表示には使わない)
-- ---------------------------------------------------------------------

-- 電話番号: 全角→半角、数字以外を除去、+81(0) → 0。空なら null
--   例) '０９０－１２３４－５６７８' → '09012345678'
--       '+81 (0)90 1234 5678'         → '09012345678'
create or replace function kouji.norm_phone(p text)
returns text
language sql immutable parallel safe
set search_path = ''
as $$
  select nullif(
    regexp_replace(
      regexp_replace(normalize(coalesce(p, ''), NFKC), '[^0-9+]', '', 'g'),
      '^\+?81(0)?', '0'),
    '')
$$;

-- 住所: 全角→半角、空白除去、小文字化、〒番号除去、
--       数字の後ろのハイフン類を '-' に統一、
--       「一〜十九丁目」を数字に、「丁目/番地/番/号/の」を '-' 区切りに、「大字」除去
--   例) '東京都新宿区西新宿２丁目８番地の１' → '東京都新宿区西新宿2-8-1'
--       '東京都新宿区西新宿二丁目8－1'      → '東京都新宿区西新宿2-8-1'
-- ※ 完全な住所正規化ではない(市区町村の表記ゆれ・建物名の有無は吸収しない)
create or replace function kouji.norm_address(p text)
returns text
language plpgsql immutable parallel safe
set search_path = ''
as $$
declare
  s text;
  i int;
begin
  if p is null or btrim(p) = '' then return null; end if;
  s := lower(normalize(p, NFKC));
  s := regexp_replace(s, '\s+', '', 'g');
  s := regexp_replace(s, '^〒?[0-9]{3}-?[0-9]{4}', '');
  s := regexp_replace(s, '([0-9])[‐‑‒–—―−ー]', '\1-', 'g');
  s := replace(s, '大字', '');
  -- 漢数字の丁目(一〜十九)
  s := regexp_replace(s, '十([一二三四五六七八九])丁目', '1\1丁目', 'g');
  s := replace(s, '十丁目', '10丁目');
  for i in 1..9 loop
    s := replace(s, substr('一二三四五六七八九', i, 1) || '丁目', i::text || '丁目');
  end loop;
  s := regexp_replace(s, '([0-9]+)丁目', '\1-', 'g');
  s := regexp_replace(s, '([0-9]+)番地?の?', '\1-', 'g');
  s := regexp_replace(s, '([0-9]+)号', '\1', 'g');
  s := regexp_replace(s, '([0-9])の([0-9])', '\1-\2', 'g');
  s := regexp_replace(s, '-{2,}', '-', 'g');
  s := regexp_replace(s, '-$', '');
  return nullif(s, '');
end
$$;

-- ---------------------------------------------------------------------
-- 営業担当マスタ
--   代理店の担当、商談の登録者、発注時点の担当者はここを参照する
-- ---------------------------------------------------------------------
create table if not exists kouji.sales_reps (
  id          uuid primary key default gen_random_uuid(),
  code        text unique,                       -- 初期データ識別用(例 'mori')。任意
  name        text not null check (btrim(name) <> ''),
  kind        text not null default '自社' check (kind in ('自社', '営業パートナー')),
  phone       text,
  email       text,
  line_url    text,                              -- 担当者個別の公式LINE(連絡用。アプリ内メッセージは作らない)
  active      boolean not null default true,
  note        text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz
);
comment on table kouji.sales_reps is '営業担当マスタ(代理店の担当営業マン・商談登録者・発注時点の担当者)';

-- 初期データ: 森さん(氏名表記は管理画面の「営業担当の管理」で直せます)
insert into kouji.sales_reps (code, name, kind, note)
values ('mori', '森', '自社', '初期データ(2026-12-17)')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- 承認テーブル
--   「承認ボタンを押したものだけを正とする」。LINEで合意しても、ここに記録が無ければ未承認
-- ---------------------------------------------------------------------
create table if not exists kouji.approvals (
  id                uuid primary key default gen_random_uuid(),
  target_type       text not null check (target_type in ('agency_order', 'lead', 'agent_submission')),
  target_id         text not null,               -- 対象のID(対象テーブルごとに型が違うため文字列で持つ)
  kind              text not null check (kind in ('卸単価100万円割れ', '販売価格180万円以下相談', '販売価格200万円未満')),
  status            text not null default '申請中' check (status in ('申請中', '承認', '却下', '取下げ')),
  detail            jsonb not null default '{}'::jsonb,   -- 申請時点の金額など
  requested_rep_id  uuid references kouji.sales_reps(id),
  requested_by      uuid,                        -- 申請したログインユーザー(auth.uid())
  requested_at      timestamptz not null default now(),
  decided_by        uuid,                        -- 承認/却下したログインユーザー
  decided_at        timestamptz,
  comment           text,
  check ((status = '申請中') = (decided_at is null))
);
comment on table kouji.approvals is '承認・事前相談の記録。承認ボタンを押したものだけを正とする';
create index if not exists approvals_target_idx on kouji.approvals (target_type, target_id);
create index if not exists approvals_pending_idx on kouji.approvals (requested_at) where status = '申請中';
-- 同じ対象・同じ種類の「申請中」は1件だけ
create unique index if not exists approvals_one_pending_uq
  on kouji.approvals (target_type, target_id, kind) where status = '申請中';

-- ブラウザから直接触らせない(関数経由のみ)
alter table kouji.sales_reps enable row level security;
alter table kouji.approvals  enable row level security;
revoke all on kouji.sales_reps, kouji.approvals from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 店主用RPC
-- ---------------------------------------------------------------------

-- 営業担当の一覧
create or replace function public.kj_admin_sales_reps()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(r) order by r.active desc, r.created_at)
    from kouji.sales_reps r
  ), '[]'::jsonb);
end
$$;

-- 営業担当の追加・修正(削除はせず active=false で無効化)
--   p = { id?, name, kind, phone, email, line_url, active, note }
create or replace function public.kj_admin_save_sales_rep(p jsonb)
returns uuid
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id   uuid := nullif(p->>'id', '')::uuid;
  v_name text := nullif(btrim(p->>'name'), '');
  v_kind text := coalesce(nullif(p->>'kind', ''), '自社');
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_name is null then
    raise exception '名前を入力してください' using errcode = 'P0001';
  end if;
  if v_id is null then
    insert into kouji.sales_reps (name, kind, phone, email, line_url, active, note)
    values (v_name, v_kind, nullif(btrim(p->>'phone'), ''), nullif(btrim(p->>'email'), ''),
            nullif(btrim(p->>'line_url'), ''), coalesce((p->>'active')::boolean, true),
            nullif(btrim(p->>'note'), ''))
    returning id into v_id;
  else
    update kouji.sales_reps set
      name = v_name, kind = v_kind,
      phone = nullif(btrim(p->>'phone'), ''), email = nullif(btrim(p->>'email'), ''),
      line_url = nullif(btrim(p->>'line_url'), ''),
      active = coalesce((p->>'active')::boolean, active),
      note = nullif(btrim(p->>'note'), ''), updated_at = now()
    where id = v_id;
    if not found then raise exception '営業担当が見つかりません' using errcode = 'P0001'; end if;
  end if;
  return v_id;
end
$$;

-- 承認の一覧(p_status を省略すると全件、'申請中' なら承認待ちだけ)
create or replace function public.kj_admin_approvals(p_status text default null)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(a) || jsonb_build_object(
             'requested_rep_name', r.name,
             'days_waiting', (current_date - a.requested_at::date))
           order by a.requested_at desc)
    from kouji.approvals a
    left join kouji.sales_reps r on r.id = a.requested_rep_id
    where p_status is null or a.status = p_status
  ), '[]'::jsonb);
end
$$;

-- 承認・却下(申請中のものだけ)
create or replace function public.kj_admin_decide_approval(p_id uuid, p_result text, p_comment text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_result not in ('承認', '却下') then
    raise exception '承認 か 却下 を指定してください' using errcode = 'P0001';
  end if;
  update kouji.approvals
     set status = p_result, decided_by = auth.uid(), decided_at = now(),
         comment = nullif(btrim(p_comment), '')
   where id = p_id and status = '申請中';
  if not found then
    raise exception 'この申請はすでに処理済みです' using errcode = 'P0001';
  end if;
end
$$;

-- 実行権限: ログインした人だけ(中で店主かを確認する)
revoke all on function public.kj_admin_sales_reps()                    from public, anon;
revoke all on function public.kj_admin_save_sales_rep(jsonb)           from public, anon;
revoke all on function public.kj_admin_approvals(text)                 from public, anon;
revoke all on function public.kj_admin_decide_approval(uuid, text, text) from public, anon;
grant execute on function public.kj_admin_sales_reps()                    to authenticated;
grant execute on function public.kj_admin_save_sales_rep(jsonb)           to authenticated;
grant execute on function public.kj_admin_approvals(text)                 to authenticated;
grant execute on function public.kj_admin_decide_approval(uuid, text, text) to authenticated;

commit;
