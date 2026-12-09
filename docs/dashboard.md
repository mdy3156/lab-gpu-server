# ダッシュボード運用ガイド（Slurm-web）

通常は `./setup.sh` で Nginx と Slurm-web を選択して構成します。以下の手動手順は、構成確認やカスタム設定を統合する際の参照用です。

従来の独自状態ページ（HTTPS 443 の `/status/`）を置き換え、Rackslab 公式の Slurm-web 4.2.0 をメインダッシュボードとして運用するための管理者向け手順です。

## 対象環境と構成

- 対応環境: Ubuntu 24.04 (amd64)、Ubuntu パッケージ版 Slurm 23.11.4 / `slurmdbd`、Slurm-web 4.2.0、Slurm REST API `/slurm/v0.0.40/`。本番では事前に `sinfo -V` と `dpkg-query` を確認し、より新しい Slurm へ無条件に導入しないこと。
- 入手先と参照資料: Rackslab 公式署名付き deb パッケージ（[Quickstart](https://docs.rackslab.io/slurm-web/v4/install/quickstart.html) / [Policy](https://docs.rackslab.io/slurm-web/v4/conf/policy.html)）。
- URL とポート: Slurm-web v4 の SPA はサイトルートに `config.json`、`assets`、Vue ルーティングを持つため、443 側の JupyterHub（`/`）を維持しつつ `https://<実ホスト名>:8443/` へ分離する。大学 VPN の利用者から同じホストの TCP 8443 に到達できるようファイアウォールを設定し、443 と同じ TLS 証明書を使用する。
- 機能分担: `https://<実ホスト名>:8443/` の Slurm-web がジョブ（待機・実行）、ノード、資源、QoS 等を表示し、同じ 8443 の `/hardware/` が CPU・RAM の実使用量、カード別の GPU 割り当て・使用率・VRAM、直近 7 日間のジョブ履歴を表示する。
- 認証と隔離: 認証済み閲覧用とする。データ API は有効な短命 Bearer トークンを必須とし、トークン発行と UI は Nginx Basic 認証で保護した上で全体を VPN allowlist で制限する。agent と専用の `slurmrestd` は同じ非特権 UID で動き、専用 Unix ソケットで接続する。Slurm は既存の MUNGE 認証を使う。gateway と agent の間は専用ネットワーク名前空間内のループバック、Nginx と gateway の間は Unix ソケットを使う。閲覧専用の policy を適用し、LDAP の追加は不要。

## 事前確認とパッケージ導入

以下のコマンドはリポジトリのルートで実行する。既存環境では `/etc/slurm-web`、Nginx 設定、既存 APT 鍵・ソース、サービスの active/enabled 状態、ユニットリンクを root の `0700` ディレクトリへ退避して差分レビューを行い、既存の `slurmrestd` やサイト設定を無断で停止・上書きしない。

```bash
sinfo -V
dpkg-query -W slurmctld slurmdbd
backup=$(sudo mktemp -d /root/lab-web-backup.XXXXXXXX)
for path in /etc/slurm-web /etc/nginx /etc/apt/sources.list.d/rackslab.sources /usr/share/keyrings/rackslab.gpg; do
  if sudo test -e "$path"; then sudo cp -a "$path" "$backup/"; fi
done
systemctl list-unit-files 'lab-*' 'slurm*' | sudo tee "$backup/units.txt" >/dev/null
systemctl list-units --type=service --state=active | sudo tee "$backup/active.txt" >/dev/null
```

Rackslab の鍵を新規ステージへ取得して主鍵 `2C7C5647ED8480198868C40273BD702ABF0CF2F8` を照合し、`gpg --dearmor` で `/usr/share/keyrings/rackslab.gpg`（`0644`）へ配置する。

```bash
keys=$(mktemp -d)
curl -fsSL https://pkgs.rackslab.io/keyring.asc -o "$keys/keyring.asc"
fingerprints=$(gpg --with-colons --show-keys "$keys/keyring.asc" | awk -F: '$1=="pub"{primary=1} primary && $1=="fpr"{print $10;primary=0}')
test "$fingerprints" = 2C7C5647ED8480198868C40273BD702ABF0CF2F8 &&
  gpg --dearmor -o "$keys/rackslab.gpg" "$keys/keyring.asc" &&
  sudo install -m 0644 "$keys/rackslab.gpg" /usr/share/keyrings/rackslab.gpg &&
  sudo install -m 0644 slurm-web/rackslab.sources /etc/apt/sources.list.d/rackslab.sources
sudo apt update
apt-cache policy slurmrestd slurm-web-agent slurm-web-gateway
SLURM_VER="$(dpkg-query -W -f='${Version}' slurmctld)"
sudo apt-get -s install "slurmrestd=${SLURM_VER}" slurm-web-agent=4.2.0-2.ubuntu2404 slurm-web-gateway=4.2.0-2.ubuntu2404 uwsgi-core uwsgi-plugin-python3 apache2-utils aha sysstat nginx
```

ドライランを確認後、`-s` を外して `sudo apt install` を実行する（`slurmrestd` は稼働中 Slurm と同一バージョン）。新規ホストでは同梱の `slurm-web-gateway.service`・`slurm-web-agent.service`・`slurmrestd.service` を起動せず、下記の専用ユニットのみで提供する。パッケージ追加前後に `systemctl is-enabled`・`is-active` と `ss -ltn` を確認する。既存サービスが稼働中ならポート・権限・他の利用者への影響を調べてから変更する。パッケージ更新時も互換性テストを実施する。

## 設定配置とサービス起動

新規ディレクトリ `/root/lab-web-candidate` を指定して設定を生成する（証明書本体はコピーされない）。`agent.ini` の `cluster` がサイト名と一致することと差分を確認してから配置し、JWT 署名鍵は新規時のみ生成する。

```bash
sudo LAB_SERVER_NAME=gpu.example.edu LAB_SERVER_TLS_CERT=/etc/ssl/certs/lab-server.crt \
  LAB_SERVER_TLS_KEY=/etc/ssl/private/lab-server.key bash scripts/stage-slurm-web.sh /root/lab-web-candidate
```

設定候補は root の端末で既存設定と比較する。ホスト名・証明書・クラスタ名と `/etc/nginx/lab-server.d/status.conf` の既存差分を確認してから配置する。

```bash
sudo install -m0644 /root/lab-web-candidate/{agent.ini,gateway.ini,policy.ini} /etc/slurm-web/
sudo test -s /var/lib/slurm-web/jwt.key || sudo /usr/libexec/slurm-web/slurm-web-gen-jwt-key
```

既存の `/etc/nginx/lab-status-vpn-allow.conf`（実 CIDR の `allow` 行）と `/etc/nginx/lab-status.htpasswd` は既存環境の秘密を保持して再利用する。初回は VPN の実際の送信元ネットワークを管理者が確認し、`/etc/nginx/lab-status-vpn-allow.conf` に `allow CIDR;` の形式で記入する。パスワードファイルの新規作成時のみ `sudo htpasswd -cB /etc/nginx/lab-status.htpasswd student` を使う。利用者の追加・更新には `-B` を使い、ファイルの所有者を `root:www-data`、モードを `0640` とする。本リポジトリの 443 vhost は `/etc/nginx/lab-server.d/*.conf` を include する。既存の vhost を使う場合はこの include を確認し、`nginx/status.conf` を配置し、8443 の追加ポート有効化前に試験する。

```bash
sudo install -m0644 nginx/status.conf /etc/nginx/lab-server.d/status.conf
sudo nginx -t
sudo install -m0644 /root/lab-web-candidate/lab-slurm-web.conf /etc/nginx/conf.d/lab-slurm-web.conf
getent passwd lab-status || sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin lab-status
```

`/opt/lab-server/systemd` にある新規ユニット 3 本（`lab-slurmrestd`、`lab-slurm-web-agent`、`lab-slurm-web-gateway`）と旧補助ユニット（`lab-status.service`、`lab-status.timer`）を絶対パスで link し、必要な順に起動する。上書きセットアップで既に enabled のユニットがある場合は `systemctl restart` を実行する。

```bash
for u in lab-slurmrestd.service lab-slurm-web-agent.service lab-slurm-web-gateway.service lab-status.service lab-status.timer; do
  sudo systemctl link "/opt/lab-server/systemd/$u"
done
sudo systemctl daemon-reload
sudo systemctl enable --now lab-slurmrestd.service
sudo systemctl enable --now lab-slurm-web-agent.service
sudo systemctl enable --now lab-slurm-web-gateway.service
sudo systemctl start lab-status.service
sudo systemctl enable --now lab-status.timer
sudo nginx -t && sudo systemctl reload nginx
```

## 検証・運用と切り戻し

`./setup.sh` が表示するバックアップ配下の `web/run.*/changed` に対象ファイルの絶対パス、`files/` に更新前に存在したファイル、`units` にサービスの元の `active`/`enabled` 状態が保存されます。後から戻すときは `changed` の各ファイルを `files/` の旧版に戻すか今回新規作成したものだけを取り除き、`nginx -t` 確認後に元のサービス状態へ戻してください（Web 段階失敗時は自動で復元を試みますが、パッケージのダウングレードと新しい JWT 鍵の削除は自動化しません）。

Slurm の `PrivateData` を設定している場合は監視ユーザーから見える範囲が異なる。学生の既知のジョブを使って表示範囲を確認する。スモークテストではトークンやパスワードをコンソールへ出力せず、大学 VPN 内の認証済みブラウザから次を確認する。

- `https://<実ホスト名>:8443/`（ジョブ）と `https://<実ホスト名>:8443/hardware/`（実測ページ）が開けること。
- 未認証アクセスが 401 になること、VPN allowlist 外が拒否されること、資格期限切れが機能すること。
- 補助ページは集計に失敗すると非公開になる。`journalctl -u lab-status.service` で確認する。タイマー自体が停止した場合は最後の集計時刻が残る。

切り戻す場合は 443 の `status.conf` を旧版へ復元し、8443 の新 vhost を外して Nginx を再読み込みした後、新規 `lab-` サービス 3 本のみ停止・無効化し、必要に応じて旧サービスと設定を復元する。JWT 署名鍵（`/var/lib/slurm-web/jwt.key`）や Slurm 会計 DB は削除しない。

```bash
# 初回導入で追加した vhost を退避する。以前からあった場合は旧版を復元する。
sudo mv /etc/nginx/conf.d/lab-slurm-web.conf "$backup/disabled-lab-slurm-web.conf"
if sudo test -f "$backup/nginx/conf.d/lab-slurm-web.conf"; then
  sudo cp -a "$backup/nginx/conf.d/lab-slurm-web.conf" /etc/nginx/conf.d/
fi
if sudo test -f "$backup/nginx/lab-server.d/status.conf"; then
  sudo cp -a "$backup/nginx/lab-server.d/status.conf" /etc/nginx/lab-server.d/
else
  sudo mv /etc/nginx/lab-server.d/status.conf "$backup/disabled-status.conf"
fi
sudo nginx -t && sudo systemctl reload nginx
sudo systemctl disable --now lab-slurm-web-gateway.service lab-slurm-web-agent.service lab-slurmrestd.service
```

以前の設定で既に補助タイマーを使っていた場合はそのまま残す。今回新設した場合は切り戻し時に `lab-status.timer` も停止・無効化する。既存の設定・ユニット・有効状態はバックアップの記録に合わせて戻す。

## 検証状況

- 確認済み: Ubuntu 24.04 の隔離環境に署名付きパッケージを導入し、Chromium で学生の待機ジョブ・詳細・Resources・QoS を表示した。補助ページへの遷移とキャンセル済みジョブの履歴、未認証・許可範囲外からのアクセス拒否も確認した。GPU 値には試験データを使用した。
- 未検証: 実 GPU および大学 VPN での動作、本番の systemd による名前空間・ソケット権限の適用。
