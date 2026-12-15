# 個人ストレージの設定

作業用のホームに 80 GiB、長期保存用の `~/data` に 1 TiB のハード上限を設けます。どちらも XFS のユーザークォータで、ファイルシステムごとに本人の UID が所有するファイルを合計します。`~/data` は `/data1/<ログイン名>` へのリンクです。ホーム側にはリンクしか置きません。

5 人が上限まで使うとホームは 400 GiB、データは 5 TiB を使います。上限は容量の予約を伴いません。対象は [Slurm 自動登録](slurm-single-node.md) と同じローカルの対話ユーザー全員で、管理者も含みます。5 人を超えても登録するため、ほかのアカウントの使用量や全体の空きにも注意してください。既存のファイルは移動も削除もしません。

## 1. マウント設定を確認する

以下は apple の構成です。別のサーバーでは実際のマウント元を確認してください。`./setup.sh` はマウント設定の変更、再起動、クォータの有効化を行いません。

```bash
findmnt -M /home
findmnt -M /data1
systemctl cat home.mount data1.mount
command -v xfs_quota
sudo find /home -mindepth 2 -maxdepth 2 -name data -ls
sudo ls -la /data1
```

`xfs_quota` がなければ管理者が `xfsprogs` を導入します。ホームとデータはそれぞれ独立した XFS が必要です。既存の `~/data` や `/data1/<ログイン名>` があれば内容や所有者を確認し、必要なファイルの保管先を決めてください。

## 2. 保守時間に XFS ユーザークォータを有効にする

現在の設定が `noquota` の場合、管理者が次の 2 ファイルを編集します。すでに両方とも `usrquota` で稼働中なら次の節へ進みます。

```bash
sudo cp -an /etc/fstab /root/fstab.before-lab-quota
sudo cp -an /etc/systemd/system/data1.mount /root/data1.mount.before-lab-quota
sudoedit /etc/fstab /etc/systemd/system/data1.mount
```

- `/etc/fstab` の `/home` の行だけ、`xfs defaults 0 1` を `xfs defaults,uquota 0 1` にします。UUID は維持します。`/data1` のコメント行はそのままにします。
- `/etc/systemd/system/data1.mount` の `[Mount]` で `Options=defaults` を `Options=defaults,uquota` にします。

```bash
sudo findmnt --verify --verbose &&
sudo systemd-analyze verify /etc/systemd/system/data1.mount &&
sudo systemctl daemon-reload
sudo /usr/bin/squeue -a
who
```

検証に失敗した場合は設定を修正してから進めます。XFS のクォータ集計はマウント時に開始します。新規投入を止め、実行中のジョブ、Jupyter セッション、Runner などが終了したことと、再接続手段を確認してから保守時間に再起動します。SSH 接続は切れます。

```bash
sudo systemctl reboot
```

再接続後、両方で `usrquota` が表示され、ユーザーの Accounting と Enforcement がともに ON であることを確認します。初回は集計に時間がかかることがあります。

```bash
for path in /home /data1; do
    findmnt -M "$path"
    sudo xfs_quota -x -c 'state -u' -c 'report -uh' "$path"
done
```

## 3. 既存ユーザーに適用し、新規ユーザーを自動登録する

この版のソースを取得し、リポジトリのルートで次を実行します。ダッシュボードの UI も更新します。通常のセットアップが失敗した場合は先にその原因を解決してください。

```bash
sudo bash scripts/build-slurm-web-ui.sh &&
./setup.sh --local &&
sudo /usr/bin/python3 -IB /opt/lab-server/scripts/sync-storage.py --check
```

`--check` は変更予定だけを表示します。上限以上の使用量、別の上限やソフト制限、既存の同名ファイル、所有者や権限の不一致があれば解決して再確認します。内容を確認してから、サービスと監視を一緒に有効にします。

```bash
sudo systemctl enable --now /opt/lab-server/systemd/lab-storage.{service,path}
systemctl is-active lab-storage.path
sudo journalctl -u lab-storage.service -n 30 --no-pager
sudo xfs_quota -x -c 'report -uh' /home
sudo xfs_quota -x -c 'report -uh' /data1
sudo -iu sakurai ls -ld /home/sakurai/data /data1/sakurai
```

`lab-storage.service` は起動時と `/etc/passwd`、`/home` 直下の変更時に実行されます。成功後は監視の `.path` だけが active です。`/data1/<ログイン名>` は本人所有の 0700 で作成し、ホームができた時点で本人権限でリンクを作ります。アカウント削除時にデータや上限は削除しません。古い UID やユーザー名を再利用しないでください。

途中で失敗した場合は、すでに設定済みの上限やディレクトリを維持します。既存の `~/data` が競合しても上限は適用されます。ログを確認し、原因を取り除いた後に `sudo systemctl restart lab-storage.service` で再試行できます。監視と起動時の同期を止めるには `sudo systemctl disable --now lab-storage.path lab-storage.service` を実行します。設定済みのクォータはそのまま残ります。

参考資料は [XFS のマウントオプション](https://man7.org/linux/man-pages/man5/xfs.5.html) と [xfs_quota の操作](https://man7.org/linux/man-pages/man8/xfs_quota.8.html) です。
