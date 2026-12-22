-- =====================================================================
-- 014_sim_input_basis.sql  入力基準(料金から推計 / 使用量から推計)の追加 と パターンC の係数を 1.00 に
--
-- 森さんの指示(2026-12-22)。
-- 1. 入力基準: メーカー版は電気料金か使用量のどちらか一方から推計する。既存契約の単価が 44.25円/kWh と違うと、
--    料金と使用量の両方をそのまま使うと金額がずれる(導入前は料金、導入後は使用量で計算するため)。
--    自社版も「料金から推計」「使用量から推計」のどちらかを選ぶ(既定は料金から推計)。
--      料金基準 'fee': 使用量 = 料金 ÷ 44.25(小数1桁)。入力された使用量は使わない(monthly.kwh = null で保存し、
--                      計算で逆算する = months[].kwh_derived = true。提案書では( )付きの推計値として出す)
--      使用量基準 'kwh': 導入前の料金 = round(使用量 × 44.25)。入力された料金は使わない(monthly.fee はサーバーが計算し直す。
--                      明細の月は fill = 'fee')
--    1か月分から推計・月ごとに入力の両方に適用。推計の月(季節指数)も同じ(基準の側を季節指数で推計し、もう片方は 44.25 で換算)。
--    44.25 は kouji.sim_calc_model の c_before(結果の unit_price_before_fallback。sim.html の UNIT_PRICE_BEFORE)と同じ値。
--    基準は simulations.input_basis と result.input_basis に保存。014 より前の保存分・input_basis を送らない古い画面からの保存は
--    null(従来どおり。両方入れた月は両方を使う)で、表示も従来のまま。
-- 2. パターンC(夜型生活型 2:1:1:6)の係数を 1.03 → 1.00 に。
--    実測(キャンペーンOFF・1台・全月同値・年間): 300kWh 107,652 / 600kWh 201,766 / 900kWh 302,512 円で A とほぼ同額。
--    超過分の傾きから逆算した移行上限は 約445kWh(係数 約1.00)。係数1.00 の式では 107,688 / 201,864 / 302,664(A と同じ)。
--    保存済みの C(係数1.03)は保存した結果のまま。開いて保存し直すと 1.00 で計算し直す。
--
-- 変えるもの
--   ・kouji.simulations に input_basis('fee' | 'kwh' | null)を追加
--   ・kouji.sim_pattern_of を置き換え(C の係数 1.00。判定のしかたは同じ)
--   ・kouji.sim_save を置き換え(013 と同じ + 入力基準)。計算(kouji.sim_calc_model)は変えない
--     (料金基準は使用量を null にして渡せば、従来の「使用量が無い月は 料金 ÷ 44.25」で計算される)
--
-- 前提: 009・010・011・012・013 を実行済み(013 → 014 の順に実行)。
-- 注意: 012・013 を後から流し直すと sim_pattern_of・sim_save が戻る。そのときは続けて 014 も流し直すこと
--       (009 → 010 → 011 → 012 → 013 → 014)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 列
-- ---------------------------------------------------------------------
alter table kouji.simulations
  add column if not exists input_basis text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'simulations_input_basis_chk' and conrelid = 'kouji.simulations'::regclass) then
    alter table kouji.simulations add constraint simulations_input_basis_chk
      check (input_basis is null or input_basis in ('fee', 'kwh'));
  end if;
end $$;
comment on column kouji.simulations.input_basis is
  '入力基準 fee = 料金から推計(使用量 = 料金 ÷ 44.25)/ kwh = 使用量から推計(料金 = 使用量 × 44.25)。014 より前の保存分は null(料金・使用量の両方を使う従来の方式)';
comment on column kouji.simulations.shift_coef is
  '移行上限の係数(A 1.00 / C 1.00(014 から。012・013 で保存した C は 1.03)。近似)。B(昼間在宅型)は 013 以降の保存で null(移行上限を使わない)。012 で保存した B は 0.85';

-- ---------------------------------------------------------------------
-- 2. 生活パターン → 係数(C を 1.00 に。sim.html の PATTERNS と同じ)
-- ---------------------------------------------------------------------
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
                                   (2, 'B', 0.85, 1.0, 2.0, 4.0, 3.0),     -- B は 013 以降 係数を使わない(一律単価)
                                   (3, 'C', 1.00, 2.0, 1.0, 1.0, 6.0)) v(o, code, coef, r1, r2, r3, r4) order by o loop
    d := power(a[1] - pat.r1 / 10, 2) + power(a[2] - pat.r2 / 10, 2)
       + power(a[3] - pat.r3 / 10, 2) + power(a[4] - pat.r4 / 10, 2);
    if bd is null or d < bd - 1e-12 then bd := d; bp := pat.code; bc := pat.coef; end if;
  end loop;
  return jsonb_build_object('pattern', bp, 'coef', bc);
end
$$;

-- ---------------------------------------------------------------------
-- 3. 保存(013 と同じ + 入力基準)
--   p に追加: input_basis 'fee' | 'kwh'(無い・null は従来どおり。それ以外の値はエラー)
--   fee: 各月の kwh を null にする(入力された使用量は使わない。計算で 料金 ÷ 44.25 に逆算)。fill は付けない。base_kwh = null
--   kwh: 各月の kwh を必須にし、fee = round(kwh × 44.25) に置き換える(入力された料金は使わない)。
--        明細の月(est = false)は fill = 'fee'。base_fee は基準月の計算した料金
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
  s.time_ratio        := jsonb_build_object('night', v_n, 'morning', v_mo, 'day', v_d, 'evening', v_ev);
  s.time_pattern      := v_tp;
  s.shift_pattern     := v_pat->>'pattern';
  -- 013: B(昼間在宅型)は移行上限を使わないので係数なし
  s.shift_coef        := case when s.shift_pattern = 'B' then null else (v_pat->>'coef')::numeric end;
  s.model_snapshot    := v_model;
  s.result            := kouji.sim_calc_model(v_month, s.purchase_price, s.units, s.shift_pattern, s.shift_coef,
                                              v_model, st.scenario_rates)
                         || jsonb_build_object('input_basis', v_basis);
  s.note              := nullif(btrim(coalesce(p->>'note', '')), '');

  if cur.id is not null then
    update kouji.simulations set
      lead_id = s.lead_id, customer_name = s.customer_name, area = s.area, contract_capacity = s.contract_capacity,
      plan = s.plan, units = s.units, purchase_price = s.purchase_price, base_month = s.base_month,
      base_fee = s.base_fee, base_kwh = s.base_kwh, monthly = s.monthly, input_basis = s.input_basis,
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
                                   plan, units, purchase_price, base_month, base_fee, base_kwh, monthly, input_basis,
                                   reduction_rate_snapshot, unit_price_snapshot, scenario_snapshot,
                                   time_ratio, time_pattern, shift_pattern, shift_coef, model_snapshot, result, note)
    values (coalesce(v_id, gen_random_uuid()), s.channel, s.agency_id, s.owner_user_id, s.lead_id, s.customer_name, s.area,
            s.contract_capacity, s.plan, s.units, s.purchase_price, s.base_month, s.base_fee, s.base_kwh, s.monthly, s.input_basis,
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
-- 4. 実行権限(置き換えた関数。012・013 と同じく直接は呼ばせない)
-- ---------------------------------------------------------------------
revoke all on function kouji.sim_pattern_of(numeric, numeric, numeric, numeric) from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                        from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select column_name from information_schema.columns where table_schema = 'kouji' and table_name = 'simulations' and column_name = 'input_basis';
--
-- C の係数: A(1:2:1:6)→A 1.00、B(1:2:4:3)→B 0.85(係数は使わない)、C(2:1:1:6)→C 1.00
-- select kouji.sim_pattern_of(1, 2, 1, 6), kouji.sim_pattern_of(1, 2, 4, 3), kouji.sim_pattern_of(2, 1, 1, 6);
--
-- 検算(龍園ケース): 9月 35,218円・関西の季節指数で推計・パターンB・料金基準・キャンペーンOFF
--   導入前 = 各月 round(35,218 ÷ 0.85 × その月の指数)(9月は 35,218)の合計 = 345,965円
--     4月〜3月 = 20,716・22,788・26,931・37,290・41,433・35,218・22,788・24,860・31,075・31,075・29,003・22,788
--   使用量 = 各月 料金 ÷ 44.25(小数1桁)= 468.2・515.0・608.6・842.7・936.3・795.9・515.0・561.8・702.3・702.3・655.4・515.0(計 7,818.5kWh)
--   導入後 = 各月 round(1,732 + 24.79 × 使用量)の合計 = 214,605円(メーカー版の実測 214,580円、差 +25)
--   ※ 013 の検算2 の 214,543円は 使用量の合計 7,816kWh の割り振り例。料金から換算すると 7,818.5kWh になるため +62円
--   (料金基準なので monthly.kwh は null。kouji.sim_calc_model が 料金 ÷ 44.25 に逆算する)
-- select r->'before_year' as before_year, r->'after_year' as after_year
--   from kouji.sim_settings st,
--        lateral (select kouji.sim_calc_model(
--          (select jsonb_agg(jsonb_build_object('m', m, 'fee', case when m = 9 then 35218 else round(35218 / 0.85 * ix) end, 'kwh', null))
--             from unnest(array[1,2,3,4,5,6,7,8,9,10,11,12], array[0.75,0.7,0.55,0.5,0.55,0.65,0.9,1.0,0.85,0.55,0.6,0.75]) t(m, ix)),
--          2000000, 1, 'B', null, kouji.sim_model_of(st) || '{"campaign_on": false}', '{0.03}') r) x;
