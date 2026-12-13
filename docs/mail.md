# Slurm メール通知（BSD mailx + Postfix）

Slurm は `/usr/bin/mail` を呼び出し、Postfix が宛先に配送します。`SMTP_HOST` が空なら `./setup.sh` は Postfix の設定を変更しません。

- **サーバー内で読む場合**　Postfix でローカル配送が有効なら、宛先に Linux ユーザー名を指定して `mail` で読めます。大学の SMTP リレーは不要です。
- **大学のメールアドレスで受け取る場合**　サーバーから外部へ配送できる設定が必要です。すでに配送できる場合は追加設定は不要です。

大学の SMTP リレーを新たに設定する場合は、大学の指定に合わせて `/etc/lab-server/setup.conf` に次の項目を記入し、`./setup.sh` を実行します。

```ini
SMTP_HOST=smtp.example.edu
SMTP_PORT=587
SMTP_WRAPPER=no
SMTP_SASL=no
```

上記は STARTTLS を使う場合の例です。接続直後から TLS を使う場合は `SMTP_WRAPPER=yes` にします。認証が必要なら `SMTP_SASL=yes` にし、`/etc/postfix/lab-sasl-passwd` に `[ホスト名]:ポート ユーザー名:パスワード` を root 所有、モード `0600` で保存します。`postfix`、`bsd-mailx`、`ca-certificates` と、認証を使う場合は `libsasl2-modules` を事前に導入します。反映前の Postfix 設定は今回のバックアップの `mail/postfix/` に保存されます。

新規ホストで中継先が未定の場合は、Postfix の導入時に「Local only」を選びます。`inet_interfaces = loopback-only` は受信側の制限なので、送信先の制限は別途確認してください。

Slurm テンプレートでは `CliFilterPlugins=cli_filter/user_defaults` を有効化し、各利用者が `~/.slurm/defaults` に一度設定するだけでジョブの既定メール通知先を利用できるようにします（[利用者向けの設定手順](usage.md#メール通知を一度だけ設定する)）。既存環境へ導入する場合は、`CliFilterPlugins` に設定済みの既存プラグインを残したままカンマ区切りで `cli_filter/user_defaults` を追加し、通常の段階適用と Slurm の再構成を行ってください。Ubuntu 26.04 環境では `dpkg -S "*/cli_filter_user_defaults.so"` を実行することで、Slurm 26.11.0 の `slurm-smd` パッケージが同プラグインを提供していることを確認できます（[Slurm の公式仕様](https://slurm.schedmd.com/cli_filter_plugins.html)）。なお、各個人の `~/.slurm/defaults` は利用者自身が管理する設定ファイルであるため、setup 処理や管理者側で上書きしない運用とします。

Slurm 26.11.0 のテスト利用者が `~/.slurm/defaults` を一度設定し、次の `sbatch` で `MailUser` および `MailType` が設定されることを確認しました。 本番では、SSH と JupyterHub から投入したジョブの属性と、大学メールでの受信を確認してください。

## 1 構成方針と事前確認事項

- **Slurm**: `slurm.conf` の `MailProg=/usr/bin/mail` を想定（**実環境の `slurm.conf` およびデプロイ済み実装と必ず照合すること**）
- **MUA**: BSD `mailx`（`/usr/bin/mail` が BSD `mailx` を指し、Slurm の呼び出し引数 `-s` 等と整合することを確認）
- **MTA**: Postfix はローカルからの受付のみとし、`inet_interfaces = loopback-only` で運用する

大学（情報基盤センター等）へ事前に確認すべき事項:

1. 中継先 SMTP サーバのホスト名（FQDN）およびポート番号
2. TLS 暗号化方式（STARTTLS / SMTPS）とサーバ証明書検証の要件（使用する CA 証明書等）
3. SMTP 認証（SASL）の要否、資格情報の発行・管理ルール
4. 許可される送信元アドレス（`From` / Envelope-From）およびドメイン制約
5. 送信レート上限、利用申請手続き、テスト送信の許可

## 2 バックアップと設定方針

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

## 3 ロールバック手順

```bash
BACKUP_DIR="/var/backups/lab-mail-<timestamp>"
# 今回変更したファイルだけを復元する。新規作成した資格情報は参照を外してから回収する。
sudo cp -a "${BACKUP_DIR}/postfix/main.cf" /etc/postfix/main.cf
sudo postfix check
sudo systemctl restart postfix
# slurm.conf を変更していた場合のみ、運用手順に従い slurmctld へ再読込/反映
```

## 4 段階的検証と再現手順（大学の許可取得後のみ実施）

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

## 参考資料

- [Slurm sbatch](https://slurm.schedmd.com/sbatch.html)
- [Postfix SASL](https://www.postfix.org/SASL_README.html)
