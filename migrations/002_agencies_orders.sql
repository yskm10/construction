-- =====================================================================
-- 002_agencies_orders.sql  代理店管理 フェーズ1「代理店台帳+発注台帳」
--   ・価格の基準(基準価格・仕入値・承認ライン)の履歴  kouji.agency_price_settings
--   ・代理店台帳                                      kouji.agencies
--   ・卸単価の履歴(代理店ごと)                        kouji.agency_prices
--   ・発注台帳                                        kouji.agency_orders
--   ・発注の台ごとの情報                              kouji.agency_order_units
--   ・発注の状態変更の記録                            kouji.agency_order_events
--   ・店主用RPC(kj_admin_*。すべて is_owner() を確認)
--
-- 前提: 001_foundation.sql を先に実行済みであること
--
-- ルール(DB側で強制)
--   ・卸単価が承認ライン(100万円)未満の発注は、承認(kouji.approvals)が「承認」に
--     なるまでメーカー発注に進めない
--   ・前金の代理店は、入金確認の前にメーカー発注に進めない
--   ・卸単価・基準価格・仕入値・担当営業マン・支払条件は発注時点の値を発注側に固定保存
--   ・取り分 = 台数 ×(卸単価 − 基準価格)。卸単価が承認ライン未満のときは 0。
--     手動調整欄(share_adjust)に入れた値があればそちらを優先
--   ・金額はすべて円。卸単価・基準価格・仕入値は 1台・税別
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 価格の基準(全代理店共通)。適用開始日つきの履歴
-- ---------------------------------------------------------------------
create table if not exists kouji.agency_price_settings (
  id              uuid primary key default gen_random_uuid(),
  effective_from  date not null unique,
  base_price      bigint not null check (base_price > 0),        -- 基準価格(取り分計算の基準)
  cost_price      bigint not null check (cost_price >= 0),       -- 仕入値(メーカーからの仕入)
  approval_floor  bigint not null check (approval_floor > 0),    -- これ未満の卸単価は承認が必要
  note            text,
  created_at      timestamptz not null default now()
);
comment on table kouji.agency_price_settings is '卸の基準価格・仕入値・承認ラインの履歴(発注時点の値を発注に固定保存する)';

-- 初期値: 基準価格100万円・承認ライン100万円。
-- 仕入値70万円は設計案の「卸粗利30万円×台数」からの逆算。違う場合はこの行を直すか、新しい適用開始日で追加する
insert into kouji.agency_price_settings (effective_from, base_price, cost_price, approval_floor, note)
values ('2026-01-01', 1000000, 700000, 1000000, '初期値(仕入値は設計案の卸粗利30万円から逆算・要確認)')
on conflict (effective_from) do nothing;

-- ---------------------------------------------------------------------
-- 代理店台帳
-- ---------------------------------------------------------------------
create sequence if not exists kouji.agency_code_seq;

create table if not exists kouji.agencies (
  id                     uuid primary key default gen_random_uuid(),
  code                   text unique,                    -- 代理店コード(A0001…)。初めて「有効」にした時に発行
  name                   text not null check (btrim(name) <> ''),
  name_kana              text,
  representative         text,                           -- 代表者
  postal_code            text,
  address                text,
  phone                  text,
  phone_norm             text,                           -- 重複チェック用(kouji.norm_phone)
  email                  text,
  contact_name           text,                           -- 先方の担当者(連絡先として保持するだけ。管理・集計しない)
  contact_phone          text,
  contact_email          text,
  sales_area             text,
  can_install            boolean,                        -- 自社施工できるか(null=未確認)
  rep_id                 uuid references kouji.sales_reps(id),   -- 担当営業マン(誰の案件か)
  payment_terms          text not null default '前金' check (payment_terms in ('前金', '売掛')),
  credit_limit           bigint check (credit_limit is null or credit_limit >= 0),  -- 与信枠(売掛のとき。税込の未入金残高の上限)
  status                 text not null default '審査中'
                           check (status in ('審査中', '有効', '停止', '却下', '取引終了')),
  status_changed_at      timestamptz not null default now(),
  prepay_agreed_version  text,                           -- 前金同意の文言の版(公開フォーム用。フェーズ5)
  prepay_agreed_at       timestamptz,
  note                   text,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz
);
comment on table kouji.agencies is '代理店台帳(他社)。発注以降の管理が中心';
create index if not exists agencies_phone_norm_idx on kouji.agencies (phone_norm);

-- 代理店ごとの卸単価の履歴(適用開始日つき)。過去の発注には影響しない(発注側に固定保存しているため)
create table if not exists kouji.agency_prices (
  id              uuid primary key default gen_random_uuid(),
  agency_id       uuid not null references kouji.agencies(id),
  unit_price      bigint not null check (unit_price > 0),   -- 卸単価(1台・税別)
  effective_from  date not null,
  note            text,
  created_by      uuid,
  created_at      timestamptz not null default now()
);
comment on table kouji.agency_prices is '代理店ごとの卸単価の履歴。同じ適用開始日が複数あれば後から登録した方を使う';
create index if not exists agency_prices_agency_idx on kouji.agency_prices (agency_id, effective_from desc, created_at desc);

-- ---------------------------------------------------------------------
-- 発注台帳
-- ---------------------------------------------------------------------
create table if not exists kouji.agency_orders (
  id                     uuid primary key default gen_random_uuid(),
  order_no               text not null unique,           -- 例 20261217-01
  agency_id              uuid not null references kouji.agencies(id),
  order_date             date not null default current_date,
  quantity               int not null check (quantity between 1 and 999),
  -- ↓ 発注時点の値を固定保存
  unit_price             bigint not null check (unit_price > 0),   -- 卸単価(1台・税別)
  base_price             bigint not null,                -- 基準価格
  cost_price             bigint not null,                -- 仕入値
  approval_floor         bigint not null,                -- 承認ライン
  rep_id                 uuid references kouji.sales_reps(id),
  rep_name               text,                           -- 担当営業マン名(発注時点)
  payment_terms          text not null check (payment_terms in ('前金', '売掛')),
  credit_limit           bigint,                         -- 与信枠(発注時点)
  tax_rate               numeric(4, 3) not null default 0.10,
  -- ↓ 自動計算
  amount                 bigint generated always as (quantity::bigint * unit_price) stored,              -- 税別
  amount_incl            bigint generated always as (floor(quantity::bigint * unit_price * (1 + tax_rate))::bigint) stored,  -- 税込(切捨て)
  share_auto             bigint generated always as (
                           case when unit_price < approval_floor then 0
                                else greatest(0, quantity::bigint * (unit_price - base_price)) end) stored,
  -- ↓ 入金(一部入金に対応するため、入金済みの合計額を持つ)
  paid_amount            bigint not null default 0 check (paid_amount >= 0),
  paid_date              date,                           -- 最後に入金を確認した日
  -- ↓ 状態
  status                 text not null default '発注受付'
                           check (status in ('発注受付', '入金確認', 'メーカー発注', '直送', '設置完了報告', '保証登録', 'キャンセル', '返金')),
  status_changed_at      timestamptz not null default now(),
  maker_order_date       date,
  shipped_date           date,
  installed_report_date  date,
  warranty_date          date,
  canceled_date          date,
  cancel_reason          text,
  refund_amount          bigint check (refund_amount is null or refund_amount >= 0),
  refunded_date          date,
  price_approval_id      uuid references kouji.approvals(id),   -- 卸単価が承認ライン未満のときの承認
  share_adjust           bigint check (share_adjust is null or share_adjust >= 0),   -- 取り分の手動調整(入れたらこちらを使う)
  share_note             text,
  note                   text,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz
);
comment on table kouji.agency_orders is '代理店からの発注。単価・基準価格・仕入値・担当・支払条件は発注時点で固定';
create index if not exists agency_orders_agency_idx on kouji.agency_orders (agency_id, order_date desc);
create index if not exists agency_orders_status_idx on kouji.agency_orders (status);

-- 台ごとの情報(製造番号・設置先・施工区分・施工案件)
create table if not exists kouji.agency_order_units (
  id                    uuid primary key default gen_random_uuid(),
  order_id              uuid not null references kouji.agency_orders(id),
  seq                   int not null check (seq >= 1),
  serial_no             text,                            -- 製造番号
  install_name          text,                            -- 設置先(お客様名)
  install_address       text,
  install_address_norm  text,                            -- 重複チェック用(kouji.norm_address)
  install_phone         text,
  install_phone_norm    text,
  construction_type     text check (construction_type is null or construction_type in ('代理店施工', 'メディコム手配')),
  installed_date        date,                            -- 設置完了日
  note                  text,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz,
  unique (order_id, seq)
);
comment on table kouji.agency_order_units is '発注の台ごとの情報';
create index if not exists agency_order_units_serial_idx on kouji.agency_order_units (serial_no);

-- 施工案件(kouji.projects)へのリンク。既存 projects.id と同じ型で列を足す(既存テーブルは変更しない)
do $$
declare
  t text;
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'kouji' and table_name = 'agency_order_units' and column_name = 'project_id') then
    select format_type(a.atttypid, a.atttypmod) into t
      from pg_attribute a
     where a.attrelid = 'kouji.projects'::regclass and a.attname = 'id' and not a.attisdropped;
    execute format('alter table kouji.agency_order_units add column project_id %s references kouji.projects(id)', t);
  end if;
end
$$;

-- 状態変更の記録(経過日数・あとから経緯を確認するため)
create table if not exists kouji.agency_order_events (
  id           uuid primary key default gen_random_uuid(),
  order_id     uuid not null references kouji.agency_orders(id),
  from_status  text,
  to_status    text not null,
  event_date   date,
  note         text,
  created_by   uuid,
  created_at   timestamptz not null default now()
);
create index if not exists agency_order_events_order_idx on kouji.agency_order_events (order_id, created_at);

alter table kouji.agency_price_settings enable row level security;
alter table kouji.agencies              enable row level security;
alter table kouji.agency_prices         enable row level security;
alter table kouji.agency_orders         enable row level security;
alter table kouji.agency_order_units    enable row level security;
alter table kouji.agency_order_events   enable row level security;
revoke all on kouji.agency_price_settings, kouji.agencies, kouji.agency_prices,
              kouji.agency_orders, kouji.agency_order_units, kouji.agency_order_events
  from public, anon, authenticated;
revoke all on sequence kouji.agency_code_seq from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 内部用の関数(kouji スキーマ。ブラウザからは呼べない)
-- ---------------------------------------------------------------------

-- その日に有効な代理店の卸単価(無ければ null)
create or replace function kouji.agency_price_on(p_agency uuid, p_date date)
returns bigint
language sql stable
set search_path = ''
as $$
  select unit_price from kouji.agency_prices
   where agency_id = p_agency and effective_from <= p_date
   order by effective_from desc, created_at desc
   limit 1
$$;

-- その日に有効な価格の基準
create or replace function kouji.agency_settings_on(p_date date)
returns kouji.agency_price_settings
language sql stable
set search_path = ''
as $$
  select * from kouji.agency_price_settings
   where effective_from <= p_date
   order by effective_from desc
   limit 1
$$;

-- 卸単価の承認が済んでいるか(承認ライン以上なら承認不要で true)
create or replace function kouji.agency_order_price_ok(o kouji.agency_orders)
returns boolean
language sql stable
set search_path = ''
as $$
  select o.unit_price >= o.approval_floor
      or exists (select 1 from kouji.approvals a where a.id = o.price_approval_id and a.status = '承認')
$$;

-- 代理店の未入金残高(税込。キャンセル・返金を除く)
create or replace function kouji.agency_outstanding(p_agency uuid)
returns bigint
language sql stable
set search_path = ''
as $$
  select coalesce(sum(greatest(amount_incl - paid_amount, 0)), 0)::bigint
    from kouji.agency_orders
   where agency_id = p_agency and status not in ('キャンセル', '返金')
$$;

-- 次に進む状態(通常の流れ。キャンセル・返金は別操作)
create or replace function kouji.agency_order_next_status(o kouji.agency_orders)
returns text
language sql immutable
set search_path = ''
as $$
  select case o.status
    when '発注受付'     then case when o.payment_terms = '前金' then '入金確認' else 'メーカー発注' end
    when '入金確認'     then 'メーカー発注'
    when 'メーカー発注' then '直送'
    when '直送'         then '設置完了報告'
    when '設置完了報告' then '保証登録'
    else null end
$$;

-- 状態を p_to に進められない理由(進められるなら null)。画面表示とRPCの両方で使う
create or replace function kouji.agency_order_blocker(o kouji.agency_orders, p_to text)
returns text
language plpgsql stable
set search_path = ''
as $$
declare
  v_missing int;
begin
  if p_to = '入金確認' then
    if o.status <> '発注受付' then return '発注受付の状態からのみ入金確認にできます'; end if;
    if o.paid_amount < o.amount_incl then return '入金額が税込金額に足りません(先に「入金を記録」してください)'; end if;
    return null;
  elsif p_to = 'メーカー発注' then
    if o.status = '発注受付' and o.payment_terms = '前金' then
      return '前金の代理店のため、入金確認の後でないとメーカー発注に進めません';
    end if;
    if o.status not in ('発注受付', '入金確認') then return '発注受付・入金確認の状態からのみ進めます'; end if;
    if not kouji.agency_order_price_ok(o) then
      return '卸単価が' || to_char(o.approval_floor, 'FM999,999,999') || '円未満のため、承認されるまでメーカー発注に進めません';
    end if;
    return null;
  elsif p_to = '直送' then
    if o.status <> 'メーカー発注' then return 'メーカー発注の後に進めます'; end if;
    return null;
  elsif p_to = '設置完了報告' then
    if o.status <> '直送' then return '直送の後に進めます'; end if;
    select count(*) into v_missing from kouji.agency_order_units u
     where u.order_id = o.id and (u.installed_date is null or coalesce(btrim(u.install_address), '') = '');
    if v_missing > 0 then return '設置日・設置先住所が未入力の台が' || v_missing || '台あります(「台ごとの情報」で入力)'; end if;
    return null;
  elsif p_to = '保証登録' then
    if o.status <> '設置完了報告' then return '設置完了報告の後に進めます'; end if;
    select count(*) into v_missing from kouji.agency_order_units u
     where u.order_id = o.id and coalesce(btrim(u.serial_no), '') = '';
    if v_missing > 0 then return '製造番号が未入力の台が' || v_missing || '台あります(「台ごとの情報」で入力)'; end if;
    return null;
  elsif p_to = 'キャンセル' then
    if o.status not in ('発注受付', '入金確認', 'メーカー発注') then
      return 'キャンセルできるのはメーカー発注までです(出荷後は返品・交換として個別に対応)';
    end if;
    return null;
  elsif p_to = '返金' then
    if o.status <> 'キャンセル' then return 'キャンセルした発注のみ返金を記録できます'; end if;
    if o.paid_amount <= 0 then return '入金が無いため返金は不要です'; end if;
    return null;
  end if;
  return '進められない状態です';
end
$$;

-- 発注1件を画面用のJSONにする
create or replace function kouji.agency_order_json(o kouji.agency_orders)
returns jsonb
language sql stable
set search_path = ''
as $$
  select to_jsonb(o) || jsonb_build_object(
    'agency_name', ag.name,
    'agency_code', ag.code,
    'share', coalesce(o.share_adjust, o.share_auto),
    'gross', o.quantity::bigint * (o.unit_price - o.cost_price),
    'price_ok', kouji.agency_order_price_ok(o),
    'approval', (select jsonb_build_object('id', a.id, 'status', a.status, 'comment', a.comment,
                                           'requested_at', a.requested_at, 'decided_at', a.decided_at,
                                           'days_waiting', current_date - a.requested_at::date)
                   from kouji.approvals a where a.id = o.price_approval_id),
    'next_status', kouji.agency_order_next_status(o),
    'next_blocker', case when kouji.agency_order_next_status(o) is null then null
                         else kouji.agency_order_blocker(o, kouji.agency_order_next_status(o)) end,
    'days_in_status', current_date - o.status_changed_at::date,
    'units', coalesce((select jsonb_agg(to_jsonb(u) order by u.seq)
                         from kouji.agency_order_units u where u.order_id = o.id), '[]'::jsonb),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by e.created_at)
                          from kouji.agency_order_events e where e.order_id = o.id), '[]'::jsonb)
  )
  from kouji.agencies ag where ag.id = o.agency_id
$$;

-- ---------------------------------------------------------------------
-- 店主用RPC: 代理店
-- ---------------------------------------------------------------------

-- 代理店の一覧(現在の卸単価・累計発注台数・最終発注日・未入金残高つき)
create or replace function public.kj_admin_agencies()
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
             'rep_name', r.name,
             'current_price', kouji.agency_price_on(a.id, current_date),
             'total_units', coalesce(o.units, 0),
             'last_order_date', o.last_date,
             'outstanding', kouji.agency_outstanding(a.id),
             'credit_over', a.payment_terms = '売掛' and a.credit_limit is not null
                            and kouji.agency_outstanding(a.id) > a.credit_limit)
           order by case a.status when '有効' then 0 when '審査中' then 1 when '停止' then 2 else 3 end, a.created_at desc)
    from kouji.agencies a
    left join kouji.sales_reps r on r.id = a.rep_id
    left join lateral (
      select sum(x.quantity) filter (where x.status not in ('キャンセル', '返金')) as units,
             max(x.order_date) filter (where x.status not in ('キャンセル', '返金')) as last_date
        from kouji.agency_orders x where x.agency_id = a.id
    ) o on true
  ), '[]'::jsonb);
end
$$;

-- 代理店の追加・修正
--   p = { id?, name, name_kana, representative, postal_code, address, phone, email,
--         contact_name, contact_phone, contact_email, sales_area, can_install('true'/'false'/''),
--         rep_id, payment_terms, credit_limit, status, note,
--         unit_price(新規時のみ。卸単価の初期値), allow_duplicate(電話番号の重複を承知で登録) }
--   返り値 { id, code }
create or replace function public.kj_admin_save_agency(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id      uuid := nullif(p->>'id', '')::uuid;
  v_name    text := nullif(btrim(p->>'name'), '');
  v_status  text := coalesce(nullif(p->>'status', ''), '審査中');
  v_terms   text := coalesce(nullif(p->>'payment_terms', ''), '前金');
  v_phone_n text := kouji.norm_phone(p->>'phone');
  v_price   bigint := nullif(p->>'unit_price', '')::bigint;
  v_dup     text;
  v_old     kouji.agencies;
  v_code    text;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_name is null then raise exception '会社名を入力してください' using errcode = 'P0001'; end if;
  if v_status not in ('審査中', '有効', '停止', '却下', '取引終了') then
    raise exception '状態の値が正しくありません' using errcode = 'P0001';
  end if;
  if v_terms not in ('前金', '売掛') then
    raise exception '支払条件の値が正しくありません' using errcode = 'P0001';
  end if;

  -- 電話番号の重複(二重登録の防止)
  if v_phone_n is not null and coalesce((p->>'allow_duplicate')::boolean, false) = false then
    select string_agg(a.name, '、') into v_dup
      from kouji.agencies a
     where a.phone_norm = v_phone_n and (v_id is null or a.id <> v_id);
    if v_dup is not null then
      raise exception 'DUP_PHONE' using errcode = 'P0001', detail = v_dup;
    end if;
  end if;

  if v_id is null then
    insert into kouji.agencies (name, name_kana, representative, postal_code, address, phone, phone_norm, email,
                                contact_name, contact_phone, contact_email, sales_area, can_install,
                                rep_id, payment_terms, credit_limit, status, note)
    values (v_name, nullif(btrim(p->>'name_kana'), ''), nullif(btrim(p->>'representative'), ''),
            nullif(btrim(p->>'postal_code'), ''), nullif(btrim(p->>'address'), ''),
            nullif(btrim(p->>'phone'), ''), v_phone_n, nullif(btrim(p->>'email'), ''),
            nullif(btrim(p->>'contact_name'), ''), nullif(btrim(p->>'contact_phone'), ''),
            nullif(btrim(p->>'contact_email'), ''), nullif(btrim(p->>'sales_area'), ''),
            nullif(p->>'can_install', '')::boolean,
            nullif(p->>'rep_id', '')::uuid, v_terms, nullif(p->>'credit_limit', '')::bigint,
            v_status, nullif(btrim(p->>'note'), ''))
    returning id into v_id;
    if v_price is not null then
      if v_price <= 0 then raise exception '卸単価は1円以上にしてください' using errcode = 'P0001'; end if;
      insert into kouji.agency_prices (agency_id, unit_price, effective_from, note, created_by)
      values (v_id, v_price, current_date, '登録時の卸単価', auth.uid());
    end if;
  else
    select * into v_old from kouji.agencies where id = v_id for update;
    if not found then raise exception '代理店が見つかりません' using errcode = 'P0001'; end if;
    update kouji.agencies set
      name = v_name, name_kana = nullif(btrim(p->>'name_kana'), ''),
      representative = nullif(btrim(p->>'representative'), ''),
      postal_code = nullif(btrim(p->>'postal_code'), ''), address = nullif(btrim(p->>'address'), ''),
      phone = nullif(btrim(p->>'phone'), ''), phone_norm = v_phone_n, email = nullif(btrim(p->>'email'), ''),
      contact_name = nullif(btrim(p->>'contact_name'), ''), contact_phone = nullif(btrim(p->>'contact_phone'), ''),
      contact_email = nullif(btrim(p->>'contact_email'), ''), sales_area = nullif(btrim(p->>'sales_area'), ''),
      can_install = nullif(p->>'can_install', '')::boolean,
      rep_id = nullif(p->>'rep_id', '')::uuid, payment_terms = v_terms,
      credit_limit = nullif(p->>'credit_limit', '')::bigint,
      status = v_status,
      status_changed_at = case when v_old.status is distinct from v_status then now() else status_changed_at end,
      note = nullif(btrim(p->>'note'), ''), updated_at = now()
    where id = v_id;
  end if;

  -- 初めて「有効」にした時に代理店コードを発行
  if v_status = '有効' then
    update kouji.agencies
       set code = 'A' || lpad(nextval('kouji.agency_code_seq')::text, 4, '0')
     where id = v_id and code is null;
  end if;
  select code into v_code from kouji.agencies where id = v_id;
  return jsonb_build_object('id', v_id, 'code', v_code);
end
$$;

-- 代理店の卸単価の履歴
create or replace function public.kj_admin_agency_prices(p_agency_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.effective_from desc, x.created_at desc)
    from kouji.agency_prices x where x.agency_id = p_agency_id
  ), '[]'::jsonb);
end
$$;

-- 卸単価の変更(適用開始日つきで履歴に追加。過去の発注は変わらない)
create or replace function public.kj_admin_set_agency_price(p_agency_id uuid, p_unit_price bigint,
                                                            p_effective_from date, p_note text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_unit_price is null or p_unit_price <= 0 then
    raise exception '卸単価を入力してください' using errcode = 'P0001';
  end if;
  if not exists (select 1 from kouji.agencies where id = p_agency_id) then
    raise exception '代理店が見つかりません' using errcode = 'P0001';
  end if;
  insert into kouji.agency_prices (agency_id, unit_price, effective_from, note, created_by)
  values (p_agency_id, p_unit_price, coalesce(p_effective_from, current_date), nullif(btrim(p_note), ''), auth.uid());
end
$$;

-- ---------------------------------------------------------------------
-- 店主用RPC: 発注
-- ---------------------------------------------------------------------

-- 発注の一覧(台ごとの情報・承認・次の状態と進めない理由つき)
create or replace function public.kj_admin_agency_orders()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(kouji.agency_order_json(o) order by o.order_date desc, o.created_at desc)
    from kouji.agency_orders o
  ), '[]'::jsonb);
end
$$;

-- 発注の登録・修正
--   新規 p = { agency_id, quantity, unit_price?(空なら代理店の現在の卸単価), order_date?, note? }
--   修正 p = { id, order_date?, note?, unit_price?(発注受付・入金確認の間だけ変更可) }
--   ※ 台数は登録後に変えられない(台ごとの行を削除できないため)。変える場合はキャンセルして登録し直す
--   返り値 { id, order_no, needs_approval, warnings[] }
create or replace function public.kj_admin_save_agency_order(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id       uuid := nullif(p->>'id', '')::uuid;
  v_date     date := coalesce(nullif(p->>'order_date', '')::date, current_date);
  v_qty      int  := nullif(p->>'quantity', '')::int;
  v_price    bigint := nullif(p->>'unit_price', '')::bigint;
  v_ag       kouji.agencies;
  v_set      kouji.agency_price_settings;
  v_rep_name text;
  v_no       text;
  v_o        kouji.agency_orders;
  v_appr     uuid;
  v_warn     text[] := '{}';
  v_out      bigint;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if v_id is null then
    -- 新規
    select * into v_ag from kouji.agencies where id = nullif(p->>'agency_id', '')::uuid;
    if not found then raise exception '代理店を選んでください' using errcode = 'P0001'; end if;
    if v_ag.status <> '有効' then
      raise exception '状態が「有効」の代理店だけ発注を登録できます(現在: %)', v_ag.status using errcode = 'P0001';
    end if;
    if v_qty is null or v_qty < 1 or v_qty > 999 then
      raise exception '台数は1〜999で入力してください' using errcode = 'P0001';
    end if;
    v_price := coalesce(v_price, kouji.agency_price_on(v_ag.id, v_date));
    if v_price is null or v_price <= 0 then
      raise exception '卸単価が決まっていません(代理店の卸単価を登録するか、発注に入力してください)' using errcode = 'P0001';
    end if;
    v_set := kouji.agency_settings_on(v_date);
    if v_set.id is null then
      raise exception '価格の基準(kouji.agency_price_settings)が登録されていません' using errcode = 'P0001';
    end if;
    select name into v_rep_name from kouji.sales_reps where id = v_ag.rep_id;

    select to_char(v_date, 'YYYYMMDD') || '-' ||
           lpad((coalesce(max(nullif(split_part(order_no, '-', 2), '')::int), 0) + 1)::text, 2, '0')
      into v_no
      from kouji.agency_orders where order_no like to_char(v_date, 'YYYYMMDD') || '-%';

    insert into kouji.agency_orders (order_no, agency_id, order_date, quantity, unit_price, base_price, cost_price,
                                     approval_floor, rep_id, rep_name, payment_terms, credit_limit, note)
    values (v_no, v_ag.id, v_date, v_qty, v_price, v_set.base_price, v_set.cost_price,
            v_set.approval_floor, v_ag.rep_id, v_rep_name, v_ag.payment_terms, v_ag.credit_limit,
            nullif(btrim(p->>'note'), ''))
    returning * into v_o;

    insert into kouji.agency_order_units (order_id, seq)
    select v_o.id, g from generate_series(1, v_qty) g;

    insert into kouji.agency_order_events (order_id, from_status, to_status, event_date, created_by)
    values (v_o.id, null, '発注受付', v_date, auth.uid());
  else
    -- 修正
    select * into v_o from kouji.agency_orders where id = v_id for update;
    if not found then raise exception '発注が見つかりません' using errcode = 'P0001'; end if;
    if v_o.status in ('キャンセル', '返金') then
      raise exception 'キャンセルした発注は修正できません' using errcode = 'P0001';
    end if;
    if v_price is not null and v_price <> v_o.unit_price then
      if v_o.status not in ('発注受付', '入金確認') then
        raise exception '卸単価はメーカー発注の前までしか変えられません' using errcode = 'P0001';
      end if;
      if v_price <= 0 then raise exception '卸単価は1円以上にしてください' using errcode = 'P0001'; end if;
      -- 単価が変わったら、前の承認申請は取下げ(承認済みでも新しい単価には効かない)
      update kouji.approvals set status = '取下げ', decided_at = now(), decided_by = auth.uid(),
                                 comment = coalesce(comment || ' / ', '') || '卸単価の変更により取下げ'
       where id = v_o.price_approval_id and status = '申請中';
      update kouji.agency_orders set unit_price = v_price, price_approval_id = null where id = v_id;
    end if;
    update kouji.agency_orders set
      order_date = coalesce(nullif(p->>'order_date', '')::date, order_date),
      note = case when p ? 'note' then nullif(btrim(p->>'note'), '') else note end,
      updated_at = now()
    where id = v_id
    returning * into v_o;
  end if;

  -- 卸単価が承認ライン未満なら承認申請を作る(未作成のときだけ)
  if v_o.unit_price < v_o.approval_floor and v_o.price_approval_id is null then
    insert into kouji.approvals (target_type, target_id, kind, detail, requested_rep_id, requested_by)
    values ('agency_order', v_o.id::text, '卸単価100万円割れ',
            jsonb_build_object('order_no', v_o.order_no, 'unit_price', v_o.unit_price,
                               'quantity', v_o.quantity, 'approval_floor', v_o.approval_floor),
            v_o.rep_id, auth.uid())
    returning id into v_appr;
    update kouji.agency_orders set price_approval_id = v_appr where id = v_o.id returning * into v_o;
  end if;

  -- 売掛の与信枠チェック(止めずに警告だけ)
  if v_o.payment_terms = '売掛' and v_o.credit_limit is not null then
    v_out := kouji.agency_outstanding(v_o.agency_id);
    if v_out > v_o.credit_limit then
      v_warn := v_warn || ('未入金残高(税込)が与信枠を超えています: ' || to_char(v_out, 'FM999,999,999,999') ||
                           '円 / 与信枠 ' || to_char(v_o.credit_limit, 'FM999,999,999,999') || '円');
    end if;
  end if;

  return jsonb_build_object('id', v_o.id, 'order_no', v_o.order_no,
                            'needs_approval', not kouji.agency_order_price_ok(v_o),
                            'warnings', to_jsonb(v_warn));
end
$$;

-- 入金の記録(入金済みの合計額で入れる。一部入金にも対応)
create or replace function public.kj_admin_record_agency_payment(p_order_id uuid, p_paid_amount bigint, p_paid_date date)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_paid_amount is null or p_paid_amount < 0 then
    raise exception '入金額を入力してください' using errcode = 'P0001';
  end if;
  if p_paid_amount > 0 and p_paid_date is null then
    raise exception '入金日を入力してください' using errcode = 'P0001';
  end if;
  update kouji.agency_orders
     set paid_amount = p_paid_amount, paid_date = p_paid_date, updated_at = now()
   where id = p_order_id and status <> '返金';
  if not found then raise exception 'この発注には入金を記録できません' using errcode = 'P0001'; end if;
  insert into kouji.agency_order_events (order_id, from_status, to_status, event_date, note, created_by)
  select id, status, status, p_paid_date, '入金記録: 合計 ' || to_char(p_paid_amount, 'FM999,999,999,999') || '円', auth.uid()
    from kouji.agency_orders where id = p_order_id;
end
$$;

-- 状態を進める・キャンセル・返金
--   p = { id, to, date?(その段階の日付。省略で今日), reason?(キャンセル理由・メモ), refund_amount?(返金時) }
create or replace function public.kj_admin_advance_agency_order(p jsonb)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id     uuid := nullif(p->>'id', '')::uuid;
  v_to     text := p->>'to';
  v_date   date := coalesce(nullif(p->>'date', '')::date, current_date);
  v_reason text := nullif(btrim(p->>'reason'), '');
  v_refund bigint := nullif(p->>'refund_amount', '')::bigint;
  v_o      kouji.agency_orders;
  v_block  text;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select * into v_o from kouji.agency_orders where id = v_id for update;
  if not found then raise exception '発注が見つかりません' using errcode = 'P0001'; end if;

  v_block := kouji.agency_order_blocker(v_o, v_to);
  if v_block is not null then raise exception '%', v_block using errcode = 'P0001'; end if;
  if v_to = 'キャンセル' and v_reason is null then
    raise exception 'キャンセルの理由を入力してください' using errcode = 'P0001';
  end if;
  if v_to = '返金' and (v_refund is null or v_refund <= 0 or v_refund > v_o.paid_amount) then
    raise exception '返金額は1円以上、入金額以下で入力してください' using errcode = 'P0001';
  end if;

  update kouji.agency_orders set
    status = v_to, status_changed_at = now(), updated_at = now(),
    maker_order_date      = case when v_to = 'メーカー発注' then v_date else maker_order_date end,
    shipped_date          = case when v_to = '直送' then v_date else shipped_date end,
    installed_report_date = case when v_to = '設置完了報告' then v_date else installed_report_date end,
    warranty_date         = case when v_to = '保証登録' then v_date else warranty_date end,
    canceled_date         = case when v_to = 'キャンセル' then v_date else canceled_date end,
    cancel_reason         = case when v_to = 'キャンセル' then v_reason else cancel_reason end,
    refund_amount         = case when v_to = '返金' then v_refund else refund_amount end,
    refunded_date         = case when v_to = '返金' then v_date else refunded_date end
  where id = v_id;

  -- キャンセルしたら、承認申請中のものは取下げ
  if v_to = 'キャンセル' then
    update kouji.approvals set status = '取下げ', decided_at = now(), decided_by = auth.uid(),
                               comment = coalesce(comment || ' / ', '') || '発注キャンセルにより取下げ'
     where id = v_o.price_approval_id and status = '申請中';
  end if;

  insert into kouji.agency_order_events (order_id, from_status, to_status, event_date, note, created_by)
  values (v_id, v_o.status, v_to, v_date, v_reason, auth.uid());
end
$$;

-- 取り分の手動調整(p_adjust を null にすると自動計算に戻る)
create or replace function public.kj_admin_set_agency_order_share(p_order_id uuid, p_adjust bigint, p_note text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_adjust is not null and p_adjust < 0 then
    raise exception '取り分は0円以上で入力してください' using errcode = 'P0001';
  end if;
  update kouji.agency_orders
     set share_adjust = p_adjust, share_note = nullif(btrim(p_note), ''), updated_at = now()
   where id = p_order_id;
  if not found then raise exception '発注が見つかりません' using errcode = 'P0001'; end if;
end
$$;

-- 台ごとの情報の保存
--   p = { id, serial_no, install_name, install_address, install_phone, construction_type,
--         installed_date, project_id, note }
create or replace function public.kj_admin_save_agency_order_unit(p jsonb)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id     uuid := nullif(p->>'id', '')::uuid;
  v_type   text := nullif(p->>'construction_type', '');
  v_status text;
  v_pid    text := nullif(p->>'project_id', '');
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select o.status into v_status
    from kouji.agency_order_units u join kouji.agency_orders o on o.id = u.order_id
   where u.id = v_id;
  if v_status is null then raise exception '対象の台が見つかりません' using errcode = 'P0001'; end if;
  if v_status in ('キャンセル', '返金') then
    raise exception 'キャンセルした発注は修正できません' using errcode = 'P0001';
  end if;
  if v_type is not null and v_type not in ('代理店施工', 'メディコム手配') then
    raise exception '施工区分の値が正しくありません' using errcode = 'P0001';
  end if;
  if v_pid is not null and not exists (select 1 from kouji.projects pr where pr.id::text = v_pid) then
    raise exception '施工案件が見つかりません' using errcode = 'P0001';
  end if;
  update kouji.agency_order_units set
    serial_no            = nullif(btrim(p->>'serial_no'), ''),
    install_name         = nullif(btrim(p->>'install_name'), ''),
    install_address      = nullif(btrim(p->>'install_address'), ''),
    install_address_norm = kouji.norm_address(p->>'install_address'),
    install_phone        = nullif(btrim(p->>'install_phone'), ''),
    install_phone_norm   = kouji.norm_phone(p->>'install_phone'),
    construction_type    = v_type,
    installed_date       = nullif(p->>'installed_date', '')::date,
    project_id           = (select pr.id from kouji.projects pr where pr.id::text = v_pid),
    note                 = nullif(btrim(p->>'note'), ''),
    updated_at           = now()
  where id = v_id;
end
$$;

-- 実行権限: ログインした人だけ(中で店主かを確認する)
revoke all on function public.kj_admin_agencies()                                   from public, anon;
revoke all on function public.kj_admin_save_agency(jsonb)                           from public, anon;
revoke all on function public.kj_admin_agency_prices(uuid)                          from public, anon;
revoke all on function public.kj_admin_set_agency_price(uuid, bigint, date, text)   from public, anon;
revoke all on function public.kj_admin_agency_orders()                              from public, anon;
revoke all on function public.kj_admin_save_agency_order(jsonb)                     from public, anon;
revoke all on function public.kj_admin_record_agency_payment(uuid, bigint, date)    from public, anon;
revoke all on function public.kj_admin_advance_agency_order(jsonb)                  from public, anon;
revoke all on function public.kj_admin_set_agency_order_share(uuid, bigint, text)   from public, anon;
revoke all on function public.kj_admin_save_agency_order_unit(jsonb)                from public, anon;
grant execute on function public.kj_admin_agencies()                                 to authenticated;
grant execute on function public.kj_admin_save_agency(jsonb)                         to authenticated;
grant execute on function public.kj_admin_agency_prices(uuid)                        to authenticated;
grant execute on function public.kj_admin_set_agency_price(uuid, bigint, date, text) to authenticated;
grant execute on function public.kj_admin_agency_orders()                            to authenticated;
grant execute on function public.kj_admin_save_agency_order(jsonb)                   to authenticated;
grant execute on function public.kj_admin_record_agency_payment(uuid, bigint, date)  to authenticated;
grant execute on function public.kj_admin_advance_agency_order(jsonb)                to authenticated;
grant execute on function public.kj_admin_set_agency_order_share(uuid, bigint, text) to authenticated;
grant execute on function public.kj_admin_save_agency_order_unit(jsonb)              to authenticated;

commit;
