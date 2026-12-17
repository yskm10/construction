-- =====================================================================
-- 004_owner_portal.sql  案件登録ページ(agents/portal.html)の「店主モード」
--   店主が自分の店主アカウント(Supabase Auth)で案件を登録・修正できるようにする。
--   登録は kouji.agent_submissions に agent_id なしで入り、admin.html の「営業登録」タブに
--   「未確認」として出る(既存の確定・却下の流れにそのまま乗る)。
--
--   ・public.kj_admin_submit_deal(p jsonb)            新規登録
--   ・public.kj_admin_my_deals()                      自分(店主)が登録した案件の一覧(詳細表示用に全項目)
--   ・public.kj_admin_update_deal(p_id uuid, p jsonb) 修正
--
-- 方針(001〜003 と同じ)
--   ・すべて最初に public.is_owner() を確認し、違えば 42501
--   ・入力の検証は営業マンの登録(kj_agent_submit)と同じ kouji.agent_clean(p) を使う
--   ・修正のルールは営業マンと同じ: 却下後は修正不可('locked')、確定後は台数・単価・契約日を変えない
--   ・既存の関数は変更しない。テーブルは「列の追加」と「agent_id の必須を外す」だけ
--
-- 前提: 001〜003 を実行済み。kouji.agent_clean / kouji.agent_submissions が既にあること
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れない。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- テーブル
-- ---------------------------------------------------------------------

-- 店主が登録した行の目印(どの店主アカウントで登録したか)。
-- agent_id が空なだけだと「営業マンが削除された登録」と区別できないため、専用の列を持つ。
alter table kouji.agent_submissions add column if not exists owner_user_id uuid;
create index if not exists agent_submissions_owner_user_idx
  on kouji.agent_submissions (owner_user_id, created_at desc) where owner_user_id is not null;

-- 店主の登録は agent_id なし。既に null 可なら何も起きない。
alter table kouji.agent_submissions alter column agent_id drop not null;

-- ---------------------------------------------------------------------
-- 新規登録
--   p は営業マンの kj_agent_submit と同じ形
--   { client_name, client_kana, postal_code, address, client_phone, client_email,
--     quantity, unit_price_man, contract_date, desired_period, power_company, power_plan,
--     usage_kwh, bill_amount, bill_paths[], note }
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_submit_deal(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id uuid;
  c    jsonb;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  c := kouji.agent_clean(p);
  insert into kouji.agent_submissions (agent_id, agent_name_snapshot, owner_user_id,
      client_name, client_kana, client_phone, client_email, postal_code,
      address, quantity, unit_price_man, contract_date, desired_period, note,
      power_company, power_plan, usage_kwh, bill_amount, bill_paths)
  values (null, '森（オーナー）', auth.uid(),
      c->>'client_name', c->>'client_kana', c->>'client_phone', c->>'client_email', c->>'postal_code',
      c->>'address', (c->>'quantity')::int, (c->>'unit_price_man')::numeric, nullif(c->>'contract_date','')::date, c->>'desired_period',
      c->>'note', c->>'power_company', c->>'power_plan', (c->>'usage_kwh')::numeric, (c->>'bill_amount')::numeric,
      array(select jsonb_array_elements_text(c->'bill_paths')))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end
$$;

-- ---------------------------------------------------------------------
-- 自分(ログイン中の店主アカウント)が登録した案件の一覧
--   一覧と詳細・修正画面の両方で使うので全項目を返す(新しい順)
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_my_deals()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', s.id, 'created_at', s.created_at, 'updated_at', s.updated_at, 'status', s.status,
             'client_name', s.client_name, 'client_kana', s.client_kana, 'postal_code', s.postal_code,
             'address', s.address, 'client_phone', s.client_phone, 'client_email', s.client_email,
             'quantity', s.quantity, 'unit_price_man', s.unit_price_man, 'contract_date', s.contract_date,
             'desired_period', s.desired_period, 'power_company', s.power_company, 'power_plan', s.power_plan,
             'usage_kwh', s.usage_kwh, 'bill_amount', s.bill_amount, 'bill_paths', to_jsonb(s.bill_paths),
             'note', s.note)
           order by s.created_at desc)
      from kouji.agent_submissions s
     where s.owner_user_id = auth.uid()
  ), '[]'::jsonb);
end
$$;

-- ---------------------------------------------------------------------
-- 修正(自分が登録した行のみ)
--   未確認 : すべての項目を修正できる
--   確定   : 台数・単価・契約日は元の値のまま(施工管理の案件・金額と食い違わないように)
--   却下   : 修正不可('locked')
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_update_deal(p_id uuid, p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s kouji.agent_submissions%rowtype;
  c jsonb;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select * into s from kouji.agent_submissions
   where id = p_id and owner_user_id = auth.uid()
   for update;
  if not found then
    raise exception 'not found' using errcode = 'P0002';
  end if;
  if s.status = '却下' then
    raise exception 'locked' using errcode = 'P0001';
  end if;
  -- 確定後は台数・単価・契約日を元の値に差し替えてから検証する(画面側で送ってきた値は使わない)
  if s.status = '確定' then
    p := coalesce(p, '{}'::jsonb) || jsonb_build_object(
           'quantity', s.quantity, 'unit_price_man', s.unit_price_man,
           'contract_date', coalesce(s.contract_date::text, ''));
  end if;
  c := kouji.agent_clean(p);
  update kouji.agent_submissions set
      client_name    = c->>'client_name',
      client_kana    = c->>'client_kana',
      client_phone   = c->>'client_phone',
      client_email   = c->>'client_email',
      postal_code    = c->>'postal_code',
      address        = c->>'address',
      quantity       = case when s.status = '確定' then s.quantity       else (c->>'quantity')::int end,
      unit_price_man = case when s.status = '確定' then s.unit_price_man else (c->>'unit_price_man')::numeric end,
      contract_date  = case when s.status = '確定' then s.contract_date  else nullif(c->>'contract_date','')::date end,
      desired_period = c->>'desired_period',
      note           = c->>'note',
      power_company  = c->>'power_company',
      power_plan     = c->>'power_plan',
      usage_kwh      = (c->>'usage_kwh')::numeric,
      bill_amount    = (c->>'bill_amount')::numeric,
      bill_paths     = array(select jsonb_array_elements_text(c->'bill_paths')),
      updated_at     = now()
   where id = s.id;
  return jsonb_build_object('ok', true, 'id', s.id);
end
$$;

revoke all on function public.kj_admin_submit_deal(jsonb)       from public, anon;
revoke all on function public.kj_admin_my_deals()               from public, anon;
revoke all on function public.kj_admin_update_deal(uuid, jsonb) from public, anon;
grant execute on function public.kj_admin_submit_deal(jsonb)       to authenticated;
grant execute on function public.kj_admin_my_deals()               to authenticated;
grant execute on function public.kj_admin_update_deal(uuid, jsonb) to authenticated;

commit;
