# 研究室計算サーバー利用ガイド

> 表の CPU・メモリは初期値です。実際の割り当て量は JupyterHub の選択画面で確認してください。

## 1. 接続とログイン

- **JupyterHub**: ブラウザから **HTTPS** でアクセスし、各自の **Linux アカウント（PAM 認証）** でログインします。
- **大学 VPN**: 学外から接続する場合は、事前に大学 VPN に接続してください。
- **SSH**: JupyterHub と**同じ Linux アカウント**で SSH ログインし、コード・スクリプトの編集や Slurm 標準コマンドを実行できます。

### ダッシュボード（利用状況・ハードウェア監視）

- **アクセスとログイン** 大学 VPN 内で `https://サーバー名/status/`（旧 `/hub/status/` も自動転送）を開き、普段の Linux アカウントとパスワードでログインします（Web 専用パスワードは不要、`root` 不可、8 時間またはログアウトで失効）。
- **確認できる情報** 自分の Jobs・Past Jobs（最大 168 時間）とクラスタ全体の Slurm 割当を確認できます。`https://サーバー名/status/hardware/`（約 1 分更新）では、全体の Slurm 割当に加えて実 CPU・RAM・各 GPU の稼働率/VRAM・SSD 容量と取得可能な稼働率も別々に確認できます。
- **ジョブ操作** 詳細画面から取消や待機中（`PENDING`）ジョブの改名ができ、操作時は自身のパスワードで再認証します（Hub ジョブ名は保護、ジョブ投入には別途 Slurm のユーザー登録が必要）。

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

Ubuntu 26.04 の Python 3.14 へ移行する前は、現在のユーザ仮想環境で導入済みパッケージの一覧を `pip freeze` などで記録し、旧仮想環境を別名で保管しておくと安全である。移行後は新しい Python 3.14 で仮想環境を作り直し、記録した一覧からパッケージを再導入する。既存の仮想環境を誤って壊さないため、`bin/ensure-user-venv` は `~/.venvs/jupyter-default` などの対象パスやシンボリックリンクが既に存在する場合、`pyvenv.cfg` のバージョンとサーバ側 Python のマイナーバージョンを照合する。実行ファイルが欠けている場合やマイナーバージョンが一致しない場合は、リンク切れの状態であっても上書きを行わず警告を出して処理を終了する。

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

自分の Linux アカウントで `~/.slurm/defaults` に宛先と通知のタイミングを設定します。すでに同じ項目がある場合はその行を編集し、ほかの設定は残します。[設定例](../slurm/user-defaults.example)

- サーバー内で受け取る場合は、`mail-user` に自分の Linux ユーザー名を指定します。ローカル配送が有効なら、SSH でログインして `mail` で読めます。
- 大学のメールで受け取る場合は、`your-name@example.edu` を自分のアドレスに置き換えます。サーバー側で[外部への配送](mail.md)が有効になっている必要があります。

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

ジョブ単位で通知先を指定したい場合は、`sbatch --mail-user=student@example.invalid script.sh` のように `--mail-user` オプションを付ける。既定の通知イベントは `slurm/user-defaults.example` などの設定例や各ユーザの設定ファイルで確認でき、`mail-type=END,FAIL` のように定義される。Slurm 26.11 で既定のイベント設定がコマンド指定によってどのように上書きされるかは未検証のため断定できない。通知イベントを確実に制御したい場合は、`--mail-type` を明示的に指定したうえで `scontrol show job` などで実際の反映内容を確認する。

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
