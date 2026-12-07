# 運用手順書 — 4 クラスタ一括構築 (`droneshop.sh`)

A / B / C / DH の 4 つの OpenShift クラスタに対する構築・停止・再デプロイを、
ラッパー `droneshop.sh` 1 本で行うための手順書です。

> **ステータス**: 構文チェックと `--dry-run`、コードの机上レビューまで実施済み。
> 実クラスタでの通し実行は未実施です。初回は「[4. 初回構築](#4-初回構築)」の段階実行で進めてください。

## 1. 構成

| サイト | 役割 | 既定のアプリ |
|---|---|---|
| **A** | 注文受付 | web, counter |
| **B** | 製造・在庫 | qdca10, qdca10pro, inventory |
| **C** | ホームオフィス | homeoffice-backend, homeoffice-ui |
| **DH** | Developer Hub / OpenMetadata / AI Agent | (RHDH, OpenMetadata, 任意で AI Agent) |

A/B/C は Skupper (VAN) と KafkaMirrorMaker2 で接続し、DH は A/B/C へ Skupper リンクを張ります。

### 仕組み

- `droneshop.sh` が **クラスタごとに別の kubeconfig** (`.droneshop/kubeconfig-<SITE>`) を使うため、
  `oc login` で他クラスタのログインを上書きしません。
- 実処理は従来どおり `script/*.sh` です。`droneshop.sh` が環境変数で確認プロンプトを自動応答します
  (`script/lib/noninteractive.sh`)。**スクリプトを単体で実行した場合は従来どおり対話式です。**
- 各ステージのログは `.droneshop/logs/<日時>-<ステージ>-<サイト>.log` に保存されます。
- 設定ファイル `clusters.env` と `.droneshop/` は `.gitignore` 済みです (トークンを含むため)。

## 2. 事前準備

### 2.1 必要なツール (Mac)

`oc` `skupper` `podman` `helm` `kustomize` `tkn` `figlet` `jq` `python3` `curl`、任意で `gh`。
`podman machine` が起動していること (`ocpdeploy.sh setup` が Ansible をコンテナで実行します)。

### 2.2 リポジトリの配置

次のリポジトリを、このリポジトリと同じ親ディレクトリに clone しておきます (相対パスで参照されます)。

```
tekton-pipelines/  datamesh-dataproducts/  developerhub-skeleton/  datamesh-ai-agent-platform/
```

### 2.3 設定ファイル

```bash
cp clusters.env.example clusters.env
chmod 600 clusters.env
```

`clusters.env` に最低限、4 クラスタの API URL と認証を記入します。

```bash
SITE_A_API=https://api.ocp.XXXXX.sandboxNNN.opentlc.com:6443
SITE_A_TOKEN=sha256~...        # または SITE_A_USER / SITE_A_PASSWORD
# B / C / DH も同様
```

主な任意設定:

| 変数 | 既定 | 用途 |
|---|---|---|
| `SITES` | `A B C DH` | 使うサイト (例: `"A B C"` で DH を除外) |
| `APPS_A` / `APPS_B` / `APPS_C` | 上表のとおり | サイトごとに Pipeline で配備するアプリ |
| `KEYCLOAK_SITES` | `A B C DH` | Keycloak を構築するサイト (構築済みなら自動スキップ) |
| `ENABLE_AIAGENT` | `0` | `1` で `up` 時に AI Agent Platform も配備 |
| `GITHUB_TOKEN` | 未設定 | 未設定なら `gh auth token`、無ければ deploy 中に入力 |
| `POSTGRESQL_PASSWORD` / `OPENMETADATA_JWT_TOKEN` | 未設定 | `ENABLE_AIAGENT=1` のとき入力待ちを避けるために設定 |
| `ASITE_APICURIO_REGISTRY_URL` ほか | 自動取得 | データプロダクトのクロスサイト設定 (取得できない場合に指定) |

### 2.4 点検

```bash
./droneshop.sh doctor
```

ツール、設定ファイル、各クラスタのログイン状態、関連リポジトリの有無を確認します。

## 3. コマンド一覧

```bash
./droneshop.sh <command> [options]
```

| コマンド | 内容 |
|---|---|
| `up` | 構築 (下記ステージ順) |
| `down` | 撤去 (`up` の逆順。破壊的。`--yes` か確認入力が必要) |
| `stop` / `start` | アプリを replicas=0 にする / 元の数に戻す (クラスタ・オペレーターは残す) |
| `redeploy [apps\|dataproducts\|skupper\|rhdh\|all]` | 部分的な再デプロイ (既定: `apps`) |
| `status` | 各クラスタの状態確認 |
| `login` | 各クラスタへ `oc login` (サイト別 kubeconfig に保存) |
| `doctor` | 前提ツール・設定・ログイン状態の点検 |
| `stages` | ステージ一覧 |

| オプション | 内容 |
|---|---|
| `--site A,B` | 対象サイトを絞る |
| `--only s1,s2` / `--skip s1,s2` | 指定ステージだけ実行 / 飛ばす |
| `--from <stage>` | 指定ステージから再開 |
| `--apps web,counter` | `redeploy apps` の対象アプリを絞る |
| `-n`, `--dry-run` | 実行せず、何をどのクラスタで実行するかだけ表示 |
| `-y`, `--yes` | `down` の確認を省略 |
| `--config FILE` | 設定ファイル (既定: `./clusters.env`) |

### `up` のステージ順

| # | ステージ | 対象 | 実体 |
|---|---|---|---|
| 1 | `login` | 全サイト | `oc login` |
| 2 | `rhdh-setup` | DH | `developer-hub.sh setup` |
| 3 | `keycloak` | `KEYCLOAK_SITES` | `developer-hub.sh keycloak` (構築済みならスキップ) |
| 4 | `platform` | A,B,C | `ocpdeploy.sh setup` (AMQ Streams / Crunchy Postgres / Skupper Operator / Tekton / Flink・MinIO・Trino) |
| 5 | `skupper-issue` | A,B,C | site 作成 + トークン発行 |
| 6 | `skupper-link` | A,B,C | 他サイトのトークンを redeem + リスナー/コネクター + MirrorMaker2 |
| 7 | `skupper-dh` | DH | A/B/C へリンク |
| 8 | `cicd` | A,B,C | `pipeline config` + `pipeline deploy` (サイト別アプリ) |
| 9 | `dataproducts` | A,B,C | Flink Session / Lakekeeper / スキーマ登録 / ジョブ投入 |
| 10 | `rhdh-deploy` | DH | カスタムイメージ (無ければビルド) → `deploy` → A/B/C の SA トークン更新 |
| 11 | `openmetadata` | DH | `openmetadata.sh deploy` |
| 12 | `aiagent` | DH | `ENABLE_AIAGENT=1` のときのみ |

Skupper を `issue` と `link` の 2 段階に分けているのは、トークン発行が全サイトで済んでから結合するためです
(従来は先に実行したサイトが、まだ無い他サイトのトークンを redeem して失敗していました)。
**トークンの有効期限は 1 時間**なので、`skupper-issue` から `skupper-dh` までは続けて実行してください。

## 4. 初回構築

最初は dry-run で計画を確認し、サイト 1 つ・ステージ数個ずつ進めるのを推奨します。

```bash
# 1) 計画の確認 (何も実行しない)
./droneshop.sh up --dry-run

# 2) ログインと A サイトのミドルウェア
./droneshop.sh login
./droneshop.sh up --site A --only login,platform

# 3) 問題なければ B, C も
./droneshop.sh up --site B,C --only login,platform

# 4) Skupper (ここは 1 時間以内に続けて)
./droneshop.sh up --only skupper-issue,skupper-link,skupper-dh

# 5) 以降を一括
./droneshop.sh up --from cicd
```

慣れたら一括実行できます。

```bash
./droneshop.sh up
```

**失敗した場合**: 失敗したステージ名と再開コマンドが表示されます。原因を解消して、そのステージから再開します。

```bash
./droneshop.sh up --from dataproducts
```

### 構築後の確認

```bash
./droneshop.sh status
```

Pipeline は `quarkusdroneshop-cicd` プロジェクトに投入されます。ビルド・デプロイの完了は OpenShift コンソールか
`tkn pipelinerun list -n quarkusdroneshop-cicd` で確認してください。

## 5. 日常運用

### 一時停止 / 再開 (クラスタは残す)

```bash
./droneshop.sh stop            # アプリを replicas=0 (元の replicas は annotation に記録)
./droneshop.sh start           # 元の replicas に復元
./droneshop.sh stop --site A   # サイトを絞る
```

対象はアプリと RHDH (`backstage-developer-hub`) のみです。Kafka・Postgres・オペレーターは止めません。

### 再デプロイ

```bash
./droneshop.sh redeploy                          # アプリを Pipeline で再ビルド・再配備
./droneshop.sh redeploy apps --apps web,counter --site A
./droneshop.sh redeploy dataproducts             # Flink ジョブ・スキーマ・クロスサイト設定を再適用
./droneshop.sh redeploy skupper                  # トークン再発行・再リンク (期限切れ時)
./droneshop.sh redeploy rhdh                     # プラグイン再ビルド + RHDH 再起動
./droneshop.sh redeploy all
```

### 撤去

```bash
./droneshop.sh down --dry-run     # まず内容を確認
./droneshop.sh down               # 確認プロンプトあり
./droneshop.sh down --yes --site A
```

`down` は `ocpdeploy.sh cleanup` を含み、`openshift-operators` の Operator 削除などを行います。
**破壊的操作**なので対象サイトを必ず確認してください。

## 6. トラブルシュート

| 症状 | 対処 |
|---|---|
| `oc login に失敗` | トークンは通常 24 時間で失効します。`clusters.env` を更新して `./droneshop.sh login` |
| `podman machine が起動していません` | `podman machine start` |
| Skupper の redeem が失敗 | トークン期限切れ。`./droneshop.sh redeploy skupper` |
| `dataproducts` で Keycloak が見つからない | `keycloak` ステージが未実施。`./droneshop.sh up --only keycloak --site <SITE>` |
| `ASITE_APICURIO_REGISTRY_URL を自動取得できません` | A サイトの Apicurio Route を確認し、`clusters.env` に直接指定 |
| RHDH で GitHub 401 | `GITHUB_TOKEN` を設定して `./script/developer-hub.sh regithubtoken` (詳細は README) |
| Sandbox を作り直した | `clusters.env` の API/トークンを更新 → `./droneshop.sh up` |

## 7. 既知の前提・制約

- **Keycloak**: `dataproducts` は各クラスタの `keycloak` namespace を前提とします。既存コードからの推測で
  A/B/C/DH 全てに `keycloak` ステージを実行します。A/B/C に不要なら `KEYCLOAK_SITES="DH"` にしてください。
- **サイト自動判定**: `ocpdeploy.sh dataproducts deploy` 単体の自動判定は特定の sandbox ドメインの決め打ちです。
  `droneshop.sh` 経由では `--site` を必ず明示して渡します。
- **`platform` は直列実行**: `source.env` と podman イメージ名を共有するため、サイトの並列実行はできません。
- **トークンの扱い**: `oc login --token` のトークンは実行中のプロセス引数に現れます (既存スクリプトと同じ)。
  `source.env` には生のトークンが書き込まれます (`.gitignore` 済み)。
- **Ansible**: ルート直下の `tasks/` `defaults/` は Role として `ansible-galaxy install git+...` から使われるため、
  構成は変更していません。Skupper・データプロダクト・RHDH は Mac のローカルツール前提のためシェルのままです。

## 8. 個別スクリプトの直接実行

`droneshop.sh` を使わず、従来どおり個別に実行することもできます (対話式)。詳細は [README](../README.md) の
「シェルスクリプト一覧」を参照してください。確認プロンプトを自動化したい場合は次の環境変数を使います。

| 変数 | 効果 |
|---|---|
| `ASSUME_YES=1` | yes/no 確認を自動で yes にする |
| `SKUPPER_SITE=A\|B\|C\|DH` | Skupper のサイト選択を省略 |
| `SKUPPER_PHASE=issue\|link` | Skupper deploy を前半 (発行) / 後半 (結合) に分ける |
| `SKUPPER_NAMESPACE=<ns>` | Skupper の対象 namespace を指定 |
| `PIPELINE_APPS="web counter"` / `all` | `pipeline deploy` のメニューを省略 |
