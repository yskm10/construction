-- =====================================================================
-- 013_sim_pattern_b_flat.sql  生活パターンB(昼間在宅型 1:2:4:3)は移行上限を使わず、一律の単価で計算する
--
-- 森さんの指示(2026-12-22)。メーカー版の追加実測(キャンペーンOFF・1台・全月同値・導入後の年間合計)で、
-- B は移行上限の折れ目が無く、月額 = 固定費 1,732円 + 約24.79円/kWh × 使用量 でほぼ一致した:
--     300kWh 実測 110,017 / 式 110,028    452kWh 155,228 / 155,244
--     600kWh 199,249 / 199,272            900kWh 288,839 / 288,516
-- A(1:2:1:6)・C(2:1:1:6)は従来の移行上限方式のまま(012 と同じ。変えない)。詳細は DESIGN-agency.md。
--
-- 計算(kouji.sim_calc_model。sim.html の calc() も同じ式)
--   係数に使うパターン(kouji.sim_pattern_of。自由入力は構成比が最も近いパターン)が B のとき:
--     月ごと 導入後 = round(固定費 + B単価 × 使用量 − キャンペーン割引(ONのとき))   ※ 0円未満は0円
--     既定 = 1,732円 + 24.79円/kWh × 使用量
--     移行上限・係数は使わない(result.shift_cap = null、simulations.shift_coef = null)
--   A・C は 012 と同じ(固定費 + 蓄電池単価 × min(使用量, 上限) + 通常単価 × 超えた分 − キャンペーン)
--   使用量が無い月の逆算(料金 ÷ 44.25)・料金0円の月・累計・回収年数は 012 と同じ
--
-- 変えるもの
--   ・kouji.sim_settings に unit_price_b(B の単価 円/kWh、既定 24.79)を追加。オーナーだけが変更できる
--   ・kouji.sim_model_of に unit_price_b を追加(model_snapshot・画面に返す設定にも入る)
--   ・kouji.sim_calc_model に パターン を受け取る版(7引数)を追加。結果に tariff('cap' | 'flat')・unit_price_flat を入れる。
--     012 の6引数版は「移行上限方式で計算する」版として残す(7引数版をパターン null で呼ぶ)
--   ・kouji.sim_save を置き換え: B のとき shift_coef = null、計算は7引数版
--   ・設定の保存は kj_admin_save_sim_settings(…012 の7つ…, p_unit_price_b)。012 の7引数版は「読み込み直して」と返すだけ
--   ・保存済みのシミュレーションは変えない(012 で B として保存した分は、移行上限376.6kWh で計算した結果のまま表示。
--     result.tariff が無いので画面は移行上限方式として出す。開いて保存し直すと B の新しい計算になる)
--
-- 前提: 009・010・011・012 を実行済み。
-- 注意: 012 を後から流し直すと kouji.sim_save が B も移行上限で計算する版に戻る。そのときは続けて 013 も流し直すこと
--       (009 → 010 → 011 → 012 → 013)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 設定の列
-- ---------------------------------------------------------------------
alter table kouji.sim_settings
  add column if not exists unit_price_b numeric(6, 2) not null default 24.79
    check (unit_price_b > 0 and unit_price_b <= 100);
comment on column kouji.sim_settings.unit_price_b is
  '生活パターンB(昼間在宅型 1:2:4:3)の単価(円/kWh。移行上限を使わず使用量の全量に掛ける。既定 24.79。013 で追加)';
comment on table kouji.sim_settings is
  'シミュレーションの設定(上昇率シナリオ・固定費・単価・移行上限・キャンペーン・Bの単価)。オーナーだけが変更できる';
comment on column kouji.simulations.shift_coef is
  '移行上限の係数(A 1.00 / C 1.03。近似)。B(昼間在宅型)は 013 以降の保存で null(移行上限を使わない)。012 で保存した B は 0.85';
comment on column kouji.simulations.model_snapshot is
  '保存した時点の計算の設定 {fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, campaign_on, campaign_amount, unit_price_b(013 以降)}';

-- 計算の設定(sim_settings 1行 → sim_calc_model に渡す形)
create or replace function kouji.sim_model_of(st kouji.sim_settings)
returns jsonb
language sql immutable
set search_path = ''
as $$
  select jsonb_build_object('fixed_fee', st.fixed_fee, 'unit_price_battery', st.unit_price_battery,
                            'unit_price_normal', st.unit_price_normal, 'shift_cap_per_unit', st.shift_cap_per_unit,
                            'campaign_on', st.campaign_on, 'campaign_amount', st.campaign_amount,
                            'unit_price_b', st.unit_price_b)
$$;

-- ---------------------------------------------------------------------
-- 2. 計算(パターンつき)
--   p_pattern = 係数に使ったパターン 'A' | 'B' | 'C'(null は移行上限方式)。B のときは移行上限・係数を使わない
--   p_model   = {fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, campaign_on, campaign_amount, unit_price_b}
-- ---------------------------------------------------------------------
create or replace function kouji.sim_calc_model(p_monthly jsonb, p_price bigint, p_units int, p_pattern text, p_coef numeric,
                                                p_model jsonb, p_scen numeric[])
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 使用量が無い月の逆算に使う導入前単価(010 と同じ。sim.html の UNIT_PRICE_BEFORE)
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
    'method', 'shift_cap',                                   -- 012 と同じ(画面の「今の方式」の判定)
    'tariff', case when v_flat then 'flat' else 'cap' end,   -- 013: flat = B の一律単価 / cap = 移行上限方式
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

-- 012 の6引数版: 移行上限方式で計算する(パターンを受け取らない。013 以降 sim_save からは呼ばない)
create or replace function kouji.sim_calc_model(p_monthly jsonb, p_price bigint, p_units int, p_coef numeric,
                                                p_model jsonb, p_scen numeric[])
returns jsonb
language sql immutable
set search_path = ''
as $$
  select kouji.sim_calc_model(p_monthly, p_price, p_units, null::text, p_coef, p_model, p_scen)
$$;
comment on function kouji.sim_calc_model(jsonb, bigint, int, numeric, jsonb, numeric[]) is
  '012 の版(移行上限方式のみ)。013 以降は パターンつきの kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[]) を使う';

-- ---------------------------------------------------------------------
-- 3. 保存(012 と同じ。B のとき係数を null にし、計算をパターンつきに変える)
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
  -- 013: B(昼間在宅型)は移行上限を使わないので係数なし
  s.shift_coef        := case when s.shift_pattern = 'B' then null else (v_pat->>'coef')::numeric end;
  s.model_snapshot    := v_model;
  s.result            := kouji.sim_calc_model(v_month, s.purchase_price, s.units, s.shift_pattern, s.shift_coef,
                                              v_model, st.scenario_rates);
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
-- 4. 設定の保存(B の単価を追加。オーナーだけ)
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric, p_unit_price_battery numeric, p_unit_price_normal numeric,
  p_shift_cap_per_unit numeric, p_campaign_on boolean, p_campaign_amount numeric, p_unit_price_b numeric)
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
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set scenario_rates = v, fixed_fee = round(p_fixed_fee, 2),
         unit_price_battery = round(p_unit_price_battery, 2), unit_price_normal = round(p_unit_price_normal, 2),
         shift_cap_per_unit = round(p_shift_cap_per_unit, 1),
         campaign_on = p_campaign_on, campaign_amount = round(p_campaign_amount),
         unit_price_b = round(p_unit_price_b, 2),
         updated_at = now(), updated_by = auth.uid()
   where id;
  return kouji.sim_settings_admin();
end
$$;

-- 012 の版(B の単価なし)。古い画面を開いたままの人が押したときに、読み込み直しを促す(何も変えない)
create or replace function public.kj_admin_save_sim_settings(
  p_scenario_rates numeric[], p_fixed_fee numeric, p_unit_price_battery numeric, p_unit_price_normal numeric,
  p_shift_cap_per_unit numeric, p_campaign_on boolean, p_campaign_amount numeric)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  raise exception '設定の項目が増えました(昼間在宅型の単価)。ページを読み込み直してください' using errcode = 'P0001';
end
$$;

-- ---------------------------------------------------------------------
-- 5. 実行権限
-- ---------------------------------------------------------------------
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric, numeric) to authenticated;
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric, numeric, numeric, numeric, boolean, numeric) to authenticated;

revoke all on function kouji.sim_calc_model(jsonb, bigint, int, text, numeric, jsonb, numeric[]) from public, anon, authenticated;
revoke all on function kouji.sim_calc_model(jsonb, bigint, int, numeric, jsonb, numeric[])       from public, anon, authenticated;
revoke all on function kouji.sim_model_of(kouji.sim_settings)                                    from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                                        from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select fixed_fee, unit_price_battery, unit_price_normal, shift_cap_per_unit, unit_price_b, campaign_on from kouji.sim_settings;
--
-- 検算1: B・452kWh × 12か月・1台・キャンペーンOFF
--   月 1,732 + 24.79 × 452 = 12,937.08 → 12,937円、年間 155,244円(メーカー版の実測 155,228円、差 +16)
-- select (kouji.sim_calc_model((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', 452)) from generate_series(1, 12) m),
--           2000000, 1, 'B', null, kouji.sim_model_of(st) || '{"campaign_on": false}', '{0.03}'))->'after_year'
--   from kouji.sim_settings st;
--
-- 検算2: B・月別の使用量の合計 7,816kWh(例: 関西の季節指数で割り振った 4月〜3月 = 468,515,608,842,936,796,515,562,702,702,655,515)
--   12 × 1,732 + 24.79 × 7,816 = 214,542.64。この割り振りで月ごとに丸めると 214,543円(メーカー版の実測 214,580円、差 −37)
--   ※ 月ごとの丸めの差は最大 ±6円。どの割り振りでも 214,537〜214,548円
-- select (kouji.sim_calc_model((select jsonb_agg(jsonb_build_object('m', m, 'fee', 30000, 'kwh', k))
--            from unnest(array[4,5,6,7,8,9,10,11,12,1,2,3], array[468,515,608,842,936,796,515,562,702,702,655,515]) t(m, k)),
--           2000000, 1, 'B', null, kouji.sim_model_of(st) || '{"campaign_on": false}', '{0.03}'))->'after_year'
--   from kouji.sim_settings st;
--
-- 検算3(A・C は 012 と同じ): A 300kWh 107,688、600kWh 201,864、900kWh 302,664(実測 107,688 / 201,837 / 302,618)
-- select (kouji.sim_calc_model((select jsonb_agg(jsonb_build_object('m', m, 'fee', 99999, 'kwh', u)) from generate_series(1, 12) m),
--           2000000, 1, 'A', 1.00, kouji.sim_model_of(st) || '{"campaign_on": false}', '{0.03}'))->'after_year'
--   from kouji.sim_settings st, unnest(array[300, 600, 900]) u;
