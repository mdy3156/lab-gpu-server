# 単一ノード Slurm 導入・移行手順

Ubuntu 単一ノードでは `/etc/lab-server/setup.conf` で `MANAGE_SLURM=auto`（または `yes`）と `SLURM_USERS` を設定して `./setup.sh` を実行すると、配置・会計・登録をまとめて実施できます（実行時の確認は基本的に `y/n` のみです）。本文は個別設定や復元時の参照用です。

対象は Ubuntu の単一ノードです。リポジトリのルートから `bash scripts/check-env.sh` を実行し、Slurm の版、`slurmd -C` の物理コア・スレッド構成と RealMemory、NVIDIA ドライバーと GPU 枚数を確認します。既存運用中は `scontrol show node` と `scontrol show config` の資源・パス・プラグイン設定も保存してください。

## Slurm 23.11（会計あり）からの更新・復旧手順

単ノード Ubuntu 24.04 (amd64) の Slurm を、`23.11.4` → `25.05.9` → `26.11.0` の順に段階更新します。手順の前提は [SchedMD アップグレードガイド](https://slurm.schedmd.com/upgrades.html) に準拠しています。

### 事前準備

- 実行中・保留中のジョブは強制停止しません。利用者へ新規 `sbatch` の停止を依頼し、`squeue` が空になってから開始してください。
- パッケージ取得とビルドのため、十分なディスク空き容量と外部通信が必要です。事前ビルド済みパッケージを使う場合は、`root` 所有でバージョン別に配置した `SLURM_PACKAGE_DIR` を指定できます。
- `./setup.sh` がビルドに必要なパッケージを準備するときは、既存の `libmysqlclient-dev`（amd64）があれば利用し、なければ `libmariadb-dev` を使用します。パッケージの削除や Slurm・MUNGE・MariaDB サーバー等の更新が必要な場合はビルド前に中止します。
- その他の依存パッケージの更新が必要な場合は対象を表示して確認を求めます（`y` で許可、既定 `N`）。なお、これらの依存パッケージ更新は Slurm のロールバック対象外です。
- 更新前の正確なバージョンの `.deb` が `apt` から入手できない場合は、root 管理の `SLURM_PACKAGE_DIR/旧バージョン/` に該当する `.deb` 一式を配置してください。
- GPU 制限・プリエンプション・メール通知など本番固有の設定は、更新後に実機で確認してください。

### 更新の実行

`/etc/lab-server/setup.conf` で `MANAGE_SLURM=auto`（または `yes`）、`MANAGE_WEB=yes`、必要に応じ `MANAGE_HUB=no` を設定し、リポジトリ直下で `./setup.sh` を実行します（`sudo` が必要な段階でスクリプトが自動で昇格します）。更新前に、会計・構成・state と一致する旧 `.deb` 群が実行時に表示されるバックアップディレクトリの `slurm-packages/` 以下へ退避されます。

### 失敗時の復旧

- **ジョブ受付の再開前に Web または Hub が失敗した場合** Slurm コアが準備完了（core-ready）であれば、`./setup.sh` を再実行します。
- **Slurm コア更新の途中で失敗した場合** 画面に表示されたバックアップディレクトリを変数に設定し、以下を実行して直前の会計・状態を復元します。最終段階で会計設定の適用またはジョブ受付の再開に入った場合は、エラーの案内に従い `./setup.sh` で更新を完了してください。
  ```bash
  BACKUP_DIR="/var/backups/lab-server/画面に表示されたディレクトリ名"
  sudo scripts/slurm-packages.sh rollback "$BACKUP_DIR"
  ```
- **Web の復元** Web 側は別途バックアップから復元します。旧版（Slurm-web v4）への自動再公開は行いません。

## 1. 新規導入と既存移行の切り分け

- 新規導入: 事前バックアップは不要。`slurm/accounting.sql` による DB 初期化、`slurm/lab-bootstrap.sacctmgr`、`slurm/lab-policy.sacctmgr` を順に適用する。
- 既存移行: 事前バックアップを取得したうえで、既存のクラスタ名・アカウント・ノード名・各種パスを保持し、必要な変更のみ設定候補へ統合する。`lab-bootstrap.sacctmgr` は新規専用であり、`lab-policy.sacctmgr` もクラスタ全体に影響して他の QoS を奪うためそのまま適用しない。

既存の Slurm に初めて会計を追加する場合は、既存クラスタ名・state・ユーザーを保存したうえで、新規 DB の初期化と利用者登録の手順を使います。登録ファイル中のクラスタ名は既存環境に合わせてください。

### 旧 Slurm からの移行

`/opt/slurm/<version>` の旧 Slurm から SchedMD パッケージ版への一回限りの移行は、単一ノード・旧パーティション `UP`・旧会計なしが前提です（`apple` 実機での切り替えは未検証）。

`/etc/lab-server/setup.conf` で Slurm 管理が有効な状態で `./setup.sh` を実行するとコマンドとユニットを照合し、差分・対象ファイル・旧クラスタ名/ノードを表示します。確認で `y` を選ぶと旧パーティションを `INACTIVE` にし、保留を含む全キューが空であることを再確認後、Hub と旧サービスを停止して旧設定・state/spool・unit/CLI 別名の原本をバックアップ配下の `legacy-slurm/` へ退避します（元の `/opt` や spool は残ります）。

新環境はクラスタ `lab-gpu-server` と実ホスト名でジョブ番号を独立管理し、`--gres=gpu:1` 等の全 GPU 単位を用います（`--gres=mps:…` は廃止）。`SLURM_USERS` にはジョブを投入する学生・管理者の Linux 名を指定します。

移行後は SSH 再ログインした一般ユーザーで `readlink -f "$(command -v sbatch)"`、`printenv SLURM_CONF`、`sinfo -N -o "%N %P %t %G"`、`squeue` を確認し、`/opt` 旧版を向くユーザーの `PATH` や `SLURM_CONF` を修正してください。

Slurm 段階の失敗時は新サービス停止を条件に旧 unit/CLI とパーティション状態を戻します。新 Slurm 起動確認後の Hub や Web の失敗は `./setup.sh` を再実行します。

旧 22.05（会計なし・独立 `/opt` 構成）からの切替途中で手動復旧が必要な場合のみ、次のコマンドで旧クラスタを復元します。
`finish`（commit）実行後（`forward-only` 到達後）はロールバックできないため、そのまま新クラスタ側でセットアップを完了させてください。
`rollback` は新パーティションが `INACTIVE` かつジョブがない状態に限り、新会計データベースに触れず旧 `slurmctld` / `slurmd` とパーティション状態を復元します。
旧版へ戻した後は、最新の Web サービスを再起動しないでください。
セキュリティ上、旧 Web は自動公開されないため、必要な場合は対応する旧 Web 配置を復元したうえで別途起動してください。

```bash
backup=$(sudo scripts/migrate-prefix-slurm.sh pending)
sudo scripts/migrate-prefix-slurm.sh rollback "$backup/lab-server.toml" "$backup"
```

## 2. 事前確認とバックアップ（既存環境のみ）

会計未導入なら `sacctmgr`、`slurmdbd` と DB ダンプの操作は省きます。既存 DB を使う場合はデータベース名を実環境に合わせます。既存環境ではサービス停止前に `StateSaveLocation`、サービス状態、会計設定を root 専用の一時ディレクトリへ退避する。`sacctmgr` は `cluster`、`assoc`、`qos` を別コマンドで取得する。

```bash
set -eo pipefail
BACKUP_DIR=$(sudo mktemp -d /root/lab-backup.XXXXXX)
STATE_DIR=$(scontrol show config | awk '$1=="StateSaveLocation" {print $3}')
test -n "$STATE_DIR"
systemctl show -p Id,LoadState,ActiveState,SubState,UnitFileState \
  mariadb munge slurmdbd slurmctld slurmd | sudo tee "$BACKUP_DIR/services.txt" >/dev/null
sudo sacctmgr -P show cluster | sudo tee "$BACKUP_DIR/cluster.txt" >/dev/null
sudo sacctmgr -P show assoc   | sudo tee "$BACKUP_DIR/assoc.txt" >/dev/null
sudo sacctmgr -P show qos     | sudo tee "$BACKUP_DIR/qos.txt" >/dev/null
```

Slurm サービスを停止するのは、投入入口を閉鎖して既存キューの drain が完了した後に限る。DB ダンプ前に MariaDB を停止してはならない。MariaDB は稼働させたまま Slurm デーモンを止め、ダンプと設定・状態ディレクトリを退避する。

```bash
sudo systemctl stop slurmctld slurmd slurmdbd
sudo mariadb-dump --single-transaction --result-file="$BACKUP_DIR/slurm_acct_db.sql" slurm_acct_db
sudo cp -a /etc/slurm "$BACKUP_DIR/etc-slurm"
sudo cp -a "$STATE_DIR" "$BACKUP_DIR/state"
```

## 3. パッケージ導入と設定候補の生成・配備

Slurm に登録する利用者の Linux アカウントは事前に作成しておく。パッケージ追加は以下を実行する（通知用 MTA やリレー設定は `docs/ssh-mail.md` を参照）。

```bash
sudo scripts/install-slurm-single-node.sh
```

Hub 設定と同じ TOML を明示し、存在しない root 専用パスへ設定候補を生成する。初回セットアップ前に限り、作業チェックアウトの `config/lab-server.toml` を指定してよい。既存移行では生成後、既存のクラスタ名・アカウント・ノード名・パス等を保持しつつ必要部分を `/root/slurm-candidate` へ統合する。

```bash
sudo LAB_SERVER_CONFIG=/opt/lab-server/config/lab-server.toml \
  python3 scripts/generate-slurm-config-single-node.py /root/slurm-candidate
sudo scripts/deploy-slurm-config.sh diff /root/slurm-candidate
```

既存の Include・ポリシー・認証設定を確認し、必要箇所を候補へ反映して差分を再確認します。適用は合意したメンテナンス時間内に行います。

```bash
sudo scripts/deploy-slurm-config.sh apply /root/slurm-candidate
```

`slurmdbd.conf` の差分は機密配慮のため概要のみ表示されるので、詳細は root でローカル確認する。`apply` が行うのは設定ファイルの配置のみである。表示されたバックアップの絶対パスを `SLURM_BACKUP` に控え、設定ファイルを戻す場合は `sudo scripts/deploy-slurm-config.sh rollback "$SLURM_BACKUP"` を実行する。

## 4. ディレクトリ初期化・DB 準備・サービス起動

状態・スプール・ログ用ディレクトリを作成し、先に `mariadb` と `munge` を有効化・起動する。

```bash
sudo install -d -o slurm -g slurm /var/lib/slurm/slurmctld /var/log/slurm
sudo install -d -o root -g root /var/lib/slurm/slurmd
sudo systemctl enable --now mariadb munge
```

新規導入では `slurm/accounting.sql` で DB を初期化し、ローカルの MariaDB に対して `slurm` ユーザーで接続できることを確認する。`innodb_buffer_pool_size` と `innodb_lock_wait_timeout` は一律に決めず、`slurmdbd` ログ・Slurm 公式推奨・ホストの RAM 予算を見ながら判断する。その後 `slurmdbd` を起動する。

```bash
sudo mariadb < slurm/accounting.sql
sudo -u slurm mariadb slurm_acct_db -e 'select 1'
sudo systemctl enable --now slurmdbd
```

新規環境ではブートストラップ（クラスタ・`background` QoS・`lab` アカウント作成）と、反復可能なポリシー定義を順に投入する。`lab-policy.sacctmgr` は `normal`（Priority=100, `Preempt+=background`）と `background`（Priority=0, `Flags=NoReserve`, `PreemptMode=REQUEUE`）を設定し、`lab` アカウントに `DefaultQOS=normal` と `QOS=normal,background` を紐づける。

```bash
sudo sacctmgr -i < slurm/lab-bootstrap.sacctmgr
sudo sacctmgr -i < slurm/lab-policy.sacctmgr
```

対象の Linux ユーザーが既に存在することを `id "$student"` で確認してから Slurm へ登録し、その後 `slurmctld` と `slurmd` を起動する。

```bash
student="alice"
id "$student"
sudo sacctmgr add user "$student" Cluster=lab-gpu-server Account=lab DefaultAccount=lab
sudo systemctl enable --now slurmctld slurmd
sinfo -Nel
sudo slurmd -G
bash scripts/check-slurm.sh
```

## 5. 資源配分・FairShare・稼働確認

- `reserved_cores=0` は OS 専用コアを 0 とする設定であり、36 コアすべてがジョブへ割り当てられる。OS・SSH・管理サービス用の RAM 予約値は `reserved_memory_mib=8192`。残りで最大プロファイル（既定 96 GiB）を収容できなければ生成を中止する。予約を増やすときは `cpus_per_gpu`・`memory_gib_per_gpu` を併せて見直す。
- `PriorityFlags=MAX_TRES` と重み（CPU=1、メモリ 0.375/GiB、GPU=12）により、ジョブ内で最大の重み付き資源使用時間が FairShare に反映される。
- 起動後は `sinfo`、`squeue`、`sacct`（ジョブ履歴）、`sstat`（実行中ステップ統計）、`sshare`（FairShare）を確認し、`sshd` 経由ログインで未割当 GPU が隔離されていることも確認する。

## 6. プリエンプション受入試験

本試験はメンテナンス状態のノードのみで行い、通常の研究ジョブは `scancel` しない。短時間のテスト用 `background` ジョブ（3 GPU）を投入し、`RUNNING` 状態になったことを確認してから `normal` ジョブ（1 GPU）を投入する。

```bash
BG_JOB_ID=$(sbatch --parsable --qos=background --requeue --gres=gpu:3 -c1 --mem=256M -t 5 --wrap='sleep 120')
squeue -j "$BG_JOB_ID"    # RUNNING を確認してから次へ
NORMAL_JOB_ID=$(sbatch --parsable --qos=normal --gres=gpu:1 -c1 --mem=256M -t 2 --wrap='sleep 20')
squeue -j "$BG_JOB_ID,$NORMAL_JOB_ID"
scontrol show job "$BG_JOB_ID"
sacct --duplicates -j "$BG_JOB_ID,$NORMAL_JOB_ID" -o JobID,User,QOS,State,Start,End
```

- 監視: `sacct --duplicates` と `scontrol show job "$BG_JOB_ID"` の `Restarts` を確認する。
- 期待値: `REQUEUE` により `background` ジョブは同一ジョブ ID のまま再キューされて `Restarts` が増加し、`normal` ジョブ完了後にバッチスクリプトの先頭から再実行される。途中からの再開にはプログラムによるチェックポイント保存・復元が必要。
- 片付け: テスト投入したジョブのみ終了・整理し、メンテナンス状態を解除する。

## 7. 切り戻しの方針

各回のバックアップ配下にある `slurm-deployment.log`（変更時）の `Configuration backup:` のパスを `scripts/deploy-slurm-config.sh rollback` に渡すと設定 4 つのみを復元でき、元のサービスと state は `slurm-services.txt` や `slurm-state/` 等で確認します。必要時に採取される DB ダンプ `slurm-accounting.sql` の対象は既存 DB で、復元すると履歴が失われ得るため、会計を止めて差分と採取後の履歴を確認してください。

設定ファイルのロールバック、MariaDB の復元、`StateSaveLocation` の復元は分離して扱う。設定だけ戻す場面で DB や state を古いバックアップで上書きすると、移行後に記録された新しい会計履歴やジョブ状態を潰すため、DB と state の復元は対象デーモン停止と記録の扱いを確認したうえで個別に判断する。

## 参考資料

- Slurm Accounting: https://slurm.schedmd.com/accounting.html
- Slurm Preemption: https://slurm.schedmd.com/preempt.html
- Multifactor Priority Plugin: https://slurm.schedmd.com/priority_multifactor.html
- sacctmgr: https://slurm.schedmd.com/sacctmgr.html
- slurm.conf: https://slurm.schedmd.com/slurm.conf.html
