-- =====================================================================
-- 017_sim_deg_unified.sql  劣化の経験式を1本の統一式に置き換える
--
-- 森さん指示(2026-12-23)。メーカー版の実験で、劣化 D(20年合計 − 初年度 × 20)は
-- 1台あたりの夜(リビング夜 17〜23時)の使用量だけで決まり、エリアの夜の超過単価に比例することを確認:
--   ・関西 A 400kWh(夜240)と B 800kWh(夜240)で D = 19,737円で一致
--   ・2台・夜のみ 480kWh(1台あたり夜240)で 39,496円(1台の約2倍)
--   ・四国 B 800kWh で 22,267円 ≒ 関西 19,737 × 7.24 ÷ 6.424
--
-- 月ごとの劣化分(料金のある月だけ。円に丸める):
--   u1 = K × e ÷ 台数            K = 月の使用量、e = リビング夜の比率 ÷ 比率の合計
--   月の劣化分 = round(台数 × (夜の超過単価 ÷ 6.424) × 4,099 × clip((u1 − 194.3) ÷ 74.3, 0, 1)^1.89)
--   夜の超過単価はお客様のエリアの値(関西は kouji.sim_settings の値、他は kouji.sim_area_tou)
-- 年間劣化分 D = round(劣化の倍率 × 月の劣化分の12か月合計)。累計への効き方は 015 と同じ(n年目に D × (n−1) ÷ 190 を加算)
--   ・A/B/C・自由入力の区別は廃止(016 の「A・C と同じ割合は一律 4,099円×台数」「それ以外は 0.06 × (E÷0.3 − 650×台数)^2」は使わない)
--   ・結果の degradation_kind = 'unified'(016 の保存分は 'fixed' / 'evening'。保存分は計算し直さず、保存した結果のまま表示する)
--
-- 変えるもの
--   ・kouji.sim_calc_tou を置き換え(劣化の計算だけ。月額・累計・結果の項目は 016 と同じ)
--   ・sim_save・設定・保存済みのシミュレーションは変えない(sim_save は sim_calc_tou を呼ぶので、次の保存から新しい式になる)
--
-- 前提: 009〜016 を実行済み(016 → 017 の順)。
-- 注意: 016 を後から流し直すと sim_calc_tou が 016 の劣化の式に戻る。016(またはそれより前)を流し直したら、
--       続けて 017 も流し直すこと(009 → … → 015 → 016 → 017)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている(create or replace のみ)。
-- =====================================================================

begin;

comment on column kouji.sim_settings.evening_cap_kwh is
  '夜の基準量 kWh/月・1台(既定 266。全エリア共通・台数に比例)。016 で追加。017 から劣化の計算には使わない';
comment on column kouji.simulations.shift_pattern is
  '016 以降: 比率が A/B/C と同じ割合ならその記号、違えば null(017 からは表示用。劣化の式は比率で分けない)。012〜015: 移行上限の係数に使ったパターン';

-- ---------------------------------------------------------------------
-- 計算(時間帯比率の一般式 + 劣化の統一式)。016 と同じ引数・同じ結果の形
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
  -- 劣化の統一式の定数(sim.html の DEG_CAP・DEG_PX_BASE・DEG_E0・DEG_EW・DEG_EXP と同じ)
  c_deg_cap  constant numeric := 4099;    -- 月の劣化分の上限(円/月・1台。夜の超過単価 6.424 のとき)
  c_deg_px   constant numeric := 6.424;   -- 基準の夜の超過単価(関西)
  c_deg_e0   constant numeric := 194.3;   -- 劣化が出始める1台あたりの夜の使用量(kWh/月)
  c_deg_ew   constant numeric := 74.3;    -- 上限に達するまでの幅(kWh/月。194.3 + 74.3 = 268.6 で上限)
  c_deg_exp  constant double precision := 1.89;
  v_cum    text := case when p_cum = 'manufacturer' then 'manufacturer' else 'symmetric' end;
  v_deg    numeric := case when p_deg > 0 then p_deg else 0 end;
  v_rn     numeric := coalesce((p_ratio->>'night')::numeric, 0);
  v_rm     numeric := coalesce((p_ratio->>'morning')::numeric, 0);
  v_rd     numeric := coalesce((p_ratio->>'day')::numeric, 0);
  v_re     numeric := coalesce((p_ratio->>'evening')::numeric, 0);
  v_rsum   numeric;
  v_preset text;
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
  v_x      numeric;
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
  if p_units is null or p_units < 1 then
    raise exception '台数を1以上にしてください' using errcode = 'P0001';
  end if;
  v_preset := kouji.sim_preset_of(v_rn, v_rm, v_rd, v_re);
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
      -- 劣化(017 の統一式): x = (1台あたりの夜の使用量 − 194.3) ÷ 74.3 を 0〜1 に収める
      v_x := (k * v_re / (v_rsum * p_units) - c_deg_e0) / c_deg_ew;
      if v_x > 0 then
        v_dm := round((p_units * (v_px / c_deg_px) * c_deg_cap)
                      * power(least(v_x, 1)::double precision, c_deg_exp)::numeric);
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
    'degradation_kind', 'unified',                           -- 017: 劣化の統一式(016 は 'fixed' / 'evening')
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

revoke all on function kouji.sim_calc_tou(jsonb, bigint, int, jsonb, jsonb, numeric[], text, numeric) from public, anon, authenticated;

commit;

-- 確認用(実行後に流す。キャンペーンOFF・劣化の倍率1・メーカー方式。使用量は12か月同じ値)
--   期待値(年間 D。メーカー版の実測): 関西 B700 → 2,589 / B800 → 19,737 / B900 → 48,228 / A452 → 49,191 /
--   2台・夜のみ(0:0:0:1)452 → 19,100 / 四国 2台 A900 → 108,781。sim.html の calc() と同じ値になること
--   (統一式はメーカー版の近似。式の値は DESIGN-agency.md「劣化」の検算の表を参照)
-- select c.name, (kouji.sim_calc_tou((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', c.kwh)) from generate_series(1, 12) m),
--         2000000, c.units, c.ratio, kouji.sim_model_for_area(kouji.sim_model_of(s) || '{"campaign_on": false}', c.area), s.scenario_rates,
--         'manufacturer', 1))->'degradation_year' as deg
--   from kouji.sim_settings s,
--        (values ('B700',  '関西', 700, 1, '{"night":1,"morning":2,"day":4,"evening":3}'::jsonb),
--                ('B800',  '関西', 800, 1, '{"night":1,"morning":2,"day":4,"evening":3}'::jsonb),
--                ('B900',  '関西', 900, 1, '{"night":1,"morning":2,"day":4,"evening":3}'::jsonb),
--                ('A400',  '関西', 400, 1, '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb),
--                ('A452',  '関西', 452, 1, '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb),
--                ('2台夜のみ452', '関西', 452, 2, '{"night":0,"morning":0,"day":0,"evening":1}'::jsonb),
--                ('2台夜のみ480', '関西', 480, 2, '{"night":0,"morning":0,"day":0,"evening":1}'::jsonb),
--                ('四国B800', '四国', 800, 1, '{"night":1,"morning":2,"day":4,"evening":3}'::jsonb),
--                ('四国2台A900', '四国', 900, 2, '{"night":1,"morning":2,"day":1,"evening":6}'::jsonb)) c(name, area, kwh, units, ratio)
--  where s.id;
--
-- 龍園ケース(関西・B・料金基準 9月35,218円を季節指数で推計)→ メーカー版 8,661 に近いこと
-- with st as (select kouji.sim_model_of(s) || '{"campaign_on": false}' as m, s.scenario_rates as sc from kouji.sim_settings s where s.id),
--      ix as (select * from unnest(array[1,2,3,4,5,6,7,8,9,10,11,12], array[0.75,0.7,0.55,0.5,0.55,0.65,0.9,1.0,0.85,0.55,0.6,0.75]) t(m, ix))
-- select (kouji.sim_calc_tou(
--          (select jsonb_agg(jsonb_build_object('m', ix.m, 'fee', case when ix.m = 9 then 35218 else round(35218 / 0.85 * ix.ix) end, 'kwh', null)) from ix),
--          2000000, 1, '{"night":1,"morning":2,"day":4,"evening":3}', st.m, st.sc, 'manufacturer', 1))->'degradation_year' as deg
--   from st;
