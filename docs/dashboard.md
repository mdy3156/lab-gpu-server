# ダッシュボード運用マニュアル

## 概要・構成

Ubuntu 24.04 (amd64) で Slurm 23.11.4 (REST v0.0.40)・Slurm-web 4.2.0・`slurmdbd` を連携します（[公式 Quickstart](https://docs.rackslab.io/slurm-web/v4/install/quickstart.html)）。
既存 JupyterHub 用 Nginx HTTPS (443) の同一ホスト・証明書で `/` を Hub、`/hub/status/` を Slurm-web、`/hub/status/hardware/` をハードウェア監視ページに割り当てます（旧 `/status/` 以下は新 URL へ転送します）。ハードウェアページは約 1 分ごとに更新し、CPU・RAM・GPU の割り当てと実使用率・VRAM、ローカルファイルシステムの容量、非回転物理デバイスの取得可能な I/O 稼働時間率をバー表示するほか、ノードの割り当て詳細・現在のジョブ・直近 7 日のジョブ履歴を掲載します。追加の公開ポートや CIDR 入力は不要です。
Slurm-web gateway はローカル Unix ソケットで動作し、agent と slurmrestd は既存の隔離・MUNGE・閲覧ポリシーを維持します。

## セットアップ

`/etc/lab-server/setup.conf` で `MANAGE_WEB=yes` とし（必要に応じ `MANAGE_SLURM=auto|yes|no` や `LAB_SERVER_NAME`・`LAB_SERVER_TLS_CERT`・`LAB_SERVER_TLS_KEY` を設定）、`./setup.sh` を実行します。ホスト名や TLS パスを空にすると既存の Web 設定（`/etc/lab-server/web.conf`）や Nginx vhost の既設定を再利用します。実行時の確認は基本的に `y/n` のみで、新規の Web 専用ユーザーや `htpasswd` の設定は不要です。
4.2 公式 Vue ソースをコミット SHA とアーカイブ SHA256 で固定し、非特権ユーザーで `npm ci` を実行し、Vite の `--base=/hub/status/` で画面をビルドします（初回は GitHub/npm 通信が必要）。既存の管理対象 8443 vhost は Nginx の変数定義へ更新し、カスタムファイルは保護します。

## 認証・アクセス制御

学内アクセス制限（既存 443 と大学 VPN/ファイアウォール）と、全員共通の閲覧権限を維持します。

- **認証（JupyterHub セッション共有）**: JupyterHub に許可された Linux/PAM ユーザーが既存の Hub ログイン画面とセッションを共有します。新規の Web 専用ユーザーや `htpasswd` の設定は不要です（既設の `/etc/nginx/lab-status.htpasswd` はロールバック用に残りますが参照しません）。Nginx は Hub の標準 `/hub/api/user` にセッションを照会し、Slurm-web 側には Hub の Cookie やパスワードを渡しません。Slurm-web 4 自体の API は共有の閲覧専用のままで、引き続き Slurm-web JWT も検証します。

- **ジョブ操作と権限**: 閲覧は全員共通です。書込み操作は Slurm-web API ではなく、Hub の保護された確認ページからのみ行います。管理者だけの例外ではなく全員について、Job 詳細の「ジョブを操作」から本人所有のジョブをキャンセルでき、待機中（`PENDING`）のジョブはジョブ名も変更できます（Hub ジョブ名は保護され、PID 操作はありません）。確認ページでは現在の利用者の Linux パスワード（PAM）を再確認します。Linux の `sudo` グループ所属者、または設定済みの Hub `admin_users` は他のユーザーのジョブにも同じ操作を行えます（ユーザー名だけで管理者扱いはしません）。JupyterHub からログアウトすると、Web ダッシュボード・操作ページともに再ログインが必要になります。なお、Slurm ジョブの投入・実行には別途 Slurm 側のユーザー関連付けが必要です。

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
sudo apt-get -s install "slurmrestd=${SLURM_VER}" slurm-web-agent=4.2.0-2.ubuntu2404 slurm-web-gateway=4.2.0-2.ubuntu2404 uwsgi-core uwsgi-plugin-python3 sysstat nginx npm
```

ドライランを確認後、`-s` を外して `sudo apt install` を実行する（`slurmrestd` は稼働中 Slurm と同一バージョン）。新規ホストでは同梱の `slurm-web-gateway.service`・`slurm-web-agent.service`・`slurmrestd.service` を起動せず、下記の専用ユニットのみで提供する。パッケージ追加前後に `systemctl is-enabled`・`is-active` と `ss -ltn` を確認する。既存サービスが稼働中ならポート・権限・他の利用者への影響を調べてから変更する。パッケージ更新時も互換性テストを実施する。

## 現地での確認

Slurm の `PrivateData` を設定している場合は監視ユーザーから見える範囲が異なる。学生の既知のジョブを使って表示範囲を確認する。スモークテストではトークンやパスワードをコンソールへ出力せず、大学 VPN 内の認証済みブラウザから次を確認する。

- `https://<実ホスト名>/hub/status/`（ジョブ）と `https://<実ホスト名>/hub/status/hardware/`（実測ページ）が開けること、および旧 `/status/` 以下から転送されること。
- 未認証アクセス（または Hub ログアウト後）に閲覧できず再ログインが必要になること、旧 allowlist がある場合にその範囲外が拒否されること、読み取り API の JWT 検証・資格期限切れが機能すること。
- 補助ページは集計に失敗すると非公開になる。`journalctl -u lab-status.service` で確認する。タイマー自体が停止した場合は最後の集計時刻が残る。

## バックアップと復元

バックアップは `/var/backups/lab-server/<実行>/web/run.*/files` と同じディレクトリの `changed`・`units` に保存され、失敗時は Web 段階の設定とサービス状態を復元します。
手動復元時は `files` から退避済みの同名設定を戻し、`changed` の新規ファイルを確認して外し、`nginx -t` と `reload` を実行します。元から稼働中のサービスを維持し、JWT 鍵と会計 DB は残してください。

## 検証状況

今回の検証は、Ubuntu 24.04 の隔離環境に実物の JupyterHub/PAM、Nginx、Slurm 23.11.4 を構築して実施しました。保留状態のテストジョブを用いて、学生による自身のジョブの名前変更およびキャンセル、他人のジョブ操作の拒否、`sudo` グループの管理者による他人のジョブのキャンセルを確認しています。あわせて、誤パスワードおよび XSRF 不一致の拒否、JupyterHub ログアウト後の再ログイン、既存 TLS の再利用も確認しました。ハードウェア表示については GPU 模擬データおよび CPU/RAM・ストレージ指標を用いて検証し、Chromium の幅 390px 表示で横あふれが発生しないことも確認しています。

なお、以前投稿された画面では `apple` 上の実 GPU 3枚の検出を確認済みですが、新版の本番環境への適用、実機でのジョブ操作および新版での実 GPU/SSD 表示、大学 VPN からの接続については、いずれも今回の検証対象外（未検証）です。
