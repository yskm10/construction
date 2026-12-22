-- =====================================================================
-- 009_simulator.sql  自社版シミュレーション(sim.html)
--
-- 背景: メーカーのシミュレーションサイトは社員を追加すると全員分が共有されてしまうため、自社用を作る。
-- 森さんの決定(2026-12-22)
--   ・削減率はオーナーだけが変更できる。代理店は変更できない(代理店には計算に必要な値だけ返す)
--   ・電気料金の上昇率シナリオは 0% / 3% / 5%(直近15年の高騰率3.1% の話に基づき、従来の2.5% を3% に)
--   ・計算は対称前提(導入前・導入後とも同じ上昇率で上がる)。購入価格と回収年数を出す
--   ・代理店は自分の分だけ見える。オーナーは全代理店分が見える(代理店の動きの把握のため)
--
-- 追加するもの
--   ・kouji.sim_settings   計算の設定(1行): 削減率・上昇率シナリオ
--   ・kouji.simulations    保存したシミュレーション(論理削除 deleted_at)
--   ・代理店用RPC  kj_agency_sims / sim / save_sim / delete_sim
--   ・オーナー用RPC kj_admin_sims / sim / save_sim / delete_sim / sim_settings / save_sim_settings
--
-- 計算(kouji.sim_calc。保存時に必ずサーバー側で計算し直す。画面から送られた計算結果・削減率は使わない)
--   月ごと   導入後 = round(導入前 × (1 − 削減率))、削減額 = 導入前 − 導入後
--   初年度   削減額 S = 12か月の削減額の合計、削減率(実績) = S ÷ 導入前の年額
--   n年累計  r>0: S × ((1+r)^n − 1) ÷ r / r=0: S × n     (n = 15, 20)
--   正味     n年累計 − 購入価格
--   回収年数 r>0: ln(1 + r × 購入価格 ÷ S) ÷ ln(1 + r) / r=0: 購入価格 ÷ S (小数1桁、S≦0 は null)
--   ※ sim.html の calc() も同じ式(保存前の試算表示用)。式を変えるときは両方を直すこと
--
-- 方針(001〜008 と同じ)
--   ・データは kouji スキーマ(API非公開)。ブラウザからは public.kj_* 関数だけを通る
--   ・代理店用は毎回トークンを確かめる(kouji.agency_auth。シミュレーションは代理店権限・施工店権限に関係なく使える。
--     agency.html のホームでシミュレーションのカードを常に出しているのに合わせた)
--   ・オーナー用はすべて最初に public.is_owner() を確認し、違えば 42501
--   ・このDBは DELETE を含む変更が取り消されるため、削除は deleted_at で管理する
--
-- 前提: 001〜007 を実行済み(kouji.agencies / kouji.leads / kouji.agency_auth を使う)。008 とは独立。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 計算の設定(1行だけ)
-- ---------------------------------------------------------------------
create table if not exists kouji.sim_settings (
  id              boolean primary key default true check (id),        -- 1行に限る
  reduction_rate  numeric(5, 4) not null default 0.35
                    check (reduction_rate > 0 and reduction_rate < 1),
  scenario_rates  numeric(5, 4)[] not null default '{0,0.03,0.05}'
                    check (cardinality(scenario_rates) between 1 and 5
                           and array_position(scenario_rates, null) is null
                           and 0 <= all (scenario_rates) and 0.2 >= all (scenario_rates)),
  updated_at      timestamptz not null default now(),
  updated_by      uuid                                                -- 変更したオーナー(auth.uid())
);
comment on table kouji.sim_settings is 'シミュレーションの設定(削減率・電気料金の上昇率シナリオ)。オーナーだけが変更できる';
insert into kouji.sim_settings (id) values (true) on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 2. シミュレーション
-- ---------------------------------------------------------------------
create table if not exists kouji.simulations (
  id                       uuid primary key default gen_random_uuid(),   -- 新規は画面が作ったIDで保存(二重送信しても1件)
  channel                  text not null check (channel in ('代理店', '店主')),
  agency_id                uuid references kouji.agencies(id),           -- 代理店が作ったとき
  owner_user_id            uuid,                                         -- オーナーが作ったとき auth.uid()
  lead_id                  uuid references kouji.leads(id),              -- 商談との紐付け(任意)
  customer_name            text not null check (btrim(customer_name) <> '' and char_length(customer_name) <= 100),
  area                     text not null check (area in ('北海道', '東北', '東京', '中部', '北陸', '関西', '中国', '四国', '九州')),
  contract_capacity        int not null check (contract_capacity in (10, 15, 20, 30, 40, 50, 60)),   -- アンペア
  plan                     text not null check (plan in ('GL', 'GH')),
  units                    int not null check (units between 1 and 99),
  purchase_price           bigint not null check (purchase_price between 1 and 999999999),       -- 円(合計)
  base_month               smallint not null check (base_month between 1 and 12),
  base_fee                 bigint not null check (base_fee between 1 and 9999999),                -- 円
  base_kwh                 numeric(9, 1) check (base_kwh is null or (base_kwh >= 0 and base_kwh <= 99999)),
  monthly                  jsonb not null,             -- [{m:1..12, fee:円, kwh:kWh|null, est:推計か}] 12件(1月→12月)
  reduction_rate_snapshot  numeric(5, 4) not null,     -- 保存した時点の削減率
  scenario_snapshot        jsonb not null,             -- 保存した時点の上昇率シナリオ [0, 0.03, 0.05]
  result                   jsonb not null,             -- kouji.sim_calc の結果
  note                     text check (note is null or char_length(note) <= 1000),
  created_at               timestamptz not null default now(),
  updated_at               timestamptz,
  deleted_at               timestamptz,                -- 論理削除
  check ((channel = '代理店') = (agency_id is not null))
);
comment on table kouji.simulations is 'シミュレーション(sim.html)。代理店は自分の分だけ、オーナーは全件を見られる。削除は deleted_at';
create index if not exists simulations_agency_idx on kouji.simulations (agency_id, created_at desc) where deleted_at is null;
create index if not exists simulations_created_idx on kouji.simulations (created_at desc) where deleted_at is null;

alter table kouji.sim_settings enable row level security;
alter table kouji.simulations  enable row level security;
revoke all on kouji.sim_settings, kouji.simulations from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. 内部用の関数(kouji スキーマ。ブラウザからは呼べない)
-- ---------------------------------------------------------------------

-- 数値の入力チェック(文字・範囲外は P0001 で日本語のメッセージ)
create or replace function kouji.sim_num(p_val text, p_label text, p_min numeric, p_max numeric, p_required boolean)
returns numeric
language plpgsql immutable
set search_path = ''
as $$
declare
  v numeric;
begin
  if p_val is null or btrim(p_val) = '' then
    if p_required then raise exception '%を入力してください', p_label using errcode = 'P0001'; end if;
    return null;
  end if;
  begin
    v := btrim(p_val)::numeric;
  exception when others then
    raise exception '%は数字で入力してください', p_label using errcode = 'P0001';
  end;
  if v = 'NaN'::numeric or v < p_min or v > p_max then
    raise exception '%は % 〜 % の範囲で入力してください', p_label, p_min, p_max using errcode = 'P0001';
  end if;
  return v;
end
$$;

-- 計算(上の「計算」の式。sim.html の calc() と同じ)
create or replace function kouji.sim_calc(p_monthly jsonb, p_price bigint, p_rate numeric, p_scen numeric[])
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  e        jsonb;
  b        bigint;
  a        bigint;
  v_before bigint := 0;
  v_after  bigint := 0;
  v_s      bigint;
  v_months jsonb := '[]'::jsonb;
  v_sc     jsonb := '[]'::jsonb;
  r        numeric;
  c15      bigint;
  c20      bigint;
  pb       numeric;
begin
  for e in select x from jsonb_array_elements(p_monthly) x order by (x->>'m')::int loop
    b := (e->>'fee')::bigint;
    a := round(b * (1 - p_rate));
    v_before := v_before + b;
    v_after  := v_after + a;
    v_months := v_months || jsonb_build_array(jsonb_build_object('m', (e->>'m')::int, 'before', b, 'after', a, 'saving', b - a));
  end loop;
  v_s := v_before - v_after;
  foreach r in array p_scen loop
    if r = 0 then
      c15 := v_s * 15;
      c20 := v_s * 20;
      pb  := case when v_s > 0 then p_price::numeric / v_s end;
    else
      c15 := round(v_s * (power(1 + r, 15) - 1) / r);
      c20 := round(v_s * (power(1 + r, 20) - 1) / r);
      pb  := case when v_s > 0 then ln(1 + r * p_price / v_s) / ln(1 + r) end;
    end if;
    v_sc := v_sc || jsonb_build_array(jsonb_build_object(
      'rate', r, 'cum15', c15, 'cum20', c20, 'net15', c15 - p_price, 'net20', c20 - p_price,
      'payback_years', round(pb, 1)));
  end loop;
  return jsonb_build_object(
    'before_year', v_before, 'after_year', v_after, 'saving_year', v_s,
    'saving_rate', case when v_before > 0 then round(v_s::numeric / v_before, 4) end,
    'reduction_rate', p_rate, 'purchase_price', p_price,
    'months', v_months, 'scenarios', v_sc);
end
$$;

-- 画面に返す1件(オーナーのアカウントIDは返さない)
create or replace function kouji.sim_json(s kouji.simulations)
returns jsonb
language sql stable
set search_path = ''
as $$
  select (to_jsonb(s) - 'owner_user_id' - 'deleted_at')
         || jsonb_build_object('lead_no', (select l.lead_no from kouji.leads l where l.id = s.lead_id))
$$;

-- 一覧用(月別・計算の内訳は省く)
create or replace function kouji.sim_summary(s kouji.simulations)
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', s.id, 'channel', s.channel, 'agency_id', s.agency_id, 'lead_id', s.lead_id,
    'lead_no', (select l.lead_no from kouji.leads l where l.id = s.lead_id),
    'customer_name', s.customer_name, 'area', s.area, 'plan', s.plan, 'units', s.units,
    'purchase_price', s.purchase_price, 'reduction_rate_snapshot', s.reduction_rate_snapshot,
    'saving_year', s.result->'saving_year', 'before_year', s.result->'before_year',
    'scenarios', s.result->'scenarios',
    'created_at', s.created_at, 'updated_at', s.updated_at)
$$;

-- 保存(新規・修正の共通)。p_channel='代理店' は p_agency の分だけ、'店主' はオーナーの分だけ修正できる
--   p = { id?, lead_id?, customer_name, area, contract_capacity, plan, units, purchase_price,
--         base_month, base_fee, base_kwh?, monthly:[{m, fee, kwh?, est}] ×12, note? }
--   画面から result・削減率・シナリオが送られても使わない(設定の今の値で計算し直す)
create or replace function kouji.sim_save(p jsonb, p_channel text, p_agency uuid)
returns kouji.simulations
language plpgsql
set search_path = ''
as $$
declare
  st      kouji.sim_settings;
  cur     kouji.simulations;
  s       kouji.simulations;
  v_id    uuid;
  v_lead  uuid;
  v_name  text;
  v_month jsonb := '[]'::jsonb;
  e       jsonb;
  i       int;
  v_fee   numeric;
  v_kwh   numeric;
begin
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception '入力内容を読み取れませんでした' using errcode = 'P0001';
  end if;
  select * into st from kouji.sim_settings where id;
  if st.id is null then
    raise exception 'シミュレーションの設定がありません。メディコムにご連絡ください' using errcode = 'P0001';
  end if;

  -- ID(新規は画面が作ったID。既にあれば修正。他の人の分なら「見つからない」)
  begin
    v_id := nullif(btrim(coalesce(p->>'id', '')), '')::uuid;
    v_lead := nullif(btrim(coalesce(p->>'lead_id', '')), '')::uuid;
  exception when others then
    raise exception '入力内容を読み取れませんでした' using errcode = 'P0001';
  end;
  if v_id is not null then
    select * into cur from kouji.simulations where id = v_id for update;
    if cur.id is not null and (cur.deleted_at is not null or cur.channel <> p_channel
                               or (p_channel = '代理店' and cur.agency_id is distinct from p_agency)) then
      raise exception 'このシミュレーションは見つかりませんでした' using errcode = 'P0002';
    end if;
  end if;
  if v_lead is not null and not exists (
       select 1 from kouji.leads l where l.id = v_lead and (p_channel = '店主' or l.agency_id = p_agency)) then
    raise exception '紐付ける商談が見つかりませんでした' using errcode = 'P0002';
  end if;

  v_name := btrim(coalesce(p->>'customer_name', ''));
  if v_name = '' then raise exception 'お客様氏名を入力してください' using errcode = 'P0001'; end if;
  if char_length(v_name) > 100 then raise exception 'お客様氏名は100文字までです' using errcode = 'P0001'; end if;
  if coalesce(p->>'area', '') not in ('北海道', '東北', '東京', '中部', '北陸', '関西', '中国', '四国', '九州') then
    raise exception 'エリアを選んでください' using errcode = 'P0001';
  end if;
  if coalesce(p->>'contract_capacity', '') not in ('10', '15', '20', '30', '40', '50', '60') then
    raise exception '契約容量を選んでください' using errcode = 'P0001';
  end if;
  if coalesce(p->>'plan', '') not in ('GL', 'GH') then
    raise exception 'プランを選んでください' using errcode = 'P0001';
  end if;
  if char_length(coalesce(p->>'note', '')) > 1000 then raise exception 'メモは1000文字までです' using errcode = 'P0001'; end if;

  -- 月別(12か月そろっていること)
  if jsonb_typeof(p->'monthly') <> 'array' or jsonb_array_length(p->'monthly') <> 12 then
    raise exception '月別の料金を12か月分入力してください' using errcode = 'P0001';
  end if;
  for i in 1..12 loop
    e := null;
    select x into e from jsonb_array_elements(p->'monthly') x
     where jsonb_typeof(x) = 'object' and x->>'m' = i::text limit 1;
    if e is null then raise exception '月別の料金を12か月分入力してください' using errcode = 'P0001'; end if;
    v_fee := round(kouji.sim_num(e->>'fee', i || '月の電気料金', 0, 9999999, true));
    v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, false), 1);
    v_month := v_month || jsonb_build_array(jsonb_build_object(
      'm', i, 'fee', v_fee::bigint, 'kwh', v_kwh, 'est', coalesce(e->>'est', '') = 'true'));
  end loop;
  if (select sum((x->>'fee')::bigint) from jsonb_array_elements(v_month) x) <= 0 then
    raise exception '電気料金を入力してください' using errcode = 'P0001';
  end if;

  s.channel           := p_channel;
  s.agency_id         := case when p_channel = '代理店' then p_agency end;
  s.owner_user_id     := case when p_channel = '店主' then coalesce(cur.owner_user_id, auth.uid()) end;
  s.lead_id           := v_lead;
  s.customer_name     := v_name;
  s.area              := p->>'area';
  s.contract_capacity := (p->>'contract_capacity')::int;
  s.plan              := p->>'plan';
  s.units             := kouji.sim_num(p->>'units', '台数', 1, 99, true)::int;
  s.purchase_price    := round(kouji.sim_num(p->>'purchase_price', '購入価格', 1, 999999999, true))::bigint;
  s.base_month        := kouji.sim_num(p->>'base_month', '基準月', 1, 12, true)::smallint;
  s.base_fee          := round(kouji.sim_num(p->>'base_fee', '基準月の電気料金', 1, 9999999, true))::bigint;
  s.base_kwh          := round(kouji.sim_num(p->>'base_kwh', '基準月の使用量', 0, 99999, false), 1);
  s.monthly           := v_month;
  s.reduction_rate_snapshot := st.reduction_rate;
  s.scenario_snapshot := to_jsonb(st.scenario_rates);
  s.result            := kouji.sim_calc(v_month, s.purchase_price, st.reduction_rate, st.scenario_rates);
  s.note              := nullif(btrim(coalesce(p->>'note', '')), '');

  if cur.id is not null then
    update kouji.simulations set
      lead_id = s.lead_id, customer_name = s.customer_name, area = s.area, contract_capacity = s.contract_capacity,
      plan = s.plan, units = s.units, purchase_price = s.purchase_price, base_month = s.base_month,
      base_fee = s.base_fee, base_kwh = s.base_kwh, monthly = s.monthly,
      reduction_rate_snapshot = s.reduction_rate_snapshot, scenario_snapshot = s.scenario_snapshot,
      result = s.result, note = s.note, updated_at = now()
     where id = cur.id
    returning * into s;
  else
    if p_channel = '代理店' and (select count(*) from kouji.simulations
                                  where agency_id = p_agency and created_at > now() - interval '1 day') >= 200 then
      raise exception '1日に作成できるシミュレーションは200件までです。明日またお試しください' using errcode = '54000';
    end if;
    insert into kouji.simulations (id, channel, agency_id, owner_user_id, lead_id, customer_name, area, contract_capacity,
                                   plan, units, purchase_price, base_month, base_fee, base_kwh, monthly,
                                   reduction_rate_snapshot, scenario_snapshot, result, note)
    values (coalesce(v_id, gen_random_uuid()), s.channel, s.agency_id, s.owner_user_id, s.lead_id, s.customer_name, s.area,
            s.contract_capacity, s.plan, s.units, s.purchase_price, s.base_month, s.base_fee, s.base_kwh, s.monthly,
            s.reduction_rate_snapshot, s.scenario_snapshot, s.result, s.note)
    on conflict (id) do nothing
    returning * into s;
    -- 同じIDの保存が同時に2回届いた(二重送信)ときは、先に保存された方を返す
    if s.id is null then
      select * into s from kouji.simulations x
       where x.id = v_id and x.deleted_at is null and x.channel = p_channel
         and (p_channel = '店主' or x.agency_id = p_agency);
      if s.id is null then raise exception 'このシミュレーションは見つかりませんでした' using errcode = 'P0002'; end if;
    end if;
  end if;
  return s;
end
$$;

-- 代理店に返す設定(計算に必要な値だけ)
create or replace function kouji.sim_settings_public()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('reduction_rate', st.reduction_rate, 'scenario_rates', to_jsonb(st.scenario_rates))
    from kouji.sim_settings st where st.id
$$;

-- ---------------------------------------------------------------------
-- 4. 代理店用RPC(anon で呼ぶ。中でトークンを確かめる)
-- ---------------------------------------------------------------------

-- 自分の代理店のシミュレーション一覧。返り値 { agency_name, settings:{reduction_rate, scenario_rates}, sims:[...] }
create or replace function public.kj_agency_sims(p_token text)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  return jsonb_build_object('agency_name', a.name, 'settings', kouji.sim_settings_public(),
    'sims', coalesce((select jsonb_agg(kouji.sim_summary(s) order by s.created_at desc)
                        from kouji.simulations s where s.agency_id = a.id and s.deleted_at is null), '[]'::jsonb));
end
$$;

-- 1件(自分の分だけ)。返り値 { agency_name, settings, sim }
create or replace function public.kj_agency_sim(p_token text, p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  s kouji.simulations;
begin
  a := kouji.agency_auth(p_token);
  select * into s from kouji.simulations where id = p_id and agency_id = a.id and deleted_at is null;
  if s.id is null then raise exception 'このシミュレーションは見つかりませんでした' using errcode = 'P0002'; end if;
  return jsonb_build_object('agency_name', a.name, 'settings', kouji.sim_settings_public(), 'sim', kouji.sim_json(s));
end
$$;

-- 保存(新規・修正)。返り値 { sim }(サーバーで計算し直した結果つき)
create or replace function public.kj_agency_save_sim(p_token text, p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  return jsonb_build_object('sim', kouji.sim_json(kouji.sim_save(p, '代理店', a.id)));
end
$$;

-- 削除(論理削除。自分の分だけ)
create or replace function public.kj_agency_delete_sim(p_token text, p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  update kouji.simulations set deleted_at = now() where id = p_id and agency_id = a.id and deleted_at is null;
  if not found then raise exception 'このシミュレーションは見つかりませんでした' using errcode = 'P0002'; end if;
  return jsonb_build_object('ok', true);
end
$$;

-- ---------------------------------------------------------------------
-- 5. オーナー用RPC(最初に is_owner() を確認)
-- ---------------------------------------------------------------------

-- 全件(代理店名つき)。返り値 { settings:{…, updated_at}, sims:[… agency_name, agency_code] }
create or replace function public.kj_admin_sims()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return jsonb_build_object(
    'settings', (select to_jsonb(st) - 'id' - 'updated_by' from kouji.sim_settings st where st.id),
    'sims', coalesce((select jsonb_agg(kouji.sim_summary(s) || jsonb_build_object('agency_name', ag.name, 'agency_code', ag.code)
                                       order by s.created_at desc)
                        from kouji.simulations s left join kouji.agencies ag on ag.id = s.agency_id
                       where s.deleted_at is null), '[]'::jsonb));
end
$$;

-- 1件(全代理店分を見られる)。返り値 { settings, sim(agency_name つき) }
create or replace function public.kj_admin_sim(p_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  s kouji.simulations;
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into s from kouji.simulations where id = p_id and deleted_at is null;
  if s.id is null then raise exception 'このシミュレーションは見つかりませんでした' using errcode = 'P0002'; end if;
  return jsonb_build_object(
    'settings', (select to_jsonb(st) - 'id' - 'updated_by' from kouji.sim_settings st where st.id),
    'sim', kouji.sim_json(s) || jsonb_build_object(
      'agency_name', (select ag.name from kouji.agencies ag where ag.id = s.agency_id),
      'agency_code', (select ag.code from kouji.agencies ag where ag.id = s.agency_id)));
end
$$;

-- オーナー自身のシミュレーションの保存(channel='店主'、agency_id は null)。代理店の分は修正できない(複製して使う)
create or replace function public.kj_admin_save_sim(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return jsonb_build_object('sim', kouji.sim_json(kouji.sim_save(p, '店主', null)));
end
$$;

-- オーナー自身の分の削除(論理削除)
create or replace function public.kj_admin_delete_sim(p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  update kouji.simulations set deleted_at = now() where id = p_id and channel = '店主' and deleted_at is null;
  if not found then raise exception 'このシミュレーションは見つかりませんでした(代理店の分は削除できません)' using errcode = 'P0002'; end if;
  return jsonb_build_object('ok', true);
end
$$;

-- 設定の取得
create or replace function public.kj_admin_sim_settings()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return (select to_jsonb(st) - 'id' - 'updated_by' from kouji.sim_settings st where st.id);
end
$$;

-- 設定の保存(オーナーだけ)。削減率 0〜1 未満(例 0.35)、シナリオ 1〜5個・各 0〜0.2(例 {0,0.03,0.05})
--   保存済みのシミュレーションは保存した時点の値(snapshot)のまま。次に保存し直したときに新しい値で計算される
create or replace function public.kj_admin_save_sim_settings(p_reduction_rate numeric, p_scenario_rates numeric[])
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v numeric[];
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_reduction_rate is null or p_reduction_rate <= 0 or p_reduction_rate >= 1 then
    raise exception '削減率は 0%% より大きく 100%% 未満で入力してください' using errcode = 'P0001';
  end if;
  if p_scenario_rates is null or cardinality(p_scenario_rates) not between 1 and 5
     or array_position(p_scenario_rates, null) is not null
     or not (0 <= all (p_scenario_rates) and 0.2 >= all (p_scenario_rates)) then
    raise exception '上昇率は 0〜20%% の値を1〜5個入力してください' using errcode = 'P0001';
  end if;
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set reduction_rate = round(p_reduction_rate, 4), scenario_rates = v, updated_at = now(), updated_by = auth.uid()
   where id;
  return (select to_jsonb(st) - 'id' - 'updated_by' from kouji.sim_settings st where st.id);
end
$$;

-- ---------------------------------------------------------------------
-- 6. 実行権限
-- ---------------------------------------------------------------------
revoke all on function public.kj_agency_sims(text)              from public;
revoke all on function public.kj_agency_sim(text, uuid)         from public;
revoke all on function public.kj_agency_save_sim(text, jsonb)   from public;
revoke all on function public.kj_agency_delete_sim(text, uuid)  from public;
grant execute on function public.kj_agency_sims(text)             to anon, authenticated;
grant execute on function public.kj_agency_sim(text, uuid)        to anon, authenticated;
grant execute on function public.kj_agency_save_sim(text, jsonb)  to anon, authenticated;
grant execute on function public.kj_agency_delete_sim(text, uuid) to anon, authenticated;

revoke all on function public.kj_admin_sims()                                    from public, anon;
revoke all on function public.kj_admin_sim(uuid)                                 from public, anon;
revoke all on function public.kj_admin_save_sim(jsonb)                           from public, anon;
revoke all on function public.kj_admin_delete_sim(uuid)                          from public, anon;
revoke all on function public.kj_admin_sim_settings()                            from public, anon;
revoke all on function public.kj_admin_save_sim_settings(numeric, numeric[])     from public, anon;
grant execute on function public.kj_admin_sims()                                to authenticated;
grant execute on function public.kj_admin_sim(uuid)                             to authenticated;
grant execute on function public.kj_admin_save_sim(jsonb)                       to authenticated;
grant execute on function public.kj_admin_delete_sim(uuid)                      to authenticated;
grant execute on function public.kj_admin_sim_settings()                        to authenticated;
grant execute on function public.kj_admin_save_sim_settings(numeric, numeric[]) to authenticated;

revoke all on function kouji.sim_num(text, text, numeric, numeric, boolean)   from public, anon, authenticated;
revoke all on function kouji.sim_calc(jsonb, bigint, numeric, numeric[])      from public, anon, authenticated;
revoke all on function kouji.sim_json(kouji.simulations)                      from public, anon, authenticated;
revoke all on function kouji.sim_summary(kouji.simulations)                   from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                      from public, anon, authenticated;
revoke all on function kouji.sim_settings_public()                            from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select * from kouji.sim_settings;
-- 検算: 月2万円×12・削減率35%・購入200万円 → 初年度削減 84,000円、
--       上昇率3%: 15年累計 1,562,309円(差引後 −437,691円)・20年累計 2,257,111円(差引後 257,111円)・回収 18.2年
--       上昇率0%: 15年 1,260,000円・回収 23.8年 / 上昇率5%: 15年 1,812,599円・回収 16.1年
-- select kouji.sim_calc((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000)) from generate_series(1, 12) m),
--                       2000000, 0.35, '{0,0.03,0.05}');
