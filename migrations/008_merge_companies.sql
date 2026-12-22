-- =====================================================================
-- 008_merge_companies.sql  請負会社アカウントを代理店台帳へ合体
--
-- 森さんの決定(2026-12-22)
--   ・管理画面の「請負会社のアカウント」タブを代理店管理へ合体する
--   ・既存の請負会社(kouji.companies。現在は「株式会社大都」1社・案件2件・写真14枚)は
--     施工店権限のみ(can_sell=false / can_install=true)の代理店として代理店台帳へ移す
--   ・ログインIDは代理店ページ(agency.html)用に新しく発行する(請負会社のID・パスワードは引き継がない)
--
-- やること
--   1. kouji.companies の全行を kouji.agencies へ移す
--      ・会社名(空白・全角半角の違いを無視)が同じ代理店がすでにあれば、新しく作らずその代理店に対応付ける
--        (その代理店の権限は変えない。施工店権限が無ければ NOTICE を出す)
--      ・無ければ新規作成: status='有効'、can_sell=false、can_install=true、支払条件=前金(既定値)、
--        代理店コードは既存と同じ採番(A + 4桁。kouji.agency_code_seq)
--      ・対応は kouji.company_agency_map に記録する(再実行時はここを見るので二重登録しない)
--   2. kouji.projects.company_id が請負会社を指している案件を、対応する代理店へ付け替える
--      (agency_id=代理店、construction_type='代理店施工'、company_id=null)
--      ・すでに別の代理店が設定されている案件は上書きせず、NOTICE を出して company_id も残す
--   3. kouji.photos.uploaded_by が請負会社を指している写真を、agency_id=代理店 に付け替え、uploaded_by=null にする
--      (uploaded_by は請負会社のID。006 の kj_admin_register_photo も案件の company_id を入れている。
--       007 の代理店写真と同じ形「uploaded_by は null、agency_id に代理店」にそろえる)
--   4. 付け替えの前の値は kouji.company_merge_log に残す(戻すときに使う。末尾に戻し方)
--   5. kj_admin_set_project_agency(007)を置き換え: 代理店を設定したら company_id を null にする(施工の担当を代理店に一本化)
--   6. 請負会社用のテーブル・関数に「新規利用しない」旨のコメントを付ける
--
-- 残すもの(戻せるように削除しない)
--   ・kouji.companies(行・列とも変更しない)、kouji.projects.company_id 列
--   ・kj_login / kj_logout / kj_my_projects / kj_project_detail / kj_prepare_photo / kj_register_photo、
--     kj_admin_companies / kj_admin_create_company / kj_admin_reset_password / kj_admin_set_active、Edge Function kouji-api
--   ※ これらは今後新しく使わない。画面(index.html・admin.html)からは呼ばなくなった。
--     旧IDでログインできても、担当案件(company_id)が空になるので何も表示されない
--
-- 方針(001〜007 と同じ)
--   ・このDBは DELETE を含む変更が取り消されるため、削除はせず状態・記録で管理する
--   ・何度実行しても壊れない(2回目以降は何も変わらない)
--
-- 前提: 001〜007 を実行済み(kouji.agencies.can_sell / can_install、projects.agency_id / construction_type、photos.agency_id)
-- 確認済みの既存定義(migrations と画面から)
--   kouji.companies: id(uuid。projects.company_id・photos.uploaded_by と同じ)、name。ほかの列は使わない
--   kouji.projects.company_id(uuid, null可)/ kouji.photos.uploaded_by(uuid, null可)
-- 実行: Supabase(pos-system)の SQL Editor で実行。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 0. 前提の確認(007 が未実行・companies の列が想定と違うときは、ここで止める)
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'kouji' and table_name = 'agencies' and column_name = 'can_sell') then
    raise exception '先に migrations/007_agency_home.sql を実行してください(kouji.agencies.can_sell がありません)';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'kouji' and table_name = 'projects' and column_name = 'agency_id')
     or not exists (select 1 from information_schema.columns
                  where table_schema = 'kouji' and table_name = 'photos' and column_name = 'agency_id') then
    raise exception '先に migrations/007_agency_home.sql を実行してください(projects.agency_id / photos.agency_id がありません)';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'kouji' and table_name = 'companies' and column_name in ('id', 'name')) < 2 then
    raise exception 'kouji.companies に id / name 列がありません。列名を確認してください';
  end if;
  if (select data_type from information_schema.columns
       where table_schema = 'kouji' and table_name = 'companies' and column_name = 'id') <> 'uuid' then
    raise exception 'kouji.companies.id が uuid ではありません。このSQLは uuid 前提です';
  end if;
end
$$;

-- ---------------------------------------------------------------------
-- 1. 対応表と移行記録
-- ---------------------------------------------------------------------
create table if not exists kouji.company_agency_map (
  company_id    uuid primary key references kouji.companies(id),
  agency_id     uuid not null references kouji.agencies(id),
  created_new   boolean not null,             -- true: この移行で代理店を新規作成 / false: 同名の既存代理店に対応付け
  company_name  text,                         -- 移行時点の会社名
  migrated_at   timestamptz not null default now()
);
comment on table kouji.company_agency_map is '請負会社(kouji.companies)→ 代理店(kouji.agencies)の対応。2026-12-22 の合体(migrations/008)で作成';

create table if not exists kouji.company_merge_log (
  id           uuid primary key default gen_random_uuid(),
  kind         text not null check (kind in ('project', 'photo')),
  target_id    text not null,                 -- projects.id / photos.id(型が違っても入るよう文字列)
  company_id   uuid not null,
  agency_id    uuid not null,
  before       jsonb not null,                -- 付け替え前の値(戻すときに使う)
  created_at   timestamptz not null default now(),
  unique (kind, target_id)
);
comment on table kouji.company_merge_log is '請負会社→代理店の付け替え前の値(migrations/008)。戻すときに使う';

alter table kouji.company_agency_map enable row level security;
alter table kouji.company_merge_log  enable row level security;
revoke all on kouji.company_agency_map, kouji.company_merge_log from public, anon, authenticated;

-- 会社名の比較用(全角半角・空白・大文字小文字の違いを無視)
create or replace function kouji.company_name_key(p text)
returns text
language sql immutable
set search_path = ''
as $$
  select nullif(lower(regexp_replace(normalize(coalesce(p, ''), NFKC), '\s+', '', 'g')), '')
$$;
revoke all on function kouji.company_name_key(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. 請負会社 → 代理店
-- ---------------------------------------------------------------------
do $$
declare
  c      record;
  v_ag   kouji.agencies;
  v_id   uuid;
  v_code text;
begin
  for c in
    select co.id, co.name from kouji.companies co
     where not exists (select 1 from kouji.company_agency_map m where m.company_id = co.id)
     order by co.name
  loop
    -- 同じ名前の代理店(有効を優先、次に古い順)
    select a.* into v_ag from kouji.agencies a
     where kouji.company_name_key(a.name) = kouji.company_name_key(c.name)
     order by (a.status = '有効') desc, a.created_at
     limit 1;

    if v_ag.id is not null then
      insert into kouji.company_agency_map (company_id, agency_id, created_new, company_name)
      values (c.id, v_ag.id, false, c.name);
      raise notice '請負会社「%」は同名の代理店「%」(%)に対応付けました(新規作成なし)', c.name, v_ag.name, coalesce(v_ag.code, 'コード未発行');
      if not v_ag.can_install then
        raise notice '  → 代理店「%」には施工店権限がありません。管理画面の代理店タブで付けてください', v_ag.name;
      end if;
      if v_ag.status <> '有効' then
        raise notice '  → 代理店「%」の状態は「%」です(有効でないとログインできません)', v_ag.name, v_ag.status;
      end if;
    else
      insert into kouji.agencies (name, status, can_sell, can_install, payment_terms, note)
      values (btrim(c.name), '有効', false, true, '前金',
              '請負会社のアカウントから移行(2026-12-22・migrations/008)。施工店権限のみ')
      returning id into v_id;
      -- 代理店コードは kj_admin_save_agency と同じ採番(初めて「有効」にした時に発行)
      update kouji.agencies
         set code = 'A' || lpad(nextval('kouji.agency_code_seq')::text, 4, '0')
       where id = v_id and code is null
      returning code into v_code;
      insert into kouji.company_agency_map (company_id, agency_id, created_new, company_name)
      values (c.id, v_id, true, c.name);
      raise notice '請負会社「%」を代理店台帳に追加しました(施工店権限のみ・コード %)', c.name, v_code;
    end if;
    v_ag := null;
  end loop;
end
$$;

-- ---------------------------------------------------------------------
-- 3. 案件の付け替え(company_id → agency_id + 代理店施工)
-- ---------------------------------------------------------------------
-- すでに別の代理店が入っている案件は触らない(知らせるだけ)
do $$
declare
  r record;
begin
  for r in
    select p.id, p.name, a.name as cur_name, m.agency_id
      from kouji.projects p
      join kouji.company_agency_map m on m.company_id = p.company_id
      join kouji.agencies a on a.id = p.agency_id
     where p.agency_id is not null and p.agency_id <> m.agency_id
  loop
    raise notice '案件「%」はすでに代理店「%」が施工に設定されているため付け替えませんでした(company_id も残しています)', r.name, r.cur_name;
  end loop;
end
$$;

insert into kouji.company_merge_log (kind, target_id, company_id, agency_id, before)
select 'project', p.id::text, p.company_id, m.agency_id,
       jsonb_build_object('company_id', p.company_id, 'agency_id', p.agency_id, 'construction_type', p.construction_type)
  from kouji.projects p
  join kouji.company_agency_map m on m.company_id = p.company_id
 where p.agency_id is null or p.agency_id = m.agency_id
on conflict (kind, target_id) do nothing;

update kouji.projects p
   set agency_id = m.agency_id,
       construction_type = '代理店施工',
       company_id = null
  from kouji.company_agency_map m
 where m.company_id = p.company_id
   and (p.agency_id is null or p.agency_id = m.agency_id);

-- ---------------------------------------------------------------------
-- 4. 写真の付け替え(uploaded_by = 請負会社 → agency_id = 代理店、uploaded_by = null)
-- ---------------------------------------------------------------------
insert into kouji.company_merge_log (kind, target_id, company_id, agency_id, before)
select 'photo', ph.id::text, ph.uploaded_by, m.agency_id,
       jsonb_build_object('uploaded_by', ph.uploaded_by, 'agency_id', ph.agency_id)
  from kouji.photos ph
  join kouji.company_agency_map m on m.company_id = ph.uploaded_by
on conflict (kind, target_id) do nothing;

update kouji.photos ph
   set agency_id = coalesce(ph.agency_id, m.agency_id),
       uploaded_by = null
  from kouji.company_agency_map m
 where m.company_id = ph.uploaded_by;

-- ---------------------------------------------------------------------
-- 5. kj_admin_set_project_agency(007 の置き換え)
--    代理店を設定したら company_id(請負会社・旧方式)を空にする。施工の担当は代理店台帳に一本化
--    返り値 { warning }
-- ---------------------------------------------------------------------
create or replace function public.kj_admin_set_project_agency(p_project_id uuid, p_agency_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  ag kouji.agencies;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_agency_id is not null then
    select * into ag from kouji.agencies where id = p_agency_id;
    if ag.id is null then raise exception '代理店が見つかりません' using errcode = 'P0001'; end if;
  end if;
  update kouji.projects set
    agency_id = p_agency_id,
    construction_type = case when p_agency_id is not null then '代理店施工'
                             when construction_type = '代理店施工' then null
                             else construction_type end,
    company_id = case when p_agency_id is not null then null else company_id end
  where id = p_project_id;
  if not found then raise exception '案件が見つかりません' using errcode = 'P0001'; end if;
  return jsonb_build_object('warning',
    case when ag.id is not null and not ag.can_install then 'この代理店には施工店権限がありません(代理店タブで付けると写真を送れるようになります)'
         when ag.id is not null and ag.status <> '有効' then 'この代理店は「' || ag.status || '」のため、ログインできません' end);
end
$$;
revoke all on function public.kj_admin_set_project_agency(uuid, uuid) from public, anon;
grant execute on function public.kj_admin_set_project_agency(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 6. 請負会社用のテーブル・関数に「新規利用しない」旨のコメント(削除はしない)
-- ---------------------------------------------------------------------
comment on table kouji.companies is
  '【新規利用しない】請負会社アカウント(旧方式)。2026-12-22 に代理店台帳(kouji.agencies・施工店権限)へ合体(migrations/008)。対応は kouji.company_agency_map。戻せるように残している';
comment on column kouji.projects.company_id is
  '【新規利用しない】請負会社(旧方式)。2026-12-22 以降は agency_id + construction_type=代理店施工 を使う(migrations/008)';
comment on column kouji.photos.uploaded_by is
  '【新規利用しない】請負会社(kouji.companies.id)。2026-12-22 以降は agency_id を使う(migrations/008)';

do $$
declare
  f regprocedure;
begin
  for f in
    select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('kj_login', 'kj_logout', 'kj_my_projects', 'kj_project_detail',
                         'kj_prepare_photo', 'kj_register_photo',
                         'kj_admin_companies', 'kj_admin_create_company', 'kj_admin_reset_password', 'kj_admin_set_active')
  loop
    execute format('comment on function %s is %L', f,
      '【新規利用しない】請負会社アカウント用(旧方式)。2026-12-22 に代理店台帳へ合体(migrations/008)。画面からは呼ばない。戻せるように残している');
  end loop;
end
$$;

commit;

-- 確認用(実行後に結果を見る)
-- select m.company_name, a.code, a.name, a.status, a.can_sell, a.can_install, m.created_new
--   from kouji.company_agency_map m join kouji.agencies a on a.id = m.agency_id;
-- select kind, count(*) from kouji.company_merge_log group by kind;        -- 大都なら project 2 / photo 14 の想定
-- select id, name, company_id, agency_id, construction_type from kouji.projects where agency_id in (select agency_id from kouji.company_agency_map);

-- =====================================================================
-- 戻し方(必要になったときだけ、手で実行する。DELETE は使わない)
-- =====================================================================
-- begin;
-- update kouji.projects p set company_id = (l.before->>'company_id')::uuid,
--                             agency_id = nullif(l.before->>'agency_id', '')::uuid,
--                             construction_type = l.before->>'construction_type'
--   from kouji.company_merge_log l where l.kind = 'project' and l.target_id = p.id::text;
-- update kouji.photos ph set uploaded_by = (l.before->>'uploaded_by')::uuid,
--                            agency_id = nullif(l.before->>'agency_id', '')::uuid
--   from kouji.company_merge_log l where l.kind = 'photo' and l.target_id = ph.id::text;
-- -- この移行で作った代理店は「取引終了」にして、代理店ページのIDを無効にする
-- update kouji.agencies set status = '取引終了', status_changed_at = now(), updated_at = now()
--  where id in (select agency_id from kouji.company_agency_map where created_new);
-- update kouji.agency_logins set active = false, updated_at = now()
--  where agency_id in (select agency_id from kouji.company_agency_map where created_new);
-- commit;
-- ※ 戻したあとに 008 をもう一度実行すると、company_agency_map が残っているため代理店は作られず、
--   同じ代理店へ付け替え直される(画面も旧 index.html / admin.html に戻す必要がある)
