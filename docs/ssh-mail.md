# SSH ログインの資源制限と Slurm のメール通知

`/etc/lab-server/setup.conf` で `ENABLE_SSH`・`SSH_USERS` や `SMTP_HOST`・`SMTP_PORT`・`SMTP_WRAPPER`・`SMTP_SASL` を設定して `./setup.sh` を実行すると、UID 単位の SSH 制限や大学確認済みの Postfix SMTP リレーを適用できます（実行時の確認は基本的に `y/n` のみです）。`SMTP_SASL=yes` を使う場合は、事前に root 所有・`0600` の専用資格ファイル `/etc/postfix/lab-sasl-passwd` に `[host]:port ユーザー名:パスワード` を保存しておきます。手動手順は本文を参照してください。

SSH の資源制限と大学へのメール配送は対象サーバーで検証してください。Slurm の 4 種類の通知は、隔離環境のローカルメールボックスで受信を確認しています。

## 1. 対象環境と前提

- **構成**: 単一 Ubuntu ノードで OpenSSH と MUNGE を利用。新規ホストに SSH サーバーがなければ、VPN からの通信を許可した上で `sudo apt install openssh-server` を実行し、学生アカウントで SSH 接続を確認する。
- **Slurm**: `slurmd` および Slurm ジョブステップが `user.slice` の外（例: `system.slice` 配下）で動作していること
- **適用単位**: 全ユーザー一括（`user-.slice.d` 等）ではなく、**対象学生の UID 単位**（`user-<UID>.slice.d/90-lab.conf`）で手動適用する
  - 管理者アカウントには一括適用しない（管理操作や復旧の阻害を防ぐため）
  - **新規利用者の追加時にも、対象となる学生 UID ごとに同様の個別設定が必要**

---

## 2. SSH ユーザーの systemd リソース・デバイス制限

### 2.1 導入ファイルと試験値

リポジトリの `systemd/ssh-user-limits.conf` を、対象学生の UID に対応するドロップイン `/etc/systemd/system/user-<UID>.slice.d/90-lab.conf` へ手動配置する。

以下の設定値は**利用者 1 人あたりの初期試験値**であり、実運用の負荷や用途に応じて調整が必要である。

```ini
[Slice]
CPUQuota=100%
MemoryMax=2G
MemorySwapMax=0
DevicePolicy=closed
```

- 単なる環境変数（`CUDA_VISIBLE_DEVICES` 等）ではプロセスによる直接オープンを防げないため、GPU 隔離はできない。本設定では `DevicePolicy=closed` により SSH セッション側からのデバイスアクセス自体を制限する。

### 2.2 適用前の前提確認

以下を満たさない場合、制限が効かないか期待通りに動作しない。

1. **OpenSSH / PAM**: `UsePAM yes`（`sshd -T | grep usepam`）および `/etc/pam.d/sshd` 等で `pam_systemd` が有効であること
2. **cgroup v2 と BPF デバイス制限**:
   - unified cgroup v2 が有効であること（`stat -fc %T /sys/fs/cgroup` が `cgroup2fs`）
   - カーネルおよび systemd で BPF ベースのデバイス制御（`DevicePolicy`）が利用可能であること
3. **Slurm の配置**: `slurmd` が `user.slice` の外にあること（`systemctl status slurmd` の `CGroup:` を確認）

### 2.3 適用手順

作業前に**別の管理者 SSH セッションを 1 本以上開いたまま保持**し、ロックアウト時に即座に復旧できるようにする。

```bash
# 対象学生の UID を確認
TARGET_USER="<student_user>"
TARGET_UID="$(id -u "${TARGET_USER}")" || exit 1
[[ "$TARGET_UID" =~ ^[1-9][0-9]*$ ]] || exit 1
DROPIN_DIR="/etc/systemd/system/user-${TARGET_UID}.slice.d"
DROPIN_FILE="${DROPIN_DIR}/90-lab.conf"

# 1. 事前バックアップ（既存ファイルがある場合）
sudo mkdir -p /var/backups/lab-systemd
if [ -f "${DROPIN_FILE}" ]; then
  sudo cp -a "${DROPIN_FILE}" "/var/backups/lab-systemd/user-${TARGET_UID}-90-lab.conf.$(date +%Y%m%d-%H%M%S)"
fi

# 2. 差分確認（既存がない場合は配置予定内容を確認）
sudo diff -u "${DROPIN_FILE}" systemd/ssh-user-limits.conf || true

# 3. 配置と設定再読込
sudo install -d -m 0755 "${DROPIN_DIR}"
sudo install -m 0644 systemd/ssh-user-limits.conf "${DROPIN_FILE}"
sudo systemctl daemon-reload
```

- **反映タイミング**: 新規ログイン（fresh SSH）で反映を確認する。既存の `user-<UID>.slice` が稼働中の場合は、ログイン中の作業を中断しないよう**メンテナンス時に該当ユーザーのセッション終了または slice の再起動（必要に応じてノード再起動）で反映を検証**する。

### 2.4 適用後の確認

1. **fresh SSH 内での cgroup 確認**（対象学生で新規 SSH ログインして実行）:
   ```bash
   cat /proc/self/cgroup
   ```
   `user.slice/user-<UID>.slice/session-*.scope` 配下に所属していることを確認する。

2. **systemd プロパティ確認**:
   ```bash
   systemctl show "user-${TARGET_UID}.slice" \
     -p CPUQuotaPerSecUSec -p MemoryMax -p MemorySwapMax -p DevicePolicy
   ```
   `CPUQuotaPerSecUSec=1s`、`MemoryMax=2147483648`、`MemorySwapMax=0`、`DevicePolicy=closed` 相当が反映されていることを確認する。

3. **Slurm step 内の確認**:
   対象学生の SSH から `srun` を起動し、Slurm ジョブステップが `user-<UID>.slice` の外（Slurm 管理下の cgroup）に入り、SSH 側の制限ではなく Slurm 側の CPU／メモリ上限が適用されることを確認する（詳細は 3 章）。

### 2.5 ロールバック手順

制限により業務・研究に支障が出た場合は、保持しておいた管理セッションから以下で明示的に元へ戻す。

```bash
TARGET_UID="<student_uid>"
DROPIN_DIR="/etc/systemd/system/user-${TARGET_UID}.slice.d"
DROPIN_FILE="${DROPIN_DIR}/90-lab.conf"

# バックアップから戻す場合:
# sudo cp -a "/var/backups/lab-systemd/user-${TARGET_UID}-90-lab.conf.<timestamp>" "${DROPIN_FILE}"

# 新規導入を取り消す場合:
# sudo rm -- "${DROPIN_FILE}"
# 上の復旧方法のどちらか一方を実行する。

sudo systemctl daemon-reload
systemctl show "user-${TARGET_UID}.slice" \
  -p CPUQuotaPerSecUSec -p MemoryMax -p MemorySwapMax -p DevicePolicy
```

既存セッションに制限が残る場合は、メンテナンス時に対象ユーザーのセッション再ログインまたは slice 再起動で解除を確認する。

---

## 3. GPU 隔離の検証

`scripts/check-slurm-gpu-isolation.sh` を**対象学生の SSH セッションから**実行し、以下の 3 ケースで `/dev/nvidia<数字>`（`/dev/nvidia[0-9]+`）の open 可能個数が期待値と一致するかを検査する。

| 検証ケース | `/dev/nvidia<数字>` open 個数の期待値 |
| --- | --- |
| 素の SSH ログイン | `0` |
| CPU-only の Slurm step | `0` |
| GPU=1 の Slurm step | `1` |

```bash
# 対象学生の fresh SSH セッション上で実行
bash scripts/check-slurm-gpu-isolation.sh
```

- **前提**: 検査用ジョブを実行するため、Slurm 上に空き CPU および空き GPU（1 基）が必要。
- **`srun` での cgroup・CPU／メモリ上限確認**: GPU 隔離とあわせ、CPU-only / GPU=1 の各 `srun` ステップ内で cgroup 経路および上限値を確認する。
  ```bash
  srun --cpus-per-task=1 --mem=1G bash -lc '
    cat /proc/self/cgroup
    cg="/sys/fs/cgroup$(awk -F: '\''$1=="0"{print $3}'\'' /proc/self/cgroup)"
    grep Cpus_allowed_list /proc/self/status
    while [[ "$cg" != /sys/fs/cgroup ]]; do
      if [[ -f "$cg/memory.max" ]]; then echo "$cg: $(cat "$cg/memory.max")"; fi
      cg=${cg%/*}
    done
  '
  ```

---

## 4. 別途監査が必要な経路（本設定の対象外）

`user-<UID>.slice` の制限は同じ slice に所属する全プロセスが対象であり、以下の経路・設定は別途監査・制御する必要がある。

- **ディスプレイデバイス**: ローカル GUI セッションや X11 / Wayland / DRM 関連デバイス経由のアクセス
- **`user-<UID>.slice` 外へ抜ける実行経路**: `sudo`、`docker`、`lxd`、`cron`、`at`、systemd の system service 等
- **OpenSSH の転送機能**: `sshd` のポート転送（`AllowTcpForwarding`、`AllowStreamLocalForwarding` 等）
- **Slurm 関連の権限昇格経路**: Slurm ユーザーが権限昇格できる設定（`SlurmUser`、Prolog/Epilog、sudoers、SUID バイナリ、スクリプト配置権限等）

---

## 5. Slurm メール通知（BSD mailx + Postfix）

大学の中継条件が決まるまではローカル配送に限る。新規ホストでは `bsd-mailx` の依存関係で MTA が導入される場合がある。インストール前に既存 MTA を確認し、Postfix を新設するときは「Local only」を選ぶ。`inet_interfaces = loopback-only` は受信側の制限なので、送信先の制限は別途確認する。

Slurm テンプレートでは `CliFilterPlugins=cli_filter/user_defaults` を有効化し、各利用者が `~/.slurm/defaults` に一度設定するだけでジョブの既定メール通知先を利用できるようにします（[利用者向けの設定手順](usage.md#メール通知を一度だけ設定する)）。既存環境へ導入する場合は、`CliFilterPlugins` に設定済みの既存プラグインを残したままカンマ区切りで `cli_filter/user_defaults` を追加し、通常の段階適用と Slurm の再構成を行ってください。Ubuntu 24.04 環境では `dpkg -S "*/cli_filter_user_defaults.so"` を実行することで、同プラグインが `slurm-wlm-basic-plugins` パッケージに含まれていることを確認できます（[Slurm の公式仕様](https://slurm.schedmd.com/cli_filter_plugins.html)）。なお、各個人の `~/.slurm/defaults` は利用者自身が管理する設定ファイルであるため、setup 処理や管理者側で上書きしない運用とします。

動作検証では、実在する複数の Linux ユーザーと Slurm 23.11.4 環境を用い、投入したジョブに対して `scontrol show job ID` を実行して `MailUser` および `MailType` の反映状態を確認します。同一ユーザーであれば SSH 相当の投入と Hub 経由の `sudo -E -u USER sbatch` の双方で同じ設定が適用されること、別ユーザーの設定と混ざらないこと、および未登録のユーザーには通知設定が付与されず通知なしとなることをあわせて確認してください。なお、`~/.slurm/defaults` による個人宛先登録とジョブ属性への反映確認自体は、大学 SMTP との疎通確認とは別の独立した確認項目であるため、実際のメール配送の可否は大学 SMTP 疎通として別途切り分けて確認します。

### 5.1 構成方針と事前確認事項

- **Slurm**: `slurm.conf` の `MailProg=/usr/bin/mail` を想定（**実環境の `slurm.conf` およびデプロイ済み実装と必ず照合すること**）
- **MUA**: BSD `mailx`（`/usr/bin/mail` が BSD `mailx` を指し、Slurm の呼び出し引数 `-s` 等と整合することを確認）
- **MTA**: Postfix はローカルからの受付のみとし、`inet_interfaces = loopback-only` で運用する

大学（情報基盤センター等）へ事前に確認すべき事項:

1. 中継先 SMTP サーバのホスト名（FQDN）およびポート番号
2. TLS 暗号化方式（STARTTLS / SMTPS）とサーバ証明書検証の要件（使用する CA 証明書等）
3. SMTP 認証（SASL）の要否、資格情報の発行・管理ルール
4. 許可される送信元アドレス（`From` / Envelope-From）およびドメイン制約
5. 送信レート上限、利用申請手続き、テスト送信の許可

### 5.2 バックアップと設定方針

変更前に既存設定をバックアップする。

```bash
TS="$(date +%Y%m%d-%H%M%S)"
sudo install -d -m 0700 "/var/backups/lab-mail-${TS}"
sudo cp -a /etc/postfix "/var/backups/lab-mail-${TS}/postfix"
sudo cp -a /etc/slurm/slurm.conf "/var/backups/lab-mail-${TS}/slurm.conf"
```

Postfix 設定の基本方針（大学指定値の確定後に反映）:

1. **ローカル限定**: `inet_interfaces = loopback-only`
2. **中継先と TLS 証明書検証**: 大学指定値に基づき `relayhost` および TLS 証明書検証設定（例: `smtp_tls_security_level = verify` または `secure`、`smtp_tls_CAfile` / `smtp_tls_CApath` 等）を `/etc/postfix/main.cf` に設定する
3. **SASL 認証（大学が要求する場合のみ）**:
   - 確認後、`smtp_sasl_auth_enable = yes` と `smtp_sasl_password_maps`（`./setup.sh` 経由では `hash:/etc/postfix/lab-sasl-passwd`、手動構成の例は `hash:/etc/postfix/sasl_passwd`）を設定する（`postconf -m` で hash 対応を確認）。中継先と同じ `[host]:port` をキーにする。資格情報ファイルを `/etc/postfix` 配下に `root:root`、権限 **`0600`** で作成する
   - **資格情報ファイルおよび生成された DB ファイルは Git にコミット不可**（リポジトリ外で管理する）
   - `postmap` 実行後の対応:
     ```bash
     sudo chown root:root /etc/postfix/sasl_passwd
     sudo chmod 0600 /etc/postfix/sasl_passwd
     sudo postmap hash:/etc/postfix/sasl_passwd
     sudo chown root:root /etc/postfix/sasl_passwd.db
     sudo chmod 0600 /etc/postfix/sasl_passwd.db
     sudo postfix check
     sudo systemctl restart postfix
     ```
     `postmap` 後に生成された `.db` ファイルも `root:root` / `0600` であることを確認する。

### 5.3 ロールバック手順

```bash
BACKUP_DIR="/var/backups/lab-mail-<timestamp>"
# 今回変更したファイルだけを復元する。新規作成した資格情報は参照を外してから回収する。
sudo cp -a "${BACKUP_DIR}/postfix/main.cf" /etc/postfix/main.cf
sudo postfix check
sudo systemctl restart postfix
# slurm.conf を変更していた場合のみ、運用手順に従い slurmctld へ再読込/反映
```

### 5.4 段階的検証と再現手順（大学の許可取得後のみ実施）

1. **段階 1: `mail` コマンド単体の疎通確認**
   ```bash
   printf 'test from %s\n' "$(hostname -f)" | /usr/bin/mail -s '[lab-test] mailx check' "<allowed_recipient>"
   ```
   送信後、キュー滞留とログを確認する。
   ```bash
   mailq
   sudo journalctl -u postfix -n 50 --no-pager
   ```

2. **段階 2: `sbatch` の通知確認（`BEGIN`, `END`, `FAIL`, `REQUEUE`）**
   ```bash
   # BEGIN / END の確認
   sbatch --job-name=mail-ok --mail-user="<allowed_recipient>" --mail-type=BEGIN,END \
     --wrap='sleep 5'

   # FAIL の確認
   sbatch --job-name=mail-fail --mail-user="<allowed_recipient>" --mail-type=FAIL \
     --wrap='exit 1'

   # REQUEUE の確認（投入後、実行中に requeue を発生させる）
   JOB_ID=$(sbatch --parsable --requeue --job-name=mail-requeue \
     --mail-user="<allowed_recipient>" --mail-type=REQUEUE \
     --wrap='sleep 60')
   # RUNNING 遷移後に別コマンドまたは管理操作で再キュー（検証終了後は scancel）
   sudo scontrol requeue "${JOB_ID}"
   scancel "${JOB_ID}"
   ```
   各段階で受信有無とあわせ、`mailq` および `sudo journalctl -u postfix -n 50 --no-pager`（必要に応じて `sudo journalctl -u slurmctld -n 50 --no-pager`）に配送エラー・認証失敗・証明書検証エラーがないことを確認する。

---

## 6. 参考資料（公式ドキュメント）

- `systemd.resource-control`: https://www.freedesktop.org/software/systemd/man/latest/systemd.resource-control.html
- `pam_systemd`: https://www.freedesktop.org/software/systemd/man/latest/pam_systemd.html
- Slurm `sbatch`: https://slurm.schedmd.com/sbatch.html
- Postfix `SASL_README`: https://www.postfix.org/SASL_README.html

自動導入の回の `access/` にある `user-UID.conf` は上書き前のスライス設定で、上書き前がなければ新規作成分のみを取り外して `daemon-reload` と再ログインを行ってください。`access/postfix` は既存時、`access/pre-relay` はパッケージ準備後でリレー設定を書き換える前の退避であり、実メールはユーザーが設定したアドレスでローカルと大学メールの受信を現地確認してください。
