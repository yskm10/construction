-- 006_owner_screens.sql  施工写真(index.html)店主モードの写真追加
-- 既存 kj_prepare_photo / kj_register_photo の定義（2026-12-17にDBで確認）に合わせた。
-- パス形式: <案件id>/<必要写真code>-<uuid>.jpg
-- kouji.photos 列: id, project_id, requirement_id(integer), storage_path, uploaded_by(uuid, nullable), created_at
begin;

do $$
begin
  if not exists (select 1 from pg_policies
                  where schemaname = 'storage' and tablename = 'objects' and policyname = 'kouji_photos_owner_insert') then
    create policy kouji_photos_owner_insert on storage.objects
      for insert to authenticated
      with check (bucket_id = 'kouji-photos' and public.is_owner());
  end if;
end
$$;

create or replace function public.kj_admin_prepare_photo(p_project_id uuid, p_requirement_id integer)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare v_code text;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select r.code into v_code
  from kouji.projects p
  join kouji.photo_requirements r on r.work_type_id = p.work_type_id
  where p.id = p_project_id and r.id = p_requirement_id;
  if v_code is null then raise exception '案件か写真の項目が見つかりません。画面を読み込み直してください' using errcode = 'P0001'; end if;
  return jsonb_build_object('path',
    p_project_id::text || '/' || v_code || '-' || gen_random_uuid()::text || '.jpg');
end
$$;

create or replace function public.kj_admin_register_photo(p_project_id uuid, p_requirement_id integer, p_path text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare v_company uuid; v_code text;
begin
  if not coalesce(public.is_owner(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select p.company_id, r.code into v_company, v_code
  from kouji.projects p
  join kouji.photo_requirements r on r.work_type_id = p.work_type_id
  where p.id = p_project_id and r.id = p_requirement_id;
  if v_code is null then raise exception '案件か写真の項目が見つかりません。画面を読み込み直してください' using errcode = 'P0001'; end if;
  if coalesce(p_path, '') !~ ('^' || p_project_id::text || '/' || v_code || '-[0-9a-f-]{36}\.jpg$') then
    raise exception '写真の保存先が正しくありません' using errcode = 'P0001';
  end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'kouji-photos' and o.name = p_path) then
    raise exception '写真がまだ保存されていません。もう一度送ってください' using errcode = 'P0001';
  end if;
  if exists (select 1 from kouji.photos where storage_path = p_path) then
    return jsonb_build_object('ok', true);
  end if;
  insert into kouji.photos (project_id, requirement_id, storage_path, uploaded_by)
  values (p_project_id, p_requirement_id, p_path, v_company);
  return jsonb_build_object('ok', true);
end
$$;

revoke all on function public.kj_admin_prepare_photo(uuid, integer)         from public, anon;
revoke all on function public.kj_admin_register_photo(uuid, integer, text)  from public, anon;
grant execute on function public.kj_admin_prepare_photo(uuid, integer)        to authenticated;
grant execute on function public.kj_admin_register_photo(uuid, integer, text) to authenticated;

commit;
