# ダッシュボード運用ガイド

## アクセス URL と権限

大学 VPN 内で `https://サーバー名/status/`（旧 `/hub/status/` も転送）を開くと、同一ホスト・既存 TLS 証明書の HTTPS 8443 `/status/` へ転送されます。JupyterHub のオリジンと分離するため、8443 には Hub を公開しません。認証には Linux アカウント（PAM、`root` 不可）を使い、普段の Linux パスワードでログインします。

- **一般ユーザー（学生）** 自分の Jobs・Past Jobs（標準では過去 7 日間まで）と、クラスタ全体の Slurm 割当・ノード・パーティションを確認できます。`/status/hardware/`（約 1 分更新）では、全体の Slurm 割当とは別に、実 CPU・RAM・各 GPU の稼働率/VRAM・SSD 容量と取得可能な稼働率も確認できます（個別ジョブ情報は非表示）。
- **管理者** `sudo` グループ所属者と `PORTAL_ADMINS` 指定者が該当し、全員のジョブと履歴を閲覧し、実行中・待機中のジョブを操作できます。
- **ジョブ操作** 詳細画面から取消と `PENDING` ジョブの改名が可能です（Hub ジョブ名は保護）。操作時は操作者自身のパスワードで再認証します。

## 構成とセットアップ

Ubuntu 24.04 (amd64) のネイティブ Slurm 26.11.0 と、Podman 版 Slurm-web 8.0.0 を連携します。新規導入・更新とも、リポジトリ直下で `./setup.sh` を実行してください（`sudo` が必要な段階でスクリプトが自動で昇格します）。パッケージ配置、UI ビルド、systemd ユニット設定は自動で実行されます。

`/etc/lab-server/setup.conf` の主な設定キーは以下のとおりです。

| 設定キー | 内容 |
| --- | --- |
| `MANAGE_SLURM` | `auto` または `yes` |
| `MANAGE_WEB` | `yes` |
| `MANAGE_HUB` | JupyterHub を管理しない場合は `no` |
| `LAB_SERVER_NAME` / `LAB_SERVER_TLS_CERT` / `LAB_SERVER_TLS_KEY` | 空欄時は既存の `/etc/lab-server/web.conf` と Nginx 設定・現在の証明書を維持 |
| `PORTAL_USERS` | ログイン許可ユーザーを空白区切りで指定（制限付き・カスタム Hub 認証からの移行時は必須） |
| `PORTAL_ADMINS` | `sudo` グループ以外に追加する管理者を空白区切りで指定（未定義時のみ既存 TOML の `jupyterhub.admin_users` を継承、空値は追加なし） |
| `PORTAL_VPN_8443_CONFIRMED` | 既定 `no`。ポート 8443 が大学 VPN のみから到達可能とネットワーク管理者に確認できた場合のみ `yes`（推測で設定しない） |

ログインを `sakurai` と `admin-student` の 2 人だけに限定したい場合の設定例です。`admin-student` が Linux の `sudo` グループに所属していれば、`PORTAL_ADMINS` の追加指定は不要です。

```ini
PORTAL_USERS=sakurai admin-student
```

## セッション管理とアカウント運用

PAM ポータル（`lab-portal`）が発行する短期 JWT を Nginx 経由で Slurm-web に渡します。セッションは JupyterHub とは独立しており、ログアウトまたは 8 時間で失効します。

- **アカウント無効化** Linux 側で該当アカウントをロック・無効化します。過去のジョブ帰属を保つため、ログイン名と UID は卒業・離籍後も再利用しないでください。
- **セッション一斉失効** 既存の閲覧セッションを即時切断したい場合は `sudo systemctl restart lab-portal` を実行します。
- **接続元制限** 既存の Nginx VPN ACL を再利用します。ネットワーク側で制限する場合は、ポート 8443 の到達範囲を確認したうえで `PORTAL_VPN_8443_CONFIRMED=yes` を設定します。

## バックアップと復元

Web 関連の退避先は `/var/backups/lab-server/実行時のディレクトリ/web/run.*/`（`files` に旧ファイル、`changed` に変更一覧、`units` にサービス状態）です。導入失敗時は自動復元を試みます。旧版（Slurm-web v4）への切り戻しではアクセスを閉じた状態で復旧してください。旧版では学生にも他の人のジョブが見えます。メンテナンス用設定で Nginx を起動できない場合は HTTPS を停止するため、Hub の入口も一時的に利用できなくなります。修正後に `./setup.sh` を再実行してください。

## 検証状況

検証環境では、実 Slurm 26.11.0・Slurm-web 8.0.0・MariaDB・PAM・Nginx を使い、2 種類の管理者と学生の実ジョブで動作を確認済みです。検証環境では `systemctl` の呼び出しをテスト用の監督プロセスに置き換えました。GPU を含む本番環境全体での動作確認は未完了です。

## 参考資料

- [Slurm-web v8 公式ドキュメント](https://docs.rackslab.io/slurm-web/v8/)
- [SchedMD アップグレードガイド](https://slurm.schedmd.com/upgrades.html)
