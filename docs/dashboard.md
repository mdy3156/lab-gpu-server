# ダッシュボード運用マニュアル

## 概要・構成

Ubuntu 24.04 (amd64) で Slurm 23.11.4 (REST v0.0.40)・Slurm-web 4.2.0・`slurmdbd` を連携します（[公式 Quickstart](https://docs.rackslab.io/slurm-web/v4/install/quickstart.html)）。
既存 JupyterHub 用 Nginx HTTPS (443) の同一ホスト・証明書で `/` を Hub、`/status/` を Slurm-web、`/status/hardware/` をハードウェア監視ページに割り当てます（旧 `/hub/status/` 以下は新 URL へ転送します）。ハードウェアページは約 1 分ごとに更新し、CPU・RAM・GPU の割り当てと実使用率・VRAM、ローカルファイルシステムの容量、非回転物理デバイスの取得可能な I/O 稼働時間率をバー表示するほか、ノードの割り当て詳細・現在のジョブ・直近 7 日のジョブ履歴を掲載します。追加の公開ポートや CIDR 入力は不要です。
Slurm-web gateway はローカル Unix ソケットで動作し、agent と slurmrestd は既存の隔離・MUNGE・閲覧ポリシーを維持します。

## セットアップ

`/etc/lab-server/setup.conf` で `MANAGE_WEB=yes` とし（必要に応じ `MANAGE_SLURM=auto|yes|no`、`MANAGE_HUB=yes|no`、`PORTAL_USERS`、`LAB_SERVER_NAME`・`LAB_SERVER_TLS_CERT`・`LAB_SERVER_TLS_KEY` を設定）、`./setup.sh` を実行します。ホスト名や TLS パスを空にすると既存の Web 設定（`/etc/lab-server/web.conf`）や Nginx vhost の既設定を再利用します。一部ユーザーのみ許可する場合は `PORTAL_USERS` に空白区切りで指定します（既定の Hub ログイン制限がある場合やカスタム認証では指定必須）。JupyterHub は現状のまま維持され、将来 Hub を停止した後は `MANAGE_HUB=no`（既定 `yes`）で Hub を再起動・導入せずに `./setup.sh` を実行できます。実行時の確認は基本的に `y/n` のみで、新規の Web 専用ユーザーや `htpasswd` の設定は不要です。
4.2 公式 Vue ソースをコミット SHA とアーカイブ SHA256 で固定し、非特権ユーザーで `npm ci` を実行し、Vite の `--base=/status/` で画面をビルドします（初回は GitHub/npm 通信が必要）。既存の管理対象 8443 vhost は Nginx の変数定義へ更新し、カスタムファイルは保護します。

## 認証・アクセス制御

学内アクセス制限（既存 443 と大学 VPN/ファイアウォール）と、全員共通の閲覧権限を維持します。

- **認証（独立ポータル `lab-portal.service` による Linux PAM 認証）**: Slurm-web 4.2 自体は標準で LDAP のみ対応しているため、`adduser` 等の通常の Linux アカウント向けに独立した `lab-portal.service` で Linux PAM（`login` の認証・account ポリシーを利用。通常ユーザー・ログインシェルのみ、`root` 不可）を行います。JupyterHub とは別のログイン・ログアウトとなりセッションは共有しません。新規の Web 専用ユーザーや `htpasswd` の設定は不要です（既設の `/etc/nginx/lab-status.htpasswd` はロールバック用に残りますが参照しません）。一部ユーザーのみ許可する場合は `setup.conf` の `PORTAL_USERS` に空白区切りで指定します（既定の Hub ログイン制限がある場合やカスタム認証では指定必須）。Nginx は非公開 Unix ソケットへセッションを照会し、Slurm-web 側には Cookie やパスワードを渡しません。Slurm-web 4 自体の API は共有の閲覧専用のままで、引き続き Slurm-web JWT も検証します。セッションはダッシュボードのログアウト、8 時間経過、またはサービス再起動で失効します。PAM アカウント無効化直後にすべての既存閲覧セッションを失効させたい場合は `sudo systemctl restart lab-portal` を実行してください。

- **ジョブ操作と権限**: 閲覧は全員共通です。ジョブ操作は全員が本人ジョブの取消と待機中ジョブの改名を行え、`sudo` グループまたは TOML の `jupyterhub.admin_users` は全ジョブを操作できます（書き込み時は本人パスワードを再認証します）。 JupyterHub のジョブ名は保護されます。Slurm ジョブの投入・実行には別途 Slurm 側のユーザー関連付けが必要です。

- **allowlist**: `/etc/nginx/lab-status-vpn-allow.conf` があると追加制限として取り込みます。変更後は `./setup.sh` の Web 段階を再実行します。`127.0.0.1/32` のみではサーバー内限定です。許可元を広げる際は既存境界を確認し、管理者が同ファイルを Nginx 設定外へ退避して再実行します。

- **カスタム vhost**: `/etc/nginx/lab-server.d/*.conf` を HTTPS の `location /` 内に読み込みます。Hub の `location /` のみに書いた接続元・認証条件はダッシュボードへも適用するよう確認・統合してください。

Slurm-web 4 は読み取り用の JWT をブラウザの `localStorage` に保存し、Hub および JupyterLab と同一のオリジンを共有する構成となっている。そのため、本構成は同じ研究室内の信頼範囲で運用・利用することを前提とする。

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
sudo apt-get -s install "slurmrestd=${SLURM_VER}" slurm-web-agent=4.2.0-2.ubuntu2404 slurm-web-gateway=4.2.0-2.ubuntu2404 uwsgi-core uwsgi-plugin-python3 sysstat nginx npm python3-pamela python3-tornado
```

ドライランを確認後、`-s` を外して `sudo apt install` を実行する（`slurmrestd` は稼働中 Slurm と同一バージョン）。新規ホストでは同梱の `slurm-web-gateway.service`・`slurm-web-agent.service`・`slurmrestd.service` を起動せず、下記の専用ユニットのみで提供する。パッケージ追加前後に `systemctl is-enabled`・`is-active` と `ss -ltn` を確認する。既存サービスが稼働中ならポート・権限・他の利用者への影響を調べてから変更する。パッケージ更新時も互換性テストを実施する。

## 現地での確認

Slurm の `PrivateData` を設定している場合は監視ユーザーから見える範囲が異なる。学生の既知のジョブを使って表示範囲を確認する。スモークテストではトークンやパスワードをコンソールへ出力せず、大学 VPN 内の認証済みブラウザから次を確認する。

- `https://<実ホスト名>/status/`（ジョブ）と `https://<実ホスト名>/status/hardware/`（実測ページ）が開けること、および旧 `/hub/status/` 以下から転送されること。
- 未認証アクセス、ダッシュボードからのログアウト後、または `sudo systemctl restart lab-portal` 実行後に閲覧できず再ログインが必要になること、`PORTAL_USERS` や旧 allowlist がある場合に範囲外が拒否されること、読み取り API の JWT 検証・資格期限切れが機能すること。
- 補助ページは集計に失敗すると非公開になる。`journalctl -u lab-status.service` で確認する。タイマー自体が停止した場合は最後の集計時刻が残る。

## バックアップと復元

バックアップは `/var/backups/lab-server/<実行>/web/run.*/files` と同じディレクトリの `changed`・`units` に保存され、失敗時は Web 段階の設定とサービス状態を復元します。
手動復元時は `files` から退避済みの同名設定を戻し、`changed` の新規ファイルを確認して外し、`nginx -t` と `reload` を実行します。元から稼働中のサービスを維持し、JWT 鍵と会計 DB は残してください。

## 検証状況

JupyterHub未導入のUbuntu 24.04隔離環境において、Linux PAMによる独立ログイン、既存TLS証明書を再利用したNginx HTTPS配信、および誤パスワードやXSRFトークン不一致時の拒否動作を確認した。Slurm 23.11.4の実ジョブを用いた操作では、学生による自身のジョブの改名・取消、他人のジョブに対する操作拒否、および管理者によるジョブ取消が想定どおり機能した。なお、systemdによるサービス管理およびagentの統計応答はテスト用の代替実装で代用しており、apple本番環境および実GPUでの動作は未検証である。
Ubuntu での独立ポータル（`lab-portal.service`）構成については、次の手順で動作を確認してください。

1. 通常ユーザー（ログインシェルあり）で `/status/` および `/status/hardware/` にログインできること、旧 `/hub/status/` から転送されること、`root` や非許可ユーザー（`PORTAL_USERS` 外・ログインシェルなし）が拒否されることを確認する。
2. JupyterHub とは別セッションとして動作し、ダッシュボードからのログアウトおよび `sudo systemctl restart lab-portal` 実行で既存セッションが失効することを確認する。
3. 本人ジョブの改名・取消と他人ジョブ操作の拒否、`sudo` グループまたは `jupyterhub.admin_users` による全ジョブ操作、および書き込み時の本人パスワード再認証（誤パスワード拒否を含む）を確認する。

なお、以前投稿された画面では `apple` 上の実 GPU 3枚の検出を確認済みですが、新版の本番環境への適用、実機でのジョブ操作および新版での実 GPU/SSD 表示、大学 VPN からの接続については、いずれも今回の検証対象外（未検証）です。
