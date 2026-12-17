# 研究室計算サーバー利用ガイド

> 表の CPU・メモリは初期値です。実際の割り当て量は JupyterHub の選択画面で確認してください。

## 1. 接続とログイン

- **JupyterHub**: ブラウザから **HTTPS** でアクセスし、各自の **Linux アカウント（PAM 認証）** でログインします。
- **大学 VPN**: 学外から接続する場合は、事前に大学 VPN に接続してください。
- **SSH**: JupyterHub と**同じ Linux アカウント**で SSH ログインし、コード・スクリプトの編集や Slurm 標準コマンドを実行できます。

### ダッシュボード（利用状況・ハードウェア監視）

- **アクセスとログイン** 大学 VPN 内で `https://サーバー名/status/`（旧 `/hub/status/` も自動転送）を開き、普段の Linux アカウントとパスワードでログインします（Web 専用パスワードは不要、`root` 不可、8 時間またはログアウトで失効）。
- **ダッシュボード** Slurm の空きリソースと CPU・RAM・各 GPU の使用状況が約 1 分ごとに更新されます。ストレージは本人の使用量と個人上限だけを約 5 分ごとに表示します。クォータを取得できない場合は、ホーム内の本人所有分のみ集計します。
- **ジョブの閲覧** Jobs と Past Jobs（最大 168 時間）では全員のジョブと詳細を確認できます。ジョブ名に秘密情報を含めないでください。
- **ジョブの停止** Jobs で対象行の「停止」を押し、ジョブ名と所有者を確認して自分の Linux パスワードを入力します。一般ユーザーは本人分、管理者は全員分を停止できます。配列の場合は対象のタスク番号を指定します。詳細画面では待機中のジョブを改名できます（Hub ジョブを除く）。

## 2. JupyterHub の利用

### リソース枠（暫定・調整可）

JupyterHub のサーバーは **`normal`** QoS で起動します。選択可能な枠は暫定値であり、運用に合わせて調整可能です。

| 枠 | GPU | CPU | メモリ |
| :--- | :---: | :---: | :---: |
| 1 GPU | 1 | 12 | 32 GiB |
| 2 GPU | 2 | 24 | 64 GiB |
| 3 GPU | 3 | 36 | 96 GiB |

### ファイルと Python 環境

- コードや仮想環境はホーム（`~`、上限 80 GiB）に、保存するデータセットや実験結果は `~/data`（上限 1 TiB）に置きます。SSH と JupyterHub で共通です。
- `~/data` は別の SSD の `/data1/<ログイン名>` へのリンクです。リンクが見つからない場合はホーム側に同名のディレクトリを作らず、管理者に連絡してください。大切なデータは別途バックアップしてください。
- Jupyter の標準 Python 環境は **`~/.venvs/jupyter-default`** です。SSH やバッチジョブからも同じ環境を有効化できます。

```bash
source ~/.venvs/jupyter-default/bin/activate
```

Ubuntu 26.04 の Python 3.14 へ移行する前は、現在のユーザ仮想環境で導入済みパッケージの一覧を `pip freeze` などで記録し、旧仮想環境を別名で保管しておくと安全である。移行後は新しい Python 3.14 で仮想環境を作り直し、記録した一覧からパッケージを再導入する。既存の仮想環境を誤って壊さないため、`bin/ensure-user-venv` は `~/.venvs/jupyter-default` などの対象パスやシンボリックリンクが既に存在する場合、`pyvenv.cfg` のバージョンとサーバ側 Python のマイナーバージョンを照合する。実行ファイルが欠けている場合やマイナーバージョンが一致しない場合は、リンク切れの状態であっても上書きを行わず警告を出して処理を終了する。

### 終了時の注意（重要）

> **GPU が idle（使用率 0%）でも、Jupyter サーバーが起動している間は GPU・CPU・メモリが割当済みになります。**
> ブラウザのタブを閉じただけでは資源は解放されません。利用終了時は必ず JupyterHub の **File → Hub Control Panel → Stop My Server** からサーバーを停止してください。

## 3. QoS・通知

| QoS | 主な用途 | 挙動 |
| :--- | :--- | :--- |
| `normal` | JupyterHub、通常の実験 | 既定。待機中の優先度が高く、実行中の `background` は中断しません。 |
| `background` | 自動実験・バッチ処理 | 低優先。ユーザーごとに同時に使える GPU は合計 1 枚です。次の GPU ジョブは待機します。 |

障害などで再実行するときに備え、途中から再開したい実験ではプログラム側でチェックポイントを保存してください。

## メール通知を一度だけ設定する

**終了メールを受け取るかは実行ごとに選びます。** `runmail` は実行した Linux ユーザー宛てに、Slurm は既定でジョブを投入した Linux ユーザー宛てに通知します。大学のメールで受け取るには、SSH または JupyterLab のターミナルで自分の転送先を一度だけ設定します。`sudo` は不要です。

**注意**　[Postfix の転送設定](https://www.postfix.org/local.8.html)は、Slurm 以外の自分宛てのローカルメールにも適用されます。Slurm の通知だけを転送する場合は `~/.forward` を作らず、`~/.slurm/defaults` に `mail-user=your-name@example.edu` だけを設定してください。

```bash
nano ~/.forward
chmod 600 ~/.forward
```

新規作成なら、自分のメールアドレスを 1 行だけ書いて保存します。既存の転送設定がある場合は内容を確認してから編集してください。

```text
your-name@example.edu
```

以前の設定から移行する場合は、`~/.slurm/defaults` にある `mail-user`（宛先の上書き）と `mail-type`（全ジョブへの通知指定）を確認し、不要な行だけを削除してください。

### ターミナルで実行したコマンドの終了を通知する

SSH や JupyterLab のターミナルで、通知が必要なコマンドの先頭に `runmail` を付けます。JupyterLab で直接起動したプログラムは、そのセッションで確保した CPU・メモリ・GPU を使います。

```bash
runmail sleep 10             # 10 秒後に通知を試す
runmail python train.py
runmail uv run train.py --epochs 10
runmail bash experiment.sh
runmail bash -o pipefail -c 'python train.py 2>&1 | tee train.log'
```

成功・失敗のどちらでも終了時に 1 通送ります。メールにはホスト名、実行コマンドの名前、終了コード、経過秒数が入ります。引数や出力は送りません。元のコマンドの標準入出力と終了コードは維持します。メールを送信できない場合は端末に警告が出ます。送信後の配送状況は `mailq` で確認できます。

- パイプや `&&` でつないだ処理全体を待つには、最後の例のようにシェルでまとめます。`pipefail` を付けると途中の失敗も終了コードに反映されます。
- `runmail` が待つのは直接起動したコマンドの終了までです。`runmail sbatch train.sh` は投入時点で通知します。Slurm ジョブが終わったときの通知には `sbm` を使います。
- セッションの強制終了などで `runmail` 自体が停止すると、メールが届かないことがあります。`~/.slurm/defaults` の宛先設定は `runmail` には適用されません。

### ジョブごとに終了メールを選ぶ

```bash
sbatch train.sh  # 通知なし
sbm train.sh     # 終了時にメールを受け取る
```

`sbm` は研究室のセットアップで導入する `sbatch --mail-type=END` の短縮コマンドです。`sbm --gres=gpu:1 train.sh` のように、普段のオプションをそのまま使えます。キャンセルによる終了でもメールが届くことがあります。

この 2 つのコマンドで通知を切り替える場合は、ジョブスクリプト内の `#SBATCH --mail-type` を外してください。

JupyterHub では GPU 枚数を選ぶ画面で「このセッションの終了時にメールを受け取る」にチェックを入れます。初期状態はオフです。通知の単位は Jupyter サーバーのセッションです。セルの実行が終わった時点やブラウザを閉じた時点では届きません。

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

### GPU の枚数でジョブを提出する

`-G1` は `--gpus=1` の略です。研究室の GPU 設定を適用すると、CPU とメモリの既定値は JupyterHub と同じになります。

| 指定 | GPU | CPU | メインメモリ |
|---|---:|---:|---:|
| `-G1` | 1 枚 | 12 コア | 32 GiB |
| `-G2` | 2 枚 | 24 コア | 64 GiB |
| `-G3` | 3 枚 | 36 コア | 96 GiB |

```bash
sbatch -G1 --wrap="uv run example.py"
sbm -G2 --wrap="uv run example.py"  # 終了メールあり
```

必要に応じて `--cpus-per-task` や `--mem` で変更できます。複数の GPU を使うにはプログラム側も対応している必要があります。

`-G` だけで提出すると、`SLURM_CPUS_PER_TASK` は未設定の場合があります。apple でジョブに割り当てられた CPU 数は `SLURM_CPUS_ON_NODE` で確認できます。

### GPU/CPU/メモリ指定の `background` バッチ例

`train_bg.sh`:

```bash
#!/bin/bash
#SBATCH --job-name=train-bg
#SBATCH --qos=background
#SBATCH -G1
#SBATCH --time=24:00:00
#SBATCH --open-mode=append
#SBATCH --output=logs/%x-%j.out

source ~/.venvs/jupyter-default/bin/activate
python train.py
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
