-- =====================================================================
-- 012_sim_model.sql  シミュレーションの計算を「メーカー版の解析モデル(移行上限方式)」に置き換える
--
-- 森さんの指示(2026-12-22)。メーカー版シミュレーションを実測して解析した結果に合わせる
-- (実測条件: キャンペーンOFF、関西・GL・1台・時間帯比率 1:2:1:6。詳細は DESIGN-agency.md)。
--
-- 計算(kouji.sim_calc_model。保存時に必ずサーバー側で計算し直す。画面から送られた結果・単価・係数は使わない)
--   移行上限 C = 1台あたりの移行上限(既定 443kWh/月)× 台数 × 生活パターンの係数   (小数1桁に丸め)
--   月ごと   導入後 = round(固定費 + 蓄電池単価 × min(使用量, C) + 通常単価 × max(0, 使用量 − C)
--                          − キャンペーン割引(ONのとき))     ※ 0円未満は0円
--            既定 = 1,732円 + 24.14円/kWh × min(使用量, C) + 28.00円/kWh × max(0, 使用量 − C) − 2,000円
--            導入前 = その月の電気料金(入力値)。導入後は使用量だけで決まり、導入前の料金には左右されない
--   使用量が未入力 or 0 の月(料金 > 0): 010 と同じく 使用量 = 料金 ÷ 44.25 で逆算(months[].kwh_derived = true)
--   料金 0 円の月: 導入後も 0 円(010 と同じ)
--   初年度   削減額 S = 導入前の年額 − 導入後の年額(12か月の合計)
--   n年累計・正味・回収年数は 009/010 と同じ(対称前提)
--   ※ sim.html の calc() も同じ式(保存前の試算表示用)。式・係数・44.25 を変えるときは両方を直すこと
--
-- 生活パターンの係数(近似)
--   時間帯比率(ナイト23-7時 : リビング朝7-10時 : デイ10-17時 : リビング夜17-23時)で移行上限が変わる。
--   正確な合成式は不明のため、実測した3パターンの係数を持つ:
--     A 標準型     1:2:1:6 → 1.00(452kWhで実測 443)
--     B 昼間在宅型 1:2:4:3 → 0.85(同 376)
--     C 夜型生活型 2:1:1:6 → 1.03(同 約457)
--   自由入力の比率は、構成比(各項目 ÷ 合計)が最も近い(ユークリッド距離が最小の)パターンの係数を使う(同点は A→B→C の順)。
--
-- 変えるもの
--   ・kouji.sim_settings に fixed_fee / unit_price_battery / unit_price_normal / shift_cap_per_unit / campaign_on / campaign_amount を追加。
--     unit_price_after・reduction_rate は残すが、計算には使わない(010/009 で保存した分の表示・互換のため)。
--   ・kouji.simulations に time_ratio / time_pattern / shift_pattern / shift_coef / model_snapshot を追加。
--     012 以降の保存は unit_price_snapshot = null、reduction_rate_snapshot = null、result.method = 'shift_cap'。
--     010/011 の保存分(result.method = 'unit_price')・009 の保存分(method なし)は保存した結果のまま読める。
--   ・計算は kouji.sim_calc_model(新設)。kouji.sim_save はこれを使う。旧 sim_calc / sim_calc_unit は残すが使わない。
--   ・設定の保存は kj_admin_save_sim_settings(p_scenario_rates, p_fixed_fee, p_unit_price_battery, p_unit_price_normal,
--     p_shift_cap_per_unit, p_campaign_on, p_campaign_amount)(オーナーだけ)。
--     旧の (p_scenario_rates, p_unit_price_after) と (p_reduction_rate, p_scenario_rates) は「読み込み直して」と返すだけにする。
--   ・代理店に返す設定は 上昇率シナリオ と 計算に必要な値(固定費・単価・移行上限・キャンペーン)。代理店の画面に設定欄は出さない。
--
-- 前提: 009・010・011 を実行済み。
-- 注意: 010・011 を後から流し直すと kouji.sim_save などが単価方式に戻る。そのときは続けて 012 も流し直すこと(009 → 010 → 011 → 012)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 列の追加
-- ---------------------------------------------------------------------
alter table kouji.sim_settings
  add column if not exists fixed_fee numeric(8, 2) not null default 1732
    check (fixed_fee >= 0 and fixed_fee <= 99999),
  add column if not exists unit_price_battery numeric(6, 2) not null default 24.14
    check (unit_price_battery > 0 and unit_price_battery <= 100),
  add column if not exists unit_price_normal numeric(6, 2) not null default 28.00
    check (unit_price_normal > 0 and unit_price_normal <= 100),
  add column if not exists shift_cap_per_unit numeric(7, 1) not null default 443
    check (shift_cap_per_unit > 0 and shift_cap_per_unit <= 9999),
  add column if not exists campaign_on boolean not null default false,
  add column if not exists campaign_amount numeric(8, 0) not null default 2000
    check (campaign_amount >= 0 and campaign_amount <= 99999);
comment on column kouji.sim_settings.fixed_fee is '導入後の固定費(円/月。既定 1,732)';
comment on column kouji.sim_settings.unit_price_battery is '蓄電池単価(円/kWh。移行上限までの使用量に掛ける。既定 24.14。供給管理費3円/kWhを含む前提)';
comment on column kouji.sim_settings.unit_price_normal is '通常単価(円/kWh。移行上限を超えた使用量に掛ける。既定 28.00)';
comment on column kouji.sim_settings.shift_cap_per_unit is '1台あたりの移行上限(kWh/月。既定 443。台数・生活パターンの係数を掛けて使う)';
comment on column kouji.sim_settings.campaign_on is 'キャンペーン割引を適用するか(既定 false。2026-12-22森さん決定)';
comment on column kouji.sim_settings.campaign_amount is 'キャンペーン割引(円/月。既定 2,000)';
comment on column kouji.sim_settings.unit_price_after is '012 以降は計算に使わない(010 の単価方式の名残。列は互換のため残す)';
comment on table kouji.sim_settings is 'シミュレーションの設定(上昇率シナリオ・固定費・単価・移行上限・キャンペーン)。オーナーだけが変更できる';

alter table kouji.simulations
  add column if not exists time_ratio     jsonb,          -- {night, morning, day, evening}(入力した比率のまま)
  add column if not exists time_pattern   text,           -- 'A' | 'B' | 'C' | 'custom'(ボタンで選んだか自由入力か)
  add column if not exists shift_pattern  text,           -- 係数に使ったパターン 'A' | 'B' | 'C'
  add column if not exists shift_coef     numeric(4, 2),  -- 移行上限の係数
  add column if not exists model_snapshot jsonb;          -- 保存した時点の計算の設定(固定費・単価・移行上限・キャンペーン)
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'simulations_time_pattern_chk' and conrelid = 'kouji.simulations'::regclass) then
    alter table kouji.simulations add constraint simulations_time_pattern_chk
      check (time_pattern is null or time_pattern in ('A', 'B', 'C', 'custom'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'simulations_shift_pattern_chk' and conrelid = 'kouji.simulations'::regclass) then
    alter table kouji.simulations add constraint simulations_shift_pattern_chk
      check (shift_pattern is null or shift_pattern in ('A', 'B', 'C'));
  end if;
end $$;
comment on column kouji.simulations.time_ratio is '時間帯比率 {night:ナイト23-7時, morning:リビング朝7-10時, day:デイ10-17時, evening:リビング夜17-23時}。012 以降の保存分だけ';
comment on column kouji.simulations.time_pattern is '時間帯比率の入れ方 A標準型 / B昼間在宅型 / C夜型生活型 / custom自由入力。012 以降の保存分だけ';
comment on column kouji.simulations.shift_pattern is '移行上限の係数に使ったパターン(自由入力は最も近いパターン)。012 以降の保存分だけ';
comment on column kouji.simulations.shift_coef is '移行上限の係数(A 1.00 / B 0.85 / C 1.03。近似)。012 以降の保存分だけ';
comment on column kouji.simulations.model_snapshot is '保存した時点の計算の設定 {fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, campaign_on, campaign_amount}。012 以降の保存分だけ';

-- ---------------------------------------------------------------------
-- 2. 生活パターン(時間帯比率)→ 係数
-- ---------------------------------------------------------------------
-- 入力 p = {night, morning, day, evening}(各 0〜100、合計 > 0)。返り値 {pattern:'A'|'B'|'C', coef}
--   構成比が最も近いパターン。sim.html の nearestPattern() と同じ
create or replace function kouji.sim_pattern_of(p_night numeric, p_morning numeric, p_day numeric, p_evening numeric)
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  t   numeric := p_night + p_morning + p_day + p_evening;
  a   numeric[];
  pat record;
  d   numeric;
  bd  numeric;
  bp  text;
  bc  numeric;
begin
  if t is null or t <= 0 then return null; end if;
  a := array[p_night / t, p_morning / t, p_day / t, p_evening / t];
  for pat in select * from (values (1, 'A', 1.00, 1.0, 2.0, 1.0, 6.0),
                                   (2, 'B', 0.85, 1.0, 2.0, 4.0, 3.0),
                                   (3, 'C', 1.03, 2.0, 1.0, 1.0, 6.0)) v(o, code, coef, r1, r2, r3, r4) order by o loop
    d := power(a[1] - pat.r1 / 10, 2) + power(a[2] - pat.r2 / 10, 2)
       + power(a[3] - pat.r3 / 10, 2) + power(a[4] - pat.r4 / 10, 2);
    if bd is null or d < bd - 1e-12 then bd := d; bp := pat.code; bc := pat.coef; end if;
  end loop;
  return jsonb_build_object('pattern', bp, 'coef', bc);
end
$$;

-- ---------------------------------------------------------------------
-- 3. 計算(移行上限方式)
-- ---------------------------------------------------------------------
--   p_model = {fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, campaign_on, campaign_amount}
create or replace function kouji.sim_calc_model(p_monthly jsonb, p_price bigint, p_units int, p_coef numeric,
                                                p_model jsonb, p_scen numeric[])
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 使用量が無い月の逆算に使う導入前単価(010 と同じ。sim.html の UNIT_PRICE_BEFORE)
  v_fixed  numeric := (p_model->>'fixed_fee')::numeric;
  v_bat    numeric := (p_model->>'unit_price_battery')::numeric;
  v_norm   numeric := (p_model->>'unit_price_normal')::numeric;
  v_camp   numeric := case when (p_model->>'campaign_on')::boolean then (p_model->>'campaign_amount')::numeric else 0 end;
  v_cap    numeric := round((p_model->>'shift_cap_per_unit')::numeric * p_units * p_coef, 1);
  e        jsonb;
  b        bigint;
  a        bigint;
  k        numeric;
  d        boolean;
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
    k := nullif(e->>'kwh', '')::numeric;
    d := false;
    if b <= 0 then
      a := 0;
    else
      if k is null or k <= 0 then
        d := true;
        k := round(b / c_before, 1);
      end if;
      a := round(greatest(0, v_fixed + v_bat * least(k, v_cap) + v_norm * greatest(0, k - v_cap) - v_camp));
    end if;
    v_before := v_before + b;
    v_after  := v_after + a;
    v_months := v_months || jsonb_build_array(jsonb_build_object(
      'm', (e->>'m')::int, 'kwh', k, 'kwh_derived', d, 'before', b, 'after', a, 'saving', b - a));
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
    'method', 'shift_cap',
    'before_year', v_before, 'after_year', v_after, 'saving_year', v_s,
    'saving_rate', case when v_before > 0 then round(v_s::numeric / v_before, 4) end,
    'fixed_fee', v_fixed, 'unit_price_battery', v_bat, 'unit_price_normal', v_norm,
    'shift_cap_per_unit', (p_model->>'shift_cap_per_unit')::numeric, 'units', p_units, 'shift_coef', p_coef,
    'shift_cap', v_cap, 'campaign_on', (p_model->>'campaign_on')::boolean, 'campaign_amount', (p_model->>'campaign_amount')::numeric,
    'unit_price_before_fallback', c_before, 'purchase_price', p_price,
    'months', v_months, 'scenarios', v_sc);
end
$$;

comment on function kouji.sim_calc_unit(jsonb, bigint, numeric, numeric[]) is '010 の単価方式。012 以降は使わない(kouji.sim_calc_model を使う)';

-- 計算の設定(sim_settings 1行 → sim_calc_model に渡す形)
create or replace function kouji.sim_model_of(st kouji.sim_settings)
returns jsonb
language sql immutable
set search_path = ''
as $$
  select jsonb_build_object('fixed_fee', st.fixed_fee, 'unit_price_battery', st.unit_price_battery,
                            'unit_price_normal', st.unit_price_normal, 'shift_cap_per_unit', st.shift_cap_per_unit,
                            'campaign_on', st.campaign_on, 'campaign_amount', st.campaign_amount)
$$;

-- ---------------------------------------------------------------------
-- 4. 一覧用(方式・生活パターンを追加)
-- ---------------------------------------------------------------------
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
    'unit_price_snapshot', s.unit_price_snapshot, 'method', s.result->'method',
    'time_pattern', s.time_pattern, 'shift_pattern', s.shift_pattern,
    'saving_year', s.result->'saving_year', 'before_year', s.result->'before_year',
    'scenarios', s.result->'scenarios',
    'created_at', s.created_at, 'updated_at', s.updated_at)
$$;

-- ---------------------------------------------------------------------
-- 5. 保存(011 と同じ。時間帯比率を読み、計算を移行上限方式に変え、設定の snapshot を保存する)
--   p に追加: time_ratio {night, morning, day, evening}(各 0〜100、合計 > 0)、time_pattern 'A'|'B'|'C'|'custom'
--   time_ratio が無い(古い画面)ときは A 標準型 1:2:1:6 とみなす。
--   time_pattern が A/B/C でも比率がそのパターンと違えば custom として保存する。係数は比率からサーバーが決める
-- ---------------------------------------------------------------------
create or replace function kouji.sim_save(p jsonb, p_channel text, p_agency uuid)
returns kouji.simulations
language plpgsql
set search_path = ''
as $$
declare
  st       kouji.sim_settings;
  cur      kouji.simulations;
  s        kouji.simulations;
  v_id     uuid;
  v_lead   uuid;
  v_name   text;
  v_month  jsonb := '[]'::jsonb;
  e        jsonb;
  i        int;
  v_fee    numeric;
  v_kwh    numeric;
  v_est    boolean;
  v_fill   text;
  v_season text;
  v_obj    jsonb;
  v_tr     jsonb;
  v_n      numeric;
  v_mo     numeric;
  v_d      numeric;
  v_ev     numeric;
  v_tp     text;
  v_pat    jsonb;
  v_model  jsonb;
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

  -- 時間帯比率(012 で追加)
  v_tr := p->'time_ratio';
  if v_tr is null or jsonb_typeof(v_tr) = 'null' then
    v_n := 1; v_mo := 2; v_d := 1; v_ev := 6; v_tp := 'A';                      -- 古い画面から: 標準型
  else
    if jsonb_typeof(v_tr) <> 'object' then
      raise exception '時間帯の比率を読み取れませんでした' using errcode = 'P0001';
    end if;
    v_n  := round(kouji.sim_num(v_tr->>'night',   '時間帯の比率(ナイト)',     0, 100, true), 1);
    v_mo := round(kouji.sim_num(v_tr->>'morning', '時間帯の比率(リビング朝)', 0, 100, true), 1);
    v_d  := round(kouji.sim_num(v_tr->>'day',     '時間帯の比率(デイ)',       0, 100, true), 1);
    v_ev := round(kouji.sim_num(v_tr->>'evening', '時間帯の比率(リビング夜)', 0, 100, true), 1);
    if v_n + v_mo + v_d + v_ev <= 0 then
      raise exception '時間帯の比率は、どれか1つ以上を0より大きくしてください' using errcode = 'P0001';
    end if;
    v_tp := coalesce(p->>'time_pattern', 'custom');
    -- ボタンのパターンは、比率がそのパターンと同じ割合のときだけ認める(違えば自由入力扱い)
    if v_tp = 'A' and not (v_n * 2 = v_mo and v_n = v_d and v_n * 6 = v_ev) then v_tp := 'custom';
    elsif v_tp = 'B' and not (v_n * 2 = v_mo and v_n * 4 = v_d and v_n * 3 = v_ev) then v_tp := 'custom';
    elsif v_tp = 'C' and not (v_mo * 2 = v_n and v_mo = v_d and v_mo * 6 = v_ev) then v_tp := 'custom';
    elsif v_tp not in ('A', 'B', 'C') then v_tp := 'custom';
    end if;
  end if;
  v_pat := kouji.sim_pattern_of(v_n, v_mo, v_d, v_ev);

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
    v_est := coalesce(e->>'est', '') = 'true';
    -- 表示用の印(011)。決まった値以外・合わない組み合わせは黙って捨てる(保存は止めない)
    v_fill := nullif(e->>'fill', '');
    if v_est or v_fill not in ('fee', 'kwh') or (v_fill = 'kwh' and v_kwh is null) then
      v_fill := null;
    end if;
    v_season := nullif(btrim(coalesce(e->>'season', '')), '');
    if not v_est or v_season not in ('北海道', '東北', '東京', '中部', '北陸', '関西', '中国', '四国', '九州') then
      v_season := null;
    end if;
    v_obj := jsonb_build_object('m', i, 'fee', v_fee::bigint, 'kwh', v_kwh, 'est', v_est);
    if v_fill is not null then v_obj := v_obj || jsonb_build_object('fill', v_fill); end if;
    if v_season is not null then v_obj := v_obj || jsonb_build_object('season', v_season); end if;
    v_month := v_month || jsonb_build_array(v_obj);
  end loop;
  if (select sum((x->>'fee')::bigint) from jsonb_array_elements(v_month) x) <= 0 then
    raise exception '電気料金を入力してください' using errcode = 'P0001';
  end if;

  v_model := kouji.sim_model_of(st);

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
  s.reduction_rate_snapshot := null;
  s.unit_price_snapshot     := null;                 -- 012 以降は単価方式ではない(model_snapshot を見る)
  s.scenario_snapshot := to_jsonb(st.scenario_rates);
  s.time_ratio        := jsonb_build_object('night', v_n, 'morning', v_mo, 'day', v_d, 'evening', v_ev);
  s.time_pattern      := v_tp;
  s.shift_pattern     := v_pat->>'pattern';
  s.shift_coef        := (v_pat->>'coef')::numeric;
  s.model_snapshot    := v_model;
  s.result            := kouji.sim_calc_model(v_month, s.purchase_price, s.units, s.shift_coef, v_model, st.scenario_rates);
  s.note              := nullif(btrim(coalesce(p->>'note', '')), '');

  if cur.id is not null then
    update kouji.simulations set
      lead_id = s.lead_id, customer_name = s.customer_name, area = s.area, contract_capacity = s.contract_capacity,
      plan = s.plan, units = s.units, purchase_price = s.purchase_price, base_month = s.base_month,
      base_fee = s.base_fee, base_kwh = s.base_kwh, monthly = s.monthly,
      reduction_rate_snapshot = s.reduction_rate_snapshot, unit_price_snapshot = s.unit_price_snapshot,
      scenario_snapshot = s.scenario_snapshot, time_ratio = s.time_ratio, time_pattern = s.time_pattern,
      shift_pattern = s.shift_pattern, shift_coef = s.shift_coef, model_snapshot = s.model_snapshot,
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
                                   reduction_rate_snapshot, unit_price_snapshot, scenario_snapshot,
                                   time_ratio, time_pattern, shift_pattern, shift_coef, model_snapshot, result, note)
    values (coalesce(v_id, gen_random_uuid()), s.channel, s.agency_id, s.owner_user_id, s.lead_id, s.customer_name, s.area,
            s.contract_capacity, s.plan, s.units, s.purchase_price, s.base_month, s.base_fee, s.base_kwh, s.monthly,
            s.reduction_rate_snapshot, s.unit_price_snapshot, s.scenario_snapshot,
            s.time_ratio, s.time_pattern, s.shift_pattern, s.shift_coef, s.model_snapshot, s.result, s.note)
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

-- ---------------------------------------------------------------------
-- 6. 設定
-- ---------------------------------------------------------------------

-- 代理店に返す設定(画面の試算に必要な値だけ。代理店の画面に設定欄は出さない)
create or replace function kouji.sim_settings_public()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates)) || kouji.sim_model_of(st)
    from kouji.sim_settings st where st.id
$$;

-- オーナーに返す設定
create or replace function kouji.sim_settings_admin()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates), 'updated_at', st.updated_at) || kouji.sim_model_of(st)
    from kouji.sim_settings st where st.id
$$;

-- 設定の保存(オーナーだけ)。保存済みのシミュレーションは保存した時点の値(snapshot)のまま
create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric, p_unit_price_battery numeric, p_unit_price_normal numeric,
  p_shift_cap_per_unit numeric, p_campaign_on boolean, p_campaign_amount numeric)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v numeric[];
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_scenario_rates is null or cardinality(p_scenario_rates) not between 1 and 5
     or array_position(p_scenario_rates, null) is not null
     or not (0 <= all (p_scenario_rates) and 0.2 >= all (p_scenario_rates)) then
    raise exception '上昇率は 0〜20%% の値を1〜5個入力してください' using errcode = 'P0001';
  end if;
  if p_fixed_fee is null or p_fixed_fee < 0 or p_fixed_fee > 99999 then
    raise exception '固定費は 0〜99,999円/月で入力してください' using errcode = 'P0001';
  end if;
  if p_unit_price_battery is null or round(p_unit_price_battery, 2) <= 0 or p_unit_price_battery > 100 then
    raise exception '蓄電池単価は 0 より大きく 100 以下(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  if p_unit_price_normal is null or round(p_unit_price_normal, 2) <= 0 or p_unit_price_normal > 100 then
    raise exception '通常単価は 0 より大きく 100 以下(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  if p_shift_cap_per_unit is null or round(p_shift_cap_per_unit, 1) <= 0 or p_shift_cap_per_unit > 9999 then
    raise exception '移行上限は 0 より大きく 9,999 以下(kWh/月・1台あたり)で入力してください' using errcode = 'P0001';
  end if;
  if p_campaign_on is null then
    raise exception 'キャンペーンの適用を選んでください' using errcode = 'P0001';
  end if;
  if p_campaign_amount is null or p_campaign_amount < 0 or p_campaign_amount > 99999 then
    raise exception 'キャンペーン割引は 0〜99,999円/月で入力してください' using errcode = 'P0001';
  end if;
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set scenario_rates = v, fixed_fee = round(p_fixed_fee, 2),
         unit_price_battery = round(p_unit_price_battery, 2), unit_price_normal = round(p_unit_price_normal, 2),
         shift_cap_per_unit = round(p_shift_cap_per_unit, 1),
         campaign_on = p_campaign_on, campaign_amount = round(p_campaign_amount),
         updated_at = now(), updated_by = auth.uid()
   where id;
  return kouji.sim_settings_admin();
end
$$;

-- 旧(010)の導入後単価つきの設定保存。古い画面を開いたままの人が押したときに、読み込み直しを促す(何も変えない)
create or replace function public.kj_admin_save_sim_settings(p_scenario_rates numeric[], p_unit_price_after numeric)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  raise exception '計算の方式が変わりました(固定費・蓄電池単価・通常単価・移行上限で計算します)。ページを読み込み直してください' using errcode = 'P0001';
end
$$;

-- ---------------------------------------------------------------------
-- 7. 実行権限(新しく作った関数の分。009/010 で付けた分はそのまま)
-- ---------------------------------------------------------------------
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric) to authenticated;
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric) to authenticated;

revoke all on function kouji.sim_pattern_of(numeric, numeric, numeric, numeric)                   from public, anon, authenticated;
revoke all on function kouji.sim_calc_model(jsonb, bigint, int, numeric, jsonb, numeric[])       from public, anon, authenticated;
revoke all on function kouji.sim_model_of(kouji.sim_settings)                                    from public, anon, authenticated;
revoke all on function kouji.sim_settings_admin()                                               from public, anon, authenticated;
revoke all on function kouji.sim_settings_public()                                              from public, anon, authenticated;
revoke all on function kouji.sim_summary(kouji.simulations)                                     from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                                        from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select scenario_rates, fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, campaign_on, campaign_amount
--   from kouji.sim_settings;
--
-- 検算1: 452kWh × 12か月・比率 1:2:1:6(係数1.00)・1台・キャンペーンON(月2,000円)
--   移行上限 443 → 月 1,732 + 24.14×443 + 28.00×9 − 2,000 = 10,678.02 → 10,678円、年間 128,136円
--   (メーカー版の実測は 152,118 − 24,000 = 128,118円。式との差 18円/年 = 0.01%。キャンペーンOFFでも同じ差がある)
-- select (kouji.sim_calc_model((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', 452)) from generate_series(1, 12) m),
--           2000000, 1, 1.00, kouji.sim_model_of(st), '{0.03}'))->'after_year' from kouji.sim_settings st;
--
-- 検算2(キャンペーンOFF。式 / 実測): 100kWh 49,752 / 49,752、200kWh 78,720 / 78,720、300kWh 107,688 / 107,688、
--   452kWh 152,136 / 152,118、600kWh 201,864 / 201,837、900kWh 302,664 / 302,618、1,500kWh 504,264 / 504,181
--   900kWh 2台(上限886)282,144 / 282,210、3台(上限1,329)281,496 / 281,495
-- select u, (kouji.sim_calc_model((select jsonb_agg(jsonb_build_object('m', m, 'fee', 99999, 'kwh', u)) from generate_series(1, 12) m),
--              2000000, 1, 1.00, kouji.sim_model_of(st) || '{"campaign_on": false}', '{0.03}'))->'after_year'
--   from kouji.sim_settings st, unnest(array[100, 200, 300, 452, 600, 900, 1500]) u;
--
-- 生活パターンの判定: A(1:2:1:6)→A 1.00、B(1:2:4:3)→B 0.85、C(2:1:1:6)→C 1.03、3:3:2:2→B 0.85
--   単一の時間帯だけの極端な比率は実測と大きくずれる(近似の範囲外。DESIGN-agency.md 参照):
--   全部ナイト→C(上限456.3、実測292) 全部リビング朝→B(376.6、実測280) 全部デイ→B(376.6、実測308) 全部リビング夜→A(443、実測250)
-- select kouji.sim_pattern_of(1, 2, 1, 6), kouji.sim_pattern_of(1, 2, 4, 3), kouji.sim_pattern_of(2, 1, 1, 6), kouji.sim_pattern_of(3, 3, 2, 2);
