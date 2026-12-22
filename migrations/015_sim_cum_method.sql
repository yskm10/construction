-- =====================================================================
-- 015_sim_cum_method.sql  累計削減額・差引後・回収年数の計算方式(メーカー方式 / 対称前提)と劣化率
--
-- 森さん決定(2026-12-22)。基本的にメーカー版に合わせる。
--   ・メーカー版は上昇率シナリオで「導入後の電気料金は初年度の金額で20年間固定、導入しない場合の電気料金だけが上昇する」
--     非対称の前提で累計を出している。これを既定(manufacturer)にする。対称前提(symmetric)も選択肢として残す。
--   ・メーカー版は年ごとに削減額が少しずつ減る(劣化率)。龍園ケースの実測: 初年度削減 131,385円、上昇率0%の20年累計
--     2,619,039円(単純20倍 2,627,700円より 8,661円少ない)= 年 約0.035%。劣化率 d(既定 0.00035)を設定に追加する。
--
--   記号: B = 導入前の年額、A = 導入後の年額、S = B − A(初年度の削減額)、r = 上昇率、d = 劣化率、q = 1 − d、g = (1+r) × q
--         G(x, n) = 1 + x + … + x^(n−1) = (x^n − 1) ÷ (x − 1)(x = 1 は n)
--   劣化率(両方式共通): n年目の削減額に q^(n−1) を掛ける(1年目は初年度の削減額のまま)
--   symmetric(対称前提):
--     n年目の削減額 = S × (1+r)^(n−1) × q^(n−1)
--     n年累計 = S × G(g, n)(d = 0 なら 009〜014 と同じ S × ((1+r)^n − 1) ÷ r、r = 0 は S × n)
--     回収年数 = ln(1 + (g − 1) × 購入価格 ÷ S) ÷ ln(g)(g = 1 は 購入価格 ÷ S。S ≦ 0、または g < 1 で累計の上限
--               S ÷ (1 − g) が購入価格に届かないときは回収できない = null)
--   manufacturer(メーカー方式・既定):
--     n年目の削減額 = (B × (1+r)^n − A) × q^(n−1)(導入なしの料金は1年目から上昇率を掛ける。導入後 A は固定)
--     n年累計 = B × (1+r) × G(g, n) − A × G(q, n)(d = 0 なら B × (1+r) × ((1+r)^n − 1) ÷ r − A × n)
--     r = 0 は対称前提と同じ式(S × G(q, n))
--     回収年数 = 上の累計(n を連続の年数 t にした式)が購入価格に達する t(二分法。100年で届かなければ null)
--     ※ 「1年目は初年度の金額のまま(k = 0〜n−1)」の式では龍園ケースが 4,545,457円になり、メーカー版の実測 4,758,235円と
--       4.5% ずれる。「1年目から上昇(k = 1〜n)」の式は劣化なしで 4,766,396円(差 +0.17%)で合うため、こちらを採用した。
--   どちらも初年度の金額(導入前・導入後・削減額・削減率・月別)は変わらない。差引後 = 累計 − 購入価格。
--   ※ sim.html の calc() も同じ式(保存前の試算表示用)。式を変えるときは両方を直すこと
--
-- 変えるもの
--   ・kouji.sim_settings.cum_method('manufacturer' | 'symmetric'、既定 manufacturer)。オーナーだけが変更できる
--   ・kouji.sim_settings.degradation_rate(劣化率/年、既定 0.00035、0〜5%)。オーナーだけが変更できる
--   ・kouji.simulations.cum_method / degradation_rate(保存した時点の方式・劣化率。015 より前の保存分は null = 対称前提・劣化なし)。
--     result.cum_method / result.degradation_rate にも入れる
--   ・kouji.sim_calc_model に方式・劣化率を受け取る版(9引数)を追加。013 の7引数版は対称前提・劣化なしで9引数版を呼ぶだけにする
--   ・kouji.sim_save を置き換え(014 と同じ + 設定の今の方式・劣化率で計算し、方式・劣化率を保存)
--   ・kouji.sim_settings_public / sim_settings_admin に cum_method・degradation_rate を追加(代理店の画面の試算にも使う。代理店に設定欄は出さない)
--   ・kouji.sim_summary に cum_method を追加(一覧の回収年数の方式表示)
--   ・設定の保存は kj_admin_save_sim_settings(…013 の8つ…, p_cum_method, p_degradation_rate)。
--     013 の8引数版は方式・劣化率を変えずに保存する(古い画面でも保存できる)
--   ・保存済みのシミュレーションは変えない(保存した結果のまま表示する)
--
-- 前提: 009〜014 を実行済み(014 → 015 の順に実行)。015 は未実行の前提で整理した(方式だけの旧 015 を実行していた場合は
--       末尾の「旧 015 を実行済みのとき」を参照)。
-- 注意: 012・013・014 を後から流し直すと sim_save などが戻る。そのときは続けて 015 も流し直すこと
--       (009 → 010 → 011 → 012 → 013 → 014 → 015)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 列
-- ---------------------------------------------------------------------
-- 既存の設定行(1行)は列の追加時に既定値 manufacturer・0.00035 が入る
alter table kouji.sim_settings
  add column if not exists cum_method text not null default 'manufacturer';
alter table kouji.sim_settings alter column cum_method set default 'manufacturer';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'sim_settings_cum_method_chk' and conrelid = 'kouji.sim_settings'::regclass) then
    alter table kouji.sim_settings add constraint sim_settings_cum_method_chk
      check (cum_method in ('symmetric', 'manufacturer'));
  end if;
end $$;
comment on column kouji.sim_settings.cum_method is
  '累計削減額・回収年数の計算方式 manufacturer = メーカー方式(導入後は初年度の金額で固定、導入しない場合だけ上昇。既定)/ symmetric = 対称前提(導入前・導入後とも上昇率で上がる)。015 で追加';

alter table kouji.sim_settings
  add column if not exists degradation_rate numeric not null default 0.00035;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'sim_settings_degradation_rate_chk' and conrelid = 'kouji.sim_settings'::regclass) then
    alter table kouji.sim_settings add constraint sim_settings_degradation_rate_chk
      check (degradation_rate >= 0 and degradation_rate <= 0.05);
  end if;
end $$;
comment on column kouji.sim_settings.degradation_rate is
  '劣化率(/年。0.00035 = 0.035%)。n年目の削減額に (1 − 劣化率)^(n−1) を掛ける(累計・回収年数。両方式共通)。0〜5%。015 で追加';

alter table kouji.simulations
  add column if not exists cum_method text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'simulations_cum_method_chk' and conrelid = 'kouji.simulations'::regclass) then
    alter table kouji.simulations add constraint simulations_cum_method_chk
      check (cum_method is null or cum_method in ('symmetric', 'manufacturer'));
  end if;
end $$;
comment on column kouji.simulations.cum_method is
  '保存した時点の累計の計算方式 symmetric / manufacturer。015 より前の保存分は null(対称前提で計算していた)';

alter table kouji.simulations
  add column if not exists degradation_rate numeric;
comment on column kouji.simulations.degradation_rate is
  '保存した時点の劣化率(/年)。015 より前の保存分は null(劣化なしで計算していた)';

-- ---------------------------------------------------------------------
-- 2. 計算(方式・劣化率つき。013 の7引数版と同じ + 累計・回収年数の方式と劣化率)
--   p_cum = 'manufacturer' | 'symmetric'(null・それ以外は symmetric。sim_save は設定の値を渡す)
--   p_deg = 劣化率(null は 0)
--   累計は sim.html と同じく倍精度で計算し、最後に numeric にして円に丸める
-- ---------------------------------------------------------------------
-- 等比数列の和 G(x, t) = (x^t − 1) ÷ (x − 1)(x = 1 は t)。t は小数も可(回収年数の二分法)
create or replace function kouji.sim_geo(x double precision, t double precision)
returns double precision
language sql immutable
set search_path = ''
as $$
  select case when abs(x - 1) < 1e-12 then t else (power(x, t) - 1) / (x - 1) end
$$;

-- 旧 015(方式だけの8引数版)を実行していた場合に残らないようにする
drop function if exists kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[], text);

create or replace function kouji.sim_calc_model(p_monthly jsonb, p_price bigint, p_units int, p_pattern text, p_coef numeric,
                                                p_model jsonb, p_scen numeric[], p_cum text, p_deg numeric)
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 使用量が無い月の逆算に使う導入前単価(010 と同じ。sim.html の UNIT_PRICE_BEFORE)
  v_cum    text := case when p_cum = 'manufacturer' then 'manufacturer' else 'symmetric' end;
  v_deg    numeric := coalesce(p_deg, 0);
  v_flat   boolean := coalesce(p_pattern = 'B', false);   -- null(012 の6引数版から)は移行上限方式
  v_fixed  numeric := (p_model->>'fixed_fee')::numeric;
  v_bat    numeric := (p_model->>'unit_price_battery')::numeric;
  v_norm   numeric := (p_model->>'unit_price_normal')::numeric;
  v_ub     numeric := coalesce((p_model->>'unit_price_b')::numeric, 24.79);
  v_camp   numeric := case when (p_model->>'campaign_on')::boolean then (p_model->>'campaign_amount')::numeric else 0 end;
  v_cap    numeric;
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
  -- 累計・回収年数(倍精度。sim.html の cumAt / payback と同じ)
  fb       double precision;
  fa       double precision;
  fs       double precision;
  fr       double precision;
  fq       double precision;
  fg       double precision;
  fp       double precision;
  fx       double precision;
  lo       double precision;
  hi       double precision;
  mid      double precision;
  it       int;
begin
  if not v_flat then
    v_cap := round((p_model->>'shift_cap_per_unit')::numeric * p_units * p_coef, 1);
  end if;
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
      if v_flat then
        a := round(greatest(0, v_fixed + v_ub * k - v_camp));
      else
        a := round(greatest(0, v_fixed + v_bat * least(k, v_cap) + v_norm * greatest(0, k - v_cap) - v_camp));
      end if;
    end if;
    v_before := v_before + b;
    v_after  := v_after + a;
    v_months := v_months || jsonb_build_array(jsonb_build_object(
      'm', (e->>'m')::int, 'kwh', k, 'kwh_derived', d, 'before', b, 'after', a, 'saving', b - a));
  end loop;
  v_s := v_before - v_after;
  fb := v_before; fa := v_after; fs := v_s; fp := p_price; fq := 1 - v_deg;
  foreach r in array p_scen loop
    fr := r; fg := (1 + fr) * fq;
    if r = 0 or v_cum = 'symmetric' then
      -- n年目の削減額 = S × g^(n−1)。r = 0 はメーカー方式も同じ式
      c15 := round((fs * kouji.sim_geo(fg, 15))::numeric);
      c20 := round((fs * kouji.sim_geo(fg, 20))::numeric);
      if fs <= 0 then
        pb := null;
      elsif abs(fg - 1) < 1e-12 then
        pb := (fp / fs)::numeric;
      else
        fx := 1 + (fg - 1) * fp / fs;                        -- g < 1 で累計の上限が購入価格に届かなければ 0 以下
        pb := case when fx > 0 then (ln(fx) / ln(fg))::numeric end;
      end if;
    else
      -- メーカー方式: n年目の削減額 = (B × (1+r)^n − A) × q^(n−1)。導入後 A は固定、導入なしの B だけが1年目から上がる
      c15 := round((fb * (1 + fr) * kouji.sim_geo(fg, 15) - fa * kouji.sim_geo(fq, 15))::numeric);
      c20 := round((fb * (1 + fr) * kouji.sim_geo(fg, 20) - fa * kouji.sim_geo(fq, 20))::numeric);
      hi := 100;
      if fb * (1 + fr) * kouji.sim_geo(fg, hi) - fa * kouji.sim_geo(fq, hi) < fp then
        pb := null;                                         -- 100年で届かない
      else
        lo := 0;
        for it in 1..60 loop
          mid := (lo + hi) / 2;
          if fb * (1 + fr) * kouji.sim_geo(fg, mid) - fa * kouji.sim_geo(fq, mid) >= fp then hi := mid; else lo := mid; end if;
        end loop;
        pb := hi::numeric;
      end if;
    end if;
    v_sc := v_sc || jsonb_build_array(jsonb_build_object(
      'rate', r, 'cum15', c15, 'cum20', c20, 'net15', c15 - p_price, 'net20', c20 - p_price,
      'payback_years', round(pb, 1)));
  end loop;
  return jsonb_build_object(
    'method', 'shift_cap',                                   -- 012 と同じ(画面の「今の方式」の判定)
    'tariff', case when v_flat then 'flat' else 'cap' end,   -- 013: flat = B の一律単価 / cap = 移行上限方式
    'cum_method', v_cum,                                     -- 015: 累計・回収年数の方式
    'degradation_rate', v_deg,                               -- 015: 劣化率(/年)
    'shift_pattern', p_pattern,
    'before_year', v_before, 'after_year', v_after, 'saving_year', v_s,
    'saving_rate', case when v_before > 0 then round(v_s::numeric / v_before, 4) end,
    'fixed_fee', v_fixed, 'unit_price_battery', v_bat, 'unit_price_normal', v_norm,
    'unit_price_flat', case when v_flat then v_ub end,
    'shift_cap_per_unit', (p_model->>'shift_cap_per_unit')::numeric, 'units', p_units,
    'shift_coef', case when v_flat then null else p_coef end,
    'shift_cap', v_cap, 'campaign_on', (p_model->>'campaign_on')::boolean, 'campaign_amount', (p_model->>'campaign_amount')::numeric,
    'unit_price_before_fallback', c_before, 'purchase_price', p_price,
    'months', v_months, 'scenarios', v_sc);
end
$$;

-- 013 の7引数版: 対称前提・劣化なしで計算する(015 以降 sim_save からは呼ばない)
create or replace function kouji.sim_calc_model(p_monthly jsonb, p_price bigint, p_units int, p_pattern text, p_coef numeric,
                                                p_model jsonb, p_scen numeric[])
returns jsonb
language sql immutable
set search_path = ''
as $$
  select kouji.sim_calc_model(p_monthly, p_price, p_units, p_pattern, p_coef, p_model, p_scen, 'symmetric'::text, 0::numeric)
$$;
comment on function kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[]) is
  '013 の版(対称前提・劣化なし)。015 以降は 方式・劣化率つきの kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[], text, numeric) を使う';

-- ---------------------------------------------------------------------
-- 3. 設定の返し方・一覧(cum_method・degradation_rate を追加)
-- ---------------------------------------------------------------------
create or replace function kouji.sim_settings_public()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates), 'cum_method', st.cum_method,
                            'degradation_rate', st.degradation_rate) || kouji.sim_model_of(st)
    from kouji.sim_settings st where st.id
$$;

create or replace function kouji.sim_settings_admin()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates), 'cum_method', st.cum_method,
                            'degradation_rate', st.degradation_rate, 'updated_at', st.updated_at)
         || kouji.sim_model_of(st)
    from kouji.sim_settings st where st.id
$$;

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
    'cum_method', coalesce(s.cum_method, s.result->>'cum_method'),
    'saving_year', s.result->'saving_year', 'before_year', s.result->'before_year',
    'scenarios', s.result->'scenarios',
    'created_at', s.created_at, 'updated_at', s.updated_at)
$$;

-- ---------------------------------------------------------------------
-- 4. 保存(014 と同じ + 設定の今の累計方式・劣化率で計算し、方式・劣化率を保存)
-- ---------------------------------------------------------------------
create or replace function kouji.sim_save(p jsonb, p_channel text, p_agency uuid)
returns kouji.simulations
language plpgsql
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 入力基準の換算単価(kouji.sim_calc_model の c_before = unit_price_before_fallback と同じ)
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
  if v_basis is not null and v_basis not in ('fee', 'kwh') then
    raise exception '推計の基準(料金から / 使用量から)を選んでください' using errcode = 'P0001';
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
    v_est := coalesce(e->>'est', '') = 'true';
    if v_basis = 'kwh' then
      -- 使用量基準: 使用量が必須。料金は送られてきた値を使わず 使用量 × 44.25
      v_kwh := round(kouji.sim_num(e->>'kwh', i || '月の使用量', 0, 99999, true), 1);
      v_fee := round(v_kwh * c_before);
      v_fill := case when v_est then null else 'fee' end;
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
    raise exception '%', case when v_basis = 'kwh' then '使用量を入力してください' else '電気料金を入力してください' end
      using errcode = 'P0001';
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
      raise exception '%', v_bm || case when v_basis = 'kwh' then '月の使用量を入力してください' else '月の電気料金を入力してください' end
        using errcode = 'P0001';
    end if;
  end if;
  s.monthly           := v_month;
  s.input_basis       := v_basis;
  s.reduction_rate_snapshot := null;
  s.unit_price_snapshot     := null;                 -- 012 以降は単価方式ではない(model_snapshot を見る)
  s.scenario_snapshot := to_jsonb(st.scenario_rates);
  s.cum_method        := st.cum_method;               -- 015: 保存した時点の累計の方式(画面から送られた値は使わない)
  s.degradation_rate  := st.degradation_rate;         -- 015: 保存した時点の劣化率(同上)
  s.time_ratio        := jsonb_build_object('night', v_n, 'morning', v_mo, 'day', v_d, 'evening', v_ev);
  s.time_pattern      := v_tp;
  s.shift_pattern     := v_pat->>'pattern';
  -- 013: B(昼間在宅型)は移行上限を使わないので係数なし
  s.shift_coef        := case when s.shift_pattern = 'B' then null else (v_pat->>'coef')::numeric end;
  s.model_snapshot    := v_model;
  s.result            := kouji.sim_calc_model(v_month, s.purchase_price, s.units, s.shift_pattern, s.shift_coef,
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
-- 5. 設定の保存(累計の方式・劣化率を追加。オーナーだけ)
-- ---------------------------------------------------------------------
-- 旧 015(方式だけの9引数版)を実行していた場合に残らないようにする
drop function if exists public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric, text);

create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric, p_unit_price_battery numeric, p_unit_price_normal numeric,
  p_shift_cap_per_unit numeric, p_campaign_on boolean, p_campaign_amount numeric, p_unit_price_b numeric,
  p_cum_method text, p_degradation_rate numeric)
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
  if p_unit_price_b is null or round(p_unit_price_b, 2) <= 0 or p_unit_price_b > 100 then
    raise exception '昼間在宅型の単価は 0 より大きく 100 以下(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  if p_cum_method is null or p_cum_method not in ('symmetric', 'manufacturer') then
    raise exception '累計の計算方式を選んでください' using errcode = 'P0001';
  end if;
  if p_degradation_rate is null or p_degradation_rate < 0 or p_degradation_rate > 0.05 then
    raise exception '劣化率は 0〜5%%/年で入力してください' using errcode = 'P0001';
  end if;
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set scenario_rates = v, fixed_fee = round(p_fixed_fee, 2),
         unit_price_battery = round(p_unit_price_battery, 2), unit_price_normal = round(p_unit_price_normal, 2),
         shift_cap_per_unit = round(p_shift_cap_per_unit, 1),
         campaign_on = p_campaign_on, campaign_amount = round(p_campaign_amount),
         unit_price_b = round(p_unit_price_b, 2), cum_method = p_cum_method,
         degradation_rate = round(p_degradation_rate, 6),
         updated_at = now(), updated_by = auth.uid()
   where id;
  return kouji.sim_settings_admin();
end
$$;

-- 013 の版(方式・劣化率なし)。古い画面から押されたときは、累計の方式・劣化率を今のまま変えずに保存する
create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric, p_unit_price_battery numeric, p_unit_price_normal numeric,
  p_shift_cap_per_unit numeric, p_campaign_on boolean, p_campaign_amount numeric, p_unit_price_b numeric)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return public.kj_admin_save_sim_settings(p_scenario_rates, p_fixed_fee, p_unit_price_battery, p_unit_price_normal,
           p_shift_cap_per_unit, p_campaign_on, p_campaign_amount, p_unit_price_b,
           (select st.cum_method from kouji.sim_settings st where st.id),
           (select st.degradation_rate from kouji.sim_settings st where st.id));
end
$$;

-- ---------------------------------------------------------------------
-- 6. 実行権限
-- ---------------------------------------------------------------------
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric, text, numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric, text, numeric) to authenticated;
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric) to authenticated;

revoke all on function kouji.sim_geo(double precision, double precision)                                from public, anon, authenticated;
revoke all on function kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[], text, numeric) from public, anon, authenticated;
revoke all on function kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[])       from public, anon, authenticated;
revoke all on function kouji.sim_settings_public()                                                    from public, anon, authenticated;
revoke all on function kouji.sim_settings_admin()                                                     from public, anon, authenticated;
revoke all on function kouji.sim_summary(kouji.simulations)                                           from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                                              from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select cum_method, degradation_rate from kouji.sim_settings;   -- manufacturer / 0.00035(既定)
--
-- 検算(龍園ケース。014 の検算と同じ月別: 9月 35,218円・関西の季節指数・パターンB・料金基準・キャンペーンOFF)
--   導入前 B = 345,965円、導入後 A = 214,605円、初年度削減 S = 131,360円(方式・劣化率で変わらない)
--   q = 0.99965、G(q, 20) = (1 − 0.99965^20) ÷ 0.00035 ≒ 19.93364
--   ※ 下の値は手計算(実行後に下の SQL で確かめる)
--   0%・20年(両方式):         131,360 × 19.93364 ≒ 2,618,48x円
--                              (メーカー版の実測 S = 131,385円 → 131,385 × 19.93364 ≒ 2,618,98x円、実測 2,619,039円と差 約 −55円)
--   メーカー方式・2.5%・20年: g = 1.025 × 0.99965 = 1.02464125、G(g, 20) ≒ 25.4526
--                              345,965 × 1.025 × 25.4526 − 214,605 × 19.93364 ≒ 9,025,856 − 4,277,859 ≒ 4,748,0xx円
--                              (メーカー版の実測 4,758,235円、差 約 −10,200円 = −0.22%。劣化なしは 4,766,396円 = +0.17%)
--   対称前提・3%・20年:       g = 1.03 × 0.99965、G(g, 20) ≒ 26.772 → 131,360 × 26.772 ≒ 3,516,8xx円(劣化なしは 3,529,692円)
-- select x.m, r->'saving_year' as s, sc->>'rate' as rate, sc->'cum20' as cum20, sc->'payback_years' as payback
--   from kouji.sim_settings st,
--        lateral (values ('manufacturer', '{0,0.025}'::numeric[]), ('symmetric', '{0,0.03}'::numeric[])) x(m, scen),
--        lateral (select kouji.sim_calc_model(
--          (select jsonb_agg(jsonb_build_object('m', m, 'fee', case when m = 9 then 35218 else round(35218 / 0.85 * ix) end, 'kwh', null))
--             from unnest(array[1,2,3,4,5,6,7,8,9,10,11,12], array[0.75,0.7,0.55,0.5,0.55,0.65,0.9,1.0,0.85,0.55,0.6,0.75]) t(m, ix)),
--          2000000, 1, 'B', null, kouji.sim_model_of(st) || '{"campaign_on": false}', x.scen, x.m, 0.00035) r) y,
--        lateral jsonb_array_elements(r->'scenarios') sc;
--
-- 旧 015 を実行済みのとき(方式だけの版。cum_method の既定が symmetric だった)
--   この 015 をもう一度流せば、劣化率の列・関数は追加される(旧の8引数 sim_calc_model・9引数 kj_admin_save_sim_settings は消す)。
--   ただし設定行の cum_method は既定値で埋まらないので、メーカー方式にするなら計算の設定欄で選ぶか、次を流す:
--   update kouji.sim_settings set cum_method = 'manufacturer', updated_at = now() where id;
