-- =====================================================================
-- 011_sim_monthly_flags.sql  シミュレーションの月別データに「補った値」「推計に使った季節指数」の印を残す
--
-- 森さんの指摘(2026-12-22)
--   ・使用量・料金の入力を「1か月分から推計」と「月ごとに入力」の2通りにする(sim.html)。
--     明細のある月は実績として使い、無い月は季節指数で推計する。片方だけの月は、もう片方を単価で補う。
--   ・季節指数はエリア別(関西は確認済み。他エリアは確認中のため関西の値で代用し、提案書に注記する)。
--
-- 変えるもの
--   ・kouji.sim_save だけ(010 と同じ内容で、月別の各月に次の2つのキーを残すようにする)
--       fill   : 'fee' | 'kwh'  入力した月(est=false)で、明細に無い方を単価で補ったとき、補った側
--       season : エリア名       推計の月(est=true)で、推計に使った季節指数のエリア(例: '関西')
--     010 までは各月を {m, fee, kwh, est} に組み直していたため、画面が送ったこの2つが消えていた。
--   ・表もRPCも列も変えない。monthly(jsonb)の各月にキーが増えるだけ。
--   ・計算(kouji.sim_calc_unit)は変えない。fill・season は表示用で、計算は従来どおり fee・kwh だけを使う。
--
-- monthly の各月(011 以降)
--   {m:1..12, fee:円, kwh:kWh|null, est:推計か, fill?:'fee'|'kwh', season?:エリア名}
--   est=false の月 = 明細の値(実績)。est=true の月 = 推計。
--   既存の保存分(fill・season なし)はそのまま読める(画面は「季節の変動の目安で推計」と従来の注記を出す)。
--
-- 前提: 009・010 を実行済み。
-- 注意: 010 を後から流し直すと kouji.sim_save が 010 の内容に戻り、fill・season が保存されなくなる。
--       そのときは続けて 011 も流し直すこと(009 → 010 → 011 の順)。
--       011 を実行する前でも sim.html は動く(fill・season が保存されないだけ。計算結果は同じ)。
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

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
    v_est := coalesce(e->>'est', '') = 'true';
    -- ここから 011 で追加: 表示用の印。決まった値以外・合わない組み合わせは黙って捨てる(保存は止めない)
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

comment on column kouji.simulations.monthly is
  '[{m:1..12, fee:円, kwh:kWh|null, est:推計か, fill?:''fee''|''kwh''(実績の月で補った側), season?:エリア(推計に使った季節指数)}] 12件。fill・season は 011 以降の保存分だけ';

commit;

-- 確認用(実行後に流すと、011 以降に保存した分の印が見える)
-- select customer_name, updated_at,
--        (select count(*) from jsonb_array_elements(monthly) x where not (x->>'est')::boolean) as 実績の月数,
--        (select count(*) from jsonb_array_elements(monthly) x where x ? 'fill') as 補った月数,
--        (select string_agg(distinct x->>'season', ',') from jsonb_array_elements(monthly) x) as 季節指数
--   from kouji.simulations where deleted_at is null order by updated_at desc limit 20;
