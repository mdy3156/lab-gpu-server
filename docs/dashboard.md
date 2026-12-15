# ダッシュボード運用ガイド

## アクセス URL と権限

大学 VPN 内で `https://サーバー名/status/` を開くと、JupyterHub と同じホストの HTTPS 443 でダッシュボードを直接表示します。旧 URL の `/hub/status/` にアクセスした場合は、同一ホストの `/status/` へ転送されます。認証には Linux アカウント（PAM、`root` 不可）を使い、普段の Linux パスワードでログインします。

- **ダッシュボード** Slurm で空いている GPU・CPU・メモリと実際の使用状況を約 1 分ごとに更新します。各 GPU の使用率と VRAM は同じ枠に表示します。旧 `/status/hardware/` はダッシュボードへ転送します。
- **ストレージ** 管理者も本人の使用量と個人上限だけを確認できます。`/home` と `/data1` のユーザークォータを本人権限で読み取り、約 5 分間キャッシュします。クォータを取得できない場合は、本人の権限でホーム内の同一ファイルシステムにある本人所有分を集計します。上限が未設定または不明ならその旨を表示します。`/data1` は走査せず、クォータが読めない場合は「取得不可」と表示します。上限と `~/data` のリンクは [個人ストレージの設定](storage.md) で有効にします。
- **ジョブの閲覧** ログインした全員が全ユーザーの Jobs、Past Jobs（標準では過去 7 日間）、詳細を確認できます。ジョブ名には秘密情報を含めないでください。
- **ジョブの操作** Jobs の「停止」で対象を確認し、自分の Linux パスワードを入力して取り消します。一般ユーザーは自分のジョブ、`sudo` グループの管理者は全員のジョブを操作できます。まとめて表示された配列ジョブはタスク番号を指定します。詳細画面からは待機中のジョブの改名もできます（Hub ジョブ名は保護）。

## 構成と Nginx の役割

本構成は Ubuntu 26.04 (amd64) 専用です。ネイティブ Slurm と Rackslab 公式 deb パッケージ版の Slurm-web 8.0.0 を連携します。各ソフトウェアのバージョン一覧は `README.md` のバージョン表を参照してください。

Nginx は HTTPS 443 で JupyterHub の入口と `/status/` の両方を担当します。`/status/` は `lab-portal` の PAM 認証と `lab-slurm-web-gateway.service` の Unix ソケット（`/run/lab-slurm-web/gateway.sock`）を中継し、旧 URL の `/hub/status/` は同一ホストの `/status/` へ転送します。エージェントとゲートウェイは `PrivateNetwork=yes` と `JoinsNamespaceOf` でホストから隔離した共有ネットワーク名前空間内で動作します。管理下にあった旧 8443 の公開設定は、セットアップ成功時に解除されます。

- **接続元と証明書** 大学 VPN 内で運用します。既存の Nginx の `allow` / `deny`、`/etc/nginx/lab-status-vpn-allow.conf`、証明書と秘密鍵を引き継ぎます。VPN の設定や到達範囲の判定は行いません。Nginx に制限がない場合、443 番に到達できる端末からログイン画面を開けます。
- **`MANAGE_HUB=no` の動作** HTTPS 443 には `/status/` と旧 `/hub/status/` からの転送だけを残し、`/hub/health` など他のパスには 404 を返します。既存の JupyterHub サービスの停止や無効化、データの削除は行いません。
- **同一オリジン運用に関する注意** JupyterHub と併用している間は HTTPS 443 で同一オリジンとなるため、Hub 側のノートブックや拡張機能からダッシュボードのセッションへ影響するリスクがあります。信頼できる少人数の利用を前提とし、管理者はノートブック操作と分けた別ブラウザプロファイルでの利用を推奨します。ジョブの取消や改名などの変更操作は操作者自身のパスワードによる PAM 再認証で保護されますが、閲覧系セッション自体は再認証の対象外である点に留意してください。

## 事前準備（管理者が先に実施）

`./setup.sh` を実行する前に、管理者が前提パッケージの導入と UI ビルドを済ませておく必要があります。

### 1. ベンダーサービスの事前マスク

Rackslab の公式パッケージは標準の `slurm-web-agent.service` と `slurm-web-gateway.service` を同梱しています。本構成では専用の `lab-slurm-web-agent.service` と `lab-slurm-web-gateway.service` を使うため、パッケージ導入前にベンダー側のユニットをマスクして不要な自動起動を防ぎます。導入後もこれらを有効化しないでください。

```bash
sudo systemctl mask slurm-web-agent.service slurm-web-gateway.service
```

既存のベンダー提供 `slurm-web-agent.service` や `slurm-web-gateway.service`（`lab-` が付かないもの）が起動中または自動起動の設定になっている場合は、事前に移行計画を確認してください。`mask` を設定するだけでは稼働中のプロセスは止まらず、パッケージの更新や切り戻し、OS の更新も `./setup.sh` の管理外です。

### 2. 標準 APT パッケージの導入

Web 実行と UI ビルドに必要なパッケージを導入します。UI ビルドには `nodejs`、`npm`、`patch`、`curl`、`ca-certificates` が必須です。

```bash
sudo apt-get update
sudo apt-get install --no-remove --no-install-recommends \
  sysstat nginx curl ca-certificates openssl gunicorn \
  python3-pamela python3-tornado python3-jwt \
  nodejs npm patch
```

### 3. Rackslab 公式 deb パッケージの導入

署名鍵を `/etc/apt/keyrings/rackslab.asc` に保存し、フィンガープリント `2C7C5647ED8480198868C40273BD702ABF0CF2F8` を指定して Ubuntu 26.04 向けリポジトリを登録します。その後、バージョン `8.0.0-1.ubuntu2604` を指定して導入します。

```bash
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL https://pkgs.rackslab.io/keyring.asc -o /etc/apt/keyrings/rackslab.asc
echo 'deb [signed-by=/etc/apt/keyrings/rackslab.asc,2C7C5647ED8480198868C40273BD702ABF0CF2F8] https://pkgs.rackslab.io/deb ubuntu26.04 main slurmweb-8' | \
  sudo tee /etc/apt/sources.list.d/rackslab.list >/dev/null
sudo apt-get update
sudo apt-get install --no-remove --no-install-recommends \
  python3-slurm-web=8.0.0-1.ubuntu2604 \
  slurm-web-agent=8.0.0-1.ubuntu2604 \
  slurm-web-gateway=8.0.0-1.ubuntu2604
```

### 4. パッチ済み UI の事前ビルド

リポジトリ直下で管理者が事前に UI をビルドします。

```bash
sudo bash scripts/build-slurm-web-ui.sh
```

## 新規導入・移行・個別更新の進め方

作業の種類によって手順を区別します。

- **新規導入** 事前準備と `/etc/lab-server/setup.conf` の作成を済ませた後、リポジトリ直下で `./setup.sh` を実行します。
- **Podman 旧版（`17d2dca`）からの移行** 下の移行手順に従ってメンテナンス停止・調査・事前準備を行ってから `./setup.sh` を実行します。
- **導入後の個別更新** すでにネイティブ構成（`pam-native-v3`）で稼働している環境で設定やスクリプトを更新する場合は、必要に応じて UI を再ビルドしたうえで `./setup.sh` を再実行します。

## Podman 旧版（`17d2dca`）からの移行

旧版で維持すべき `/etc/lab-server/web.sha256`、`/etc/lab-server/portal`、`/etc/lab-server/slurm-web-keys`、`/etc/slurm-web` は、パーミッションごと退避してください。deb パッケージの導入時に旧設定をむやみに上書きしないよう注意してください。旧 UI（pam-v1、pam-v2）から更新するときも、`./setup.sh` の前に `sudo bash scripts/build-slurm-web-ui.sh` を実行します。ビルダーは `/usr/local/share/lab-server/slurm-web-8.0.0-pam-v3/index.html` がすでにあれば再利用します。

Podman 版からネイティブ deb 版へ移行する場合は、次の順序を守ってください。

1. **メンテナンス停止** メンテナンス時間を設け、利用者に周知したうえで旧ダッシュボード関連サービスを停止します。
2. **OS 更新の分離** Ubuntu 24.04 から 26.04 への OS アップグレードは本手順とは別に実施し、26.04 で安定稼働することを確認してから移行に進みます。
3. **APT ソース重複の確認** `/etc/apt/sources.list.d/` に旧 Ubuntu 24.04 向けの Rackslab リポジトリ設定が残っていないか確認し、重複があれば整理します。
4. **既存設定の保持** `/etc/lab-server/setup.conf`、`/etc/lab-server/web.conf`、TLS 証明書と秘密鍵、Nginx の VPN ACL は削除せずそのまま保持します。
5. **既存の起動構成の調査** 移行前に `systemctl status` や `/etc/systemd/system/`、`/etc/lab-server/portal/` を確認し、旧ユニットのシンボリックリンクや独自カスタム設定の有無を把握しておきます。
6. **事前準備とセットアップ実行** 上記の事前準備（マスク・APT 導入・UI ビルド）を済ませ、`./setup.sh` を実行します。
7. **旧 Podman 環境の手動撤去** 新構成のログイン・権限・ジョブ表示を確認した後、不要になった旧 Podman コンテナやイメージを管理者が対象を特定して個別に撤去します。他の用途のコンテナに影響するため、全コンテナの一括削除や `podman` の一括 purge は禁止します。

なお、移行途中で失敗した場合、旧構成（Podman 版や旧 v4）への自動再公開は行いません。

## 設定ファイル（`/etc/lab-server/setup.conf`）

ホスト名と TLS 証明書を変更する場合は `LAB_SERVER_NAME`、`LAB_SERVER_TLS_CERT`、`LAB_SERVER_TLS_KEY` を指定します。空欄なら既存の `/etc/lab-server/web.conf` と Nginx の設定を引き継ぎます。

PAM 認証を通過した Linux ユーザーが利用できます。管理者判定はリクエストごとに `sudo` グループの所属を参照します。旧版で `PORTAL_USERS` を指定していた場合は、対象者を確認してこの行を削除してから移行してください。

## セッション管理とアカウント運用

PAM ポータル（`lab-portal`）が発行する短期 JWT を Nginx 経由で Slurm-web に渡します。セッションは JupyterHub とは独立しており、ログアウトまたは 8 時間で失効します。

- **アカウント無効化** Linux 側で該当アカウントをロック・無効化します。過去のジョブ帰属を保つため、ログイン名と UID は卒業・離籍後も再利用しないでください。
- **セッション一斉失効** 既存の閲覧セッションを即時切断したい場合は `sudo systemctl restart lab-portal` を実行します。

## バックアップと復旧

Web 関連の退避先は `/var/backups/lab-server/実行時のディレクトリ/web/run.*/` です。`files` に旧ファイル、`changed` に変更一覧、`units` にサービス状態が記録されます。

- **ネイティブ構成（`pam-native-v3`）更新時の失敗** 変更前のファイルと systemd ユニット状態へ自動復元を試みます。
- **旧構成からの移行時の失敗** 旧構成の自動再公開は行いません。443 の `/status/` はメンテナンス応答（503）に切り替え、旧 8443 の公開設定を閉じます。
- **Nginx の再起動にも失敗した場合** 旧ワーカーが古い設定のまま残るのを防ぐため、Nginx 自体を停止します。この間は 443 の Hub 入口も一時的に利用できなくなります。

障害時は退避先の `health.log` や `journalctl` で原因を確認し、設定を修正したうえで `./setup.sh` を再実行してください。旧版（Slurm-web v4）へ手動で切り戻す場合は、学生にも他者のジョブが見えるため、外部からのアクセスを閉じた状態で作業してください。

## 検証状況とテスト観点

使い捨ての Ubuntu 26.04 systemd コンテナを用いた `tests/test_web_setup.sh` では、以下の観点を検査します。

- Rackslab 公式 deb（`8.0.0-1.ubuntu2604`）と事前ビルド済み UI を使った導入および再実行の冪等性
- 旧構成からの移行失敗時に旧 8443 を閉じ 503 メンテナンス応答へ切り替える挙動と、Nginx 再起動失敗時に 443・8443 を停止する挙動
- `PrivateNetwork=yes` による共有名前空間の隔離と、Unix ソケット経由のゲートウェイ疎通
- 443 の `/status/` 直接表示、`/hub/status/` から同一ホスト `/status/` への転送、セットアップ成功時の管理下旧 8443 解除、不正 Host ヘッダ拒否（421）および CORS 抑止の確認
- 既存の Nginx の接続元制限の継承と追加の許可リストの適用
- `MANAGE_HUB=no` 時の 443 動作（`/status/` と旧 URL 転送のみ残し、`/hub/health` など他は 404）と、カスタム設定ファイルの保護確認
- 実 PAM ユーザー（一般学生と管理者）によるログイン・ログアウト、ダッシュボードの表示、ジョブ操作と権限分離

一方、本番環境での実操作、OS の 24.04 から 26.04 への更新、物理 GPU を用いた実測、学内 VPN 経由の到達性確認は未検証です。

## 参考資料

- [Slurm-web v8 公式ドキュメント](https://docs.rackslab.io/slurm-web/v8/)
- [SchedMD アップグレードガイド](https://slurm.schedmd.com/upgrades.html)
