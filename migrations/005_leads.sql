-- =====================================================================
-- 005_leads.sql  代理店管理 フェーズ2「商談登録の軽量化+重複チェック+価格判定」
--   ・商談                              kouji.leads
--   ・商談の経緯(進展メモ・延長・成約/失注など) kouji.lead_events
--   ・代理店ログイン                    kouji.agency_logins / kouji.agency_sessions
--   ・発注の台 → 商談の紐付け            kouji.agency_order_units.lead_id(列の追加)
--   ・代理店用RPC  kj_agency_login / logout / leads / submit_lead / add_lead_note / report_lead
--   ・店主用RPC    kj_admin_leads / save_lead / add_lead_note / set_lead_status / decide_lead_dup
--                  kj_admin_lead_sales_agents
--                  kj_admin_agency_logins / agency_issue_login / agency_reset_password / agency_set_login_active
--                  kj_admin_link_order_lead / set_order_unit_lead
--   ・kj_admin_home_counts を置き換え(商談の重複確認・価格の承認待ち・優先権切れ間近を追加)
--
-- ルール
--   ・商談の必須: 顧客名・住所・電話・販売価格(1台・税別・万円)・台数・チャネル・登録者
--     電力切替の情報は持たない(成約後に kouji.agent_submissions と submission_id で紐付ける想定)
--   ・優先権: 登録日から60日(priority_until)。進展メモを登録すると「その日から60日」に更新(延長)。
--     延長の回数は extend_count、履歴は lead_events(priority_before / priority_after)
--   ・優先権が切れた商談は、次にRPCが呼ばれた時に状態「優先権切れ」になる(kouji.leads_expire)
--   ・重複チェック: 電話(kouji.norm_phone)か住所(kouji.norm_address)が、
--     「別の登録者」の「優先権が有効な商談中」または「成約」の商談と一致したら dup_status='確認中'。
--     ※ 同じチャネルでも登録者が違えば(例: 代理店A と 代理店B)対象。同じ代理店の登録同士は対象外
--     ※ 店主チャネル(店主の登録)は店主アカウントが違っても1つの登録者として扱う
--     登録者(代理店)には「確認中」とだけ返し、相手の情報は一切返さない。店主の画面では相手が見える
--   ・価格判定(商談も発注も止めない。記録と承認のみ):
--       代理店チャネル     1台 180万円以下 → approvals「販売価格180万円以下相談」
--       営業パートナー     1台 200万円未満 → approvals「販売価格200万円未満」
--   ・このDBは DELETE を含む変更が取り消されるため、削除はせず状態・有効期限で管理する
--
-- 前提: 001〜004 を実行済み。pgcrypto(extensions スキーマ)が有効であること(Supabase は標準で有効)
-- 実行: Supabase(pos-system)の SQL Editor で実行。何度実行しても壊れないように作っている。
-- =====================================================================
begin;

-- pgcrypto の確認(パスワードのハッシュに使う)
do $$
begin
  if to_regprocedure('extensions.crypt(text,text)') is null or to_regprocedure('extensions.gen_salt(text)') is null then
    raise exception 'pgcrypto が extensions スキーマにありません(Database → Extensions で pgcrypto を有効にしてください)';
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 商談
-- ---------------------------------------------------------------------
create sequence if not exists kouji.lead_no_seq;

create table if not exists kouji.leads (
  id                uuid primary key default gen_random_uuid(),
  lead_no           text not null unique default ('L' || lpad(nextval('kouji.lead_no_seq')::text, 5, '0')),
  channel           text not null check (channel in ('代理店', '営業パートナー', '店主')),
  -- ↓ 登録者(チャネルに応じてどれか1つ)
  agency_id         uuid references kouji.agencies(id),
  -- sales_agent_id(public.sales_agents.id と同じ型)は下の do ブロックで追加
  owner_user_id     uuid,                            -- 店主チャネル: 登録した店主アカウント
  proxy_user_id     uuid,                            -- 店主が代理で登録・入力したとき、その店主アカウント
  rep_id            uuid references kouji.sales_reps(id),   -- 担当営業マン(代理店チャネルは代理店の担当を登録時点で保存)
  -- ↓ 顧客(軽い必須項目のみ)
  client_name       text not null check (btrim(client_name) <> ''),
  address           text not null check (btrim(address) <> ''),
  address_norm      text,
  phone             text not null check (btrim(phone) <> ''),
  phone_norm        text,
  unit_price_man    numeric(6, 1) not null check (unit_price_man > 0 and unit_price_man < 2000),  -- 1台・税別・万円
  quantity          int not null check (quantity between 1 and 99),
  note              text,
  -- ↓ 状態・優先権
  status            text not null default '商談中' check (status in ('商談中', '成約', '失注', '優先権切れ')),
  status_changed_at timestamptz not null default now(),
  priority_until    date not null default (current_date + 60),
  extend_count      int not null default 0,
  closed_date       date,                            -- 成約・失注の日
  -- ↓ 重複チェック
  dup_status        text check (dup_status is null or dup_status in ('確認中', '問題なし', '重複')),
  dup_flagged_at    timestamptz,
  dup_decided_at    timestamptz,
  dup_decided_by    uuid,
  dup_comment       text,
  -- ↓ 価格判定(承認テーブルの行)
  price_approval_id uuid references kouji.approvals(id),
  created_at        timestamptz not null default now(),
  updated_at        timestamptz
);
comment on table kouji.leads is '商談(重複チェック・優先権・価格判定のため登録する)。電力切替の情報は成約後に agent_submissions へ';

-- 営業パートナー(public.sales_agents.id)と電力切替申込(kouji.agent_submissions.id)。既存の id と同じ型で列を足す
do $$
declare
  t text;
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'kouji' and table_name = 'leads' and column_name = 'sales_agent_id') then
    select format_type(a.atttypid, a.atttypmod) into t
      from pg_attribute a where a.attrelid = 'public.sales_agents'::regclass and a.attname = 'id' and not a.attisdropped;
    execute format('alter table kouji.leads add column sales_agent_id %s references public.sales_agents(id)', t);
  end if;
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'kouji' and table_name = 'leads' and column_name = 'submission_id') then
    select format_type(a.atttypid, a.atttypmod) into t
      from pg_attribute a where a.attrelid = 'kouji.agent_submissions'::regclass and a.attname = 'id' and not a.attisdropped;
    execute format('alter table kouji.leads add column submission_id %s references kouji.agent_submissions(id)', t);
  end if;
  -- チャネルと登録者の対応(どれか1つだけ)
  if not exists (select 1 from pg_constraint where conname = 'leads_registrant_chk' and conrelid = 'kouji.leads'::regclass) then
    alter table kouji.leads add constraint leads_registrant_chk check (
      (channel = '代理店'         and agency_id is not null and sales_agent_id is null and owner_user_id is null) or
      (channel = '営業パートナー' and agency_id is null and sales_agent_id is not null and owner_user_id is null) or
      (channel = '店主'           and agency_id is null and sales_agent_id is null and owner_user_id is not null));
  end if;
end
$$;

create index if not exists leads_phone_norm_idx   on kouji.leads (phone_norm);
create index if not exists leads_address_norm_idx on kouji.leads (address_norm);
create index if not exists leads_agency_idx       on kouji.leads (agency_id, created_at desc);
create index if not exists leads_status_idx       on kouji.leads (status, priority_until);

-- 経緯(登録・進展メモ・延長・成約/失注・優先権切れ・重複の確認・修正・社内メモ)
create table if not exists kouji.lead_events (
  id               uuid primary key default gen_random_uuid(),
  lead_id          uuid not null references kouji.leads(id),
  kind             text not null check (kind in ('登録', '進展メモ', '成約', '失注', '優先権切れ', '状態変更', '重複確認', '修正', '社内メモ')),
  note             text,
  priority_before  date,                             -- 延長したときだけ入る
  priority_after   date,
  actor            text not null check (actor in ('代理店', '店主', 'システム')),
  actor_user       uuid,                             -- 店主のとき auth.uid()
  actor_agency     uuid,                             -- 代理店のとき
  created_at       timestamptz not null default now()
);
comment on table kouji.lead_events is '商談の経緯。代理店には 登録・進展メモ・成約・失注・優先権切れ・状態変更 だけを見せる';
create index if not exists lead_events_lead_idx on kouji.lead_events (lead_id, created_at);

-- 発注の台 → 商談
alter table kouji.agency_order_units add column if not exists lead_id uuid references kouji.leads(id);
create index if not exists agency_order_units_lead_idx on kouji.agency_order_units (lead_id) where lead_id is not null;

-- ---------------------------------------------------------------------
-- 代理店ログイン(1代理店1ID。請負会社と同じ方式)
-- ---------------------------------------------------------------------
create table if not exists kouji.agency_logins (
  id             uuid primary key default gen_random_uuid(),
  agency_id      uuid not null unique references kouji.agencies(id),
  login_id       text not null unique check (login_id ~ '^[a-z0-9._-]{3,40}$'),
  password_hash  text not null,
  active         boolean not null default true,
  failed_count   int not null default 0,
  locked_until   timestamptz,
  last_login_at  timestamptz,
  password_set_at timestamptz not null default now(),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz
);
comment on table kouji.agency_logins is '代理店の商談登録ページ(agency.html)のログイン。5回続けて間違えると15分ロック';

create table if not exists kouji.agency_sessions (
  id          uuid primary key default gen_random_uuid(),
  login_ref   uuid not null references kouji.agency_logins(id),
  token_hash  text not null unique,                 -- トークンそのものは保存しない(sha256)
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null                  -- ログアウト・無効化・再発行は「今」に更新して無効にする
);
create index if not exists agency_sessions_login_idx on kouji.agency_sessions (login_ref, expires_at);

alter table kouji.leads           enable row level security;
alter table kouji.lead_events     enable row level security;
alter table kouji.agency_logins   enable row level security;
alter table kouji.agency_sessions enable row level security;
revoke all on kouji.leads, kouji.lead_events, kouji.agency_logins, kouji.agency_sessions from public, anon, authenticated;
revoke all on sequence kouji.lead_no_seq from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 内部用の関数(kouji スキーマ。ブラウザからは呼べない)
-- ---------------------------------------------------------------------

-- 登録者の識別キー(重複チェックで「同じ登録者どうし」を除くため)
create or replace function kouji.lead_registrant_key(l kouji.leads)
returns text
language sql immutable
set search_path = ''
as $$
  select case l.channel
    when '代理店'         then 'A:' || l.agency_id::text
    when '営業パートナー' then 'S:' || l.sales_agent_id::text
    else 'O' end
$$;

-- 優先権が有効か(商談中・期限内・重複と判定されていない)
create or replace function kouji.lead_has_priority(l kouji.leads)
returns boolean
language sql stable
set search_path = ''
as $$
  select l.status = '商談中' and l.priority_until >= current_date and l.dup_status is distinct from '重複'
$$;

-- 重複の相手になる商談の件数(登録・修正時の判定用)
--   別の登録者で、優先権が有効な商談中か成約の商談のうち、電話か住所が一致するもの
create or replace function kouji.lead_conflict_count(l kouji.leads)
returns int
language sql stable
set search_path = ''
as $$
  select count(*)::int
    from kouji.leads o
   where o.id <> l.id
     and kouji.lead_registrant_key(o) <> kouji.lead_registrant_key(l)
     and (kouji.lead_has_priority(o) or (o.status = '成約' and o.dup_status is distinct from '重複'))
     and ((l.phone_norm is not null and o.phone_norm = l.phone_norm)
       or (l.address_norm is not null and o.address_norm = l.address_norm))
$$;

-- 重複の判定をやり直して dup_status を入れる(新規・電話/住所の修正・商談中に戻した時)
--   見つかれば '確認中'(店主の判断はやり直し)、無ければ null
create or replace function kouji.lead_recheck_dup(p_id uuid)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  l kouji.leads;
  n int;
begin
  select * into l from kouji.leads where id = p_id;
  n := kouji.lead_conflict_count(l);
  if n > 0 then
    update kouji.leads set dup_status = '確認中', dup_flagged_at = now(),
                           dup_decided_at = null, dup_decided_by = null, dup_comment = null
     where id = p_id;
  else
    update kouji.leads set dup_status = null, dup_flagged_at = null,
                           dup_decided_at = null, dup_decided_by = null, dup_comment = null
     where id = p_id;
  end if;
  return n > 0;
end
$$;

-- 価格判定。必要なら承認申請を作り、不要になった申請中のものは取下げる。申請の種類(不要なら null)を返す
create or replace function kouji.lead_price_check(p_id uuid)
returns text
language plpgsql
set search_path = ''
as $$
declare
  l      kouji.leads;
  v_kind text;
  v_cur  kouji.approvals;
  v_appr uuid;
begin
  select * into l from kouji.leads where id = p_id;
  v_kind := case
    when l.channel = '代理店'         and l.unit_price_man <= 180 then '販売価格180万円以下相談'
    when l.channel = '営業パートナー' and l.unit_price_man <  200 then '販売価格200万円未満'
    else null end;
  select * into v_cur from kouji.approvals where id = l.price_approval_id;

  -- 今の申請が「同じ種類・同じ価格・同じ台数」ならそのまま(承認済み・却下済みも含めて残す)
  if v_kind is not null and v_cur.id is not null and v_cur.kind = v_kind
     and (v_cur.detail->>'unit_price_man')::numeric = l.unit_price_man
     and (v_cur.detail->>'quantity')::int = l.quantity then
    return v_kind;
  end if;
  -- 価格などが変わった: 前の申請中は取下げ
  if v_cur.id is not null and v_cur.status = '申請中' then
    update kouji.approvals set status = '取下げ', decided_at = now(), decided_by = auth.uid(),
                               comment = coalesce(comment || ' / ', '') || '商談の価格・台数の変更により取下げ'
     where id = v_cur.id;
  end if;
  if v_kind is null then
    update kouji.leads set price_approval_id = null where id = p_id;
    return null;
  end if;
  insert into kouji.approvals (target_type, target_id, kind, detail, requested_rep_id, requested_by)
  values ('lead', l.id::text, v_kind,
          jsonb_build_object('lead_no', l.lead_no, 'channel', l.channel, 'client_name', l.client_name,
                             'unit_price_man', l.unit_price_man, 'quantity', l.quantity),
          l.rep_id, auth.uid())
  returning id into v_appr;
  update kouji.leads set price_approval_id = v_appr where id = p_id;
  return v_kind;
end
$$;

-- 商談を閉じた(失注など)ときに、申請中の価格承認を取下げる
create or replace function kouji.lead_withdraw_approval(p_id uuid, p_reason text)
returns void
language sql
set search_path = ''
as $$
  update kouji.approvals a set status = '取下げ', decided_at = now(), decided_by = auth.uid(),
                               comment = coalesce(a.comment || ' / ', '') || p_reason
    from kouji.leads l
   where l.id = p_id and a.id = l.price_approval_id and a.status = '申請中'
$$;

-- 期限の切れた商談を「優先権切れ」にする(各RPCの最初に呼ぶ。定期実行の代わり)
create or replace function kouji.leads_expire()
returns void
language plpgsql
set search_path = ''
as $$
begin
  with x as (
    update kouji.leads set status = '優先権切れ', status_changed_at = now()
     where status = '商談中' and priority_until < current_date
    returning id, priority_until
  )
  insert into kouji.lead_events (lead_id, kind, note, actor)
  select id, '優先権切れ', to_char(priority_until, 'YYYY/MM/DD') || ' で優先権の期限が切れました', 'システム' from x;
end
$$;

-- 入力の検証。p = { client_name, address, phone, unit_price_man, quantity, note }
-- 問題があれば P0001 で日本語のメッセージを返す。整えた値を jsonb で返す
create or replace function kouji.lead_clean(p jsonb)
returns jsonb
language plpgsql immutable
set search_path = ''
as $$
declare
  v_name  text := nullif(btrim(normalize(coalesce(p->>'client_name', ''), NFKC)), '');
  v_addr  text := nullif(btrim(normalize(coalesce(p->>'address', ''), NFKC)), '');
  v_phone text := nullif(btrim(normalize(coalesce(p->>'phone', ''), NFKC)), '');
  v_price text := replace(btrim(normalize(coalesce(p->>'unit_price_man', ''), NFKC)), ',', '');
  v_qty   text := btrim(normalize(coalesce(p->>'quantity', ''), NFKC));
  v_note  text := nullif(btrim(coalesce(p->>'note', '')), '');
begin
  if v_name is null then raise exception 'お客様名を入力してください' using errcode = 'P0001'; end if;
  if length(v_name) > 100 then raise exception 'お客様名は100文字までにしてください' using errcode = 'P0001'; end if;
  if v_addr is null or length(v_addr) < 5 then raise exception '住所を入力してください(番地まで)' using errcode = 'P0001'; end if;
  if length(v_addr) > 200 then raise exception '住所は200文字までにしてください' using errcode = 'P0001'; end if;
  if v_phone is null then raise exception '電話番号を入力してください' using errcode = 'P0001'; end if;
  if coalesce(kouji.norm_phone(v_phone), '') !~ '^0[0-9]{9,10}$' then
    raise exception '電話番号は市外局番から10〜11桁で入力してください' using errcode = 'P0001';
  end if;
  -- 形式を先に確かめてから数値にする(OR だと評価順が保証されず、変換エラーになることがあるため分ける)
  if v_price !~ '^[0-9]{1,4}(\.[0-9])?$' then
    raise exception '販売価格は1台あたりの万円で入力してください(例: 200。小数は1桁まで)' using errcode = 'P0001';
  end if;
  if v_price::numeric <= 0 or v_price::numeric >= 2000 then
    raise exception '販売価格は1台あたりの万円で入力してください(例: 200。小数は1桁まで)' using errcode = 'P0001';
  end if;
  if v_qty !~ '^[0-9]{1,2}$' then
    raise exception '台数は1〜99で入力してください' using errcode = 'P0001';
  end if;
  if v_qty::int < 1 then
    raise exception '台数は1〜99で入力してください' using errcode = 'P0001';
  end if;
  if length(coalesce(v_note, '')) > 1000 then raise exception 'メモは1000文字までにしてください' using errcode = 'P0001'; end if;
  return jsonb_build_object('client_name', v_name, 'address', v_addr, 'phone', v_phone,
                            'unit_price_man', v_price::numeric, 'quantity', v_qty::int, 'note', v_note);
end
$$;

-- 代理店のトークンを確かめて代理店を返す(だめなら 28000 'unauthorized')
create or replace function kouji.agency_auth(p_token text)
returns kouji.agencies
language plpgsql stable
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  select ag.* into a
    from kouji.agency_sessions s
    join kouji.agency_logins l on l.id = s.login_ref
    join kouji.agencies ag on ag.id = l.agency_id
   where s.token_hash = encode(sha256(convert_to(coalesce(p_token, ''), 'UTF8')), 'hex')
     and s.expires_at > now() and l.active and ag.status = '有効';
  if a.id is null then
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  return a;
end
$$;

-- 代理店に返す商談1件(相手の情報・社内の判断は一切含めない)
create or replace function kouji.lead_json_for_registrant(l kouji.leads)
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', l.id, 'lead_no', l.lead_no, 'created_at', l.created_at,
    'client_name', l.client_name, 'address', l.address, 'phone', l.phone,
    'unit_price_man', l.unit_price_man, 'quantity', l.quantity, 'note', l.note,
    'status', l.status, 'priority_until', l.priority_until,
    'days_left', case when l.status = '商談中' then l.priority_until - current_date end,
    'extend_count', l.extend_count, 'closed_date', l.closed_date,
    -- 重複: 確認中 / 優先権なし(店主が重複と判断) / null
    'check_label', case l.dup_status when '確認中' then '確認中' when '重複' then '優先権なし' end,
    'price_consult', l.channel = '代理店' and l.unit_price_man <= 180,
    'events', coalesce((
      select jsonb_agg(jsonb_build_object('kind', e.kind, 'note', e.note, 'created_at', e.created_at,
                                          'by', case e.actor when '代理店' then '自社' when '店主' then 'メディコム' else '' end,
                                          'priority_after', e.priority_after)
                       order by e.created_at)
        from kouji.lead_events e
       where e.lead_id = l.id and e.kind in ('登録', '進展メモ', '成約', '失注', '優先権切れ', '状態変更')
    ), '[]'::jsonb))
$$;

-- 店主に返す商談1件(重複の相手・価格の承認・経緯・紐付いた発注つき)
create or replace function kouji.lead_json_admin(l kouji.leads)
returns jsonb
language sql stable
set search_path = ''
as $$
  select to_jsonb(l) || jsonb_build_object(
    'agency_name', (select a.name from kouji.agencies a where a.id = l.agency_id),
    'agency_code', (select a.code from kouji.agencies a where a.id = l.agency_id),
    'sales_agent_name', (select coalesce(nullif(sa.company_name, ''), sa.name) from public.sales_agents sa where sa.id = l.sales_agent_id),
    'rep_name', (select r.name from kouji.sales_reps r where r.id = l.rep_id),
    'has_priority', kouji.lead_has_priority(l),
    'days_left', case when l.status = '商談中' then l.priority_until - current_date end,
    'dup_days', case when l.dup_status = '確認中' then current_date - l.dup_flagged_at::date end,
    -- 重複の相手: 別の登録者で電話か住所が一致する商談(状態を問わず。判断の材料)
    'matches', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', o.id, 'lead_no', o.lead_no, 'channel', o.channel,
               'registrant', case o.channel
                  when '代理店' then (select a.name from kouji.agencies a where a.id = o.agency_id)
                  when '営業パートナー' then (select coalesce(nullif(sa.company_name, ''), sa.name) from public.sales_agents sa where sa.id = o.sales_agent_id)
                  else '店主' end,
               'client_name', o.client_name, 'address', o.address, 'phone', o.phone,
               'status', o.status, 'priority_until', o.priority_until, 'has_priority', kouji.lead_has_priority(o),
               'dup_status', o.dup_status, 'created_at', o.created_at,
               'earlier', o.created_at < l.created_at,
               'match_phone', l.phone_norm is not null and o.phone_norm = l.phone_norm,
               'match_address', l.address_norm is not null and o.address_norm = l.address_norm)
             order by o.created_at)
        from kouji.leads o
       where o.id <> l.id
         and kouji.lead_registrant_key(o) <> kouji.lead_registrant_key(l)
         and ((l.phone_norm is not null and o.phone_norm = l.phone_norm)
           or (l.address_norm is not null and o.address_norm = l.address_norm))
    ), '[]'::jsonb),
    'approval', (select jsonb_build_object('id', a.id, 'kind', a.kind, 'status', a.status, 'comment', a.comment,
                                           'requested_at', a.requested_at, 'decided_at', a.decided_at,
                                           'days_waiting', current_date - a.requested_at::date)
                   from kouji.approvals a where a.id = l.price_approval_id),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by e.created_at)
                          from kouji.lead_events e where e.lead_id = l.id), '[]'::jsonb),
    'order_units', coalesce((select jsonb_agg(jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'seq', u.seq,
                                                                 'unit_id', u.id, 'order_status', o.status)
                                              order by o.order_no, u.seq)
                               from kouji.agency_order_units u join kouji.agency_orders o on o.id = u.order_id
                              where u.lead_id = l.id), '[]'::jsonb)
  )
$$;

-- 商談の新規登録(代理店・店主で共通)。返り値 { id, lead_no, checking, approval_kind }
create or replace function kouji.lead_insert(p_channel text, p_agency uuid, p_sales_agent text, p_owner uuid,
                                             p_proxy uuid, p_rep uuid, c jsonb,
                                             p_actor text, p_actor_agency uuid)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_id   uuid;
  v_no   text;
  v_dup  boolean;
  v_kind text;
begin
  insert into kouji.leads (channel, agency_id, sales_agent_id, owner_user_id, proxy_user_id, rep_id,
                           client_name, address, address_norm, phone, phone_norm, unit_price_man, quantity, note)
  values (p_channel, p_agency,
          (select sa.id from public.sales_agents sa where sa.id::text = p_sales_agent),
          p_owner, p_proxy, p_rep,
          c->>'client_name', c->>'address', kouji.norm_address(c->>'address'),
          c->>'phone', kouji.norm_phone(c->>'phone'),
          (c->>'unit_price_man')::numeric, (c->>'quantity')::int, c->>'note')
  returning id, lead_no into v_id, v_no;
  insert into kouji.lead_events (lead_id, kind, note, priority_after, actor, actor_user, actor_agency)
  values (v_id, '登録', c->>'note', current_date + 60, p_actor,
          case when p_actor = '店主' then auth.uid() end, p_actor_agency);
  v_dup  := kouji.lead_recheck_dup(v_id);
  v_kind := kouji.lead_price_check(v_id);
  return jsonb_build_object('id', v_id, 'lead_no', v_no, 'checking', v_dup, 'approval_kind', v_kind);
end
$$;

-- 進展メモ(商談中なら優先権を「今日から60日」に延長)。返り値 { extended, priority_until }
create or replace function kouji.lead_add_note(p_id uuid, p_note text, p_actor text, p_actor_agency uuid)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  l     kouji.leads;
  v_new date;
  v_ext boolean := false;
begin
  select * into l from kouji.leads where id = p_id for update;
  if nullif(btrim(coalesce(p_note, '')), '') is null then
    raise exception '進展の内容を入力してください' using errcode = 'P0001';
  end if;
  if length(p_note) > 1000 then raise exception 'メモは1000文字までにしてください' using errcode = 'P0001'; end if;
  -- 延長できるのは、優先権が有効な商談中だけ(切れた後・重複と判断された後は延長しない)
  if kouji.lead_has_priority(l) then
    v_new := greatest(l.priority_until, current_date + 60);
    v_ext := v_new > l.priority_until;
  end if;
  if v_ext then
    update kouji.leads set priority_until = v_new, extend_count = extend_count + 1, updated_at = now() where id = p_id;
  end if;
  insert into kouji.lead_events (lead_id, kind, note, priority_before, priority_after, actor, actor_user, actor_agency)
  values (p_id, '進展メモ', btrim(p_note),
          case when v_ext then l.priority_until end, case when v_ext then v_new end,
          p_actor, case when p_actor = '店主' then auth.uid() end, p_actor_agency);
  return jsonb_build_object('extended', v_ext, 'priority_until', coalesce(v_new, l.priority_until));
end
$$;

-- 状態の変更(成約・失注など)
create or replace function kouji.lead_set_status(p_id uuid, p_to text, p_note text, p_actor text, p_actor_agency uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
  l kouji.leads;
begin
  select * into l from kouji.leads where id = p_id for update;
  if p_to not in ('商談中', '成約', '失注', '優先権切れ') then
    raise exception '状態の値が正しくありません' using errcode = 'P0001';
  end if;
  if l.status = p_to then raise exception 'すでに「%」です', p_to using errcode = 'P0001'; end if;
  update kouji.leads set
    status = p_to, status_changed_at = now(), updated_at = now(),
    closed_date = case when p_to in ('成約', '失注') then current_date else null end,
    -- 商談中に戻すときは、今日から60日の優先権を付け直す(延長として数える)
    priority_until = case when p_to = '商談中' then greatest(priority_until, current_date + 60) else priority_until end,
    extend_count = case when p_to = '商談中' and priority_until < current_date + 60 then extend_count + 1 else extend_count end
  where id = p_id;
  insert into kouji.lead_events (lead_id, kind, note, priority_before, priority_after, actor, actor_user, actor_agency)
  values (p_id, case when p_to in ('成約', '失注') then p_to else '状態変更' end,
          concat_ws(' / ', case when p_to not in ('成約', '失注') then l.status || ' → ' || p_to end, nullif(btrim(coalesce(p_note, '')), '')),
          case when p_to = '商談中' then l.priority_until end,
          case when p_to = '商談中' then greatest(l.priority_until, current_date + 60) end,
          p_actor, case when p_actor = '店主' then auth.uid() end, p_actor_agency);
  if p_to = '失注' then
    perform kouji.lead_withdraw_approval(p_id, '失注により取下げ');
  end if;
  -- 商談中に戻したら、その時点で重複をもう一度確かめる
  if p_to = '商談中' then
    perform kouji.lead_recheck_dup(p_id);
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 代理店用RPC(anon で呼ぶ。トークンで代理店を確かめ、自分の代理店の商談だけを扱う)
-- ---------------------------------------------------------------------

-- ログイン。返り値 { ok:true, token, agency_name } / { ok:false, error:'invalid'|'locked'|'disabled' }
create or replace function public.kj_agency_login(p_login_id text, p_password text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  l      kouji.agency_logins;
  a      kouji.agencies;
  v_tok  text;
begin
  select * into l from kouji.agency_logins
   where login_id = lower(btrim(normalize(coalesce(p_login_id, ''), NFKC)))
   for update;
  if l.id is null then return jsonb_build_object('ok', false, 'error', 'invalid'); end if;
  if l.locked_until is not null and l.locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'locked');
  end if;
  if l.password_hash <> extensions.crypt(coalesce(p_password, ''), l.password_hash) then
    if l.failed_count + 1 >= 5 then
      update kouji.agency_logins set failed_count = 0, locked_until = now() + interval '15 minutes' where id = l.id;
      return jsonb_build_object('ok', false, 'error', 'locked');
    end if;
    update kouji.agency_logins set failed_count = failed_count + 1 where id = l.id;
    return jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  select * into a from kouji.agencies where id = l.agency_id;
  if not l.active or a.status <> '有効' then
    return jsonb_build_object('ok', false, 'error', 'disabled');
  end if;
  v_tok := encode(extensions.gen_random_bytes(32), 'hex');
  insert into kouji.agency_sessions (login_ref, token_hash, expires_at)
  values (l.id, encode(sha256(convert_to(v_tok, 'UTF8')), 'hex'), now() + interval '14 days');
  update kouji.agency_logins set failed_count = 0, locked_until = null, last_login_at = now() where id = l.id;
  return jsonb_build_object('ok', true, 'token', v_tok, 'agency_name', a.name);
end
$$;

-- ログアウト(有効期限を今にする)
create or replace function public.kj_agency_logout(p_token text)
returns void
language sql security definer
set search_path = ''
as $$
  update kouji.agency_sessions set expires_at = now()
   where token_hash = encode(sha256(convert_to(coalesce(p_token, ''), 'UTF8')), 'hex') and expires_at > now()
$$;

-- 自分の代理店の商談一覧。返り値 { agency_name, agency_code, leads:[...] }
create or replace function public.kj_agency_leads(p_token text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  perform kouji.leads_expire();
  return jsonb_build_object('agency_name', a.name, 'agency_code', a.code,
    'leads', coalesce((select jsonb_agg(kouji.lead_json_for_registrant(l) order by l.created_at desc)
                         from kouji.leads l where l.agency_id = a.id), '[]'::jsonb));
end
$$;

-- 商談の登録。p = { client_name, address, phone, unit_price_man, quantity, note }
--   返り値 { ok, id, lead_no, checking(重複の確認中か), price_consult(180万円以下の相談対象か) }
create or replace function public.kj_agency_submit_lead(p_token text, p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  c jsonb;
  r jsonb;
begin
  a := kouji.agency_auth(p_token);
  if (select count(*) from kouji.leads where agency_id = a.id and created_at > now() - interval '1 day') >= 50 then
    raise exception '1日に登録できる商談は50件までです。明日またお試しください' using errcode = '54000';
  end if;
  perform kouji.leads_expire();
  c := kouji.lead_clean(p);
  r := kouji.lead_insert('代理店', a.id, null, null, null, a.rep_id, c, '代理店', a.id);
  return jsonb_build_object('ok', true, 'id', r->'id', 'lead_no', r->'lead_no',
                            'checking', r->'checking', 'price_consult', (r->>'approval_kind') is not null);
end
$$;

-- 進展メモ(優先権を延長)。返り値 { ok, extended, priority_until }
create or replace function public.kj_agency_add_lead_note(p_token text, p_id uuid, p_note text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
begin
  a := kouji.agency_auth(p_token);
  perform kouji.leads_expire();
  if not exists (select 1 from kouji.leads where id = p_id and agency_id = a.id) then
    raise exception 'この商談は見つかりませんでした' using errcode = 'P0002';
  end if;
  return jsonb_build_object('ok', true) || kouji.lead_add_note(p_id, p_note, '代理店', a.id);
end
$$;

-- 成約・失注の報告(商談中・優先権切れから)
create or replace function public.kj_agency_report_lead(p_token text, p_id uuid, p_result text, p_note text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  a kouji.agencies;
  v_status text;
begin
  a := kouji.agency_auth(p_token);
  perform kouji.leads_expire();
  select status into v_status from kouji.leads where id = p_id and agency_id = a.id;
  if v_status is null then raise exception 'この商談は見つかりませんでした' using errcode = 'P0002'; end if;
  if p_result not in ('成約', '失注') then raise exception '成約 か 失注 を選んでください' using errcode = 'P0001'; end if;
  if v_status not in ('商談中', '優先権切れ') then
    raise exception 'この商談はすでに「%」です。変更はメディコムにご連絡ください', v_status using errcode = 'P0001';
  end if;
  perform kouji.lead_set_status(p_id, p_result, p_note, '代理店', a.id);
  return jsonb_build_object('ok', true);
end
$$;

-- ---------------------------------------------------------------------
-- 店主用RPC: 商談
-- ---------------------------------------------------------------------

-- 全商談(重複の相手・価格の承認・経緯つき)
create or replace function public.kj_admin_leads()
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform kouji.leads_expire();
  return coalesce((select jsonb_agg(kouji.lead_json_admin(l) order by l.created_at desc) from kouji.leads l), '[]'::jsonb);
end
$$;

-- 代理登録の選択肢: 営業パートナー(有効な人)
create or replace function public.kj_admin_lead_sales_agents()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', sa.id, 'name', coalesce(nullif(sa.company_name, ''), sa.name))
                                    order by sa.name)
                     from public.sales_agents sa where sa.status = 'active'), '[]'::jsonb);
end
$$;

-- 商談の代理登録・修正
--   新規 p = { channel('代理店'|'営業パートナー'|'店主'), agency_id?, sales_agent_id?,
--              client_name, address, phone, unit_price_man, quantity, note }
--   修正 p = { id, client_name, address, phone, unit_price_man, quantity, note }(チャネル・登録者は変えない)
--   返り値 { id, lead_no, checking, approval_kind }
create or replace function public.kj_admin_save_lead(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_id   uuid := nullif(p->>'id', '')::uuid;
  v_ch   text := nullif(p->>'channel', '');
  c      jsonb;
  a      kouji.agencies;
  l      kouji.leads;
  v_dup  boolean;
  v_kind text;
  v_chg  text[] := '{}';
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform kouji.leads_expire();
  c := kouji.lead_clean(p);

  if v_id is null then
    if v_ch = '代理店' then
      select * into a from kouji.agencies where id = nullif(p->>'agency_id', '')::uuid;
      if a.id is null then raise exception '代理店を選んでください' using errcode = 'P0001'; end if;
      if a.status <> '有効' then raise exception '状態が「有効」の代理店だけ商談を登録できます(現在: %)', a.status using errcode = 'P0001'; end if;
      return kouji.lead_insert('代理店', a.id, null, null, auth.uid(), a.rep_id, c, '店主', null);
    elsif v_ch = '営業パートナー' then
      if not exists (select 1 from public.sales_agents sa where sa.id::text = nullif(p->>'sales_agent_id', '')) then
        raise exception '営業パートナーを選んでください' using errcode = 'P0001';
      end if;
      return kouji.lead_insert('営業パートナー', null, p->>'sales_agent_id', null, auth.uid(), null, c, '店主', null);
    elsif v_ch = '店主' then
      return kouji.lead_insert('店主', null, null, auth.uid(), null,
                               (select r.id from kouji.sales_reps r where r.code = 'mori'), c, '店主', null);
    end if;
    raise exception 'チャネルを選んでください' using errcode = 'P0001';
  end if;

  -- 修正
  select * into l from kouji.leads where id = v_id for update;
  if l.id is null then raise exception '商談が見つかりません' using errcode = 'P0001'; end if;
  if l.client_name    is distinct from c->>'client_name'               then v_chg := v_chg || 'お客様名'::text; end if;
  if l.address        is distinct from c->>'address'                   then v_chg := v_chg || '住所'::text; end if;
  if l.phone          is distinct from c->>'phone'                     then v_chg := v_chg || '電話'::text; end if;
  if l.unit_price_man is distinct from (c->>'unit_price_man')::numeric then v_chg := v_chg || '販売価格'::text; end if;
  if l.quantity       is distinct from (c->>'quantity')::int           then v_chg := v_chg || '台数'::text; end if;
  if l.note           is distinct from c->>'note'                      then v_chg := v_chg || 'メモ'::text; end if;
  if cardinality(v_chg) = 0 then
    return jsonb_build_object('id', l.id, 'lead_no', l.lead_no, 'checking', l.dup_status = '確認中',
                              'approval_kind', (select ap.kind from kouji.approvals ap where ap.id = l.price_approval_id));
  end if;
  update kouji.leads set
    client_name = c->>'client_name', address = c->>'address', address_norm = kouji.norm_address(c->>'address'),
    phone = c->>'phone', phone_norm = kouji.norm_phone(c->>'phone'),
    unit_price_man = (c->>'unit_price_man')::numeric, quantity = (c->>'quantity')::int, note = c->>'note',
    updated_at = now()
  where id = v_id;
  insert into kouji.lead_events (lead_id, kind, note, actor, actor_user)
  values (v_id, '修正', array_to_string(v_chg, '・') || ' を修正', '店主', auth.uid());
  -- 電話・住所が変わったら重複をやり直す(店主の判断もやり直し)
  if kouji.norm_phone(c->>'phone') is distinct from l.phone_norm
     or kouji.norm_address(c->>'address') is distinct from l.address_norm then
    v_dup := kouji.lead_recheck_dup(v_id);
  else
    v_dup := l.dup_status = '確認中';
  end if;
  v_kind := kouji.lead_price_check(v_id);
  return jsonb_build_object('id', l.id, 'lead_no', l.lead_no, 'checking', v_dup, 'approval_kind', v_kind);
end
$$;

-- 進展メモ(p_internal=true なら社内メモ: 代理店に見せず、延長もしない)
create or replace function public.kj_admin_add_lead_note(p_id uuid, p_note text, p_internal boolean default false)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform kouji.leads_expire();
  if not exists (select 1 from kouji.leads where id = p_id) then
    raise exception '商談が見つかりません' using errcode = 'P0001';
  end if;
  if coalesce(p_internal, false) then
    if nullif(btrim(coalesce(p_note, '')), '') is null then raise exception 'メモを入力してください' using errcode = 'P0001'; end if;
    insert into kouji.lead_events (lead_id, kind, note, actor, actor_user)
    values (p_id, '社内メモ', btrim(p_note), '店主', auth.uid());
    return jsonb_build_object('extended', false);
  end if;
  return kouji.lead_add_note(p_id, p_note, '店主', null);
end
$$;

-- 状態の変更(店主はどの状態にも変えられる。商談中に戻すと今日から60日の優先権と重複の再確認)
create or replace function public.kj_admin_set_lead_status(p_id uuid, p_status text, p_note text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform kouji.leads_expire();
  if not exists (select 1 from kouji.leads where id = p_id) then
    raise exception '商談が見つかりません' using errcode = 'P0001';
  end if;
  perform kouji.lead_set_status(p_id, p_status, p_note, '店主', null);
end
$$;

-- 重複の確認結果。p_result: '問題なし'(別のお客様・両方有効) / '重複'(この商談は優先権なし)
create or replace function public.kj_admin_decide_lead_dup(p_id uuid, p_result text, p_comment text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_result not in ('問題なし', '重複') then
    raise exception '問題なし か 重複 を指定してください' using errcode = 'P0001';
  end if;
  update kouji.leads set dup_status = p_result, dup_decided_at = now(), dup_decided_by = auth.uid(),
                         dup_comment = nullif(btrim(coalesce(p_comment, '')), ''), updated_at = now()
   where id = p_id and dup_status is not null;
  if not found then raise exception 'この商談は重複の確認対象ではありません' using errcode = 'P0001'; end if;
  insert into kouji.lead_events (lead_id, kind, note, actor, actor_user)
  values (p_id, '重複確認', concat_ws(' / ', p_result, nullif(btrim(coalesce(p_comment, '')), '')), '店主', auth.uid());
end
$$;

-- ---------------------------------------------------------------------
-- 店主用RPC: 発注と商談の紐付け
-- ---------------------------------------------------------------------

-- 紐付けたときに画面に出す注意(重複の確認中・優先権切れ・代理店の違いなど)
create or replace function kouji.lead_link_warnings(l kouji.leads, p_agency uuid)
returns text[]
language sql stable
set search_path = ''
as $$
  select array_remove(array[
    case when l.dup_status = '確認中' then '重複の確認中です(別の登録者の商談と電話か住所が一致しています)。商談タブで確認してください' end,
    case when l.dup_status = '重複' then 'この商談は「重複(優先権なし)」と判断済みです' end,
    case when l.status = '失注' then 'この商談は「失注」です' end,
    case when l.status = '優先権切れ' then 'この商談は優先権が切れています' end,
    case when l.channel <> '代理店' then 'この商談は' || l.channel || 'チャネルの登録です(代理店の商談ではありません)'
         when l.agency_id is distinct from p_agency then '商談の代理店と発注の代理店が違います' end
  ], null)
$$;

-- 発注に商談を紐付け(新規発注の直後に使う)。紐付いていない台に、商談の台数まで順に紐付け、
-- 設置先(お客様名・住所・電話)が空なら商談の内容を写す。返り値 { linked, lead_no, dup_status, warnings[] }
create or replace function public.kj_admin_link_order_lead(p_order_id uuid, p_lead_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  o kouji.agency_orders;
  l kouji.leads;
  n int;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select * into o from kouji.agency_orders where id = p_order_id;
  if o.id is null then raise exception '発注が見つかりません' using errcode = 'P0001'; end if;
  if o.status in ('キャンセル', '返金') then raise exception 'キャンセルした発注は修正できません' using errcode = 'P0001'; end if;
  select * into l from kouji.leads where id = p_lead_id;
  if l.id is null then raise exception '商談が見つかりません' using errcode = 'P0001'; end if;
  with t as (
    select u.id from kouji.agency_order_units u
     where u.order_id = o.id and u.lead_id is null
     order by u.seq limit l.quantity
  ), x as (
    update kouji.agency_order_units u set
      lead_id = l.id,
      install_name = coalesce(u.install_name, l.client_name),
      install_address = coalesce(u.install_address, l.address),
      install_address_norm = coalesce(u.install_address_norm, l.address_norm),
      install_phone = coalesce(u.install_phone, l.phone),
      install_phone_norm = coalesce(u.install_phone_norm, l.phone_norm),
      updated_at = now()
     from t where u.id = t.id
    returning 1
  )
  select count(*) into n from x;
  return jsonb_build_object('linked', n, 'lead_no', l.lead_no, 'dup_status', l.dup_status,
                            'warnings', to_jsonb(kouji.lead_link_warnings(l, o.agency_id)
                              || case when n = 0 then array['紐付けられる台がありませんでした(全台にすでに商談が紐付いています)'] else '{}'::text[] end));
end
$$;

-- 台ごとの商談の付け替え(p_lead_id を null にすると外す)。返り値 { lead_no, dup_status, warnings[] }
create or replace function public.kj_admin_set_order_unit_lead(p_unit_id uuid, p_lead_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  o kouji.agency_orders;
  l kouji.leads;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select ord.* into o from kouji.agency_order_units u join kouji.agency_orders ord on ord.id = u.order_id where u.id = p_unit_id;
  if o.id is null then raise exception '対象の台が見つかりません' using errcode = 'P0001'; end if;
  if o.status in ('キャンセル', '返金') then raise exception 'キャンセルした発注は修正できません' using errcode = 'P0001'; end if;
  if p_lead_id is not null then
    select * into l from kouji.leads where id = p_lead_id;
    if l.id is null then raise exception '商談が見つかりません' using errcode = 'P0001'; end if;
  end if;
  update kouji.agency_order_units u set
    lead_id = p_lead_id,
    install_name = coalesce(u.install_name, l.client_name),
    install_address = coalesce(u.install_address, l.address),
    install_address_norm = coalesce(u.install_address_norm, l.address_norm),
    install_phone = coalesce(u.install_phone, l.phone),
    install_phone_norm = coalesce(u.install_phone_norm, l.phone_norm),
    updated_at = now()
  where u.id = p_unit_id;
  if p_lead_id is null then return jsonb_build_object('lead_no', null, 'warnings', '[]'::jsonb); end if;
  return jsonb_build_object('lead_no', l.lead_no, 'dup_status', l.dup_status,
                            'warnings', to_jsonb(kouji.lead_link_warnings(l, o.agency_id)));
end
$$;

-- ---------------------------------------------------------------------
-- 店主用RPC: 代理店のログインID
-- ---------------------------------------------------------------------

-- 発行済みのIDの一覧(パスワードは返さない)
create or replace function public.kj_admin_agency_logins()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('agency_id', l.agency_id, 'login_id', l.login_id, 'active', l.active,
                                                       'locked_until', l.locked_until, 'last_login_at', l.last_login_at,
                                                       'password_set_at', l.password_set_at, 'created_at', l.created_at))
                     from kouji.agency_logins l), '[]'::jsonb);
end
$$;

-- IDの発行(1代理店1ID)。パスワードは画面側で作って渡す(DBにはハッシュだけ保存)
create or replace function public.kj_admin_agency_issue_login(p_agency uuid, p_login_id text, p_password text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  v_lid text := lower(btrim(normalize(coalesce(p_login_id, ''), NFKC)));
  v_st  text;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select status into v_st from kouji.agencies where id = p_agency;
  if v_st is null then raise exception '代理店が見つかりません' using errcode = 'P0001'; end if;
  if v_st <> '有効' then raise exception '状態が「有効」の代理店だけIDを発行できます(現在: %)', v_st using errcode = 'P0001'; end if;
  if exists (select 1 from kouji.agency_logins where agency_id = p_agency) then
    raise exception 'この代理店にはIDを発行済みです(パスワード再発行を使ってください)' using errcode = 'P0001';
  end if;
  if v_lid !~ '^[a-z0-9._-]{3,40}$' then
    raise exception 'IDは英数字(. _ - 可)3〜40文字にしてください' using errcode = 'P0001';
  end if;
  if length(coalesce(p_password, '')) < 8 then
    raise exception 'パスワードは8文字以上にしてください' using errcode = 'P0001';
  end if;
  insert into kouji.agency_logins (agency_id, login_id, password_hash)
  values (p_agency, v_lid, extensions.crypt(p_password, extensions.gen_salt('bf')));
end
$$;

-- パスワードの再発行(ロック解除・ログイン中の端末はログアウト)
create or replace function public.kj_admin_agency_reset_password(p_agency uuid, p_password text)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  v_ref uuid;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if length(coalesce(p_password, '')) < 8 then
    raise exception 'パスワードは8文字以上にしてください' using errcode = 'P0001';
  end if;
  update kouji.agency_logins
     set password_hash = extensions.crypt(p_password, extensions.gen_salt('bf')),
         failed_count = 0, locked_until = null, password_set_at = now(), updated_at = now()
   where agency_id = p_agency
  returning id into v_ref;
  if v_ref is null then raise exception 'この代理店にはまだIDがありません' using errcode = 'P0001'; end if;
  update kouji.agency_sessions set expires_at = now() where login_ref = v_ref and expires_at > now();
end
$$;

-- IDの無効化・有効に戻す(無効化するとログイン中の端末もすぐ使えなくなる)
create or replace function public.kj_admin_agency_set_login_active(p_agency uuid, p_active boolean)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  v_ref uuid;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  update kouji.agency_logins set active = coalesce(p_active, false), updated_at = now()
   where agency_id = p_agency
  returning id into v_ref;
  if v_ref is null then raise exception 'この代理店にはまだIDがありません' using errcode = 'P0001'; end if;
  if not coalesce(p_active, false) then
    update kouji.agency_sessions set expires_at = now() where login_ref = v_ref and expires_at > now();
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 入口ページの件数(003 の置き換え)
--   変更点: approvals_pending は発注の承認だけを数える(商談の価格承認は lead_approvals_pending で別に数える)
--           商談の重複確認中・価格の承認待ち・優先権切れ間近(7日以内)を追加
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_home_counts()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  r jsonb := '{}'::jsonb;
  n int;
  d int;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- ---- 既存: 営業マンからの未確認の登録(商談登録) ----
  begin
    select count(*), max(current_date - created_at::date) into n, d
      from kouji.agent_submissions where status = '未確認';
    r := r || jsonb_build_object('submissions_pending', n, 'submissions_oldest_days', d);
  exception when others then
    r := r || jsonb_build_object('submissions_pending', null);
  end;

  -- ---- 既存: 施工案件の入金待ち(工事代金があり入金日が空) ----
  begin
    select count(*) into n from kouji.projects where billing_amount is not null and payment_in_date is null;
    r := r || jsonb_build_object('projects_unpaid', n);
  exception when others then
    r := r || jsonb_build_object('projects_unpaid', null);
  end;

  -- ---- 承認待ち(発注の卸単価) ----
  select count(*), max(current_date - requested_at::date) into n, d
    from kouji.approvals where status = '申請中' and target_type = 'agency_order';
  r := r || jsonb_build_object('approvals_pending', n, 'approvals_oldest_days', d);

  -- ---- 発注: 入金待ち(前金で発注受付のまま) ----
  select count(*), max(current_date - created_at::date) into n, d
    from kouji.agency_orders where status = '発注受付' and payment_terms = '前金';
  r := r || jsonb_build_object('orders_wait_payment', n, 'orders_wait_payment_oldest_days', d);

  -- ---- 発注: メーカー発注待ち(進める条件がそろっているもの) ----
  select count(*), max(current_date - o.status_changed_at::date) into n, d
    from kouji.agency_orders o
   where o.status in ('発注受付', '入金確認')
     and kouji.agency_order_blocker(o, 'メーカー発注') is null;
  r := r || jsonb_build_object('orders_wait_maker', n, 'orders_wait_maker_oldest_days', d);

  -- ---- 発注: 出荷待ち・設置報告待ち・保証登録待ち ----
  select count(*) into n from kouji.agency_orders where status = 'メーカー発注';
  r := r || jsonb_build_object('orders_wait_ship', n);
  select count(*), max(current_date - status_changed_at::date) into n, d
    from kouji.agency_orders where status = '直送';
  r := r || jsonb_build_object('orders_wait_install', n, 'orders_wait_install_oldest_days', d);
  select count(*) into n from kouji.agency_orders where status = '設置完了報告';
  r := r || jsonb_build_object('orders_wait_warranty', n);

  -- ---- 代理店: 審査中・与信枠超過 ----
  select count(*) into n from kouji.agencies where status = '審査中';
  r := r || jsonb_build_object('agencies_reviewing', n);
  select count(*) into n from kouji.agencies a
   where a.payment_terms = '売掛' and a.credit_limit is not null
     and kouji.agency_outstanding(a.id) > a.credit_limit;
  r := r || jsonb_build_object('agencies_credit_over', n);

  -- ---- 商談: 重複の確認中(商談中・成約のもの) ----
  select count(*), max(current_date - dup_flagged_at::date) into n, d
    from kouji.leads where dup_status = '確認中' and status in ('商談中', '成約');
  r := r || jsonb_build_object('leads_dup_pending', n, 'leads_dup_oldest_days', d);

  -- ---- 商談: 価格の承認待ち(180万円以下相談・200万円未満) ----
  select count(*), max(current_date - requested_at::date) into n, d
    from kouji.approvals where status = '申請中' and target_type = 'lead';
  r := r || jsonb_build_object('lead_approvals_pending', n, 'lead_approvals_oldest_days', d);

  -- ---- 商談: 優先権切れ間近(7日以内) ----
  select count(*) into n from kouji.leads
   where status = '商談中' and priority_until between current_date and current_date + 7;
  r := r || jsonb_build_object('leads_expiring', n);

  return r;
end
$$;

-- ---------------------------------------------------------------------
-- 実行権限
-- ---------------------------------------------------------------------
-- 代理店用: ログインしていない(anon)状態から呼ぶ。中でトークンを確かめる
revoke all on function public.kj_agency_login(text, text)                 from public;
revoke all on function public.kj_agency_logout(text)                      from public;
revoke all on function public.kj_agency_leads(text)                       from public;
revoke all on function public.kj_agency_submit_lead(text, jsonb)          from public;
revoke all on function public.kj_agency_add_lead_note(text, uuid, text)   from public;
revoke all on function public.kj_agency_report_lead(text, uuid, text, text) from public;
grant execute on function public.kj_agency_login(text, text)                 to anon, authenticated;
grant execute on function public.kj_agency_logout(text)                      to anon, authenticated;
grant execute on function public.kj_agency_leads(text)                       to anon, authenticated;
grant execute on function public.kj_agency_submit_lead(text, jsonb)          to anon, authenticated;
grant execute on function public.kj_agency_add_lead_note(text, uuid, text)   to anon, authenticated;
grant execute on function public.kj_agency_report_lead(text, uuid, text, text) to anon, authenticated;

-- 店主用: ログインした人だけ(中で店主かを確認する)
revoke all on function public.kj_admin_leads()                                   from public, anon;
revoke all on function public.kj_admin_lead_sales_agents()                       from public, anon;
revoke all on function public.kj_admin_save_lead(jsonb)                          from public, anon;
revoke all on function public.kj_admin_add_lead_note(uuid, text, boolean)        from public, anon;
revoke all on function public.kj_admin_set_lead_status(uuid, text, text)         from public, anon;
revoke all on function public.kj_admin_decide_lead_dup(uuid, text, text)         from public, anon;
revoke all on function public.kj_admin_link_order_lead(uuid, uuid)               from public, anon;
revoke all on function public.kj_admin_set_order_unit_lead(uuid, uuid)           from public, anon;
revoke all on function public.kj_admin_agency_logins()                           from public, anon;
revoke all on function public.kj_admin_agency_issue_login(uuid, text, text)      from public, anon;
revoke all on function public.kj_admin_agency_reset_password(uuid, text)         from public, anon;
revoke all on function public.kj_admin_agency_set_login_active(uuid, boolean)    from public, anon;
revoke all on function public.kj_admin_home_counts()                             from public, anon;
grant execute on function public.kj_admin_leads()                                to authenticated;
grant execute on function public.kj_admin_lead_sales_agents()                    to authenticated;
grant execute on function public.kj_admin_save_lead(jsonb)                       to authenticated;
grant execute on function public.kj_admin_add_lead_note(uuid, text, boolean)     to authenticated;
grant execute on function public.kj_admin_set_lead_status(uuid, text, text)      to authenticated;
grant execute on function public.kj_admin_decide_lead_dup(uuid, text, text)      to authenticated;
grant execute on function public.kj_admin_link_order_lead(uuid, uuid)            to authenticated;
grant execute on function public.kj_admin_set_order_unit_lead(uuid, uuid)        to authenticated;
grant execute on function public.kj_admin_agency_logins()                        to authenticated;
grant execute on function public.kj_admin_agency_issue_login(uuid, text, text)   to authenticated;
grant execute on function public.kj_admin_agency_reset_password(uuid, text)      to authenticated;
grant execute on function public.kj_admin_agency_set_login_active(uuid, boolean) to authenticated;
grant execute on function public.kj_admin_home_counts()                          to authenticated;

-- kouji の内部関数は直接呼ばせない(kouji スキーマ自体が API 非公開だが念のため)
revoke all on function kouji.agency_auth(text)                         from public, anon, authenticated;
revoke all on function kouji.lead_insert(text, uuid, text, uuid, uuid, uuid, jsonb, text, uuid) from public, anon, authenticated;
revoke all on function kouji.lead_add_note(uuid, text, text, uuid)     from public, anon, authenticated;
revoke all on function kouji.lead_set_status(uuid, text, text, text, uuid) from public, anon, authenticated;
revoke all on function kouji.lead_recheck_dup(uuid)                    from public, anon, authenticated;
revoke all on function kouji.lead_price_check(uuid)                    from public, anon, authenticated;
revoke all on function kouji.lead_withdraw_approval(uuid, text)        from public, anon, authenticated;
revoke all on function kouji.leads_expire()                            from public, anon, authenticated;

commit;
