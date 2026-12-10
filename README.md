# 研究室 GPU サーバー運用ガイド

研究室の Ubuntu サーバー 1 台（GPU 3 枚・物理 36 コア）を想定しています。JupyterHub では GPU 1〜3 枚のプロファイルから選びます。SSH では CPU のみのジョブも投入できます。両方のジョブを同じ Linux ユーザーとして Slurm が管理します。大学 VPN 内の `/status/` から Slurm-web を開けます（旧 `/hub/status/` 以下からも転送されます）。メール通知は各利用者が `~/.slurm/defaults` に宛先とイベントを一度登録すると、以後のジョブで有効になります。

## ドキュメント

- 学生向け利用手順: [docs/usage.md](docs/usage.md)
- 管理者向け Slurm 単体構築: [docs/slurm-single-node.md](docs/slurm-single-node.md)
- 管理者向け SSH・メール通知: [docs/ssh-mail.md](docs/ssh-mail.md)
- Slurm-web の導入・更新・切り戻し: [docs/dashboard.md](docs/dashboard.md)

## Python 環境とカーネル選択

各ユーザーのホーム配下にある標準 Python 仮想環境は `~/.venvs/jupyter-default` です。Notebook を開いたら右上のカーネル選択から標準環境（または各自で登録した仮想環境カーネル）を選んで実行してください。

## 新規導入・既存更新・ロールバック

### 前提と事前準備

- **環境**: Ubuntu 24.04 (amd64) / systemd、`git` と `sudo` が使える管理者
- **作業前の案内**: 利用者と保守時間を定め、ジョブ投入を止めたうえで、旧 Jupyter セッションを各自終了してもらってください。

### 実行コマンド

新規導入、または旧版からの移行時は最初だけ、稼働ディレクトリとは別の作業コピーを作って実行します。

```bash
git clone https://github.com/mdy3156/lab-gpu-server.git ~/lab-gpu-server-admin &&
  cd ~/lab-gpu-server-admin &&
  ./setup.sh
```

現行版を導入済みなら、同じ作業コピーで次の 1 行を実行します。最新の `main` へ fast-forward し、自動で `sudo` を付けて進みます。

```bash
./setup.sh
```

チェックアウト済みの現在のコードをそのまま使う場合は `./setup.sh --local` を指定します（パッケージ取得用のネットワーク接続は別途必要です）。

### セットアップ設定と実行の流れ

設定値は `/etc/lab-server/setup.conf` で管理します。必要に応じて最初の実行前にも次のようにテンプレートを配置するか、既存ファイルを `sudoedit` で編集してください（既存ファイルは上書きしません）。未作成のまま `./setup.sh` を実行した場合は初回にテンプレートが自動配置されます。

```bash
sudo install -d /etc/lab-server
sudo test -e /etc/lab-server/setup.conf || sudo install -m 600 config/setup.conf.example /etc/lab-server/setup.conf
sudoedit /etc/lab-server/setup.conf
```

主な項目は次のとおりです（シェル引用符なしの値で記述します）。

- **`MANAGE_SLURM=auto|yes|no`**: `auto` は `sinfo` と `normal` QoS が稼働中で、`SLURM_USERS` が未指定、ダッシュボード用の版更新・中断した更新の再開も不要なら既存 Slurm を維持し、それ以外はローカル Slurm を管理します。`yes` はユーザー関連付けを含めて管理、`no` は既存 Slurm（`sinfo` と `normal` QoS が前提）を維持します。
- **`MANAGE_WEB=yes|no`**、**`MANAGE_HUB=yes|no`**、**`PORTAL_USERS`** と **TLS 設定（`LAB_SERVER_NAME`・`LAB_SERVER_TLS_CERT`・`LAB_SERVER_TLS_KEY`）**: `MANAGE_WEB=yes` でダッシュボードの HTTPS 設定を管理します。ホスト名や TLS パスを空にすると、既存の Web 設定（`/etc/lab-server/web.conf`）や Nginx vhost の既設定を再利用します。一部ユーザーのみ閲覧を許可する場合は `PORTAL_USERS` に空白区切りで指定します（既定の Hub ログイン制限がある場合やカスタム認証では指定必須）。JupyterHub は現状のまま維持されますが、将来 Hub を停止した後は `MANAGE_HUB=no`（既定 `yes`）で Hub を再起動・導入せずに `./setup.sh` を実行できます。
- **`SLURM_USERS`・`SSH_USERS`・`ENABLE_SSH=yes|no`**: Slurm へ登録する Linux ユーザー、SSH の UID 単位制限を適用する学生ユーザー、`openssh-server` の有効化を指定します。
- **`SMTP_HOST`・`SMTP_PORT`・`SMTP_WRAPPER`・`SMTP_SASL`**: 大学確認済みの SMTP リレーを設定します（空欄なら変更しません）。`SMTP_SASL=yes` を使う場合は、root 所有・`0600` の専用資格ファイル `/etc/postfix/lab-sasl-passwd` に `[host]:port ユーザー名:パスワード` を保存しておきます。個人の `~/.slurm/defaults` はそのまま残ります。

`./setup.sh` 実行時の質問は基本的に `y/n` による差分確認・適用確認のみで、文字列入力やエディタ起動は行いません。

- **設定の確認**: 新旧の Hub 設定候補に差分や手動移行が必要な項目があれば表示されます。
- **Slurm の構成**: 管理対象時は実機値・変更差分を確認し、キューが空の状態で適用します。
- **Web ダッシュボード（任意）**: 独立した `lab-portal.service` による Linux PAM 認証（JupyterHub とは別のログイン・ログアウト）を使用するため、Web 専用のユーザーや `htpasswd` 設定は不要です。
- **Hub の更新**: 更新が必要な場合、停止 → `/opt/lab-server` 全体のバックアップ → DB 更新 → サービス起動 → HTTP 確認の順に進みます。

### 失敗時の挙動と再実行

- Hub 更新段階で失敗した場合は、その段階の変更を戻します。
- Web などの後続段階でエラーになった場合は、正常に動いている Hub は維持されるため、同じコマンドを再実行してください。

### バックアップと手動復元

バックアップは `/var/backups/lab-server/` 配下に実行回ごとのディレクトリで保存されます。既存 Hub を更新した回には `lab-server.tar` があり、外部 TOML を使用している場合は `external.toml` も保存されます。

適用後に手動で戻す場合は、利用を停止してから次の手順を実行します。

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

### 復元対象と未検証項目

- 上記の手動復元は Hub（`/opt/lab-server` および外部 TOML）を対象とします。Slurm、会計、Web パッケージは個別手順となるため、[docs/slurm-single-node.md](docs/slurm-single-node.md) と [docs/dashboard.md](docs/dashboard.md) を参照してください。
- 現地環境では SSH・SMTP・GPU・VPN について未検証です。

## 設定移行とアイドル停止

古い `[[profiles]]` は除去し、`lab-server.toml` の `[slurm]` へ統合します。下記は追加・見直し箇所のみです。既存のセクション内で編集し、従来の runtime、PAM、partition、account などのサイト固有値を引き継いでください。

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

`idle_timeout_seconds` はデフォルト `0`（無効）です。有効時は切断済みかつアイドル（idle）なカーネルのみを停止し、実行中（busy）カーネル・接続中（connected）カーネル・開いている terminal は保護します。カーネル内の background thread や `nohup` は検出不能で停止対象となり得るほか、カーネル破棄でメモリ上の変数は失われるため、長時間計算は SSH 経由の `sbatch` を推奨します。Hub に届く活動時刻だけでは、個々のカーネルや端末の状態までは判定できません。ここでは Jupyter Server の機能を使い、カーネルと端末がなくなり、サーバーの無操作時間が設定値を超えると終了します。[Jupyter Server の設定](https://jupyter-server.readthedocs.io/en/latest/other/full-config.html)・[JupyterHub Idle Culler の活動判定](https://github.com/jupyterhub/jupyterhub-idle-culler#how-it-works)

## ネットワークと HTTPS（Nginx）

- **ダッシュボード** Slurm 26.11.0 と Slurm-web 8.0.0 を連携し、既存証明書・8443 番ポートで稼働状況とハードウェア監視を提供します。
- セットアップ、アクセス制御、独立ポータルによる Linux PAM 認証、バックアップと復元の手順は [docs/dashboard.md](docs/dashboard.md) を参照してください。

ホストのファイアウォールと大学側の経路で HTTPS・SSH の接続元を制限します。Hub 内部 API、single-user サーバーの動的ポート、Slurm と DB のサービスは利用者端末へ公開しません。

## 検証実績と現場での確認事項

- 使い捨ての Ubuntu 24.04 (amd64) 環境で、Slurm 23.11.4 → 25.05.9 → 26.11.0 の二段更新と、会計 DB・パッケージの復元を別々に実施して検証しました。
- Slurm-web 8.0.0 について、実際の PAM・Nginx・MariaDB・ジョブを用いて学生本人および管理者によるジョブ停止を `sacct` の `CANCELLED` まで確認し、Chromium でも 443 から 8443 経由で学生・管理者の一覧・履歴・操作範囲・ログアウトを確認しました。
- **従来版で検証済み（使い捨て Ubuntu 24.04・物理 GPU なし環境）**:
  - Slurm 23.11.4 / MUNGE / MariaDB / slurmdbd での DB 初期化・QoS 設定の反復確認
  - テスト学生アカウントによる CPU / GPU キュー投入・取消・`sacct` 会計確認
  - CPU 1枠のテスト環境での `background` プリエンプションおよび `normal` 実行確認
  - 設定候補の適用・再適用・ロールバックと、適用途中のエラー発生時に元の内容が復元されること
  - 同じ background ジョブ ID での自動再開と、ローカルメールボックスへの BEGIN・END・FAIL・REQUEUE 通知
- **開発環境での検証**
  - 使い捨ての Ubuntu 24.04 コンテナで Hub と proxy の実プロセス、SQLite、設定更新と失敗時復元を照合しました。この Hub 試験では systemd のサービス制御と Slurm 照会を代替しており、インストーラーの Web 用試験と Slurm 用試験は別々に実施、実 GPU と大学のネットワークは未検証です。
  - Python 3.12 / JupyterHub 6.2 / BatchSpawner 1.3 での Hub 初期化・ジョブ生成テスト
- **現場未検証・本番環境で確認すべき項目**:
  - 実機 GPU 環境での新版全体の動作確認（GPU 隔離、GPU 各枚数割当、同一ユーザー共有、Notebook、Python 仮想環境、Web からのジョブ操作・ハードウェア監視表示を含む）
  - OS 再起動時の systemd 制御、実機での PAM / SSH 認証とダッシュボード（独立ポータル PAM 認証、実機未適用）の動作、大学 VPN 経由アクセスと SMTP 通知、実環境でのアイドル終了動作
