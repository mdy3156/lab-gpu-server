# 研究室 GPU サーバー運用ガイド

研究室の Ubuntu サーバー 1 台（GPU 3 枚・物理 36 コア）を運用するための構成です。JupyterHub では GPU 1〜3 枚のプロファイルを選びます。SSH では CPU のみのジョブも投入できます。どちらのジョブも同じ Linux ユーザーとして Slurm が管理します。大学 VPN 内の `/status/` から Slurm-web を開けます（旧 `/hub/status/` からも転送されます）。メール通知は各利用者が `~/.slurm/defaults` に宛先とイベントを登録すると有効になります。各ユーザーの標準 Python 仮想環境は `~/.venvs/jupyter-default` です。

## ドキュメント

- [docs/usage.md](docs/usage.md)（学生向け利用手順）
- [docs/slurm-single-node.md](docs/slurm-single-node.md)（管理者向け Slurm 単体構築・導入手順）
- [docs/dashboard.md](docs/dashboard.md)（Slurm-web の導入・更新・切り戻し・24.04 からの移行注意）
- [docs/mail.md](docs/mail.md)（管理者向けメール通知）

## 対象環境と前提バージョン

この版は Ubuntu 26.04 (amd64) 専用です。Ubuntu 24.04 ではサービスを変更する前にセットアップを中断します。OS アップグレード自体は本リポジトリの対象外です。24.04 からの移行時の注意は [docs/dashboard.md](docs/dashboard.md) と [docs/slurm-single-node.md](docs/slurm-single-node.md) を参照してください。

Ubuntu 24.04 で運用を続ける場合は、通常の `./setup.sh` をそのまま実行しないでください。既定の `./setup.sh` は最新の `main` ブランチを取得します。24.04 向けの最終版であるコミット `17d2dca` を別の `git worktree` に展開し、必要なときだけそのディレクトリ内で `./setup.sh --local` を実行してください。なお、24.04 用の旧セットアップはパッケージ操作も伴うため、実行前に影響を確認してください。

```bash
git worktree add ../lab-server-2404 17d2dca
cd ../lab-server-2404
./setup.sh --local
```

既存環境で旧版の移行処理が中断している場合、`/var/lib/lab-server/slurm-*-in-progress` マーカーが残ります。この状態で新版を実行しても停止します。マーカーは手動で削除せず、必ず旧コミット（`17d2dca` など中断時の版）で回復またはロールバックを完了してください。

| ソフトウェア | 前提・検証済みバージョン | 備考 |
| --- | --- | --- |
| OS | Ubuntu 26.04 (amd64) | systemd 環境、`git` と `sudo` が必要 |
| Slurm | 26.11.0（SchedMD 製 6 deb） | `slurm-smd` 系の 6 パッケージを別途導入 |
| Slurm-web | `8.0.0-1.ubuntu2604`（Rackslab 製） | PAM 用パッチ済み UI の事前ビルドが必要 |
| Python | 3.14 | Ubuntu 26.04 で動作確認済み |
| JupyterHub | 6.2.0 | `requirements.txt` は `>=5.3,<7` |
| BatchSpawner | 1.3.0 | `requirements.txt` で固定 |
| configurable-http-proxy | 4.6.3 | npm でグローバル導入（`@4.6.3`） |

別の版へ移行するときは、事前に `scripts/check-prerequisites.sh` の版検査、REST データ形式、`slurm-web/lab-ui.patch` と権限設定を確認してください。Ubuntu 26.04 用に同じ版の deb を再ビルドした場合は `apt` で再インストールを指定します。旧 Slurm が `PATH` で優先されていないか、`SLURM_CONF` が古い設定を指していないかも確認してください。

## 運用作業の使い分け

| 作業 | 手順 |
| --- | --- |
| 初回導入 | 下記の手順で必要なソフトウェアを用意してから `./setup.sh` を実行 |
| 設定変更・コード更新 | 作業コピーで `./setup.sh` を実行 |
| OS パッケージ・Python 仮想環境の更新 | 保守時間を確保し、管理者が個別に更新した後で `./setup.sh` を実行 |
| Hub のログ確認 | `sudo journalctl -fu jupyterhub` |
| Hub の停止・再起動 | `sudo systemctl stop jupyterhub` または `sudo systemctl restart jupyterhub` |

Nginx は HTTPS 443 で JupyterHub と Slurm-web（`/status/`）を公開します。管理者は、利用者のノートブックから管理者の閲覧セッションにアクセスされるリスクを避けるため、ダッシュボード専用のブラウザプロファイルを使ってください。

大学 VPN 内での利用を前提にしています。セットアップは既存の Nginx の接続元制限を維持します。新しい機械に移す場合は、HTTPS 443 の到達範囲をネットワーク側で確認してください。[TLS 証明書と接続元制限の詳細](docs/dashboard.md#構成と-nginx-の役割)

HTTPS の設定は `MANAGE_WEB=yes` で `./setup.sh` を実行して反映します。旧版の `setup-nginx-https.sh` と `bind-lan-http.sh` がサーバーに残っていても実行しないでください。旧 Hub 内のジョブ操作画面を使っている場合は、Hub 更新時に Web も有効にして `/status/` へ移行してください。

## 事前準備の手順

作業前に利用者と保守時間を定め、ジョブ投入を止めて旧 Jupyter セッションを終了してもらってください。

### 1. リポジトリの取得

稼働ディレクトリ（`/opt/lab-server`）とは別の場所に作業コピーを作ります。

```bash
git clone https://github.com/mdy3156/lab-gpu-server.git ~/lab-gpu-server-admin
cd ~/lab-gpu-server-admin
```

### 2. OS パッケージの導入

必要な基本パッケージを導入します。SMTP リレーを使う場合は `ca-certificates`（SASL 利用時は `libsasl2-modules` も）を追加してください。

```bash
sudo apt-get update
sudo apt-get install --no-remove dbus curl munge mariadb-server postfix bsd-mailx
```

新規構築の Postfix では、大学の SMTP リレー情報が分かるまで `Local only` を選択してください。既存のメール設定は不用意に上書きしないでください。

JupyterHub を利用する場合は次も導入します。

```bash
sudo apt-get install --no-remove python3-venv nodejs npm
```

### 3. Slurm と Slurm-web の導入

- **Slurm 26.11.0**　SchedMD 製の 6 パッケージ（`slurm-smd`・`slurm-smd-client`・`slurm-smd-slurmd`・`slurm-smd-slurmctld`・`slurm-smd-slurmdbd`・`slurm-smd-slurmrestd`）を導入します。手順は [docs/slurm-single-node.md](docs/slurm-single-node.md) を参照してください。
- **Slurm-web 8.0.0**　Rackslab 製 `8.0.0-1.ubuntu2604` の導入と、PAM 認証用パッチ済み UI の事前ビルド（`sudo bash scripts/build-slurm-web-ui.sh`）を行います。手順は [docs/dashboard.md](docs/dashboard.md) を参照してください。

### 4. JupyterHub 環境の準備（任意）

JupyterHub を使う場合のみ、初回に `/opt/lab-server/venv` と `configurable-http-proxy` を準備します。Hub を使わない場合は `/etc/lab-server/setup.conf` で `MANAGE_HUB=no` とします。

```bash
sudo install -d -m 0755 /opt/lab-server
sudo python3 -m venv /opt/lab-server/venv
sudo /opt/lab-server/venv/bin/python -m pip install -r requirements.txt
sudo npm install -g configurable-http-proxy@4.6.3
```

Python の版変更やパッケージ再構築時は、既存の `/opt/lab-server/venv` へ上書きしないでください。保守時間にサービスを停止し、旧 venv を別名へ退避してから新規作成します。各ユーザーの `~/.venvs/jupyter-default` など個人用 venv も Python の版が変わると動かなくなるため、利用者へ再作成を案内してください。

## セットアップの実行と設定

### 設定ファイル `/etc/lab-server/setup.conf`

設定値は `/etc/lab-server/setup.conf` にシェル引用符なしで記述します。初回実行前にテンプレートを配置して編集できます（未作成なら初回実行時に自動配置されます）。

```bash
sudo install -d /etc/lab-server
sudo test -e /etc/lab-server/setup.conf || sudo install -m 600 config/setup.conf.example /etc/lab-server/setup.conf
sudoedit /etc/lab-server/setup.conf
```

通常は初期値のまま使えます。サーバーを移すときはホスト名、証明書、メール中継先と `config/lab-server.toml` のリソース配分を確認してください。

| 項目 | 既定の動作 |
| --- | --- |
| `MANAGE_HUB=yes` | JupyterHub を管理します。廃止時は `no` にします。 |
| `MANAGE_SLURM=auto` | 未構築時だけ Slurm の構成を行い、既存環境でも Linux ユーザーを自動登録します。`yes` は構成も毎回確認し、`no` は構成と自動登録の両方を管理対象から外します。 |
| `MANAGE_WEB=yes` | Slurm-web、PAM ポータル、Nginx の HTTPS 設定を管理します。 |
| `LAB_SERVER_NAME`、`LAB_SERVER_TLS_CERT`、`LAB_SERVER_TLS_KEY` | 空欄なら既存のホスト名、証明書、秘密鍵を引き継ぎます。 |
| `SMTP_HOST`、`SMTP_PORT`、`SMTP_WRAPPER`、`SMTP_SASL` | `SMTP_HOST` が空ならメール設定を維持します。設定例は [メール通知](docs/mail.md) を参照してください。 |

`MANAGE_HUB=no` と `MANAGE_WEB=yes` を指定して Nginx の Hub 転送を外しても、既存の JupyterHub サービス自体の停止や無効化、データの削除は行いません。完全廃止が必要な場合は、保守時間に別途作業してください。

### 利用者と管理者

初回セットアップ後、利用者の追加は Linux の `adduser` だけで済みます。通常のローカルユーザーは Slurm に自動登録されます。登録条件と確認方法は [Slurm の運用手順](docs/slurm-single-node.md#ローカルユーザーの自動登録) を参照してください。

- JupyterHub と Slurm-web は Linux の PAM で認証し、`sudo` グループのメンバーを管理者として扱います。個別の sudoers ルールは参照しません。Slurm の会計管理権限や Linux のグループ所属は変更しません。Hub は[ログイン時に管理者グループを確認](https://jupyterhub.readthedocs.io/en/stable/reference/api/auth.html#jupyterhub.auth.PAMAuthenticator.admin_groups)します。グループ変更後は再ログインしてください。
- 旧版のユーザー指定、SSH 管理、VPN 確認の設定は削除できます。SSH サービスや既存のユーザー別リソース制限は変更しません。新規ホストでは SSH ログイン時の GPU 制限も作成しません。
- 旧 `PORTAL_USERS` に名前がある場合や独自の Hub 認証を使っていた場合は、自動移行を止めます。PAM に移行する前にログイン対象を確認してください。旧 `PORTAL_ADMINS` や TOML の `admin_users` は管理者の判定に使いません。

### 実行コマンド

作業コピー（`~/lab-gpu-server-admin`）で実行します。自動で最新の `main` へ fast-forward し、`sudo` を付けて進みます。

```bash
./setup.sh
```

手元のチェックアウトをそのまま適用する場合は `--local` を付けます。

```bash
./setup.sh --local
```

実行中は差分表示と適用確認があります。Hub の更新が必要な場合は、停止、`/opt/lab-server` のバックアップ、DB 更新、起動、HTTP 疎通確認の順に進みます。

### 設定移行とアイドル停止

旧形式の `[[profiles]]` は `lab-server.toml` の `[slurm]` へ統合します。既存のサイト固有値（runtime・PAM・partition・account など）は引き継いでください。

```toml
[slurm]
cpus_per_gpu = 12
memory_gib_per_gpu = 32
reserved_cores = 0
reserved_memory_mib = 8192
partition = ""
account = ""
gres_type = ""

[jupyterhub]
idle_timeout_seconds = 0
```

`idle_timeout_seconds` の既定値は `0`（無効）です。有効時は切断済みかつアイドルなカーネルのみを停止し、実行中・接続中のカーネルと開いている terminal は保護します。長時間計算は SSH 経由の `sbatch` を使ってください。仕様の詳細は [Jupyter Server の設定](https://jupyter-server.readthedocs.io/en/latest/other/full-config.html) と [JupyterHub Idle Culler の活動判定](https://github.com/jupyterhub/jupyterhub-idle-culler#how-it-works) を参照してください。

## バックアップ・復元・ロールバック

### 失敗時の挙動

- Hub 更新段階で失敗すると、`/opt/lab-server` と外部 TOML は自動で直前の状態へ戻ります。
- Web やアクセス設定の後続段階で失敗しても、正常稼働している Hub は維持されます。原因を直してから同じコマンドを再実行してください。

### Hub の手動復元

バックアップは `/var/backups/lab-server/` 配下に実行回ごとのディレクトリで保存されます。Hub を手動で戻す場合は利用を停止してから次を実行します。

```bash
(
  set -e
  read -r -p "復元対象のバックアップディレクトリ（絶対パス）: " BACKUP_DIR
  sudo tar -tf "$BACKUP_DIR/lab-server.tar" >/dev/null
  sudo test ! -e "$BACKUP_DIR/after-update"
  sudo systemctl stop jupyterhub
  sudo mv -T /opt/lab-server "$BACKUP_DIR/after-update"
  sudo tar -C /opt -xpf "$BACKUP_DIR/lab-server.tar"
  if sudo test -f "$BACKUP_DIR/external.toml"; then
    config=$(sudo cat "$BACKUP_DIR/external.path")
    sudo cp -p -- "$BACKUP_DIR/external.toml" "$config"
  fi
  sudo systemctl daemon-reload
  sudo systemctl start jupyterhub
)
```

### ロールバック可能範囲と旧版誤実行の注意

- 上記の手動復元が対象とするのは JupyterHub（`/opt/lab-server` と外部 TOML）のみです。
- Slurm、会計 DB、Slurm-web、Nginx の切り戻しは個別の手順が必要です。[docs/slurm-single-node.md](docs/slurm-single-node.md) と [docs/dashboard.md](docs/dashboard.md) を参照してください。
- Ubuntu 26.04 環境で旧版（`17d2dca` など 24.04 向けコミット）の `./setup.sh` を誤って実行しないでください。逆に Ubuntu 24.04 環境ではこの版を実行せず、旧版を維持してください。

## 検証状況と未検証項目

Ubuntu 26.04 (amd64) の検証環境で、Python 3.14・JupyterHub 6.2.0・BatchSpawner 1.3.0・configurable-http-proxy 4.6.3 の組み合わせと、設定適用・バックアップ復元を確認しています。

Ubuntu 26.04 amd64 の検証では、単体 Slurm deb パッケージ 6 個のビルドと、実物の `slurmctld`、`slurmdbd`、MariaDB、REST `0.0.46` による構成および再実行を確認しました。この Slurm 構成試験では `slurmd` と `systemd` を模擬しており、NVML ヘッダは含まれていません。また、使い捨ての Ubuntu 26.04（実 systemd・Slurm 26.11・MariaDB）環境では、既存ローカルユーザーの初回登録、`adduser` 後の自動登録、および新規ユーザーへの既定 `lab` アカウント付与を確認しています。本番環境での操作、OS 更新、物理 GPU、学内 VPN、メール配送は未検証です。

Ubuntu 26.04 の Web 検証コンテナでは、systemd、Nginx、PAM、Slurm 26.11.0、Slurm-web 8.0.0 公式 deb、Gunicorn を使用し、GPU を模擬しました。一般ユーザーと管理者のジョブ・履歴表示、テストジョブの操作、保守画面への退避、設定復元と TLS 証明書の再利用、443 での `/status/` の直接表示、Hub の有無による切替を確認しました。同じ環境で JupyterHub 6.2.0 を併用して `./setup.sh --local` を 2 回実行し、Hub ログイン画面の HTTP 200、PID の維持、dpkg の status ファイルと Rackslab の APT ソースのハッシュが変わらないことを確認しました。

次の項目は本番環境で未検証です。導入・保守時に実機で確認してください。

- 本番サーバーでの実運用操作と OS 再起動時のサービス連動
- Ubuntu 24.04 から 26.04 への OS アップグレード手順
- 物理 GPU 環境での GPU 隔離・枚数割当・Notebook 実行・ハードウェア監視表示
- 大学 VPN 経由の HTTPS（443 番ポート）の接続元制限
- 大学の SMTP リレーを用いた実際のメール配送と通知受信
