-- =====================================================================
-- 003_home_counts.sql  入口ページ(home.html)の「要対応件数バッジ」
--   public.kj_admin_home_counts() : 店主のみ。件数と、いちばん長く待っている日数を返す
--
-- 前提: 001, 002 を先に実行済みであること
-- 既存テーブル(kouji.agent_submissions / kouji.projects)を読む部分は、列名などが
-- 想定と違っても全体が止まらないように、項目ごとに例外を受け止めて null を返す。
-- =====================================================================
begin;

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

  -- ---- 承認待ち ----
  select count(*), max(current_date - requested_at::date) into n, d
    from kouji.approvals where status = '申請中';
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

  return r;
end
$$;

revoke all on function public.kj_admin_home_counts() from public, anon;
grant execute on function public.kj_admin_home_counts() to authenticated;

commit;
