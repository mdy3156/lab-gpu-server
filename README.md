# 研究室 GPU サーバー運用ガイド

研究室の Ubuntu サーバー 1 台（GPU 3 枚・物理 36 コア）を想定しています。JupyterHub では GPU 1〜3 枚のプロファイルから選びます。SSH では CPU のみのジョブも投入できます。両方のジョブを同じ Linux ユーザーとして Slurm が管理します。大学 VPN 内の `/status/` から Slurm-web を開けます。メール通知は各利用者が `~/.slurm/defaults` に宛先とイベントを一度登録すると、以後のジョブで有効になります。

## ドキュメント

- 学生向け利用手順: [docs/usage.md](docs/usage.md)
- 管理者向け Slurm 単体構築: [docs/slurm-single-node.md](docs/slurm-single-node.md)
- 管理者向け SSH・メール通知: [docs/ssh-mail.md](docs/ssh-mail.md)
- Slurm-web の導入・更新・切り戻し: [docs/dashboard.md](docs/dashboard.md)

## Python 環境とカーネル選択

各ユーザーのホーム配下にある標準 Python 仮想環境は `~/.venvs/jupyter-default` です。Notebook を開いたら右上のカーネル選択から標準環境（または各自で登録した仮想環境カーネル）を選んで実行してください。

## 新規導入・既存更新・ロールバック

`setup.sh` は `/opt/lab-server` へ資材を同期し、既存の `lab-server.toml`・`env`・`venv`・`state` を保持したまま終了します（自動再起動は行いません）。PAM 認証と利用者設定（`allow_all` / `admin_users`）および systemd 環境変数 `LAB_SERVER_CONFIG` も維持されます。カスタマイズ済みの旧 `[[profiles]]` が残っている場合は、明示的に移行するまで起動を拒否します。

`wrapspawner` から `SlurmSpawner` への切り替えを伴うため、既存環境の更新時は旧 Hub セッションをすべて停止し、Hub 停止中に `/opt/lab-server` 全体（`venv`・`state`・`env`・SQLite・secret・旧コード）を root 専用権限でバックアップして復元可能な状態にしてから実行してください。

新規導入時は checkout で `sudo bash setup.sh` を実行します。下記の設定と Slurm の会計・ユーザー登録を済ませ、SSH から `sbatch` が通った段階で `sudo systemctl start jupyterhub` を実行します。

既存環境では旧セッションが終了してから、更新前の状態を保存します。保存先は今回作成したディレクトリを記録してください。

```bash
sudo systemctl stop jupyterhub
backup=$(sudo mktemp -d /root/lab-hub.XXXXXXXX)
sudo tar -C /opt -cpf "$backup/lab-server.tar" lab-server &&
  sudo tar -tf "$backup/lab-server.tar" >/dev/null &&
  sudo bash setup.sh
```

本番で読み込む TOML を移行してから Hub を起動します。Hub が SQLite スキーマの更新を要求した場合は、停止・バックアップ済みであることを確認し、サービスと同じ `LAB_SERVER_CONFIG` で `/opt/lab-server/venv/bin/jupyterhub upgrade-db -f /opt/lab-server/config/jupyterhub_config.py` を管理者として実行します。切り戻す場合はセッションを停止し、上で取得したバックアップを使います。

```bash
sudo systemctl stop jupyterhub
sudo tar -tf "$backup/lab-server.tar" >/dev/null &&
  sudo mv /opt/lab-server "$backup/after-update" &&
  sudo tar -C /opt -xpf "$backup/lab-server.tar" &&
  sudo systemctl daemon-reload &&
  sudo systemctl start jupyterhub
```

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

大学 VPN 経由でのアクセスを前提とし、Nginx が `localhost:8000`（JupyterHub 公開口、内部 Hub API は `8081`）へ転送します。Nginx 証明書と環境変数を指定して下記を実行してください。既存 Nginx 設定と差分がある場合は `--apply` が必要ですが、意図しない上書きを避けるため手動マージを優先してください。

```bash
sudo LAB_SERVER_NAME=gpu.example.ac.jp \
     LAB_SERVER_TLS_CERT=/etc/ssl/certs/lab.crt \
     LAB_SERVER_TLS_KEY=/etc/ssl/private/lab.key \
     bash /opt/lab-server/scripts/setup-nginx-https.sh
```

ホストのファイアウォールと大学側の経路で HTTPS・SSH の接続元を制限します。Hub 内部 API、single-user サーバーの動的ポート、Slurm と DB のサービスは利用者端末へ公開しません。

## 検証実績と現場での確認事項

- **検証済み（使い捨て Ubuntu 24.04・物理 GPU なし環境）**:
  - Slurm 23.11.4 / MUNGE / MariaDB / slurmdbd での DB 初期化・QoS 設定の反復確認
  - テスト学生アカウントによる CPU / GPU キュー投入・取消・`sacct` 会計確認
  - CPU 1枠のテスト環境での `background` プリエンプションおよび `normal` 実行確認
  - 設定候補の適用・再適用・ロールバックと、適用途中のエラー発生時に元の内容が復元されること
  - 同じ background ジョブ ID での自動再開と、ローカルメールボックスへの BEGIN・END・FAIL・REQUEUE 通知
- **開発環境での検証**
  - Python 3.12 / JupyterHub 6.2 / BatchSpawner 1.3 での Hub 初期化・ジョブ生成テスト
  - `requirements` 導入済み venv と `aha` を入れた環境での `python -m unittest discover -s tests -v`
- **現場未検証・本番環境で確認すべき項目**:
  - 実機での GPU 隔離、GPU 各枚数割当、同一ユーザー共有、Notebook、Python 仮想環境の動作確認
  - 実 PAM / SSH 認証、大学 VPN 経由アクセスと SMTP 通知、実環境でのアイドル終了動作
