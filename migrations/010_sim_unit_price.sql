-- =====================================================================
-- 010_sim_unit_price.sql  シミュレーションの計算を「単価方式」に変える(009 の訂正)
--
-- 森さんの訂正(2026-12-22)
--   ・オーナーが変えたかったのは削減率ではなく、電気料金の上昇率(高騰率)の前提。
--   ・計算方式はメーカー版に合わせる。メーカー版は削減率を前提にせず単価で計算している
--     (導入前 約44.25円/kWh 一律、導入後 平均 約26.96円/kWh。削減率は計算の結果として出る)。
--
-- 変えるもの
--   ・kouji.sim_settings に unit_price_after(導入後単価 円/kWh、既定 26.96)を追加。
--     reduction_rate 列は残すが、計算には使わない(009 で保存した分の表示・互換のためだけ)。
--   ・kouji.simulations に unit_price_snapshot(保存した時点の導入後単価)を追加。
--     reduction_rate_snapshot は null を許す(010 以降の保存は null。009 で保存した分は値が残り、そのまま読める)。
--   ・計算は kouji.sim_calc_unit(新設)。kouji.sim_save はこれを使う。旧 kouji.sim_calc は残すが使わない。
--   ・設定の保存は kj_admin_save_sim_settings(p_scenario_rates, p_unit_price_after) に変える(オーナーだけ)。
--     旧の (p_reduction_rate, p_scenario_rates) は、古い画面を開いたままの人向けに「読み込み直して」と返すだけにする。
--   ・代理店に返す設定は 上昇率シナリオ と 導入後単価(画面の試算に必要な値)。
--
-- 計算(kouji.sim_calc_unit。保存時に必ずサーバー側で計算し直す。画面から送られた結果・単価は使わない)
--   月ごと   導入前 = その月の電気料金(入力値)
--            導入後 = round(その月の使用量 kWh × 導入後単価)
--            削減額 = 導入前 − 導入後(マイナスもそのまま出す。お客様の今の単価が導入後単価より安い月など)
--   使用量が未入力 or 0 の月(料金 > 0):
--            使用量 = 料金 ÷ 44.25(メーカー版の導入前単価)で逆算し、導入後 = round(料金 × 導入後単価 ÷ 44.25)。
--            理由: 「0円」にすると料金の全額が削減額になり、削減額を大きく見せすぎる(使用量0kWhでも基本料金はかかる)。
--                  メーカー版は導入前を 44.25円/kWh 一律で見ているので、同じ前提で戻すのが一番ずれが小さく、控えめ。
--            逆算した月は months[].kwh_derived = true。料金 0 円の月は導入後も 0 円。
--   初年度   削減額 S = 導入前の年額 − 導入後の年額、削減率 = S ÷ 導入前の年額(結果として出す)
--   n年累計  r>0: S × ((1+r)^n − 1) ÷ r / r=0: S × n     (n = 15, 20)  ← 009 と同じ(対称前提)
--   正味     n年累計 − 購入価格
--   回収年数 r>0: ln(1 + r × 購入価格 ÷ S) ÷ ln(1 + r) / r=0: 購入価格 ÷ S (小数1桁、S≦0 は null)
--   ※ sim.html の calc() も同じ式(保存前の試算表示用)。式・44.25 を変えるときは両方を直すこと
--
-- 前提: 009 を実行済み。
-- 注意: 009 を後から流し直すと kouji.sim_save などが削減率方式に戻る。そのときは続けて 010 も流し直すこと。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 列の追加
-- ---------------------------------------------------------------------
alter table kouji.sim_settings
  add column if not exists unit_price_after numeric(6, 2) not null default 26.96
    check (unit_price_after > 0 and unit_price_after <= 100);
comment on column kouji.sim_settings.unit_price_after is '導入後単価(円/kWh)。導入後の月額 = 使用量 × この単価。オーナーだけが変更できる';
comment on column kouji.sim_settings.reduction_rate is '010 以降は計算に使わない(009 の削減率方式の名残。列は互換のため残す)';
comment on table kouji.sim_settings is 'シミュレーションの設定(電気料金の上昇率シナリオ・導入後単価)。オーナーだけが変更できる';

alter table kouji.simulations
  add column if not exists unit_price_snapshot numeric(6, 2);
alter table kouji.simulations alter column reduction_rate_snapshot drop not null;
comment on column kouji.simulations.unit_price_snapshot is '保存した時点の導入後単価(円/kWh)。null は 009 の削減率方式で保存した分';
comment on column kouji.simulations.reduction_rate_snapshot is '009 の削減率方式で保存した分の削減率。010 以降の保存は null';

-- ---------------------------------------------------------------------
-- 2. 計算(単価方式)
-- ---------------------------------------------------------------------
create or replace function kouji.sim_calc_unit(p_monthly jsonb, p_price bigint, p_unit numeric, p_scen numeric[])
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  c_before constant numeric := 44.25;   -- 使用量が無い月の逆算に使う導入前単価(メーカー版の前提。sim.html の UNIT_PRICE_BEFORE と同じ)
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
    elsif k is null or k <= 0 then
      -- 使用量が無い(または0)月は 料金 ÷ 44.25 で使用量を逆算(理由はファイル先頭)
      d := true;
      k := round(b / c_before, 1);
      a := round(b * p_unit / c_before);
    else
      a := round(k * p_unit);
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
    'method', 'unit_price',
    'before_year', v_before, 'after_year', v_after, 'saving_year', v_s,
    'saving_rate', case when v_before > 0 then round(v_s::numeric / v_before, 4) end,
    'unit_price_after', p_unit, 'unit_price_before_fallback', c_before, 'purchase_price', p_price,
    'months', v_months, 'scenarios', v_sc);
end
$$;

comment on function kouji.sim_calc(jsonb, bigint, numeric, numeric[]) is '009 の削減率方式。010 以降は使わない(kouji.sim_calc_unit を使う)';

-- ---------------------------------------------------------------------
-- 3. 一覧用(単価の snapshot を追加)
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
    'unit_price_snapshot', s.unit_price_snapshot,
    'saving_year', s.result->'saving_year', 'before_year', s.result->'before_year',
    'scenarios', s.result->'scenarios',
    'created_at', s.created_at, 'updated_at', s.updated_at)
$$;

-- ---------------------------------------------------------------------
-- 4. 保存(009 と同じ。計算だけ単価方式に変え、unit_price_snapshot を保存する)
-- ---------------------------------------------------------------------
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
  s.reduction_rate_snapshot := null;                 -- 削減率は前提にしない(結果の result.saving_rate に出る)
  s.unit_price_snapshot     := st.unit_price_after;
  s.scenario_snapshot := to_jsonb(st.scenario_rates);
  s.result            := kouji.sim_calc_unit(v_month, s.purchase_price, st.unit_price_after, st.scenario_rates);
  s.note              := nullif(btrim(coalesce(p->>'note', '')), '');

  if cur.id is not null then
    update kouji.simulations set
      lead_id = s.lead_id, customer_name = s.customer_name, area = s.area, contract_capacity = s.contract_capacity,
      plan = s.plan, units = s.units, purchase_price = s.purchase_price, base_month = s.base_month,
      base_fee = s.base_fee, base_kwh = s.base_kwh, monthly = s.monthly,
      reduction_rate_snapshot = s.reduction_rate_snapshot, unit_price_snapshot = s.unit_price_snapshot,
      scenario_snapshot = s.scenario_snapshot, result = s.result, note = s.note, updated_at = now()
     where id = cur.id
    returning * into s;
  else
    if p_channel = '代理店' and (select count(*) from kouji.simulations
                                  where agency_id = p_agency and created_at > now() - interval '1 day') >= 200 then
      raise exception '1日に作成できるシミュレーションは200件までです。明日またお試しください' using errcode = '54000';
    end if;
    insert into kouji.simulations (id, channel, agency_id, owner_user_id, lead_id, customer_name, area, contract_capacity,
                                   plan, units, purchase_price, base_month, base_fee, base_kwh, monthly,
                                   reduction_rate_snapshot, unit_price_snapshot, scenario_snapshot, result, note)
    values (coalesce(v_id, gen_random_uuid()), s.channel, s.agency_id, s.owner_user_id, s.lead_id, s.customer_name, s.area,
            s.contract_capacity, s.plan, s.units, s.purchase_price, s.base_month, s.base_fee, s.base_kwh, s.monthly,
            s.reduction_rate_snapshot, s.unit_price_snapshot, s.scenario_snapshot, s.result, s.note)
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
-- 5. 設定
-- ---------------------------------------------------------------------

-- 代理店に返す設定(画面の試算に必要な値だけ: 上昇率シナリオ・導入後単価)
create or replace function kouji.sim_settings_public()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates), 'unit_price_after', st.unit_price_after)
    from kouji.sim_settings st where st.id
$$;

-- オーナーに返す設定(削減率は使わないので返さない)
create or replace function kouji.sim_settings_admin()
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('scenario_rates', to_jsonb(st.scenario_rates), 'unit_price_after', st.unit_price_after,
                            'updated_at', st.updated_at)
    from kouji.sim_settings st where st.id
$$;

-- 一覧・1件・設定の取得(オーナー)。009 と同じで、返す設定だけ sim_settings_admin に変える
create or replace function public.kj_admin_sims()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return jsonb_build_object(
    'settings', kouji.sim_settings_admin(),
    'sims', coalesce((select jsonb_agg(kouji.sim_summary(s) || jsonb_build_object('agency_name', ag.name, 'agency_code', ag.code)
                                       order by s.created_at desc)
                        from kouji.simulations s left join kouji.agencies ag on ag.id = s.agency_id
                       where s.deleted_at is null), '[]'::jsonb));
end
$$;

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
    'settings', kouji.sim_settings_admin(),
    'sim', kouji.sim_json(s) || jsonb_build_object(
      'agency_name', (select ag.name from kouji.agencies ag where ag.id = s.agency_id),
      'agency_code', (select ag.code from kouji.agencies ag where ag.id = s.agency_id)));
end
$$;

create or replace function public.kj_admin_sim_settings()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  return kouji.sim_settings_admin();
end
$$;

-- 設定の保存(オーナーだけ)。上昇率シナリオ 1〜5個・各 0〜0.2(例 {0,0.03,0.05})、導入後単価 0 より大きく 100 以下(円/kWh、例 26.96)
--   保存済みのシミュレーションは保存した時点の値(snapshot)のまま。次に保存し直したときに新しい値で計算される
create or replace function public.kj_admin_save_sim_settings(p_scenario_rates numeric[], p_unit_price_after numeric)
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
  if p_unit_price_after is null or round(p_unit_price_after, 2) <= 0 or p_unit_price_after > 100 then
    raise exception '導入後単価は 0 より大きく 100 以下(円/kWh)で入力してください' using errcode = 'P0001';
  end if;
  select array_agg(distinct round(x, 4) order by round(x, 4)) into v from unnest(p_scenario_rates) x;
  update kouji.sim_settings
     set scenario_rates = v, unit_price_after = round(p_unit_price_after, 2), updated_at = now(), updated_by = auth.uid()
   where id;
  return kouji.sim_settings_admin();
end
$$;

-- 旧(009)の削減率つきの設定保存。古い画面を開いたままの人が押したときに、読み込み直しを促す(何も変えない)
create or replace function public.kj_admin_save_sim_settings(p_reduction_rate numeric, p_scenario_rates numeric[])
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then raise exception 'forbidden' using errcode = '42501'; end if;
  raise exception '計算の方式が変わりました(削減率ではなく導入後単価で計算します)。ページを読み込み直してください' using errcode = 'P0001';
end
$$;

-- ---------------------------------------------------------------------
-- 6. 実行権限(新しく作った関数の分。009 で付けた分はそのまま)
-- ---------------------------------------------------------------------
revoke all on function public.kj_admin_save_sim_settings(numeric[], numeric) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric[], numeric) to authenticated;
revoke all on function public.kj_admin_save_sim_settings(numeric, numeric[]) from public, anon;
grant execute on function public.kj_admin_save_sim_settings(numeric, numeric[]) to authenticated;

revoke all on function kouji.sim_calc_unit(jsonb, bigint, numeric, numeric[]) from public, anon, authenticated;
revoke all on function kouji.sim_settings_admin()                            from public, anon, authenticated;
revoke all on function kouji.sim_settings_public()                           from public, anon, authenticated;
revoke all on function kouji.sim_summary(kouji.simulations)                  from public, anon, authenticated;
revoke all on function kouji.sim_save(jsonb, text, uuid)                     from public, anon, authenticated;

commit;

-- 確認用(実行後に流す)
-- select scenario_rates, unit_price_after from kouji.sim_settings;
-- 検算: 月20,000円・452kWh × 12か月、導入後単価 26.96円/kWh、購入200万円
--       導入後 月 round(452 × 26.96) = 12,186円 → 年 146,232円。初年度削減 S = 240,000 − 146,232 = 93,768円、削減率 39.07%
--       上昇率3%: 15年累計 1,743,983円(差引後 −256,017円)・20年累計 2,519,581円(差引後 519,581円)・回収 16.7年
--       上昇率0%: 15年 1,406,520円・回収 21.3年 / 上昇率5%: 15年 2,023,379円・回収 14.9年
--       (手計算の値。累計は丸めで ±1円ずれることがある。下の SELECT の結果を正とする)
-- select kouji.sim_calc_unit((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000, 'kwh', 452)) from generate_series(1, 12) m),
--                            2000000, 26.96, '{0,0.03,0.05}');
-- 使用量なし(逆算)の例: 月20,000円 → 導入後 round(20000 × 26.96 ÷ 44.25) = 12,185円
-- select kouji.sim_calc_unit((select jsonb_agg(jsonb_build_object('m', m, 'fee', 20000)) from generate_series(1, 12) m),
--                            2000000, 26.96, '{0.03}');
