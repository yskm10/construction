-- =====================================================================
-- 016_sim_tou_model.sql  導入後の電気料金を時間帯比率の一般式に置き換える
--
-- 森さん指示(2026-12-23)。メーカー版の実験29点で年間の誤差がほぼ数円以内になることを確認済みの式:
--   導入後の月額 = 固定費(1,732)
--                + K × (25.507 × n + 25.606 × m + 25.374 × d + 23.218 × e)
--                + 6.424 × max(0, K × e − 266 × 台数)
--                − キャンペーン割引(ONのとき)。円に丸め、0円未満は0円
--   K = 月の使用量(kWh)、n/m/d/e = ナイト/リビング朝/デイ/リビング夜 の比率 ÷ 比率の合計
--   ・A(1:2:1:6)/B(1:2:4:3)/C(2:1:1:6)もこの式(プリセットは比率の入力として残す)。
--     B の 900kWh ではメーカー版より年48円安く出る(既知の差・許容)
--   ・係数(25.507 / 25.606 / 25.374 / 23.218 / 6.424 / 266)はオーナーが kouji.sim_settings で変更できる
--   ・012〜015 の移行上限方式・B の一律単価・係数(sim_pattern_of)は使わない。列(unit_price_battery / normal / b、
--     shift_cap_per_unit)は残す(古い保存分の model_snapshot の表示と、古い画面からの設定保存のため)
--
-- 【同日追記】エリア別の係数(森さん指示 2026-12-23。メーカー版の実験でエリアごとに時間帯単価が違うと判明)
--   月額の式は同じで、ナイト/朝/デイ/夜/夜の超過単価 をお客様のエリア(simulations.area)の値にする。
--   固定費 1,732・夜の基準量 266 は全エリア共通。契約容量は影響なし(30A/60A で同額を確認済み)。
--     エリア     ナイト / 朝 / デイ / 夜 / 夜の超過
--     北海道 28.136 / 26.157 / 26.311 / 23.59  / 8.26
--     東北   28.672 / 26.880 / 26.575 / 23.786 / 6.424
--     東京   27.282 / 27.319 / 27.550 / 25.41  / 5.24
--     中部   27.469 / 27.015 / 26.655 / 24.330 / 6.424
--     北陸   25.351 / 25.428 / 25.219 / 23.076 / 6.424
--     関西   25.507 / 25.606 / 25.374 / 23.218 / 6.424  ← kouji.sim_settings の値(オーナーが変更できる)
--     中国   26.974 / 26.735 / 25.444 / 23.495 / 6.424
--     四国   26.088 / 24.710 / 23.105 / 21.59  / 7.24
--     九州   25.974 / 25.178 / 23.503 / 21.60  / 8.10
--   関西以外は kouji.sim_area_tou の定数(sim.html の TOU_BY_AREA と同じ。設定欄では変わらない)。
--   model_snapshot・result にはエリアの単価を入れた値と price_area(単価のエリア)を保存する。
--
-- 【同日追記】推計の基準に 'both' = 料金と使用量の両方(実績)を追加(新電力など単価が 44.25円/kWh と違うお客様向け)
--   入力した月(est = false): 料金・使用量とも送られた値をそのまま使う(換算しない)。
--     片方だけの月は fill = 補った側。fill = 'fee' は 料金 = round(使用量 × 44.25)、fill = 'kwh' は 使用量 = round(料金 ÷ 44.25, 1)
--     をサーバーで計算し直す(画面から送られた補った値は使わない)
--   空欄の月(est = true): 料金は料金の入力月から、使用量は使用量の入力月から季節指数で推計した値(画面で推計。
--     'fee' / 'kwh' と同じく推計値は画面の値を保存する)。使用量があれば計算にそのまま使う
--   simulations.input_basis の制約に 'both' を足す
--
-- 劣化(015 の経験式を一般化。年間劣化分 D = round(倍率 × 月ごとの劣化分の合計)、累計への効き方は 015 と同じ)
--   月ごとの劣化分(料金のある月だけ。円に丸め):
--     比率が A・C と同じ割合: K × e > 266 × 台数(夜の基準量を超えた月)なら 4,099円 × 台数、それ以外 0
--       (015 の「移行上限 443kWh を超えた月は 4,099円×台数」と同じ考え方。A・C は e = 0.6 なので境目は 443.3kWh)
--     それ以外(B と同じ割合・自由入力): E = K × e が 195kWh × 台数 を超えた月だけ
--       0.06 × (E ÷ 0.3 − 650 × 台数)^2、上限 4,099円 × 台数
--       (B は e = 0.3 なので E ÷ 0.3 = K となり 015 の B の式と同じ。夜0 の比率(例 1:3:3:0)は劣化0)
--     ※ 指示の式は 1台の値(195・650)。015 の B の式に合わせて台数に比例させた(1台なら指示の式と同じ)
--
-- 丸め: 月額は 1回の割り算で求めてから丸める(sim.html の calc() は同じ値を整数で計算している)
--   月額 = round((固定費 × R + K × Σ(単価 × 比率) + 超過単価 × max(0, K × 夜の比率 − 基準量 × 台数 × R) − 割引 × R) ÷ R)
--   R = 比率の合計(比率は0.1単位)
--
-- 変えるもの
--   ・kouji.sim_settings に unit_price_night / morning / day / evening(円/kWh)、evening_excess_price(円/kWh)、
--     evening_cap_kwh(kWh/月・1台)を追加
--   ・kouji.sim_model_of に上の6つを追加(model_snapshot・画面に返す設定 sim_settings_public / admin にも入る)
--   ・kouji.sim_preset_of(比率が A/B/C と同じ割合ならその記号、違えば null)
--   ・kouji.sim_area_tou(エリア → 時間帯単価・夜の超過単価。関西・不明は null = 設定の値)
--   ・kouji.simulations.input_basis の制約に 'both' を追加
--   ・kouji.sim_calc_tou(計算本体。結果の method = 'tou')
--   ・kouji.sim_save を置き換え(015 と同じ + sim_calc_tou で計算。shift_pattern = プリセットと同じ割合ならその記号・違えば null、shift_coef = null)
--   ・kj_admin_save_sim_settings(p_scenario_rates, p_fixed_fee, p_unit_price_night, p_unit_price_morning, p_unit_price_day,
--     p_unit_price_evening, p_evening_excess_price, p_evening_cap_kwh, p_campaign_on, p_campaign_amount, p_cum_method, p_degradation_rate)。
--     015・013 の版は残す(古い画面からの保存。使わなくなった列と共通の列を保存するだけで、時間帯別単価は変えない)
--   ・保存済みのシミュレーションは変えない(保存した結果のまま表示する。method = 'shift_cap' の分は画面で「以前の方式」と出す)
--
-- 前提: 009〜015 を実行済み(015 → 016 の順)。
-- 注意: 012〜015 を後から流し直すと sim_save・sim_model_of が戻る。そのときは続けて 016 も流し直すこと
--       (009 → 010 → 011 → 012 → 013 → 014 → 015 → 016)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 設定の列(既存の設定行には既定値が入る)
-- ---------------------------------------------------------------------
alter table kouji.sim_settings
  add column if not exists unit_price_night     numeric(7, 3) not null default 25.507,
  add column if not exists unit_price_morning   numeric(7, 3) not null default 25.606,
  add column if not exists unit_price_day       numeric(7, 3) not null default 25.374,
  add column if not exists unit_price_evening   numeric(7, 3) not null default 23.218,
  add column if not exists evening_excess_price numeric(7, 3) not null default 6.424,
  add column if not exists evening_cap_kwh      numeric(7, 1) not null default 266;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'sim_settings_tou_price_chk' and conrelid = 'kouji.sim_settings'::regclass) then
    alter table kouji.sim_settings add constraint sim_settings_tou_price_chk
      check (unit_price_night > 0 and unit_price_night <= 100 and unit_price_morning > 0 and unit_price_morning <= 100
             and unit_price_day > 0 and unit_price_day <= 100 and unit_price_evening > 0 and unit_price_evening <= 100);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'sim_settings_evening_excess_chk' and conrelid = 'kouji.sim_settings'::regclass) then
    alter table kouji.sim_settings add constraint sim_settings_evening_excess_chk
      check (evening_excess_price >= 0 and evening_excess_price <= 100);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'sim_settings_evening_cap_chk' and conrelid = 'kouji.sim_settings'::regclass) then
    alter table kouji.sim_settings add constraint sim_settings_evening_cap_chk
      check (evening_cap_kwh > 0 and evening_cap_kwh <= 9999);
  end if;
end $$;
comment on column kouji.sim_settings.unit_price_night     is '関西エリアのナイト(23〜7時)の単価 円/kWh(既定 25.507)。導入後の月額 = 固定費 + K×Σ(時間帯の単価×割合) + 夜の超過単価×max(0, K×夜の割合 − 夜の基準量×台数) − 割引。他のエリアは kouji.sim_area_tou の値。016 で追加';
comment on column kouji.sim_settings.unit_price_morning   is '関西エリアのリビング朝(7〜10時)の単価 円/kWh(既定 25.606。他のエリアは kouji.sim_area_tou)。016 で追加';
comment on column kouji.sim_settings.unit_price_day       is '関西エリアのデイ(10〜17時)の単価 円/kWh(既定 25.374。他のエリアは kouji.sim_area_tou)。016 で追加';
comment on column kouji.sim_settings.unit_price_evening   is '関西エリアのリビング夜(17〜23時)の単価 円/kWh(既定 23.218。他のエリアは kouji.sim_area_tou)。016 で追加';
comment on column kouji.sim_settings.evening_excess_price is '関西エリアの、リビング夜の使用量が夜の基準量×台数を超えた分に加算する単価 円/kWh(既定 6.424。他のエリアは kouji.sim_area_tou)。016 で追加';
comment on column kouji.sim_settings.evening_cap_kwh      is '夜の基準量 kWh/月・1台(既定 266。全エリア共通・台数に比例)。比率が A・C と同じ割合のときの劣化の境目にも使う。016 で追加';

-- 推計の基準に 'both'(料金と使用量の両方・実績)を追加
alter table kouji.simulations drop constraint if exists simulations_input_basis_chk;
alter table kouji.simulations add constraint simulations_input_basis_chk
  check (input_basis is null or input_basis in ('fee', 'kwh', 'both'));
comment on column kouji.simulations.input_basis is
  '推計の基準: fee = 料金から推計 / kwh = 使用量から推計(014)/ both = 料金と使用量の両方(実績。016)/ null = 014 より前の保存分';
comment on column kouji.sim_settings.unit_price_battery   is '016 以降は計算に使わない(012〜015 の移行上限方式の蓄電池単価)';
comment on column kouji.sim_settings.unit_price_normal    is '016 以降は計算に使わない(012〜015 の移行上限方式の通常単価)';
comment on column kouji.sim_settings.shift_cap_per_unit   is '016 以降は計算に使わない(012〜015 の移行上限 kWh/月・1台)';
comment on column kouji.sim_settings.unit_price_b         is '016 以降は計算に使わない(013〜015 の昼間在宅型の一律単価)';
comment on column kouji.simulations.shift_pattern is
  '016 以降: 比率が A/B/C と同じ割合ならその記号、違えば null(劣化の式の見分けに使う)。012〜015: 移行上限の係数に使ったパターン';

-- ---------------------------------------------------------------------
-- 2. 計算の設定・プリセットの判定
-- ---------------------------------------------------------------------
-- 計算の設定(sim_settings 1行 → 計算に渡す形。model_snapshot・画面に返す設定にも入る)。
-- 012〜015 の項目も残す(古い画面が設定を読み込めるように)
create or replace function kouji.sim_model_of(st kouji.sim_settings)
returns jsonb
language sql immutable
set search_path = ''
as $$
  select jsonb_build_object('fixed_fee', st.fixed_fee,
                            'unit_price_night', st.unit_price_night, 'unit_price_morning', st.unit_price_morning,
                            'unit_price_day', st.unit_price_day, 'unit_price_evening', st.unit_price_evening,
                            'evening_excess_price', st.evening_excess_price, 'evening_cap_kwh', st.evening_cap_kwh,
                            'campaign_on', st.campaign_on, 'campaign_amount', st.campaign_amount,
                            'unit_price_battery', st.unit_price_battery, 'unit_price_normal', st.unit_price_normal,
                            'shift_cap_per_unit', st.shift_cap_per_unit, 'unit_price_b', st.unit_price_b)
$$;

-- 比率(0.1単位に丸めた値)が A/B/C と同じ割合ならその記号、違えば null(sim.html の exactPattern() と同じ判定)
create or replace function kouji.sim_preset_of(p_night numeric, p_morning numeric, p_day numeric, p_evening numeric)
returns text
language sql immutable
set search_path = ''
as $$
  select case
    when p_night > 0 and p_night * 2 = p_morning and p_night = p_day and p_night * 6 = p_evening then 'A'
    when p_night > 0 and p_night * 2 = p_morning and p_night * 4 = p_day and p_night * 3 = p_evening then 'B'
    when p_morning > 0 and p_morning * 2 = p_night and p_morning = p_day and p_morning * 6 = p_evening then 'C'
  end
$$;

-- エリア別の時間帯単価・夜の超過単価(sim.html の TOU_BY_AREA と同じ値)。関西・不明は null(= kouji.sim_settings の値を使う)
create or replace function kouji.sim_area_tou(p_area text)
returns jsonb
language sql immutable
set search_path = ''
as $$
  select case p_area
    when '北海道' then '{"unit_price_night": 28.136, "unit_price_morning": 26.157, "unit_price_day": 26.311, "unit_price_evening": 23.59,  "evening_excess_price": 8.26}'
    when '東北'   then '{"unit_price_night": 28.672, "unit_price_morning": 26.880, "unit_price_day": 26.575, "unit_price_evening": 23.786, "evening_excess_price": 6.424}'
    when '東京'   then '{"unit_price_night": 27.282, "unit_price_morning": 27.319, "unit_price_day": 27.550, "unit_price_evening": 25.41,  "evening_excess_price": 5.24}'
    when '中部'   then '{"unit_price_night": 27.469, "unit_price_morning": 27.015, "unit_price_day": 26.655, "unit_price_evening": 24.330, "evening_excess_price": 6.424}'
    when '北陸'   then '{"unit_price_night": 25.351, "unit_price_morning": 25.428, "unit_price_day": 25.219, "unit_price_evening": 23.076, "evening_excess_price": 6.424}'
    when '中国'   then '{"unit_price_night": 26.974, "unit_price_morning": 26.735, "unit_price_day": 25.444, "unit_price_evening": 23.495, "evening_excess_price": 6.424}'
    when '四国'   then '{"unit_price_night": 26.088, "unit_price_morning": 24.710, "unit_price_day": 23.105, "unit_price_evening": 21.59,  "evening_excess_price": 7.24}'
    when '九州'   then '{"unit_price_night": 25.974, "unit_price_morning": 25.178, "unit_price_day": 23.503, "unit_price_evening": 21.60,  "evening_excess_price": 8.10}'
  end::jsonb
$$;

-- 計算の設定(関西の値)をエリアの単価にしたもの。price_area = 単価のエリア(model_snapshot・計算に使う)
create or replace function kouji.sim_model_for_area(p_model jsonb, p_area text)
returns jsonb
language sql immutable
set search_path = ''
as $$
  select p_model || coalesce(kouji.sim_area_tou(p_area), '{}'::jsonb)
         || jsonb_build_object('price_area', case when kouji.sim_area_tou(p_area) is null then '関西' else p_area end)
$$;

-- ---------------------------------------------------------------------
-- 3. 計算(時間帯比率の一般式)。累計・回収年数は 015 と同じ(kouji.sim_cum_at)
--   p_ratio = {night, morning, day, evening}(sim_save で 0.1単位に丸め・合計 > 0 を確認済み)
--   p_cum = 'manufacturer' | 'symmetric'(それ以外は symmetric)、p_deg = 劣化の倍率(null・0以下は 0)
-- ---------------------------------------------------------------------
create or replace function kouji.sim_calc_tou(p_monthly jsonb, p_price bigint, p_units int, p_ratio jsonb,
                                              p_model jsonb, p_scen numeric[], p_cum text, p_deg numeric)
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  c_before   constant numeric := 44.25;   -- 使用量が無い月の逆算に使う導入前単価(sim.html の UNIT_PRICE_BEFORE)
  -- 劣化の経験式の定数(sim.html の DEG_CAP・DEG_K・DEG_E_THR と同じ)
  c_deg_cap  constant numeric := 4099;    -- 月の劣化分の上限(円/月・1台)
  c_deg_k    constant numeric := 0.06;
  c_deg_ethr constant numeric := 195;     -- 夜の使用量の境目(kWh/月・1台)= 0.3 × 650
  v_cum    text := case when p_cum = 'manufacturer' then 'manufacturer' else 'symmetric' end;
  v_deg    numeric := case when p_deg > 0 then p_deg else 0 end;
  v_rn     numeric := coalesce((p_ratio->>'night')::numeric, 0);
  v_rm     numeric := coalesce((p_ratio->>'morning')::numeric, 0);
  v_rd     numeric := coalesce((p_ratio->>'day')::numeric, 0);
  v_re     numeric := coalesce((p_ratio->>'evening')::numeric, 0);
  v_rsum   numeric;
  v_preset text;
  v_fixdeg boolean;
  v_fixed  numeric := (p_model->>'fixed_fee')::numeric;
  v_pn     numeric := (p_model->>'unit_price_night')::numeric;
  v_pm     numeric := (p_model->>'unit_price_morning')::numeric;
  v_pd     numeric := (p_model->>'unit_price_day')::numeric;
  v_pe     numeric := (p_model->>'unit_price_evening')::numeric;
  v_px     numeric := (p_model->>'evening_excess_price')::numeric;
  v_cap    numeric := (p_model->>'evening_cap_kwh')::numeric;
  v_camp   numeric := case when (p_model->>'campaign_on')::boolean then (p_model->>'campaign_amount')::numeric else 0 end;
  v_spr    numeric;                       -- Σ(単価 × 比率)
  v_dsum   numeric := 0;
  v_dm     numeric;
  v_dy     bigint;
  v_over   numeric;
  v_w      numeric;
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
  fb       double precision;
  fa       double precision;
  fr       double precision;
  fd       double precision;
  fp       double precision;
  fm       boolean;
  lo       double precision;
  hi       double precision;
  mid      double precision;
  n        int;
  it       int;
begin
  v_rsum := v_rn + v_rm + v_rd + v_re;
  if v_rsum <= 0 then
    raise exception '時間帯の比率は、どれか1つ以上を0より大きくしてください' using errcode = 'P0001';
  end if;
  if v_pn is null or v_pm is null or v_pd is null or v_pe is null or v_px is null or v_cap is null then
    raise exception 'シミュレーションの設定(時間帯別の単価)がありません。メディコムにご連絡ください' using errcode = 'P0001';
  end if;
  v_preset := kouji.sim_preset_of(v_rn, v_rm, v_rd, v_re);
  v_fixdeg := coalesce(v_preset in ('A', 'C'), false);
  v_spr := v_pn * v_rn + v_pm * v_rm + v_pd * v_rd + v_pe * v_re;

  for e in select x from jsonb_array_elements(p_monthly) x order by (x->>'m')::int loop
    b := (e->>'fee')::bigint;
    k := nullif(e->>'kwh', '')::numeric;
    d := false;
    v_dm := 0;
    if b <= 0 then
      a := 0;
    else
      if k is null or k <= 0 then
        d := true;
        k := round(b / c_before, 1);
      end if;
      -- 夜の使用量 − 夜の基準量 × 台数(× R)
      v_over := k * v_re - v_cap * p_units * v_rsum;
      a := round(greatest(0, ((v_fixed - v_camp) * v_rsum + k * v_spr + v_px * greatest(0, v_over)) / v_rsum));
      -- 劣化
      if v_fixdeg then
        if v_over > 0 then v_dm := c_deg_cap * p_units; end if;
      else
        -- v_w = (E − 195×台数) × R。E ÷ 0.3 − 650×台数 = v_w ÷ (0.3 × R)
        v_w := k * v_re - c_deg_ethr * p_units * v_rsum;
        if v_w > 0 then
          v_dm := least(c_deg_cap * p_units, round(c_deg_k * (v_w / (0.3 * v_rsum)) ^ 2));
        end if;
      end if;
    end if;
    v_before := v_before + b;
    v_after  := v_after + a;
    v_dsum   := v_dsum + v_dm;
    v_months := v_months || jsonb_build_array(jsonb_build_object(
      'm', (e->>'m')::int, 'kwh', k, 'kwh_derived', d, 'before', b, 'after', a, 'saving', b - a));
  end loop;
  v_s  := v_before - v_after;
  v_dy := round(v_deg * v_dsum);
  fb := v_before; fa := v_after; fp := p_price; fd := v_dy; fm := v_cum = 'manufacturer';
  foreach r in array p_scen loop
    fr := r;
    c15 := round(kouji.sim_cum_at(fb, fa, fr, fm, fd, 15)::numeric);
    c20 := round(kouji.sim_cum_at(fb, fa, fr, fm, fd, 20)::numeric);
    pb := null;
    for n in 1..100 loop
      if kouji.sim_cum_at(fb, fa, fr, fm, fd, n) >= fp then
        lo := n - 1; hi := n;
        for it in 1..60 loop
          mid := (lo + hi) / 2;
          if kouji.sim_cum_at(fb, fa, fr, fm, fd, mid) >= fp then hi := mid; else lo := mid; end if;
        end loop;
        pb := hi::numeric;
        exit;
      end if;
    end loop;
    v_sc := v_sc || jsonb_build_array(jsonb_build_object(
      'rate', r, 'cum15', c15, 'cum20', c20, 'net15', c15 - p_price, 'net20', c20 - p_price,
      'payback_years', round(pb, 1)));
  end loop;
  return jsonb_build_object(
    'method', 'tou',                                         -- 016: 時間帯比率の一般式
    'cum_method', v_cum,
    'degradation_model', 'empirical',
    'degradation_rate', v_deg,
    'degradation_year', v_dy,
    'degradation_kind', case when v_fixdeg then 'fixed' else 'evening' end,   -- fixed = A・C と同じ割合 / evening = 夜の使用量の式
    'shift_pattern', v_preset,
    'before_year', v_before, 'after_year', v_after, 'saving_year', v_s,
    'saving_rate', case when v_before > 0 then round(v_s::numeric / v_before, 4) end,
    'fixed_fee', v_fixed, 'unit_price_night', v_pn, 'unit_price_morning', v_pm, 'unit_price_day', v_pd, 'unit_price_evening', v_pe,
    'evening_excess_price', v_px, 'evening_cap_kwh', v_cap, 'price_area', p_model->>'price_area', 'units', p_units,
    'campaign_on', (p_model->>'campaign_on')::boolean, 'campaign_amount', (p_model->>'campaign_amount')::numeric,
    'unit_price_before_fallback', c_before, 'purchase_price', p_price,
    'months', v_months, 'scenarios', v_sc);
end
$$;

-- ---------------------------------------------------------------------
-- 4. 保存(015 と同じ + sim_calc_tou で計算)
-- ---------------------------------------------------------------------
create or replace function kouji.sim_save(p jsonb, p_channel text, p_agency uuid)
returns kouji.simulations
language plpgsql
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 入力基準の換算単価(kouji.sim_calc_tou の c_before と同じ)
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
  v_model  jsonb;
  v_basis  text;
  v_bm     int;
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

  -- 入力基準(014)。送られてこない(古い画面)は null = 従来どおり
  v_basis := nullif(p->>'input_basis', '');
  if v_basis is not null and v_basis not in ('fee', 'kwh', 'both') then
    raise exception '推計の基準(料金から / 使用量から / 両方)を選んでください' using errcode = 'P0001';
  end if;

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
    if v_tp not in ('A', 'B', 'C') or v_tp is distinct from kouji.sim_preset_of(v_n, v_mo, v_d, v_ev) then
      v_tp := 'custom';
    end if;
  end if;

  -- 月別(12か月そろっていること)
  if jsonb_typeof(p->'monthly') <> 'array' or jsonb_array_length(p->'monthly') <> 12 then
    raise exception '月別の料金を12か月分入力してください' using errcode = 'P0001';
  end if;
  for i in 1..12 loop
    e := null;
    select x into e from jsonb_array_elements(p->'monthly') x
     where jsonb_typeof(x) = 'object' and x->>'m' = i::text limit 1;
    if e is null then raise exception '月別の料金を12か月分入力してください' using errcode = 'P0001'; end if;
    v_est := coalesce(e->>'est', '') = 'true';
    if v_basis = 'kwh' then
      -- 使用量基準: 使用量が必須。料金は送られてきた値を使わず 使用量 × 44.25
      v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, true), 1);
      v_fee := round(v_kwh * c_before);
      v_fill := case when v_est then null else 'fee' end;
    elsif v_basis = 'both' then
      -- 料金と使用量の両方(実績)。入力した値はそのまま、片方だけの月(fill = 補った側)はサーバーで 44.25円/kWh で補い直す
      v_fill := case when v_est then null else nullif(e->>'fill', '') end;
      if v_fill = 'fee' then
        v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, true), 1);
        v_fee := round(v_kwh * c_before);
      elsif v_fill = 'kwh' then
        v_fee := round(kouji.sim_num(e->>'fee', i || '月の電気料金', 0, 9999999, true));
        v_kwh := round(v_fee / c_before, 1);
      else
        v_fill := null;
        v_fee := round(kouji.sim_num(e->>'fee', i || '月の電気料金', 0, 9999999, true));
        -- 入力した月は使用量も必須。推計の月は無くてもよい(無ければ計算で 料金 ÷ 44.25)
        v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, not v_est), 1);
      end if;
    else
      v_fee := round(kouji.sim_num(e->>'fee', i || '月の電気料金', 0, 9999999, true));
      if v_basis = 'fee' then
        -- 料金基準: 入力された使用量は使わない(計算で 料金 ÷ 44.25 に逆算)
        v_kwh := null;
        v_fill := null;
      else
        v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, false), 1);
        -- 表示用の印(011)。決まった値以外・合わない組み合わせは黙って捨てる(保存は止めない)
        v_fill := nullif(e->>'fill', '');
        if v_est or v_fill not in ('fee', 'kwh') or (v_fill = 'kwh' and v_kwh is null) then
          v_fill := null;
        end if;
      end if;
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
    raise exception '%', case when v_basis = 'kwh' then '使用量を入力してください'
                              when v_basis = 'both' then '電気料金か使用量を入力してください' else '電気料金を入力してください' end
      using errcode = 'P0001';
  end if;

  -- 時間帯単価はお客様のエリアの値(関西は設定の値)。model_snapshot にもエリアの単価を入れる
  v_model := kouji.sim_model_for_area(kouji.sim_model_of(st), p->>'area');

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
  v_bm                := kouji.sim_num(p->>'base_month', '基準月', 1, 12, true)::int;
  s.base_month        := v_bm;
  if v_basis is null then
    s.base_fee := round(kouji.sim_num(p->>'base_fee', '基準月の電気料金', 1, 9999999, true))::bigint;
    s.base_kwh := round(kouji.sim_num(p->>'base_kwh', '基準月の使用量', 0, 99999, false), 1);
  else
    -- 入力基準があるときは、基準月の値を月別(サーバーで換算し直した値)から取る
    select (x->>'fee')::bigint, nullif(x->>'kwh', '')::numeric into s.base_fee, s.base_kwh
      from jsonb_array_elements(v_month) x where (x->>'m')::int = v_bm;
    if coalesce(s.base_fee, 0) < 1 then
      raise exception '%', v_bm || case when v_basis = 'kwh' then '月の使用量を入力してください'
                                        when v_basis = 'both' then '月の電気料金か使用量を入力してください' else '月の電気料金を入力してください' end
        using errcode = 'P0001';
    end if;
  end if;
  s.monthly           := v_month;
  s.input_basis       := v_basis;
  s.reduction_rate_snapshot := null;
  s.unit_price_snapshot     := null;
  s.scenario_snapshot := to_jsonb(st.scenario_rates);
  s.cum_method        := st.cum_method;
  s.degradation_rate  := st.degradation_rate;
  s.time_ratio        := jsonb_build_object('night', v_n, 'morning', v_mo, 'day', v_d, 'evening', v_ev);
  s.time_pattern      := v_tp;
  s.shift_pattern     := kouji.sim_preset_of(v_n, v_mo, v_d, v_ev);   -- 016: プリセットと同じ割合ならその記号(劣化の式の見分け)
  s.shift_coef        := null;                                         -- 016: 係数は使わない
  s.model_snapshot    := v_model;
  s.result            := kouji.sim_calc_tou(v_month, s.purchase_price, s.units, s.time_ratio,
                                            v_model, st.scenario_rates, st.cum_method, st.degradation_rate)
                         || jsonb_build_object('input_basis', v_basis);
  s.note              := nullif(btrim(coalesce(p->>'note', '')), '');

  if cur.id is not null then
    update kouji.simulations set
      lead_id = s.lead_id, customer_name = s.customer_name, area = s.area, contract_capacity = s.contract_capacity,
      plan = s.plan, units = s.units, purchase_price = s.purchase_price, base_month = s.base_month,
      base_fee = s.base_fee, base_kwh = s.base_kwh, monthly = s.monthly, input_basis = s.input_basis,
      reduction_rate_snapshot = s.reduction_rate_snapshot, unit_price_snapshot = s.unit_price_snapshot,
      scenario_snapshot = s.scenario_snapshot, cum_method = s.cum_method, degradation_rate = s.degradation_rate,
      time_ratio = s.time_ratio, time_pattern = s.time_pattern,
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
                                   plan, units, purchase_price, base_month, base_fee, base_kwh, monthly, input_basis,
                                   reduction_rate_snapshot, unit_price_snapshot, scenario_snapshot, cum_method, degradation_rate,
                                   time_ratio, time_pattern, shift_pattern, shift_coef, model_snapshot, result, note)
    values (coalesce(v_id, gen_random_uuid()), s.channel, s.agency_id, s.owner_user_id, s.lead_id, s.customer_name, s.area,
            s.contract_capacity, s.plan, s.units, s.purchase_price, s.base_month, s.base_fee, s.base_kwh, s.monthly, s.input_basis,
            s.reduction_rate_snapshot, s.unit_price_snapshot, s.scenario_snapshot, s.cum_method, s.degradation_rate,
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
-- 5. 設定の保存(時間帯別単価。オーナーだけ)
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric,
  p_unit_price_night numeric, p_unit_price_morning numeric, p_unit_price_day numeric, p_unit_price_evening numeric,
  p_evening_excess_price numeric, p_evening_cap_kwh numeric,
  p_campaign_on boolean, p_campaign_amount numeric, p_cum_method text, p_degradation_rate numeric)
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
  if p_unit_price_night is null or round(p_unit_price_night, 3) <= 0 or p_unit_price_night > 100
     or p_unit_price_morning is null or round(p_unit_price_morning, 3) <= 0 or p_unit_price_morning > 100
     or p_unit_price_day is null or round(p_unit_price_day, 3) <= 0 or p_unit_price_day > 100
     or p_unit_price_evening is null or round(p_unit_price_evening, 3) <= 0 or p_unit_price_evening > 100 then
    raise exception '時間帯ごとの単価は 0 より大きく 100 以下(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  if p_evening_excess_price is null or p_evening_excess_price < 0 or p_evening_excess_price > 100 then
    raise exception '夜の超過単価は 0〜100(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  if p_evening_cap_kwh is null or round(p_evening_cap_kwh, 1) <= 0 or p_evening_cap_kwh > 9999 then
    raise exception '夜の基準量は 0 より大きく 9,999 以下(kWh/月・1台あたり)で入力してください' using errcode = 'P0001';
  end if;
  if p_campaign_on is null then
    raise exception 'キャンペーンの適用を選んでください' using errcode = 'P0001';
  end if;
  if p_campaign_amount is null or p_campaign_amount < 0 or p_campaign_amount > 99999 then
    raise exception 'キャンペーン割引は 0〜99,999円/月で入力してください' using errcode = 'P0001';
  end if;
  if p_cum_method is null or p_cum_method not in ('symmetric', 'manufacturer') then
    raise exception '累計の計算方式を選んでください' using errcode = 'P0001';
  end if;
  if p_degradation_rate is null or p_degradation_rate < 0 or p_degradation_rate > 5 then
    raise exception '劣化の倍率は 0〜5 で入力してください(既定 1.0、0 で劣化なし)' using errcode = 'P0001';
  end if;
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set scenario_rates = v, fixed_fee = round(p_fixed_fee, 2),
         unit_price_night = round(p_unit_price_night, 3), unit_price_morning = round(p_unit_price_morning, 3),
         unit_price_day = round(p_unit_price_day, 3), unit_price_evening = round(p_unit_price_evening, 3),
         evening_excess_price = round(p_evening_excess_price, 3), evening_cap_kwh = round(p_evening_cap_kwh, 1),
         campaign_on = p_campaign_on, campaign_amount = round(p_campaign_amount),
         cum_method = p_cum_method, degradation_rate = round(p_degradation_rate, 2),
         updated_at = now(), updated_by = auth.uid()
   where id;
  return kouji.sim_settings_admin();
end
$$;

-- ---------------------------------------------------------------------
-- 6. 実行権限
-- ---------------------------------------------------------------------
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, numeric, numeric, numeric, boolean, numeric, text, numeric)
  from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, numeric, numeric, numeric, boolean, numeric, text, numeric)
  to authenticated;
revoke all on function kouji.sim_model_of(kouji.sim_settings)                                       from public, anon, authenticated;
revoke all on function kouji.sim_preset_of(numeric, numeric, numeric, numeric)                      from public, anon, authenticated;
revoke all on function kouji.sim_area_tou(text)                                                     from public, anon, authenticated;
revoke all on function kouji.sim_model_for_area(jsonb, text)                                        from public, anon, authenticated;
revoke all on function kouji.sim_calc_tou(jsonb, bigint, int, jsonb, jsonb, numeric[], text, numeric) from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                                            from public, anon, authenticated;

commit;

-- 確認用(実行後に流す。いずれもキャンペーンOFF・劣化の倍率1・メーカー方式)
-- select unit_price_night, unit_price_morning, unit_price_day, unit_price_evening, evening_excess_price, evening_cap_kwh from kouji.sim_settings;
--   → 25.507 / 25.606 / 25.374 / 23.218 / 6.424 / 266
--
-- 料金から推計(関西の季節指数)の月別を作って計算する。期待値は DESIGN-agency.md「時間帯比率の一般式」の検算を参照
-- with st as (select kouji.sim_model_of(s) || '{"campaign_on": false}' as m, s.scenario_rates as sc from kouji.sim_settings s where s.id),
--      ix as (select * from unnest(array[1,2,3,4,5,6,7,8,9,10,11,12], array[0.75,0.7,0.55,0.5,0.55,0.65,0.9,1.0,0.85,0.55,0.6,0.75]) t(m, ix)),
--      cases(name, bm, fee, ratio) as (values
--        ('宍戸 1:3:3:0・8月30,000円', 8, 30000, '{"night":1,"morning":3,"day":3,"evening":0}'::jsonb),
--        ('龍園 B・9月35,218円',        9, 35218, '{"night":1,"morning":2,"day":4,"evening":3}'::jsonb))
-- select c.name, r->'before_year' as before, r->'after_year' as after, r->'degradation_year' as deg, r->'shift_pattern' as preset
--   from cases c, st,
--        lateral (select kouji.sim_calc_tou(
--          (select jsonb_agg(jsonb_build_object('m', ix.m, 'fee',
--                  case when ix.m = c.bm then c.fee else round(c.fee / (select i2.ix from ix i2 where i2.m = c.bm) * ix.ix) end, 'kwh', null))
--             from ix), 2000000, 1, c.ratio, st.m, st.sc, 'manufacturer', 1) r) x;
-- select (kouji.sim_calc_tou((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', 452)) from generate_series(1, 12) m),
--         2000000, 1, '{"night":1,"morning":2,"day":1,"evening":6}', kouji.sim_model_of(s) || '{"campaign_on": false}', s.scenario_rates,
--         'manufacturer', 1))->'after_year' from kouji.sim_settings s where s.id;   -- 452kWh・A
--
-- エリア別の係数(452kWh×12か月・キャンペーンOFF・1台)。森さんの検証値(誤差1,000円以内)と sim.html の calc() の値が一致すること
--   四国 1:2:1:6 → 144,960前後 / 四国 1:3:3:0 → 152,149前後 / 東京 1:2:1:6 → 163,620前後 / 関西 1:2:1:6 → 152,118(従来と同じ)
-- select c.area, c.ratio, (kouji.sim_calc_tou((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', 452)) from generate_series(1, 12) m),
--         2000000, 1, c.ratio, kouji.sim_model_for_area(kouji.sim_model_of(s) || '{"campaign_on": false}', c.area), s.scenario_rates,
--         'manufacturer', 1))->'after_year' as after_year
--   from kouji.sim_settings s,
--        (values ('四国', '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb), ('四国', '{"night":1,"morning":3,"day":3,"evening":0}'::jsonb),
--                ('東京', '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb), ('関西', '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb)) c(area, ratio)
--  where s.id;
-- select conname, pg_get_constraintdef(oid) from pg_constraint where conname = 'simulations_input_basis_chk';   -- 'both' を含むこと
