# 研究室計算サーバー利用ガイド

> 表の CPU・メモリは初期値です。実際の割り当て量は JupyterHub の選択画面で確認してください。

## 1. 接続とログイン

- **JupyterHub**: ブラウザから **HTTPS** でアクセスし、各自の **Linux アカウント（PAM 認証）** でログインします。
- **大学 VPN**: 学外から接続する場合は、事前に大学 VPN に接続してください。
- **SSH**: JupyterHub と**同じ Linux アカウント**で SSH ログインし、コード・スクリプトの編集や Slurm 標準コマンドを実行できます。
- **利用状況**: 大学 VPN 内で `https://サーバー名/status/`（旧 `/hub/status/` 以下からも転送されます）を開きます。独立したポータル（`lab-portal.service`）から各自の Linux アカウント（PAM 認証、通常ユーザー・ログインシェルのみ、`root` 不可）でログインするため、専用の閲覧用アカウントは不要です。JupyterHub とは別のログイン・ログアウトとなりセッションは共有しません。ダッシュボードからログアウトするか、8 時間経過、またはサービス再起動でセッションが失効し再ログインが必要になります。Slurm-web の **Jobs** で待機・実行中のジョブを、**Resources** でノードの割り当てを確認できます。閲覧は全員共通で、Job 詳細の「ジョブを操作」から全員が本人所有のジョブをキャンセルでき、待機中（`PENDING`）はジョブ名も変更できます（Hub ジョブ名は保護され、PID 操作はありません）。操作時の確認ページでは現在の利用者の Linux パスワードを再確認します。Linux の `sudo` グループまたは設定済みの TOML `jupyterhub.admin_users` は他のユーザーのジョブにも同じ操作が可能です。CPU・RAM・GPU の割り当てと実使用率・VRAM、ローカルファイルシステムの容量、非回転物理デバイスの取得可能な I/O 稼働時間率（約 1 分ごとにバー表示）や直近 7 日の履歴は **Hardware usage and job history**（`https://サーバー名/status/hardware/`）から開きます。なお、Slurm ジョブの投入・実行には別途 Slurm のユーザー関連付けが必要です。

## 2. JupyterHub の利用

### リソース枠（暫定・調整可）

JupyterHub のサーバーは **`normal`** QoS で起動します。選択可能な枠は暫定値であり、運用に合わせて調整可能です。

| 枠 | GPU | CPU | メモリ |
| :--- | :---: | :---: | :---: |
| 1 GPU | 1 | 12 | 32 GiB |
| 2 GPU | 2 | 24 | 64 GiB |
| 3 GPU | 3 | 36 | 96 GiB |

### ファイルと Python 環境

- 作業ファイルは各自の **ホームディレクトリ（`~`）** に保存します（SSH と共通）。
- Jupyter の標準 Python 環境は **`~/.venvs/jupyter-default`** です。SSH やバッチジョブからも同じ環境を有効化できます。

```bash
source ~/.venvs/jupyter-default/bin/activate
```

### 終了時の注意（重要）

> **GPU が idle（使用率 0%）でも、Jupyter サーバーが起動している間は GPU・CPU・メモリが割当済みになります。**
> ブラウザのタブを閉じただけでは資源は解放されません。利用終了時は必ず JupyterHub の **File → Hub Control Panel → Stop My Server** からサーバーを停止してください。

## 3. QoS・プリエンプション・通知

| QoS | 主な用途 | 挙動 |
| :--- | :--- | :--- |
| `normal` | JupyterHub、対話作業、短時間ジョブ | 高優先。資源が必要になると `background` ジョブをプリエンプト（中断）することがあります。 |
| `background` | 長時間の学習・バッチ処理 | 低優先。`normal`（JupyterHub を含む）のジョブによりプリエンプトされることがあります。 |

- **`--requeue` の挙動**: `--requeue` を付けたジョブは、プリエンプト後にキューへ戻され、資源が空き次第**バッチスクリプトの先頭から再実行**されます。
- **チェックポイント**: 計算途中の状態は自動保存されません。再実行時に途中から再開できるよう、**チェックポイントの保存・復元は利用者本人が実装してください**。

## メール通知を一度だけ設定する

メール通知は大学の SMTP リレー設定後に利用できます。設定を登録していなければ通常は通知されないため、自分の Linux アカウントで次のコマンドを実行して `~/.slurm/defaults` を開き、次の 2 項目を設定してください。同じ項目がある場合はその行を編集し、ほかの設定は残します。`your-name@example.edu` を自分の受信先に置き換えてください。[設定例](../slurm/user-defaults.example)

```bash
mkdir -p ~/.slurm
chmod 700 ~/.slurm
(umask 077; touch ~/.slurm/defaults)
chmod 600 ~/.slurm/defaults
editor ~/.slurm/defaults
```

```text
mail-user=your-name@example.edu
mail-type=END,FAIL
```

一度保存しておけば、以後は SSH からの `sbatch`・`salloc`・`srun` で新しく作る割当にも、同じ Linux ユーザーで `sbatch` する JupyterHub にも自動で適用されます。JupyterHub ではセル単位ではなく、セッションのジョブ単位で通知が届きます。開始や再キューの通知も必要な場合は、`mail-type` に `BEGIN` や `REQUEUE` を追加できます。

今回だけ別のアドレスに送りたいときは、実行時に `--mail-user` を指定します。なお、Slurm 23.11.4（`cli_filter/user_defaults`）では `--mail-type` を指定すると既定イベントへの追加になり、`--mail-type=NONE` を指定しても設定済みイベントは消えません。将来の新規ジョブの通知をオフにしたい場合は、`~/.slurm/defaults` から `mail-type` 行を取り除いてください（投入済みジョブの設定は変わりません）。

## 4. SSH からの Slurm ジョブ実行例

### CPU のみ・短時間の `sbatch` 例

`cpu_short.sh`:

```bash
#!/bin/bash
#SBATCH --job-name=cpu-short
#SBATCH --qos=normal
#SBATCH --cpus-per-task=4
#SBATCH --mem=8G
#SBATCH --time=00:15:00
#SBATCH --output=logs/%x-%j.out

source ~/.venvs/jupyter-default/bin/activate
python -c 'import os; print(os.environ["SLURM_JOB_ID"])'
```

```bash
mkdir -p logs
sbatch cpu_short.sh
```

### GPU/CPU/メモリ指定の `background` バッチ例

`train_bg.sh`:

```bash
#!/bin/bash
#SBATCH --job-name=train-bg
#SBATCH --qos=background
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=12
#SBATCH --mem=32G
#SBATCH --time=24:00:00
#SBATCH --requeue
#SBATCH --open-mode=append
#SBATCH --output=logs/%x-%j.out

source ~/.venvs/jupyter-default/bin/activate
# 再投入時に先頭から実行されるため、チェックポイントがあれば再開する構成にする
python train.py  # train.py 側でチェックポイントを読み書きする
```

```bash
mkdir -p logs
sbatch train_bg.sh
```

### `srun` による対話・単発実行例

```bash
# CPU のみで対話シェルを起動
srun --qos=normal --cpus-per-task=4 --mem=8G --time=00:30:00 --pty bash

# GPU 1 枚を確保してコマンドを単発実行
srun --qos=normal --gres=gpu:1 --cpus-per-task=12 --mem=32G --time=00:30:00 \
  ~/.venvs/jupyter-default/bin/python eval.py
```

## 5. ジョブの確認・監視・キャンセル

| コマンド | 用途 | 実行例 |
| :--- | :--- | :--- |
| `squeue` | 実行中・待機中ジョブの確認 | `squeue -u "$USER"` |
| `sinfo` | パーティション・ノードの空き状況確認 | `sinfo` / `sinfo -N -l` |
| `sacct` | 終了済みを含むジョブ履歴・資源使用量の確認 | `sacct -j <JOBID> --format=JobID,JobName,Partition,State,Elapsed,MaxRSS` |
| `sstat` | 実行中ジョブのリアルタイム資源使用量確認 | `sstat -j <JOBID>.batch --format=JobID,MaxRSS,AveCPU,NTasks` |
| `scancel` | ジョブのキャンセル | `scancel <JOBID>` |

- **`sstat` の batch step 指定**: `sbatch` ジョブ本体を確認するときは、`<JOBID>` ではなく batch step である **`<JOBID>.batch`** を指定します（スクリプト内で `srun` を起動しているステップを見る場合は `<JOBID>.<STEPID>`）。
