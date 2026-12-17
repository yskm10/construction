# PROJECT_NOTES — ENELEAGE Zero 営業パートナー管理(eneleage-zero-agents)

このファイルは、新しいチャットでClaudeに作業を頼むときに最初に渡す「引き継ぎ資料」です。
最新版の確認先: `https://raw.githubusercontent.com/yskm10/construction/main/agents/PROJECT_NOTES.md`。作業前に必ず最新を確認し、差分があればそれを土台にしてから編集すること。

## Claudeへのお願い

このリポジトリは、非エンジニアの担当者(森)がClaudeに依頼しながら運用している静的サイトです。変更を依頼された際は、専門用語を避けて具体的に説明し、大きな変更は小さいステップに分けて進めてください。可能であれば変更前にコミットしておき、うまくいかなければ無理に直そうとせず元に戻して再度試してください。

## この `agents/` フォルダの役割

ENELEAGE Zero(太陽光パネル不要のスマート蓄電池、メーカー:株式会社ボルタ)の営業パートナー(業務委託)の募集・管理システム。GitHub Pagesで静的ホスティングし、Supabaseをバックエンドに使っている。2026-11-10に旧リポジトリ eneleage-zero-agents から `construction` リポジトリの `agents/` フォルダへ統合した。公開URLは `https://sekou.medicom.co.jp/agents/`(応募フォーム)と `https://sekou.medicom.co.jp/agents/agent-admin.html`(管理画面)。旧ドメイン agent.medicom.co.jp は使わない(応募フォームは未配布だったためリンク切れの影響なし)。

## ファイル構成

- `index.html`(旧 agent-registration.html を改名):公開の応募フォーム。
  - 種別(個人/法人)トグルで表示項目が切り替わる
  - 氏名・住所・電話番号・LINE ID(必須)・メールアドレス・営業エリア
  - インボイス登録区分トグル(登録ありなら登録番号欄が出る)
  - 振込先(銀行名・支店名・口座種別・口座番号・口座名義カナ)
  - 身分証明書アップロード(表面必須・裏面任意)、Supabase Storageの `id-documents` バケットへ保存
  - 主要営業品目チェックボックス(太陽光/リフォーム・外壁塗装/注文住宅/その他+自由記述)
  - Supabaseクライアントは `persistSession: false` にしている(下記「注意点」を参照)
- `agent-admin.html`:社内管理者用ダッシュボード。Supabase Authのemail/passwordでログイン。3タブ構成:
  - **計算タブ**:歩合計算機(下記「歩合計算の仕様」を参照)
  - **応募者タブ**:応募者一覧、ステータス変更(pending/active/inactive/rejected)、身分証明書の閲覧(`createSignedUrl`で署名付きURLを発行)、詳細表示のトグル
  - **案件タブ**:成約記録の入力(担当者・金額・日付・メモ)、歩合の自動計算プレビュー、支払いステータス管理(成約/施工完了/歩合支払済)、集計サマリー

## Supabase

- **2026-11-10 に移転**: 旧Supabaseプロジェクト `eneleage-zero-agents`(ref: `escdzmgtgqssbqhqlubw`)は、ゴルフ用プロジェクトを作る際に削除されたため、施工管理・見積と同じ `pos-system`(ref: `hxrycxlcsetpjfbwqybv`)の `public` に作り直した。旧データは復元不可(応募フォーム未配布のため実データなし)。
- テーブル:
  - `public.sales_agents`:応募者情報。主なカラムは `entity_type`, `company_name`, `name`, `address`, `phone`, `line_id`, `email`, `staff_mobile`, `sales_area`, `invoice_registered`, `invoice_number`, `bank_name`, `bank_branch`, `bank_account_type`, `bank_account_number`, `bank_account_holder`, `id_document_path_front`, `id_document_path_back`, `main_products`(配列), `status`, `note`
  - `public.deals`:成約記録。`agent_id`, `agent_name_snapshot`, `price`, `invoice_registered_at_sale`, `commission`, `status`, `deal_date`, `note`
- Storageバケット:`id-documents`(非公開)
- RLS(新・pos-system側):
  - `sales_agents`: `anon`/`authenticated` はinsertのみ可(`status='pending'` かつ `reviewed_at is null` の行だけ)。閲覧・更新・削除は `is_owner()`(店主)のみ。`deals` は `is_owner()` のみ全操作可
  - Storage `id-documents`(非公開): `applications/` 配下へのアップロードは誰でも可、閲覧・削除は `is_owner()` のみ
  - 管理画面(`agent-admin.html`)は施工管理・見積と同じ店主アカウントでログインする(同じドメインなのでログインは共有される)
  - `index.html` 側のSupabaseクライアントは `persistSession: false, autoRefreshToken: false, detectSessionInUrl: false` にしている。これを外すと、同じブラウザで管理画面にログイン済みの状態で応募フォームを開いたときに `authenticated` ロールとして送信されてしまい、ポリシー次第で失敗する

## 歩合計算の仕様(2026年9月時点)

- 基準価格:200万円(税別・本体価格のみ、施工費は含まない)
- インボイス登録事業者:基準委託料40万円、200万円超過分の60%を加算
- インボイス未登録事業者:基準委託料37.5万円、200万円超過分の58%を加算
- 200万円を下回る値引きは、金額の大小にかかわらず事前承認が必要(社内ルール。以前は160万円まではノーチェックだったが、現在は全て承認必須に変更済み)
- **この計算式は3箇所に重複している**:`agent-admin.html`の計算タブ、単体配布しているコミッション計算アーティファクト(Claude Artifact)、営業資料の記載。仕様変更時はこの3つを揃えて直すこと

## 既知の未対応事項

- `agent-admin.html`の応募者詳細ビューに法人電話番号(`staff_mobile`)の表示が抜けている。次に何か機能を触るタイミングで一緒に直す予定

## デプロイ方法

GitHub Pagesで公開(ビルドステップなし、HTMLファイルを直接配置)。`index.html`と`agent-admin.html`を更新してpushすれば反映される。カスタムドメイン・HTTPS強制は設定済み。

## 営業マンの案件登録(2026-11-16 追加)

- 流れ: 店主が応募を承認(active) → 応募者タブの「ログイン発行」でID・パスワード(自動生成)を発行して営業マンに伝える → 営業マンが `https://sekou.medicom.co.jp/agents/portal.html` にログインして案件を登録 → 施工管理の管理画面(`sekou.medicom.co.jp/admin.html`)の「営業登録」タブに「未確認」で出る → 店主が「確定」すると、施工管理の案件(`kouji.projects`)と、営業マン管理の成約記録(`public.deals`、歩合つき)が自動で作られる。「却下」もできる。
- 営業マンの画面で見せるのは、登録フォームと、自分が送った案件の一覧(お客様名・台数・状態のみ。金額・歩合は見せない)。
- 営業マンが入力するのは、お客様名・電話・住所・台数・**1台あたりの販売価格(本体・税別・万円)**・契約日・施工希望時期・メモ。
- 歩合は「台数 × 1台あたりの歩合」で計算(`public.kj_calc_commission`、式は agent-admin.html の calcCommission と同じ。**式を変えるときは両方直す**)。`deals.price` には合計(1台価格×台数)を入れる。
- DB(pos-system): `kouji.agent_logins` / `kouji.agent_sessions` / `kouji.agent_submissions`(APIに公開されないスキーマ)。関数は `kj_agent_login` `kj_agent_logout` `kj_agent_submit` `kj_agent_my_submissions`(営業マン用)と `kj_admin_agent_logins` `kj_admin_agent_issue_login` `kj_admin_agent_set_active` `kj_admin_submissions` `kj_admin_confirm_submission` `kj_admin_reject_submission`(店主用、`is_owner()`で確認)。ログインは請負会社(`kj_login`)と同じ方式(5回間違えると15分ロック、14日で期限切れ、無効化で即時ログアウト)。
- 営業マン1人につき1日30件まで登録できる(連続送信の防止)。

## 案件登録の項目追加・詳細表示・修正(2026-11-16)
- 追加項目: お客様名フリガナ・郵便番号・メール・電力会社・電力プラン・直近1カ月の使用量(kWh)/料金(円)・電気料金明細(最大3件)。
  必須=フリガナ・郵便番号・メール・電力会社・プラン名・使用量・料金・明細1件以上(電力切替に必要なため全て必須。電話・施工希望・メモのみ任意)。DB側 kouji.agent_clean でも検証。
- 営業マンは portal.html の一覧から詳細表示・修正が可能(RPC: kj_agent_my_submission / kj_agent_update_submission)。
  確定後は台数・単価・契約日は変更不可(歩合に影響するため)。却下後は修正不可。
- 明細はStorageバケット `agent-bills`(非公開・10MB・jpg/png/webp/pdf)。アップロードは anon で `bills/` 配下のみ、閲覧は店主のみ(admin.html が署名付きURLで表示)。
- admin.html「営業登録」タブに新項目・明細リンク・「修正あり」表示。

## 店主モード(2026-12-17 追加、DBは migrations/004_owner_portal.sql)
- portal.html のログイン画面に「営業パートナー / 店主ログイン」の切替。店主ログインは admin.html・home.html と同じ Supabase Auth(同じドメインなのでログイン状態は共有。店主セッションがあれば自動で店主モード)。supabase-js は店主ログインを使うときだけ読み込む(営業パートナーの画面は従来どおり)。
- 店主の登録は `kouji.agent_submissions` に agent_id なし・`agent_name_snapshot='森（店主）'`・`owner_user_id=auth.uid()` で入る → admin.html「営業登録」タブに「未確認」で出る(従来の確定・却下の流れ)。
- RPC: `kj_admin_submit_deal(p)` / `kj_admin_my_deals()` / `kj_admin_update_deal(p_id, p)`(すべて is_owner() 確認、検証は kouji.agent_clean で営業マンと同じ。修正ルールも同じ: 却下後は不可、確定後は台数・単価・契約日を変えない)。
- 明細のアップロードは店主モードでも anon キーで `agent-bills/bills/` へ(Storageのポリシーが anon 前提のため)。
- ログアウトすると、同じブラウザの管理画面からもログアウトされる(ログインを共有しているため)。
