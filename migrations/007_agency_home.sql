-- =====================================================================
-- 007_agency_home.sql  代理店ページのホーム化(商談・案件登録・施工写真)
--
-- 森さんの決定(2026-12-22)
--   1. 代理店と施工店は同じIDの枠(kouji.agencies / agency_logins)で管理する。
--      権限はオーナーが管理画面で登録する
--        can_sell    = 代理店権限(商談登録・案件登録)
--        can_install = 施工店権限(施工写真)
--   2. 商談が成約になったら、ボタン1つで商談の情報が案件登録(申込情報)に自動入力される
--   3. シミュレーションは外部URLへのリンク(DBは関係なし)
--
-- 追加・変更するもの
--   ・kouji.agencies       can_sell(新規・既定 true)/ can_install(既存列を not null・既定 false に変更)
--   ・kouji.projects       agency_id(施工する代理店)/ construction_type(施工区分)
--   ・kouji.photos         agency_id(代理店が送った写真の目印)
--   ・kouji.agency_switch_requests  案件登録(電力切替の申込情報)。商談1件に1件
--   ・kouji.agency_photo_uploads    代理店の写真アップロードの許可(保存先ごと・15分・1回限り)
--   ・Storage ポリシー     kouji-photos へ、上で許可した保存先だけ anon でアップロード可
--   ・代理店用RPC  kj_agency_home / win_lead / switch / save_switch /
--                  my_projects / project_detail / prepare_photo / register_photo
--                  既存の kj_agency_leads / submit_lead / add_lead_note / report_lead を
--                  「代理店権限(can_sell)が無ければ拒否」に置き換え
--   ・オーナー用RPC kj_admin_set_agency_permissions / switch_requests / confirm_switch /
--                  win_lead / switch / save_switch / set_project_agency / project_agency_links
--
-- 方針(001〜006 と同じ)
--   ・データは kouji スキーマ(API非公開)。ブラウザからは public.kj_* 関数だけを通る
--   ・代理店用は毎回トークンと権限を確かめる(can_sell が無い代理店が商談系を呼ぶと 42501、
--     can_install が無い代理店が写真系を呼ぶと 42501)
--   ・代理店に返すJSONには、卸単価・基準価格・仕入値・取り分・担当営業マン・他の登録者の情報を入れない
--   ・オーナー用はすべて最初に public.is_owner() を確認し、違えば 42501
--   ・このDBは DELETE を含む変更が取り消されるため、削除はせず状態で管理する
--
-- 前提: 001〜006 を実行済み。
-- 確認済みの既存定義(migrations と PROJECT_NOTES から)
--   kouji.agencies.id = uuid / kouji.leads.id = uuid / kouji.projects.id = uuid(006 の関数の引数から)
--   kouji.photos: id, project_id, requirement_id(integer), storage_path, uploaded_by(uuid, null可), created_at
--   kouji.photo_requirements: id(integer), work_type_id, code, sort, label
--   kouji.projects: name, address, status('施工前'/'完工'/'請求中'/'完了'), end_date, work_type_id, company_id
--   写真の保存先: kouji-photos バケットの <案件id>/<必要写真code>-<uuid>.jpg
--   電気料金明細: agent-bills バケットの bills/<uuid>.<jpg|pdf>(anon でアップロード可・閲覧はオーナーのみ)
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 代理店の権限
-- ---------------------------------------------------------------------
alter table kouji.agencies add column if not exists can_sell boolean not null default true;

-- can_install は 002 で「自社施工できるか(null=未確認)」として作ってある。
-- 意味を「施工店権限」に変え、null(未確認)は false(権限なし)にそろえる。true の代理店はそのまま権限ありになる。
do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'kouji' and table_name = 'agencies' and column_name = 'can_install') then
    alter table kouji.agencies add column can_install boolean not null default false;
  else
    update kouji.agencies set can_install = false where can_install is null;
    alter table kouji.agencies alter column can_install set default false;
    alter table kouji.agencies alter column can_install set not null;
  end if;
end
$$;
comment on column kouji.agencies.can_sell    is '代理店権限(商談登録・案件登録)。オーナーが管理画面で設定';
comment on column kouji.agencies.can_install is '施工店権限(施工写真)。オーナーが管理画面で設定(2026-12-22 までは「自社施工できるか」)';

-- 既存の kj_admin_save_agency は can_install に null を書くことがある(画面で未選択のとき)。
-- not null で保存が失敗しないよう、null なら「今の値(新規は既定値)」にする
create or replace function kouji.agencies_perm_default()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.can_sell    := coalesce(new.can_sell, old.can_sell, true);
    new.can_install := coalesce(new.can_install, old.can_install, false);
  else
    new.can_sell    := coalesce(new.can_sell, true);
    new.can_install := coalesce(new.can_install, false);
  end if;
  return new;
end
$$;
create or replace trigger agencies_perm_default_trg
  before insert or update on kouji.agencies
  for each row execute function kouji.agencies_perm_default();

-- ---------------------------------------------------------------------
-- 2. 施工案件・写真に代理店を持たせる
-- ---------------------------------------------------------------------
alter table kouji.projects add column if not exists agency_id uuid references kouji.agencies(id);
-- 施工区分(発注の台ごとの情報 agency_order_units.construction_type と同じ値)。
-- 既に同名の列があれば何もしない(その場合は値が '代理店施工' になっているかを確認すること)
do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'kouji' and table_name = 'projects' and column_name = 'construction_type') then
    alter table kouji.projects add column construction_type text
      check (construction_type is null or construction_type in ('代理店施工', 'メディコム手配'));
  end if;
end
$$;
comment on column kouji.projects.agency_id is '施工する代理店(施工区分が代理店施工のとき)。代理店の施工写真画面に出る';
create index if not exists projects_agency_idx on kouji.projects (agency_id) where agency_id is not null;

alter table kouji.photos add column if not exists agency_id uuid references kouji.agencies(id);
comment on column kouji.photos.agency_id is '代理店(施工店権限)が送った写真のとき、その代理店';

-- ---------------------------------------------------------------------
-- 3. 案件登録(電力切替の申込情報)
--   項目は agents/portal.html の案件登録フォームと同じ
--   (お客様名・フリガナ・郵便番号・住所・電話・メール・台数・1台価格・契約日・施工希望時期・
--    電力会社・電力プラン・直近1カ月の使用量/料金・電気料金明細(最大3件)・メモ)
--   状態: 下書き(成約時に自動作成) → 未確認(代理店が提出) → 確認済み(オーナーが確認)
-- ---------------------------------------------------------------------
create table if not exists kouji.agency_switch_requests (
  id              uuid primary key default gen_random_uuid(),
  lead_id         uuid not null unique references kouji.leads(id),
  agency_id       uuid references kouji.agencies(id),          -- 代理店チャネルの商談のとき。オーナー等の商談は null
  status          text not null default '下書き' check (status in ('下書き', '未確認', '確認済み')),
  client_name     text not null check (btrim(client_name) <> ''),
  client_kana     text,
  postal_code     text,
  address         text not null check (btrim(address) <> ''),
  client_phone    text,
  client_email    text,
  quantity        int not null check (quantity between 1 and 99),                         -- 商談の値を写す(申込画面では変えない)
  unit_price_man  numeric(6, 1) not null check (unit_price_man > 0 and unit_price_man < 2000),
  contract_date   date,
  desired_period  text,
  power_company   text,
  power_plan      text,
  usage_kwh       numeric(12, 2) check (usage_kwh is null or usage_kwh >= 0),
  bill_amount     numeric(12, 2) check (bill_amount is null or bill_amount >= 0),
  bill_paths      text[] not null default '{}',                -- agent-bills バケットの bills/… (最大3件)
  note            text,
  submitted_at    timestamptz,                                 -- 最後に提出した日時
  confirmed_at    timestamptz,
  confirmed_by    uuid,                                        -- 確認したオーナー(auth.uid())
  created_at      timestamptz not null default now(),
  updated_at      timestamptz
);
comment on table kouji.agency_switch_requests is '案件登録(電力切替の申込情報)。商談の成約時に商談の内容で下書きを自動作成する';
create index if not exists agency_switch_requests_agency_idx on kouji.agency_switch_requests (agency_id, updated_at desc);
create index if not exists agency_switch_requests_status_idx on kouji.agency_switch_requests (status);

-- ---------------------------------------------------------------------
-- 4. 代理店の写真アップロードの許可
--   kj_agency_prepare_photo が保存先を発行したときだけ、その保存先へ anon でアップロードできる
--   (15分以内・登録したら使えなくなる)。請負会社の Edge Function(kouji-api)は代理店のトークンを知らないため
-- ---------------------------------------------------------------------
create table if not exists kouji.agency_photo_uploads (
  path            text primary key,
  agency_id       uuid not null references kouji.agencies(id),
  project_id      uuid not null references kouji.projects(id),
  requirement_id  integer not null,
  expires_at      timestamptz not null,
  used_at         timestamptz,
  created_at      timestamptz not null default now()
);
create index if not exists agency_photo_uploads_agency_idx on kouji.agency_photo_uploads (agency_id, created_at desc);

alter table kouji.agency_switch_requests enable row level security;
alter table kouji.agency_photo_uploads   enable row level security;
revoke all on kouji.agency_switch_requests, kouji.agency_photo_uploads from public, anon, authenticated;

-- Storage のポリシーから呼ぶ(anon で実行されるため public に置き、security definer で kouji を読む)
-- 返すのは「その保存先が今アップロード可能か」だけ
create or replace function public.kj_agency_photo_upload_ok(p_name text)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (select 1 from kouji.agency_photo_uploads u
                  where u.path = p_name and u.used_at is null and u.expires_at > now())
$$;
revoke all on function public.kj_agency_photo_upload_ok(text) from public;
grant execute on function public.kj_agency_photo_upload_ok(text) to anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_policies
                  where schemaname = 'storage' and tablename = 'objects' and policyname = 'kouji_photos_agency_insert') then
    create policy kouji_photos_agency_insert on storage.objects
      for insert to anon
      with check (bucket_id = 'kouji-photos' and public.kj_agency_photo_upload_ok(name));
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 内部用の関数(kouji スキーマ。ブラウザからは呼べない)
-- ---------------------------------------------------------------------

-- 代理店権限(商談・案件登録)の確認
create or replace function kouji.agency_auth_sell(p_token text)
returns kouji.agencies
language plpgsql stable
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  if not coalesce(a.can_sell, false) then
    raise exception '商談・案件登録の権限がありません。メディコムの担当にお問い合わせください' using errcode = '42501';
  end if;
  return a;
end
$$;

-- 施工店権限(施工写真)の確認
create or replace function kouji.agency_auth_install(p_token text)
returns kouji.agencies
language plpgsql stable
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  if not coalesce(a.can_install, false) then
    raise exception '施工写真の権限がありません。メディコムの担当にお問い合わせください' using errcode = '42501';
  end if;
  return a;
end
$$;

-- 申込情報1件を画面用のJSONにする(代理店・オーナー共通。原価・卸・他社の情報は持っていない)
--   台数・1台価格は商談の今の値を返す(オーナーが商談を直した場合に合わせる)
create or replace function kouji.switch_json(s kouji.agency_switch_requests)
returns jsonb
language sql stable
set search_path = ''
as $$
  select (to_jsonb(s) - 'confirmed_by') || jsonb_build_object(
    'lead_no', l.lead_no, 'lead_status', l.status, 'closed_date', l.closed_date,
    'quantity', l.quantity, 'unit_price_man', l.unit_price_man,
    'lead_client_name', l.client_name, 'lead_address', l.address, 'lead_phone', l.phone)
  from kouji.leads l where l.id = s.lead_id
$$;

-- 成約した商談から申込情報の下書きを作る(既にあればそれを返す。二重に作らない)
create or replace function kouji.switch_create_draft(p_lead_id uuid)
returns kouji.agency_switch_requests
language plpgsql
set search_path = ''
as $$
declare
  s kouji.agency_switch_requests;
begin
  insert into kouji.agency_switch_requests (lead_id, agency_id, client_name, address, client_phone,
                                            quantity, unit_price_man, contract_date)
  select l.id, l.agency_id, l.client_name, l.address, l.phone,
         l.quantity, l.unit_price_man, coalesce(l.closed_date, current_date)
    from kouji.leads l where l.id = p_lead_id
  on conflict (lead_id) do nothing;
  select * into s from kouji.agency_switch_requests where lead_id = p_lead_id;
  return s;
end
$$;

-- 成約にして下書きを作る(商談中・優先権切れ → 成約。既に成約なら下書きだけ)
create or replace function kouji.lead_win(p_lead_id uuid, p_note text, p_actor text, p_actor_agency uuid)
returns kouji.agency_switch_requests
language plpgsql
set search_path = ''
as $$
declare
  l kouji.leads;
begin
  select * into l from kouji.leads where id = p_lead_id for update;
  if l.id is null then raise exception 'この商談は見つかりませんでした' using errcode = 'P0002'; end if;
  if l.status = '失注' then
    raise exception 'この商談は「失注」のため成約にできません。変更はメディコムにご連絡ください' using errcode = 'P0001';
  end if;
  if l.status in ('商談中', '優先権切れ') then
    perform kouji.lead_set_status(p_lead_id, '成約', p_note, p_actor, p_actor_agency);
  end if;
  return kouji.switch_create_draft(p_lead_id);
end
$$;

-- 申込情報の入力チェック。p_submit=true(提出)のときは portal.html と同じ項目を必須にする
--   下書き保存のときは、お客様名・住所だけ必須(入っている項目は形式を確かめる)
create or replace function kouji.switch_clean(p jsonb, p_submit boolean)
returns jsonb
language plpgsql stable
set search_path = ''
as $$
declare
  v_name   text := nullif(btrim(normalize(coalesce(p->>'client_name', ''), NFKC)), '');
  v_kana   text := nullif(btrim(normalize(coalesce(p->>'client_kana', ''), NFKC)), '');
  v_zip    text := nullif(regexp_replace(normalize(coalesce(p->>'postal_code', ''), NFKC), '[^0-9]', '', 'g'), '');
  v_addr   text := nullif(btrim(normalize(coalesce(p->>'address', ''), NFKC)), '');
  v_phone  text := nullif(btrim(normalize(coalesce(p->>'client_phone', ''), NFKC)), '');
  v_mail   text := nullif(btrim(normalize(coalesce(p->>'client_email', ''), NFKC)), '');
  v_cdate  text := nullif(btrim(coalesce(p->>'contract_date', '')), '');
  v_period text := nullif(btrim(normalize(coalesce(p->>'desired_period', ''), NFKC)), '');
  v_pc     text := nullif(btrim(normalize(coalesce(p->>'power_company', ''), NFKC)), '');
  v_pp     text := nullif(btrim(normalize(coalesce(p->>'power_plan', ''), NFKC)), '');
  v_kwh    text := nullif(replace(btrim(normalize(coalesce(p->>'usage_kwh', ''), NFKC)), ',', ''), '');
  v_bill   text := nullif(replace(btrim(normalize(coalesce(p->>'bill_amount', ''), NFKC)), ',', ''), '');
  v_note   text := nullif(btrim(coalesce(p->>'note', '')), '');
  v_paths  text[] := '{}';
  v_p      text;
begin
  if jsonb_typeof(p->'bill_paths') = 'array' then
    select coalesce(array_agg(t.v), '{}') into v_paths from jsonb_array_elements_text(p->'bill_paths') as t(v);
  end if;

  if v_name is null then raise exception 'お客様名を入力してください' using errcode = 'P0001'; end if;
  if length(v_name) > 100 then raise exception 'お客様名は100文字までにしてください' using errcode = 'P0001'; end if;
  if v_addr is null or length(v_addr) < 5 then raise exception '設置場所の住所を入力してください(番地まで)' using errcode = 'P0001'; end if;
  if length(v_addr) > 200 then raise exception '住所は200文字までにしてください' using errcode = 'P0001'; end if;
  if length(coalesce(v_kana, '')) > 100 then raise exception 'フリガナは100文字までにしてください' using errcode = 'P0001'; end if;
  if v_zip is not null and v_zip !~ '^[0-9]{7}$' then raise exception '郵便番号は7桁の数字で入力してください' using errcode = 'P0001'; end if;
  if v_phone is not null and coalesce(kouji.norm_phone(v_phone), '') !~ '^0[0-9]{9,10}$' then
    raise exception '電話番号は市外局番から10〜11桁で入力してください' using errcode = 'P0001';
  end if;
  if v_mail is not null and (length(v_mail) > 100 or v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$') then
    raise exception 'メールアドレスを正しく入力してください' using errcode = 'P0001';
  end if;
  if v_cdate is not null and v_cdate !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception '契約日の形式が正しくありません' using errcode = 'P0001';
  end if;
  if length(coalesce(v_period, '')) > 100 then raise exception '施工の希望時期は100文字までにしてください' using errcode = 'P0001'; end if;
  if length(coalesce(v_pc, '')) > 100 or length(coalesce(v_pp, '')) > 100 then
    raise exception '電力会社名・プラン名は100文字までにしてください' using errcode = 'P0001';
  end if;
  if v_kwh is not null and v_kwh !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' then
    raise exception '直近1カ月の電気使用量は数字で入力してください' using errcode = 'P0001';
  end if;
  if v_bill is not null and v_bill !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' then
    raise exception '直近1カ月の電気料金は数字で入力してください' using errcode = 'P0001';
  end if;
  if cardinality(v_paths) > 3 then raise exception '電気料金明細は3件までです' using errcode = 'P0001'; end if;
  foreach v_p in array v_paths loop
    if v_p !~ '^bills/[A-Za-z0-9-]{8,64}\.(jpg|pdf)$' then
      raise exception '電気料金明細の保存先が正しくありません。添付し直してください' using errcode = 'P0001';
    end if;
  end loop;
  if length(coalesce(v_note, '')) > 1000 then raise exception 'メモは1000文字までにしてください' using errcode = 'P0001'; end if;

  if coalesce(p_submit, false) then
    if v_kana is null then raise exception 'お客様名のフリガナを入力してください' using errcode = 'P0001'; end if;
    if v_zip is null then raise exception '郵便番号を入力してください' using errcode = 'P0001'; end if;
    if v_mail is null then raise exception 'お客様のメールアドレスを入力してください' using errcode = 'P0001'; end if;
    if v_pc is null then raise exception '現在ご利用中の電力会社名を入力してください' using errcode = 'P0001'; end if;
    if v_pp is null then raise exception '現在ご利用中の電力プラン名を入力してください' using errcode = 'P0001'; end if;
    if v_kwh is null then raise exception '直近1カ月の電気使用量を入力してください' using errcode = 'P0001'; end if;
    if v_bill is null then raise exception '直近1カ月の電気料金を入力してください' using errcode = 'P0001'; end if;
    if cardinality(v_paths) < 1 then raise exception '電気料金明細(写真かPDF)を1件以上添付してください' using errcode = 'P0001'; end if;
  end if;

  return jsonb_build_object(
    'client_name', v_name, 'client_kana', v_kana,
    'postal_code', case when v_zip is null then null else substr(v_zip, 1, 3) || '-' || substr(v_zip, 4) end,
    'address', v_addr, 'client_phone', v_phone, 'client_email', v_mail,
    'contract_date', v_cdate, 'desired_period', v_period, 'power_company', v_pc, 'power_plan', v_pp,
    'usage_kwh', v_kwh, 'bill_amount', v_bill, 'bill_paths', to_jsonb(v_paths), 'note', v_note);
end
$$;

-- 申込情報の保存(下書き保存 / 提出)。確認済みは修正不可。成約の商談だけ
create or replace function kouji.switch_save(p_lead_id uuid, p jsonb, p_submit boolean)
returns kouji.agency_switch_requests
language plpgsql
set search_path = ''
as $$
declare
  s kouji.agency_switch_requests;
  l kouji.leads;
  c jsonb;
  v_submit boolean := coalesce(p_submit, false);
begin
  select * into s from kouji.agency_switch_requests where lead_id = p_lead_id for update;
  if s.id is null then
    raise exception '申込情報が見つかりません(商談を成約にすると作られます)' using errcode = 'P0002';
  end if;
  if s.status = '確認済み' then
    raise exception 'メディコムで確認済みのため修正できません。変更はメディコムにご連絡ください' using errcode = 'P0001';
  end if;
  select * into l from kouji.leads where id = p_lead_id;
  if l.status <> '成約' then
    raise exception '成約の商談だけ申込情報を保存できます(今の状態: %)', l.status using errcode = 'P0001';
  end if;
  c := kouji.switch_clean(p, v_submit);
  update kouji.agency_switch_requests set
    client_name    = c->>'client_name',
    client_kana    = c->>'client_kana',
    postal_code    = c->>'postal_code',
    address        = c->>'address',
    client_phone   = c->>'client_phone',
    client_email   = c->>'client_email',
    quantity       = l.quantity,
    unit_price_man = l.unit_price_man,
    contract_date  = nullif(c->>'contract_date', '')::date,
    desired_period = c->>'desired_period',
    power_company  = c->>'power_company',
    power_plan     = c->>'power_plan',
    usage_kwh      = nullif(c->>'usage_kwh', '')::numeric,
    bill_amount    = nullif(c->>'bill_amount', '')::numeric,
    bill_paths     = array(select jsonb_array_elements_text(c->'bill_paths')),
    note           = c->>'note',
    -- 提出したら未確認。提出済み(未確認)を下書き保存しても下書きには戻さない
    status         = case when v_submit then '未確認' else s.status end,
    submitted_at   = case when v_submit then now() else s.submitted_at end,
    updated_at     = now()
  where id = s.id
  returning * into s;
  return s;
end
$$;

-- 案件の必要写真の数・撮影済みの数
create or replace function kouji.project_photo_counts(p_project_id uuid)
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object(
    'required', (select count(*) from kouji.photo_requirements r where r.work_type_id = p.work_type_id),
    'done', (select count(distinct ph.requirement_id) from kouji.photos ph
               join kouji.photo_requirements r on r.id = ph.requirement_id and r.work_type_id = p.work_type_id
              where ph.project_id = p.id))
  from kouji.projects p where p.id = p_project_id
$$;

-- ---------------------------------------------------------------------
-- 代理店用RPC(anon で呼ぶ。中でトークンと権限を確かめる)
-- ---------------------------------------------------------------------

-- ホーム: 代理店名・権限・要対応件数(権限の無い項目は null)
create or replace function public.kj_agency_home(p_token text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  r jsonb;
begin
  a := kouji.agency_auth(p_token);
  r := jsonb_build_object('agency_name', a.name, 'agency_code', a.code,
                          'can_sell', a.can_sell, 'can_install', a.can_install,
                          'leads_open', null, 'leads_expiring', null, 'won_unfiled', null,
                          'install_projects', null, 'install_missing', null);
  if a.can_sell then
    perform kouji.leads_expire();
    r := r || jsonb_build_object(
      'leads_open', (select count(*) from kouji.leads l where l.agency_id = a.id and l.status = '商談中'),
      'leads_expiring', (select count(*) from kouji.leads l where l.agency_id = a.id and l.status = '商談中'
                           and l.dup_status is distinct from '重複'
                           and l.priority_until between current_date and current_date + 7),
      -- 成約したのに申込情報を提出していないもの(未作成・下書き)
      'won_unfiled', (select count(*) from kouji.leads l
                        left join kouji.agency_switch_requests s on s.lead_id = l.id
                       where l.agency_id = a.id and l.status = '成約' and (s.id is null or s.status = '下書き')));
  end if;
  if a.can_install then
    r := r || jsonb_build_object(
      'install_projects', (select count(*) from kouji.projects p
                            where p.agency_id = a.id and p.construction_type = '代理店施工'
                              and p.status is distinct from '完了'),
      'install_missing', (select count(*) from kouji.projects p
                           cross join lateral kouji.project_photo_counts(p.id) x
                           where p.agency_id = a.id and p.construction_type = '代理店施工'
                             and p.status is distinct from '完了'
                             and (x->>'done')::int < (x->>'required')::int));
  end if;
  return r;
end
$$;

-- 商談一覧(005 の置き換え: 代理店権限の確認と、申込情報の状態を追加)
create or replace function public.kj_agency_leads(p_token text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth_sell(p_token);
  perform kouji.leads_expire();
  return jsonb_build_object('agency_name', a.name, 'agency_code', a.code,
    'leads', coalesce((select jsonb_agg(kouji.lead_json_for_registrant(l) ||
                                        jsonb_build_object('switch_status', s.status, 'switch_updated_at', s.updated_at)
                                        order by l.created_at desc)
                         from kouji.leads l
                         left join kouji.agency_switch_requests s on s.lead_id = l.id
                        where l.agency_id = a.id), '[]'::jsonb));
end
$$;

-- 商談の登録(005 の置き換え: 代理店権限の確認を追加。中身は同じ)
create or replace function public.kj_agency_submit_lead(p_token text, p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  c jsonb;
  r jsonb;
begin
  a := kouji.agency_auth_sell(p_token);
  if (select count(*) from kouji.leads where agency_id = a.id and created_at > now() - interval '1 day') >= 50 then
    raise exception '1日に登録できる商談は50件までです。明日またお試しください' using errcode = '54000';
  end if;
  perform kouji.leads_expire();
  c := kouji.lead_clean(p);
  r := kouji.lead_insert('代理店', a.id, null, null, null, a.rep_id, c, '代理店', a.id);
  return jsonb_build_object('ok', true, 'id', r->'id', 'lead_no', r->'lead_no',
                            'checking', r->'checking', 'price_consult', (r->>'approval_kind') is not null);
end
$$;

-- 進展メモ(005 の置き換え: 代理店権限の確認を追加。中身は同じ)
create or replace function public.kj_agency_add_lead_note(p_token text, p_id uuid, p_note text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth_sell(p_token);
  perform kouji.leads_expire();
  if not exists (select 1 from kouji.leads where id = p_id and agency_id = a.id) then
    raise exception 'この商談は見つかりませんでした' using errcode = 'P0002';
  end if;
  return jsonb_build_object('ok', true) || kouji.lead_add_note(p_id, p_note, '代理店', a.id);
end
$$;

-- 成約・失注の報告(005 の置き換え: 代理店権限の確認を追加。
--   成約のときは申込情報の下書きも作る(画面は kj_agency_win_lead を使うが、古い画面から呼ばれても下書きが出来るように))
create or replace function public.kj_agency_report_lead(p_token text, p_id uuid, p_result text, p_note text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  v_status text;
begin
  a := kouji.agency_auth_sell(p_token);
  perform kouji.leads_expire();
  select status into v_status from kouji.leads where id = p_id and agency_id = a.id;
  if v_status is null then raise exception 'この商談は見つかりませんでした' using errcode = 'P0002'; end if;
  if p_result not in ('成約', '失注') then raise exception '成約 か 失注 を選んでください' using errcode = 'P0001'; end if;
  if v_status not in ('商談中', '優先権切れ') then
    raise exception 'この商談はすでに「%」です。変更はメディコムにご連絡ください', v_status using errcode = 'P0001';
  end if;
  perform kouji.lead_set_status(p_id, p_result, p_note, '代理店', a.id);
  if p_result = '成約' then perform kouji.switch_create_draft(p_id); end if;
  return jsonb_build_object('ok', true);
end
$$;

-- 成約にして、申込情報の下書きを商談の内容(お客様名・住所・電話・販売価格・台数)で作る。
-- 既に成約・下書きがあれば、それを返す(二重に作らない)。返り値は申込情報(kouji.switch_json)
create or replace function public.kj_agency_win_lead(p_token text, p_lead_id uuid, p_note text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  s kouji.agency_switch_requests;
begin
  a := kouji.agency_auth_sell(p_token);
  perform kouji.leads_expire();
  if not exists (select 1 from kouji.leads where id = p_lead_id and agency_id = a.id) then
    raise exception 'この商談は見つかりませんでした' using errcode = 'P0002';
  end if;
  s := kouji.lead_win(p_lead_id, p_note, '代理店', a.id);
  return kouji.switch_json(s);
end
$$;

-- 申込情報の取得。返り値 { lead_id, lead_no, lead_status, request: 申込情報 or null }
create or replace function public.kj_agency_switch(p_token text, p_lead_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  l kouji.leads;
  s kouji.agency_switch_requests;
begin
  a := kouji.agency_auth_sell(p_token);
  select * into l from kouji.leads where id = p_lead_id and agency_id = a.id;
  if l.id is null then raise exception 'この商談は見つかりませんでした' using errcode = 'P0002'; end if;
  select * into s from kouji.agency_switch_requests where lead_id = l.id;
  return jsonb_build_object('lead_id', l.id, 'lead_no', l.lead_no, 'lead_status', l.status,
                            'request', case when s.id is null then null else kouji.switch_json(s) end);
end
$$;

-- 申込情報の保存。p_submit=false: 下書き保存 / true: 提出(未確認へ)。返り値は申込情報
--   p = { client_name, client_kana, postal_code, address, client_phone, client_email, contract_date,
--         desired_period, power_company, power_plan, usage_kwh, bill_amount, bill_paths[], note }
--   台数・販売価格は商談の値を使う(ここでは変えない)
create or replace function public.kj_agency_save_switch(p_token text, p_lead_id uuid, p jsonb, p_submit boolean default false)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth_sell(p_token);
  if not exists (select 1 from kouji.leads where id = p_lead_id and agency_id = a.id) then
    raise exception 'この商談は見つかりませんでした' using errcode = 'P0002';
  end if;
  return kouji.switch_json(kouji.switch_save(p_lead_id, p, p_submit));
end
$$;

-- 施工写真: 自分の施工案件の一覧(代理店施工で、この代理店が施工する案件だけ。金額・請負会社は返さない)
create or replace function public.kj_agency_my_projects(p_token text)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth_install(p_token);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', p.id, 'name', p.name, 'address', p.address, 'status', p.status, 'end_date', p.end_date,
             'required', (x->>'required')::int, 'done', (x->>'done')::int, 'locked', p.status = '完了')
           order by (p.status = '完了'), p.end_date nulls last, p.name)
      from kouji.projects p
      cross join lateral kouji.project_photo_counts(p.id) x
     where p.agency_id = a.id and p.construction_type = '代理店施工'
  ), '[]'::jsonb);
end
$$;

-- 施工写真: 案件の詳細(必要写真ごとの枚数)
create or replace function public.kj_agency_project_detail(p_token text, p_project_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  p kouji.projects;
begin
  a := kouji.agency_auth_install(p_token);
  select * into p from kouji.projects
   where id = p_project_id and agency_id = a.id and construction_type = '代理店施工';
  if p.id is null then raise exception 'この案件は見つかりませんでした' using errcode = 'P0002'; end if;
  return jsonb_build_object(
    'id', p.id, 'name', p.name, 'address', p.address, 'status', p.status, 'end_date', p.end_date,
    'locked', p.status = '完了',
    'requirements', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'sort', r.sort, 'label', r.label,
               'count', (select count(*) from kouji.photos ph where ph.project_id = p.id and ph.requirement_id = r.id),
               'last_at', (select max(ph.created_at) from kouji.photos ph where ph.project_id = p.id and ph.requirement_id = r.id))
             order by r.sort, r.id)
        from kouji.photo_requirements r where r.work_type_id = p.work_type_id
    ), '[]'::jsonb));
end
$$;

-- 施工写真: 保存先を決める(<案件id>/<必要写真code>-<uuid>.jpg。既存と同じ形)。
-- 返した保存先だけ、15分以内に anon でアップロードできる(kouji_photos_agency_insert)
create or replace function public.kj_agency_prepare_photo(p_token text, p_project_id uuid, p_requirement_id integer)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a        kouji.agencies;
  v_code   text;
  v_status text;
  v_path   text;
begin
  a := kouji.agency_auth_install(p_token);
  select r.code, p.status into v_code, v_status
    from kouji.projects p
    join kouji.photo_requirements r on r.work_type_id = p.work_type_id
   where p.id = p_project_id and r.id = p_requirement_id
     and p.agency_id = a.id and p.construction_type = '代理店施工';
  if v_code is null then raise exception '案件か写真の項目が見つかりません。画面を読み込み直してください' using errcode = 'P0001'; end if;
  if v_status = '完了' then
    raise exception '完了した案件のため、写真の追加・差し替えはできません。メディコムにご連絡ください' using errcode = 'P0001';
  end if;
  if (select count(*) from kouji.agency_photo_uploads
       where agency_id = a.id and created_at > now() - interval '1 hour') >= 300 then
    raise exception '短い時間に送る写真が多すぎます。しばらくしてからもう一度お試しください' using errcode = '54000';
  end if;
  v_path := p_project_id::text || '/' || v_code || '-' || gen_random_uuid()::text || '.jpg';
  insert into kouji.agency_photo_uploads (path, agency_id, project_id, requirement_id, expires_at)
  values (v_path, a.id, p_project_id, p_requirement_id, now() + interval '15 minutes');
  return jsonb_build_object('path', v_path);
end
$$;

-- 施工写真: アップロードした写真を登録する(kouji.photos。uploaded_by は null、agency_id に代理店)
create or replace function public.kj_agency_register_photo(p_token text, p_project_id uuid, p_requirement_id integer, p_path text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a        kouji.agencies;
  u        kouji.agency_photo_uploads;
  v_code   text;
  v_status text;
begin
  a := kouji.agency_auth_install(p_token);
  select * into u from kouji.agency_photo_uploads where path = p_path for update;
  if u.path is null or u.agency_id <> a.id or u.project_id <> p_project_id or u.requirement_id <> p_requirement_id then
    raise exception '写真の保存先が正しくありません' using errcode = 'P0001';
  end if;
  if exists (select 1 from kouji.photos where storage_path = p_path) then
    return jsonb_build_object('ok', true);
  end if;
  -- 発行後に担当が外れた・完了になった場合もここで止める
  select r.code, p.status into v_code, v_status
    from kouji.projects p
    join kouji.photo_requirements r on r.work_type_id = p.work_type_id
   where p.id = p_project_id and r.id = p_requirement_id
     and p.agency_id = a.id and p.construction_type = '代理店施工';
  if v_code is null then raise exception '案件か写真の項目が見つかりません。画面を読み込み直してください' using errcode = 'P0001'; end if;
  if v_status = '完了' then
    raise exception '完了した案件のため、写真の追加・差し替えはできません。メディコムにご連絡ください' using errcode = 'P0001';
  end if;
  if p_path !~ ('^' || p_project_id::text || '/' || v_code || '-[0-9a-f-]{36}\.jpg$') then
    raise exception '写真の保存先が正しくありません' using errcode = 'P0001';
  end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'kouji-photos' and o.name = p_path) then
    raise exception '写真がまだ保存されていません。もう一度送ってください' using errcode = 'P0001';
  end if;
  insert into kouji.photos (project_id, requirement_id, storage_path, uploaded_by, agency_id)
  values (p_project_id, p_requirement_id, p_path, null, a.id);
  update kouji.agency_photo_uploads set used_at = now() where path = p_path;
  return jsonb_build_object('ok', true);
end
$$;

-- ---------------------------------------------------------------------
-- オーナー用RPC(is_owner() を確認)
-- ---------------------------------------------------------------------

-- 代理店の権限(代理店権限・施工店権限)
create or replace function public.kj_admin_set_agency_permissions(p_agency_id uuid, p_can_sell boolean, p_can_install boolean)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  update kouji.agencies
     set can_sell = coalesce(p_can_sell, can_sell), can_install = coalesce(p_can_install, can_install), updated_at = now()
   where id = p_agency_id;
  if not found then raise exception '代理店が見つかりません' using errcode = 'P0001'; end if;
end
$$;

-- 申込情報の一覧(未確認を先に)
create or replace function public.kj_admin_switch_requests()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(kouji.switch_json(s) || jsonb_build_object(
             'confirmed_by', s.confirmed_by,
             'agency_name', (select ag.name from kouji.agencies ag where ag.id = s.agency_id),
             'channel', (select l.channel from kouji.leads l where l.id = s.lead_id))
           order by case s.status when '未確認' then 0 when '下書き' then 1 else 2 end, coalesce(s.updated_at, s.created_at) desc)
      from kouji.agency_switch_requests s
  ), '[]'::jsonb);
end
$$;

-- 申込情報を確認済みにする(未確認のものだけ)
create or replace function public.kj_admin_confirm_switch(p_id uuid)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  update kouji.agency_switch_requests
     set status = '確認済み', confirmed_at = now(), confirmed_by = auth.uid(), updated_at = now()
   where id = p_id and status = '未確認';
  if not found then
    raise exception '提出済み(未確認)の申込情報だけ確認済みにできます' using errcode = 'P0001';
  end if;
end
$$;

-- オーナーモード(agency.html)用: 成約+下書き作成 / 取得 / 保存(どの商談でも可)
create or replace function public.kj_admin_win_lead(p_lead_id uuid, p_note text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform kouji.leads_expire();
  return kouji.switch_json(kouji.lead_win(p_lead_id, p_note, '店主', null));
end
$$;

create or replace function public.kj_admin_switch(p_lead_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  l kouji.leads;
  s kouji.agency_switch_requests;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select * into l from kouji.leads where id = p_lead_id;
  if l.id is null then raise exception '商談が見つかりません' using errcode = 'P0002'; end if;
  select * into s from kouji.agency_switch_requests where lead_id = l.id;
  return jsonb_build_object('lead_id', l.id, 'lead_no', l.lead_no, 'lead_status', l.status,
                            'request', case when s.id is null then null else kouji.switch_json(s) end);
end
$$;

create or replace function public.kj_admin_save_switch(p_lead_id uuid, p jsonb, p_submit boolean default false)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return kouji.switch_json(kouji.switch_save(p_lead_id, p, p_submit));
end
$$;

-- 施工案件に、施工する代理店を設定する(代理店施工)。p_agency_id を null にすると外す
--   返り値 { warning }(施工店権限の無い代理店を選んだときの注意)
create or replace function public.kj_admin_set_project_agency(p_project_id uuid, p_agency_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  ag kouji.agencies;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_agency_id is not null then
    select * into ag from kouji.agencies where id = p_agency_id;
    if ag.id is null then raise exception '代理店が見つかりません' using errcode = 'P0001'; end if;
  end if;
  update kouji.projects set
    agency_id = p_agency_id,
    construction_type = case when p_agency_id is not null then '代理店施工'
                             when construction_type = '代理店施工' then null
                             else construction_type end
  where id = p_project_id;
  if not found then raise exception '案件が見つかりません' using errcode = 'P0001'; end if;
  return jsonb_build_object('warning',
    case when ag.id is not null and not ag.can_install then 'この代理店には施工店権限がありません(代理店タブで付けると写真を送れるようになります)'
         when ag.id is not null and ag.status <> '有効' then 'この代理店は「' || ag.status || '」のため、ログインできません' end);
end
$$;

-- 施工案件と代理店の紐付けの一覧(管理画面の案件タブ用)
create or replace function public.kj_admin_project_agency_links()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('project_id', p.id, 'agency_id', p.agency_id,
                                        'agency_name', ag.name, 'construction_type', p.construction_type))
      from kouji.projects p
      left join kouji.agencies ag on ag.id = p.agency_id
     where p.agency_id is not null or p.construction_type is not null
  ), '[]'::jsonb);
end
$$;

-- ---------------------------------------------------------------------
-- 実行権限
-- ---------------------------------------------------------------------
-- 代理店用: anon から呼ぶ。中でトークンと権限を確かめる
revoke all on function public.kj_agency_home(text)                                  from public;
revoke all on function public.kj_agency_leads(text)                                 from public;
revoke all on function public.kj_agency_submit_lead(text, jsonb)                    from public;
revoke all on function public.kj_agency_add_lead_note(text, uuid, text)             from public;
revoke all on function public.kj_agency_report_lead(text, uuid, text, text)         from public;
revoke all on function public.kj_agency_win_lead(text, uuid, text)                  from public;
revoke all on function public.kj_agency_switch(text, uuid)                          from public;
revoke all on function public.kj_agency_save_switch(text, uuid, jsonb, boolean)     from public;
revoke all on function public.kj_agency_my_projects(text)                           from public;
revoke all on function public.kj_agency_project_detail(text, uuid)                  from public;
revoke all on function public.kj_agency_prepare_photo(text, uuid, integer)          from public;
revoke all on function public.kj_agency_register_photo(text, uuid, integer, text)   from public;
grant execute on function public.kj_agency_home(text)                                to anon, authenticated;
grant execute on function public.kj_agency_leads(text)                               to anon, authenticated;
grant execute on function public.kj_agency_submit_lead(text, jsonb)                  to anon, authenticated;
grant execute on function public.kj_agency_add_lead_note(text, uuid, text)           to anon, authenticated;
grant execute on function public.kj_agency_report_lead(text, uuid, text, text)       to anon, authenticated;
grant execute on function public.kj_agency_win_lead(text, uuid, text)                to anon, authenticated;
grant execute on function public.kj_agency_switch(text, uuid)                        to anon, authenticated;
grant execute on function public.kj_agency_save_switch(text, uuid, jsonb, boolean)   to anon, authenticated;
grant execute on function public.kj_agency_my_projects(text)                         to anon, authenticated;
grant execute on function public.kj_agency_project_detail(text, uuid)                to anon, authenticated;
grant execute on function public.kj_agency_prepare_photo(text, uuid, integer)        to anon, authenticated;
grant execute on function public.kj_agency_register_photo(text, uuid, integer, text) to anon, authenticated;

-- オーナー用: ログインした人だけ(中でオーナーかを確認する)
revoke all on function public.kj_admin_set_agency_permissions(uuid, boolean, boolean) from public, anon;
revoke all on function public.kj_admin_switch_requests()                             from public, anon;
revoke all on function public.kj_admin_confirm_switch(uuid)                          from public, anon;
revoke all on function public.kj_admin_win_lead(uuid, text)                          from public, anon;
revoke all on function public.kj_admin_switch(uuid)                                  from public, anon;
revoke all on function public.kj_admin_save_switch(uuid, jsonb, boolean)             from public, anon;
revoke all on function public.kj_admin_set_project_agency(uuid, uuid)                from public, anon;
revoke all on function public.kj_admin_project_agency_links()                        from public, anon;
grant execute on function public.kj_admin_set_agency_permissions(uuid, boolean, boolean) to authenticated;
grant execute on function public.kj_admin_switch_requests()                             to authenticated;
grant execute on function public.kj_admin_confirm_switch(uuid)                          to authenticated;
grant execute on function public.kj_admin_win_lead(uuid, text)                          to authenticated;
grant execute on function public.kj_admin_switch(uuid)                                  to authenticated;
grant execute on function public.kj_admin_save_switch(uuid, jsonb, boolean)             to authenticated;
grant execute on function public.kj_admin_set_project_agency(uuid, uuid)                to authenticated;
grant execute on function public.kj_admin_project_agency_links()                        to authenticated;

-- kouji の内部関数は直接呼ばせない
revoke all on function kouji.agencies_perm_default()                          from public, anon, authenticated;
revoke all on function kouji.agency_auth_sell(text)                           from public, anon, authenticated;
revoke all on function kouji.agency_auth_install(text)                        from public, anon, authenticated;
revoke all on function kouji.switch_json(kouji.agency_switch_requests)        from public, anon, authenticated;
revoke all on function kouji.switch_create_draft(uuid)                        from public, anon, authenticated;
revoke all on function kouji.lead_win(uuid, text, text, uuid)                 from public, anon, authenticated;
revoke all on function kouji.switch_clean(jsonb, boolean)                     from public, anon, authenticated;
revoke all on function kouji.switch_save(uuid, jsonb, boolean)                from public, anon, authenticated;
revoke all on function kouji.project_photo_counts(uuid)                       from public, anon, authenticated;

commit;
