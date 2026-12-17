# 単一ノード Slurm 導入・移行手順

この手順書は、Ubuntu 26.04 (amd64) の単一ノード環境へ SchedMD 版 Slurm 26.11.0 を導入および構成するための資料です。システム全体の概要と他の手順書への案内は [README.md](../README.md) を参照してください。

本番環境での実操作、OS 更新、物理 GPU での動作、学内 VPN 経由の接続については未検証です。実運用へ適用する際は、必ず実機で動作を確認してください。

旧版 23.11 からの自動段階更新および `/opt/slurm` からの自動切替は廃止しました。旧版（コミット `17d2dca`）での更新や切替が途中で中断している場合は、新手順へ進まず、まず旧版の手順とスクリプトで復旧を完了してください。

## 1. 導入の前提と事前準備

対象は Ubuntu 26.04 (amd64) の単一ノードです。Slurm 本体は SchedMD 公式ソースからビルドした 26.11.0 の `.deb` パッケージ 6 個を、管理者が手動で別途準備して事前導入します。Ubuntu 標準リポジトリが提供する Slurm パッケージとは混在させないでください。

事前導入する Slurm パッケージは次の 6 個です。

- `slurm-smd`
- `slurm-smd-client`
- `slurm-smd-slurmd`
- `slurm-smd-slurmctld`
- `slurm-smd-slurmdbd`
- `slurm-smd-slurmrestd`

サーバー本体には、Slurm の稼働と通知に必要な `munge`、`mariadb-server`、`postfix`、`bsd-mailx` などの基本パッケージも導入します。Slurm は `MailProg=/usr/bin/mail` で通知を送ります。各自の [`~/.forward` による転送](usage.md#メール通知を一度だけ設定する)には、Linux ユーザー名宛てのメールを Postfix がローカル配送する必要があります。`postconf mydestination local_transport forward_path` で確認できます。`cli_filter/user_defaults` は `~/.slurm/defaults` を使う場合に必要です。

作業の前に、リポジトリのルートで `bash scripts/check-env.sh` を実行し、OS の版、`slurmd -C` の CPU とメモリ構成、NVIDIA ドライバーと GPU 枚数を確認します。既に Slurm を運用している場合は、`scontrol show node` と `scontrol show config` の出力も控えておきます。

## 2. Slurm 26.11.0 パッケージのビルドと導入

パッケージのビルドは、本番サーバーではなく別の使い捨て Ubuntu 26.04 (amd64) 環境で行うことを推奨します。ビルド用環境へ必要な開発パッケージを導入します。

```bash
sudo apt-get update
sudo apt-get install --no-remove --no-install-recommends \
  curl ca-certificates build-essential fakeroot bash-completion \
  debhelper dh-exec hdf5-helpers libcurl4-openssl-dev libdbus-1-dev \
  libfreeipmi-dev libgtk2.0-dev libhdf5-dev libhttp-parser-dev \
  libhwloc-dev libipmimonitoring-dev libjson-c-dev libjwt-dev \
  liblua5.3-dev liblz4-dev libmariadb-dev libmunge-dev libncurses-dev libnvidia-ml-dev \
  libpam0g-dev libperl-dev libpmix-dev librdkafka-dev libyaml-dev \
  man2html-base po-debconf python3 bzip2 librrd-dev libsystemd-dev
```

次に、ビルダー上の非 root ユーザーで `scripts/build-slurm-packages.sh` を実行します。このスクリプトは SchedMD 公式アーカイブを取得して SHA-256 を検証し、6 個の `.deb` と `SHA256SUMS` を出力先配下の `26.11.0/` へ生成します。並列数は環境変数 `LAB_SLURM_BUILD_JOBS` で変更できます。

```bash
mkdir -p "$HOME/slurm-packages"
bash scripts/build-slurm-packages.sh "$HOME/slurm-packages"
```

生成された `26.11.0/` ディレクトリを `scp` や `rsync` などの安全な経路で本番サーバーへ転送し、配置先でハッシュを検証します。

```bash
cd /path/to/transferred/26.11.0
sha256sum -c SHA256SUMS
```

新規導入では、管理者が `apt-get -s` で依存関係と不要な削除が発生しないことを事前確認したうえで、本体側パッケージと 6 個の `.deb` を導入します。

```bash
sudo apt-get update
sudo apt-get -s install munge mariadb-server postfix bsd-mailx ./*.deb
sudo apt-get install --no-remove munge mariadb-server postfix bsd-mailx ./*.deb
```

既存の `/etc/slurm` がある環境では、パッケージ導入時に既存設定を保持し、上書きや差分が生じていないか導入後に必ず確認してください。

## 3. セットアップスクリプトによる構成と確認

リポジトリ直下で `./setup.sh` を実行します。既定の `MANAGE_SLURM=auto` は `/etc/slurm/slurm.conf` がないか空のときに構成を行います。既存の構成を更新する場合は `MANAGE_SLURM=yes` を指定してください。

スクリプトは次の流れで自動的に構成を進めます。

1. 前提パッケージと `SLURM_CONF` を検証し、`slurm` システムユーザーを確認する。
2. `munge`、`mariadb`、`slurmdbd`、`slurmctld`、`slurmd` の状態と `/etc/slurm` を実行ごとのバックアップ先へ退避する。
3. 設定候補を生成し、既存の `slurm.conf` やローカル `slurmdbd.conf` がある場合は `ClusterName`、`StateSaveLocation`、`SlurmdSpoolDir`、および既存の DB 接続設定を保持する。
4. `scripts/deploy-slurm-config.sh diff` で設定差分を表示し、稼働中クラスタではキューが空であることを確認したうえで適用可否を尋ねる。
5. `munge` と `mariadb` を起動し、既存 DB がある場合はダンプを取得する。新規時は `slurm/accounting.sql` で DB を初期化する。
6. `slurmdbd` を起動し、クラスタ、`background` QoS、アカウント、`slurm/lab-policy.sacctmgr` による QoS ポリシー（`normal` と `background`）の設定コマンドを表示して確認後に適用する。新規 DB では、クラスタと QoS の作成後に `slurmctld` を先に起動し、`gres/gpu` が登録されてから上限を設定する。
7. `slurmctld` と `slurmd` を有効化・起動し、ノード状態が `IDLE`、`ALLOCATED`、`MIXED` のいずれかかつ `gres/gpu=3` で応答することを確認する。

既存の `/etc/slurm` で `Include` を使っている場合や、外部 SlurmDBD、複数パーティション、異なる `SlurmUser` を使用している場合は自動適用を中止します。その場合はバックアップ先に生成された候補ディレクトリを確認し、手動で統合してください。

処理が途中で失敗した場合、スクリプトは設定ファイルとサービス状態の自動ロールバックを試みます。ただし会計 DB は履歴保護のため自動では戻しません。中断時は画面に表示されたバックアップ先の内容を確認してください。

完了後は、次のコマンドで稼働状態と GPU 認識を手動でも確認します。

```bash
scontrol ping
sinfo -Nel
scontrol show node "$(hostname -s)"
sudo slurmd -G
bash scripts/check-slurm.sh
```

### ローカルユーザーの自動登録

`MANAGE_SLURM=auto` または `yes` で `./setup.sh` を実行すると、ローカルの対話ユーザーを Slurm アカウント（`lab-server.toml` の `[slurm].account`、空欄時は `lab`）に自動登録します。適用前に表示されるユーザー一覧を確認してください。初回設定後は Linux 側でアカウントを作るだけで登録されます。

- **再スキャン**　`lab-slurm-users.service` と `lab-slurm-users.path` が有効化され、セットアップ実行時、OS 起動時、および `/etc/passwd` 変更時（`adduser`・`useradd` による作成を含む）に未登録ユーザーを追加します。
- **対象条件**　`/etc/login.defs` の `UID_MIN`〜`UID_MAX`（UID `0`・`65534` を除く）、`/etc/shells` に記載された対話シェル（末尾が `false`・`nologin` 以外、空欄は `/bin/sh` 扱い）、および小文字の安全なユーザー名（`[a-z_][a-z0-9_.-]*`）で、大文字小文字を区別せずユーザー名と UID が `/etc/passwd` 内で一意のアカウントが対象です。UID 範囲と対話シェルの条件に一致すれば、パスワードがロックされたアカウントやサービス用アカウントも対象になり得るため、すべてのサービスアカウントが自動除外される前提にはせず、適用前の一覧を必ず確認してください。
- **挙動と運用上の禁止事項**　追加専用で既存の所属を維持します。Linux ユーザーの削除やシェル変更を行っても Slurm 側の削除や権限剥奪は行わず、Slurm 管理者権限も付与しません。自動登録が有効なまま Slurm の所属だけを削除しても、Linux 側のアカウントが条件を満たしたままだと再スキャン時に再登録されます。また、過去のジョブ帰属や会計履歴を守るため、ユーザー名と UID は削除・離籍後も再利用しないでください（`sacctmgr` で所属を削除しても再利用は安全になりません）。
- **無効化**　`/etc/lab-server/setup.conf` を `MANAGE_SLURM=no` に変更して `./setup.sh` を再実行すると、`lab-slurm-users.path` と `lab-slurm-users.service` を停止・無効化します。既存の Slurm 所属はそのまま維持されます。

有効化後の稼働ログと登録結果は次のコマンドで確認できます。

```bash
systemctl status lab-slurm-users.path lab-slurm-users.service
journalctl -u lab-slurm-users.service -n 50 --no-pager
sacctmgr -nP show assoc format=Cluster,Account,User
```

### GPU 割り当ての確認

`bash scripts/check-slurm-gpu-isolation.sh` は、GPU を要求しない Slurm ジョブと 1 枚要求するジョブで、アクセス可能なデバイス数がそれぞれ 0 枚と 1 枚かを検査します。ログインセッションの制限はセットアップの対象外です。

## 4. Ubuntu 24.04 からの移行準備

本文書では Ubuntu 24.04 から 26.04 への OS アップグレード手順そのものは扱いません。OS 更新を伴う移行では、事前に次の準備と方針を整えてから作業してください。

- OS 更新の前に、サーバー全体の外部バックアップを取得し、十分な保守窓と切り戻しを含む復旧計画を用意する。
- 利用者へ新規ジョブ投入の停止を依頼し、`squeue` で実行中および保留中のジョブが空であることを確認する。
- 既存の会計 DB と `StateSaveLocation` などの state ディレクトリは削除せず保持する。
- Slurm が同じバージョンであっても、Ubuntu 26.04 向けの `.deb` パッケージを 26.04 ビルダーで再構築する。
- Slurm パッケージの更新は、SchedMD 標準手順に従い `slurmdbd` を先に更新する DBD-first の順序で別途手動実施する。
- Slurm-web と Hub の更新および再構成は、Slurm 本体の移行とは切り離して別途実施する。

## 5. 資源配分・FairShare・稼働確認

- GPU ジョブの既定値は JupyterHub と共通です。パーティションの `DefCpuPerGPU` と `DefMemPerGPU`（MiB）を `cpus_per_gpu` と `memory_gib_per_gpu` から生成します。クラスタ全体の `DefMemPerCPU=1024` は CPU のみのジョブ用に維持します。
- 既存環境への反映はキューが空の保守時間に `/etc/lab-server/setup.conf` で `MANAGE_SLURM=yes` を指定して `./setup.sh` を実行します。`scontrol show partition -o` の `JobDefaults` を確認します。待機中の `ReqTRES` では CPU 数が 1 の場合があります。実際の割り当ては開始後に `sacct -X -j ジョブID -o JobID,State,AllocTRES%80` で確認します。
- `reserved_cores=0` は OS 専用コアを 0 とする設定であり、36 コアすべてがジョブへ割り当てられる。OS・SSH・管理サービス用の RAM 予約値は `reserved_memory_mib=8192`。残りで最大プロファイル（既定 96 GiB）を収容できなければ生成を中止する。予約を増やすときは `cpus_per_gpu`・`memory_gib_per_gpu` を併せて見直す。
- `PriorityFlags=MAX_TRES` と重み（CPU=1、メモリ 0.375/GiB、GPU=12）により、ジョブ内で最大の重み付き資源使用時間が FairShare に反映される。
- 起動後は `sinfo`、`squeue`、`sacct`（ジョブ履歴）、`sstat`（実行中ステップ統計）、`sshare`（FairShare）を確認し、`sshd` 経由ログインで未割当 GPU が隔離されていることも確認する。

## 6. background の GPU 上限と割り込み無効化の確認

`normal` の優先度は 100、`background` は 0 です。`PreemptType=preempt/none` により、後から提出したジョブのために実行中のジョブを中断しません。`background` の `MaxTRESPU=gres/gpu=1` はユーザーごとの合計です。別のユーザーや同じ人の `normal` はこの上限に含まれません。ジョブ数や投入数の上限は追加しません。

既存環境では `/etc/lab-server/setup.conf` の `MANAGE_SLURM=yes` を確認し、キューが空の保守時間に `./setup.sh` で設定と会計 DB の両方の差分を承認します。旧 `normal` の割り込み対象から `background` を外し、`background` の `PreemptMode` をクラスタ設定に戻して `NoReserve` を解除します。

```bash
scontrol show config | grep -E 'Preempt(Type|Mode)'
sacctmgr show qos format=Name,Priority,Preempt,PreemptMode,Flags,MaxTRESPU%40
```

3 枚とも空いているときに、同じ一般ユーザーで試験します。1 件目が RUNNING になってから残りを投入します。

```bash
A=$(sbatch --parsable --qos=background -G1 -t 3 --wrap='sleep 90')
squeue -j "$A"
B=$(sbatch --parsable --qos=background -G1 -t 2 --wrap='sleep 10')
C=$(sbatch --parsable --qos=normal -G3 -t 2 --wrap='sleep 10')
squeue -j "$A,$B,$C"
scontrol show job "$A"
```

B は空き GPU があっても待機します。C は GPU を 3 枚使うため A の終了まで待ち、A は `Restarts=0` のまま完了します。終了後に `sacct -X -j "$A,$B,$C" -o JobID,QOS,State,Start,End` で確認します。

## 7. 切り戻しの方針

各回のバックアップ配下にある `slurm-deployment.log`（変更時）の `Configuration backup:` のパスを `scripts/deploy-slurm-config.sh rollback` に渡すと設定 4 つのみを復元でき、元のサービスと state は `slurm-services.txt` や `slurm-state/` 等で確認します。必要時に採取される DB ダンプ `slurm-accounting.sql` の対象は既存 DB で、復元すると履歴が失われ得るため、会計を止めて差分と採取後の履歴を確認してください。

設定ファイルのロールバック、MariaDB の復元、`StateSaveLocation` の復元は分離して扱う。設定だけ戻す場面で DB や state を古いバックアップで上書きすると、移行後に記録された新しい会計履歴やジョブ状態を潰すため、DB と state の復元は対象デーモン停止と記録の扱いを確認したうえで個別に判断する。

## 参考資料

- Slurm Accounting: https://slurm.schedmd.com/accounting.html
- Slurm QoS https://slurm.schedmd.com/qos.html
- Multifactor Priority Plugin: https://slurm.schedmd.com/priority_multifactor.html
- sacctmgr: https://slurm.schedmd.com/sacctmgr.html
- slurm.conf: https://slurm.schedmd.com/slurm.conf.html
