#!/usr/bin/env bash
# Called by the single-node setup wizard with a private per-run backup directory.
set -euo pipefail
umask 077
export LC_ALL=C
die() { echo "$*" >&2; exit 1; }
confirm() {
    local answer
    read -r -p "$1 [y/N] " answer || die "入力がありません。"
    [[ "$answer" == [yY] ]] || die "適用を中止しました。"
}
[[ $# == 2 && $EUID == 0 && -f $1 && -d $2 ]] || die "Usage (root): $0 CONFIG_PATH BACKUP_DIR"
root=$(cd "$(dirname "$0")/.." && pwd)
backup=$(realpath "$2")
[[ $(stat -c %u:%a "$backup") == 0:700 ]] || die "バックアップ先は root 所有の 0700 ディレクトリを指定してください。"
path=$backup
while [[ "$path" != / ]]; do
    [[ $(stat -c %u "$path") == 0 && -z $(find "$path" -maxdepth 0 -perm /022 -print) ]] ||
        die "バックアップ先の親ディレクトリは root のみが変更できる場所を指定してください: $path"
    path=$(dirname "$path")
done
candidate=$backup/slurm-candidate
[[ ! -e "$candidate" ]] || die "今回の実行用の新しいバックアップ先を指定してください。"
exec 8>/run/lab-slurm-setup.lock
flock -x 8
live=/etc/slurm
[[ -z ${SLURM_CONF:-} || ${SLURM_CONF} == "$live/slurm.conf" ]] ||
    die "SLURM_CONF が別のクラスタを指定しています。このサーバーの構成を確認してください。"
pkg=$root/scripts/slurm-packages.sh
[[ -f $backup/slurm-packages/ready ]] || "$pkg" stage "$backup"
if ! "$pkg" ready; then
    # Staging can take a long time. Recheck before the package and DB cutover.
    LAB_SERVER_CONFIG=$1 python3 "$root/scripts/generate-slurm-config-single-node.py" --check-gpus
fi
"$pkg" apply "$backup"
"$pkg" ready || die "期待する Slurm パッケージを確認できません。"
getent passwd slurm >/dev/null || adduser --system --no-create-home --group slurm
deploy=$root/scripts/deploy-slurm-config.sh
units=(munge mariadb slurmdbd slurmctld slurmd)
systemctl show -p Id,LoadState,ActiveState,UnitFileState "${units[@]}" > "$backup/slurm-services.txt" ||
    [[ -s "$backup/slurm-services.txt" ]] || die "systemd のサービス状態を取得できません。"
if [[ -d "$live" ]]; then cp -a "$live" "$backup/etc-slurm"; fi
active() { systemctl is-active --quiet "$1"; }
declare -A originally_active originally_enabled
for unit in "${units[@]}"; do
    originally_active[$unit]=false
    if active "$unit"; then originally_active[$unit]=true; fi
    originally_enabled[$unit]=$(systemctl is-enabled "$unit" 2>/dev/null || :)
    originally_enabled[$unit]=${originally_enabled[$unit]:-not-found}
done
empty_queue() {
    local jobs
    jobs=$(squeue --local --all --noheader -o '%i %u %T') || die "既存キューを取得できません。"
    [[ -z "$jobs" ]] || die "既存ジョブを保護するため移行を見送りました。キューが空いたときに再実行してください。
$jobs"
}
packages=()
required=(munge mariadb-server)
[[ -x /usr/bin/mail ]] || required+=(bsd-mailx)
for package in "${required[@]}"; do
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || :) != installed ]]; then
        packages+=("$package")
    fi
done
if (( ${#packages[@]} )); then
    if active slurmctld; then empty_queue; fi
    echo "追加するパッケージ: ${packages[*]}"
    if [[ ! -x /usr/bin/mail && ! -x /usr/sbin/sendmail ]]; then
        echo "メール配送の初期設定はローカルのみです。"
    fi
    confirm "apt の変更内容を確認して導入しますか?"
    apt-get update
    apt-get -s --no-remove --no-upgrade install "${packages[@]}" > "$backup/slurm-apt-plan"
    if grep -E '^Inst (slurm|libslurm|munge|mariadb|mysql)[^ ]* \[' "$backup/slurm-apt-plan"; then
        die "既存デーモンのパッケージ更新が必要です。メンテナンス時に版の移行を確認してください。"
    fi
    if [[ ! -x /usr/sbin/sendmail ]] && ! dpkg-query -W -f='${db:Status-Status}' postfix 2>/dev/null | grep -qx installed; then
        echo 'postfix postfix/main_mailer_type select Local only' | debconf-set-selections
    fi
    DEBIAN_FRONTEND=noninteractive apt-get -y --no-remove --no-upgrade install "${packages[@]}"
fi
LAB_SERVER_CONFIG=$1 python3 "$root/scripts/generate-slurm-config-single-node.py" "$candidate"
legacy_pending=$("$root/scripts/migrate-prefix-slurm.sh" pending)
if [[ -n $("$pkg" pending) || -n $legacy_pending ]]; then
    # Keep submissions closed while setup deploys and checks Web and Hub.
    sed -i -E '/^PartitionName=/{s/(^|[[:space:]])State=[^[:space:]]+/ /; s/$/ State=INACTIVE/;}' "$candidate/slurm.conf"
fi

# Existing custom databases, state directories and controller identities stay with their site.
conf_value() {
    awk -F= -v key="$2" 'tolower($1) ~ ("^[[:space:]]*" tolower(key) "[[:space:]]*$") {
        sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); print
    }' "$1"
}
cluster=lab-gpu-server
state=/var/lib/slurm/slurmctld
spool=/var/lib/slurm/slurmd
node=$(hostname -s)
if [[ -s "$live/slurm.conf" ]]; then
    cluster=$(conf_value "$live/slurm.conf" ClusterName)
    [[ "$cluster" =~ ^[a-z0-9][a-z0-9_-]{0,39}$ ]] || die "既存 ClusterName を一意に確認できません。$candidate で既存構成と統合してください。"
    state=$(conf_value "$live/slurm.conf" StateSaveLocation)
    spool=$(conf_value "$live/slurm.conf" SlurmdSpoolDir)
    if active slurmctld; then
        scontrol show config > "$backup/slurm-effective.conf"
        state=${state:-$(conf_value "$backup/slurm-effective.conf" StateSaveLocation)}
        spool=${spool:-$(conf_value "$backup/slurm-effective.conf" SlurmdSpoolDir)}
    fi
    [[ "$state" =~ ^/[a-zA-Z0-9_./-]+$ && "$spool" =~ ^/[a-zA-Z0-9_./-]+$ && "$state" != / && "$spool" != / ]] ||
        die "既存 StateSaveLocation/SlurmdSpoolDir を確認し、$candidate と統合してください。"
    sed -i -e "s|^ClusterName=.*|ClusterName=$cluster|" -e "s|^StateSaveLocation=.*|StateSaveLocation=$state|" \
        -e "s|^SlurmdSpoolDir=.*|SlurmdSpoolDir=$spool|" "$candidate/slurm.conf"
    storage_host=$(conf_value "$live/slurm.conf" AccountingStorageHost)
    [[ -z "$storage_host" || "$storage_host" == localhost || "$storage_host" == 127.0.0.1 || "$storage_host" == "$node" ]] ||
        die "外部 SlurmDBD を参照する既存クラスタの会計情報は、自動移行できません。"
    if grep -Eiq '^[[:space:]]*Include[[:space:]=]' "$live/slurm.conf"; then
        die "Include を利用する既存クラスタです。既存のセキュリティ設定・追加パーティションを $candidate と統合してください。"
    fi
    previous_user=$(conf_value "$live/slurm.conf" SlurmUser)
    [[ -z "$previous_user" || "$previous_user" == slurm ]] ||
        die "SlurmUser=$previous_user の所有権を維持するため、候補を手動で統合してください。"
    if active slurmctld; then
        effective=$(< "$backup/slurm-effective.conf")
        runtime_cluster=$(awk '$1=="ClusterName" {print $3}' <<< "$effective")
        runtime_storage=$(awk '$1=="AccountingStorageHost" {print $3}' <<< "$effective")
        [[ -z "$runtime_storage" || "$runtime_storage" == localhost || "$runtime_storage" == 127.0.0.1 || "$runtime_storage" == "$node" || "$runtime_storage" == "(null)" ]] ||
            die "稼働中のクラスタは外部会計を利用しています。$candidate を確認してください。"
        runtime_state=$(awk '$1=="StateSaveLocation" {print $3}' <<< "$effective")
        runtime_nodes=$(scontrol show nodes -o | awk '{print $1}')
        [[ "$runtime_cluster" == "$cluster" && "$runtime_state" == "$state" && "$runtime_nodes" == "NodeName=$node" ]] ||
            die "稼働中のクラスタ名・state・ノード名が単一ノード候補と一致しません。稼働構成を維持し $candidate を確認してください。"
    else
        old_nodes=$(awk 'tolower($1) ~ /^nodename=/ {sub(/^[^=]*=/,"",$1);if(toupper($1)!="DEFAULT")print $1}' "$live/slurm.conf")
        [[ "$old_nodes" == "$node" ]] || die "旧ノード一覧が $node に一致しません。既存の登録を保持し $candidate を確認してください。"
    fi
fi
db=slurm_acct_db
db_transport=(--protocol=socket)
if active slurmdbd && [[ ! -s "$live/slurmdbd.conf" ]]; then
    die "稼働中の slurmdbd の設定が $live にありません。会計デーモンを維持します。"
fi
if [[ -s "$live/slurmdbd.conf" ]]; then
    host=$(conf_value "$live/slurmdbd.conf" StorageHost)
    db=$(conf_value "$live/slurmdbd.conf" StorageLoc)
    db=${db:-slurm_acct_db}
    [[ "$db" =~ ^[a-zA-Z0-9_]+$ && ( -z "$host" || "$host" == localhost || "$host" == 127.0.0.1 ) ]] ||
        die "外部会計 DB はこのウィザードの対象外です。既存の DB 管理者と $candidate を確認してください。"
    if [[ "$host" == 127.0.0.1 ]]; then
        port=$(conf_value "$live/slurmdbd.conf" StoragePort)
        [[ -z "$port" || "$port" =~ ^[0-9]+$ ]] || die "既存 DB の StoragePort を確認してください。"
        db_transport=(--protocol=tcp --host=127.0.0.1 "--port=${port:-3306}")
    fi
    db_host=$(conf_value "$live/slurmdbd.conf" DbdHost)
    [[ "$db_host" == "$node" || "$db_host" == localhost || "$db_host" == "$(hostname -f)" ]] ||
        die "既存 SlurmDBD ホストがローカルノードと一致しません。"
    if active slurmdbd; then
        runtime_db=$(sacctmgr show config | awk '$1=="StorageLoc" {print $3}')
        # SlurmDBD 26.11 redacts the storage database name from sacctmgr.
        if [[ -z $runtime_db ]]; then
            db_user=$(conf_value "$live/slurmdbd.conf" StorageUser)
            [[ $db_user =~ ^[a-zA-Z0-9_]+$ ]] || die "既存 DB ユーザー名を確認してください。"
            connections=$(mariadb "${db_transport[@]}" -BN -e "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE DB='$db' AND USER='$db_user'")
            [[ $connections =~ ^[1-9][0-9]*$ ]] && runtime_db=$db
        fi
        [[ $runtime_db == "$db" ]] || die "稼働中の DB 名が $db と一致しません。既存 slurmdbd の状態を確認してください。"
        clusters=$(sacctmgr -nP show cluster format=Cluster)
        [[ -z "$clusters" || "$clusters" == "$cluster" ]] || die "他クラスタの会計設定を使用しています。DBD を維持します。"
    fi
    install -m 0600 "$live/slurmdbd.conf" "$candidate/slurmdbd.conf"
fi
# Keep the previous scheduler's site settings visible for the operator's decision.
"$deploy" diff "$candidate"
changed=false
for f in slurm.conf slurmdbd.conf gres.conf cgroup.conf; do
    if ! cmp -s "$live/$f" "$candidate/$f"; then changed=true; fi
    if [[ -e "$live/$f" ]]; then
        expected=root:root:644
        if [[ "$f" == slurmdbd.conf ]]; then expected=slurm:slurm:600; fi
        seen=$(stat -c %U:%G:%a "$live/$f")
        if [[ "$seen" != "$expected" ]]; then
            echo "$live/$f 所有者・モード: $seen -> $expected"
            changed=true
        fi
    fi
done
account=$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["slurm"].get("account") or "lab")' "$1")
[[ "$account" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "Slurm アカウント名を確認してください。"
echo "クラスタ=$cluster, 会計 DB=$db, Slurm アカウント=$account, 候補=$candidate, バックアップ=$backup"
echo "Slurm に追加する Linux ユーザー: ${SLURM_USERS:-追加なし}（/etc/lab-server/setup.conf）"
read -r -a users <<< "${SLURM_USERS:-}"
for user in "${users[@]}"; do
    [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*[$]?$ ]] || die "ユーザー名が無効です: $user"
    id "$user" >/dev/null || die "Linux ユーザーが無効です: $user"
done
if $changed; then
    if active slurmctld; then
        empty_queue
    elif active slurmd; then
        die "コントローラ停止中で実行中ジョブを確認できません。既存のワーカーを維持します。"
    fi
    if ! active slurmctld && [[ -e "$state/job_state" ]]; then
        confirm "旧コントローラが停止しています。停止前に既存キューが空だったことを確認しましたか?"
    fi
    confirm "表示した設定差分を適用し、Slurm サービスを起動または再起動しますか?"
fi

# Stop submissions before the final queue check; restore the former partition state on exit.
old_partition='' old_status='' gated=false
target_partition=$(awk '/^PartitionName=/ {sub(/^PartitionName=/,"",$1);print $1}' "$candidate/slurm.conf")
finish() {
    local result=$? snapshot='' jobs safe=true unit
    trap - EXIT HUP INT TERM
    set +e
    if (( result != 0 )); then
        echo "中断しました。サービス状態・候補・バックアップ: $backup" >&2
        if [[ -f "$backup/slurm-deployment.log" ]]; then
            snapshot=$(sed -n 's/^Configuration backup: //p' "$backup/slurm-deployment.log")
        fi
        # After the controller reopened, another user may have submitted a job.
        if active slurmctld && [[ -n "$snapshot" || ${originally_active[slurmctld]} == false ]]; then
            if scontrol update "PartitionName=$target_partition" State=INACTIVE; then
                if ! jobs=$(squeue --local --all --noheader -o %i) || [[ -n "$jobs" ]]; then safe=false; fi
            else
                safe=false
            fi
            if ! $safe; then scontrol update "PartitionName=$target_partition" "State=${old_status:-UP}"; fi
        fi
        if $safe; then
            for unit in slurmd slurmctld slurmdbd mariadb munge; do
                if active "$unit" && { ! "${originally_active[$unit]}" ||
                     [[ -n "$snapshot" && ( "$unit" == slurmctld || "$unit" == slurmd ) ]]; }; then
                    if ! systemctl stop "$unit"; then safe=false; break; fi
                fi
            done
        fi
        if $safe && [[ -n "$snapshot" ]]; then "$deploy" rollback "$snapshot" || safe=false; fi
        if $safe; then
            for unit in "${units[@]}"; do
                if "${originally_active[$unit]}" && ! active "$unit"; then systemctl start "$unit"; fi
                if [[ ${originally_enabled[$unit]} == disabled || ${originally_enabled[$unit]} == not-found ]] &&
                   systemctl is-enabled --quiet "$unit"; then systemctl disable "$unit"; fi
            done
        else
            echo "キューまたはデーモン状態の確認が必要です。設定バックアップ: ${snapshot:-$backup}" >&2
        fi
        if [[ -s "$backup/slurm-changes.sacctmgr" ]]; then
            echo "会計 DB は履歴保護のため維持しました。適用状況は sacctmgr と $backup/slurm-* で確認してください。" >&2
        fi
    fi
    if $gated && active slurmctld; then
        for attempt in {1..10}; do
            if scontrol update "PartitionName=$old_partition" "State=$old_status"; then break; fi
            if (( attempt == 10 )); then echo "パーティション復旧を確認してください: $old_partition=$old_status" >&2; result=1; break; fi
            sleep 1
        done
    fi
    exit "$result"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
if $changed && active slurmctld; then
    partitions=$(scontrol show partition -o)
    old_partition=$(awk '{sub(/^PartitionName=/,"",$1); print $1}' <<< "$partitions")
    old_status=$(awk '{for(i=1;i<=NF;i++) if($i ~ /^State=/){ sub(/^State=/,"",$i);print $i}}' <<< "$partitions")
    [[ "$old_partition" =~ ^[A-Za-z0-9_.-]+$ && "$old_status" =~ ^(UP|DOWN|INACTIVE|DRAIN)$ ]] ||
        die "複数パーティションまたは状態不明のクラスタは手動移行してください。"
    [[ "$target_partition" == "$old_partition" ]] || die "既存パーティション $old_partition を TOML の [slurm].partition に指定してください。"
    printf '%s %s\n' "$old_partition" "$old_status" > "$backup/slurm-partition-state"
    scontrol update "PartitionName=$old_partition" State=INACTIVE
    gated=true
    empty_queue
    systemctl stop slurmctld
fi
if $changed; then
    if active slurmd; then systemctl stop slurmd; fi
    if [[ -d "$state" ]]; then cp -a "$state" "$backup/slurm-state"; fi
    "$deploy" apply "$candidate" "$backup/etc-slurm" | tee "$backup/slurm-deployment.log"
fi

if ! runuser -u slurm -- test -w "$state"; then
    [[ ! -e $state || ( ! -L $state && -d $state && -z $(find "$state" -mindepth 1 -maxdepth 1 -print -quit) ) ]] ||
        die "Slurm cannot write its configured StateSaveLocation: $state"
    install -d -o slurm -g slurm -m 0750 "$state"
fi
[[ -d "$spool" ]] || install -d -m 0755 "$spool"
# Some native packages create an empty root-owned log directory. Existing
# non-writable sites may already provision a writable controller log.
if [[ ! -L /var/log/slurm ]] && ! runuser -u slurm -- test -w /var/log/slurm &&
    [[ ! -e /var/log/slurm || -n $(find /var/log/slurm -maxdepth 0 -type d -empty -print) ]]; then
    install -d -o slurm -g slurm -m 0750 /var/log/slurm
fi
systemctl enable --now munge mariadb
existing_db=$(mariadb "${db_transport[@]}" -BN -e "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$db'")
dbd_config=$candidate/slurmdbd.conf
local_socket=false
if [[ "$db" == slurm_acct_db && $(conf_value "$dbd_config" StorageUser) == slurm &&
      $(conf_value "$dbd_config" StorageHost) == localhost && -z $(conf_value "$dbd_config" StoragePass) ]]; then
    local_socket=true
fi
dump_accounting() {
    mariadb-dump "${db_transport[@]}" --single-transaction --result-file="$backup/slurm-accounting.sql.partial" "$db"
    mv "$backup/slurm-accounting.sql.partial" "$backup/slurm-accounting.sql"
}
if [[ -n "$existing_db" ]] && { $changed || ! active slurmdbd; }; then
    dump_accounting
fi
if [[ -z "$existing_db" ]]; then
    $local_socket || die "既存の会計 DB $db がありません。独自の接続設定を確認してください。"
    mariadb "${db_transport[@]}" < "$root/slurm/accounting.sql"
elif $local_socket && ! runuser -u slurm -- mariadb "${db_transport[@]}" "$db" -e 'SELECT 1' >/dev/null 2>&1; then
    confirm "既存ローカル DB の slurm ユーザーに接続できません。初期化 SQL を再適用しますか?"
    mariadb "${db_transport[@]}" < "$root/slurm/accounting.sql"
fi
if $local_socket; then
    runuser -u slurm -- mariadb "${db_transport[@]}" "$db" -e 'SELECT 1' >/dev/null ||
        die "ローカル DB ユーザー slurm の認証方式と権限を確認してください。"
fi
systemctl enable --now slurmdbd
for attempt in {1..30}; do
    if sacctmgr -nP show cluster format=Cluster > "$backup/slurm-clusters" 2>"$backup/slurmdbd-connect.log"; then break; fi
    (( attempt < 30 )) || die "slurmdbd に接続できません。journalctl -u slurmdbd を確認してください。"
    sleep 1
done
if awk -v cluster="$cluster" 'NF && $0!=cluster {found=1} END{exit !found}' "$backup/slurm-clusters"; then
    die "会計 DB を他クラスタと共有しています。グローバル QoS の変更は DB 管理者と確認してください。"
fi
sacctmgr -nP show assoc format=Cluster,Account,User,QOS,DefaultQOS > "$backup/slurm-assoc"
sacctmgr -nP show qos format=Name,Priority,Flags,Preempt,PreemptMode > "$backup/slurm-qos"
# Capture the intended changes before mutating the database. Existing user defaults stay intact.
commands=$backup/slurm-changes.sacctmgr
touch "$commands"
if ! grep -qxF "$cluster" "$backup/slurm-clusters"; then echo "add cluster $cluster" >> "$commands"; fi
if ! grep -q '^background|' "$backup/slurm-qos"; then echo "add qos background" >> "$commands"; fi
if ! awk -F'|' -v c="$cluster" -v a="$account" '$1==c && $2==a && $3=="" {found=1} END {exit !found}' "$backup/slurm-assoc"; then
    echo "add account $account Cluster=$cluster Organization=lab Description=lab" >> "$commands"
fi
if ! awk -F'|' '$1=="normal" && $2==100 && $4 ~ /(^|,)background(,|$)/ {n=1}
                  $1=="background" && $2==0 && tolower($3) ~ /noreserve/ && tolower($5)=="requeue" {b=1}
                  END {exit !(n && b)}' "$backup/slurm-qos" ||
   ! awk -F'|' -v c="$cluster" -v a="$account" '$1==c && $2==a && $3=="" && ($4=="background,normal" || $4=="normal,background") && $5=="normal" {ok=1} END {exit !ok}' "$backup/slurm-assoc"; then
    sed -e "s/Cluster=lab-gpu-server/Cluster=$cluster/g" -e "s/name=lab Cluster/name=$account Cluster/" "$root/slurm/lab-policy.sacctmgr" >> "$commands"
fi
if [[ -s "$commands" ]] && active slurmctld; then empty_queue; fi
for user in "${users[@]}"; do
    if ! awk -F'|' -v c="$cluster" -v a="$account" -v u="$user" '$1==c && $2==a && $3==u {ok=1} END {exit !ok}' "$backup/slurm-assoc" &&
       ! grep -qxF "add user $user Cluster=$cluster Account=$account" "$commands"; then
        echo "add user $user Cluster=$cluster Account=$account" >> "$commands"
    fi
done
if [[ -s "$commands" ]]; then
    cat "$commands"
    confirm "上記の Slurm 会計・ユーザー登録の変更を適用しますか?"
    if [[ -n "$existing_db" && ! -f "$backup/slurm-accounting.sql" ]]; then
        dump_accounting
    fi
    if [[ -n $("$pkg" pending) ]]; then
        # Until Web also succeeds the accounting rollback must discard no new accepted writes.
        install -m0600 "$commands" "$backup/slurm-accounting-pending"
    else
        sacctmgr -i < "$commands"
    fi
fi
systemctl enable --now slurmctld slurmd
for attempt in {1..30}; do
    if registration=$(scontrol show node "$node" -o) &&
        [[ "$registration" =~ [[:space:]]State=(IDLE|ALLOCATED|MIXED)([[:space:]]|$) &&
           "$registration" =~ [,=]gres/gpu=3([,[:space:]]|$) ]] &&
        ping=$(scontrol ping) && [[ $ping == *' is UP'* ]]; then
        printf '%s\n' "$ping"
        sinfo -Nel
        if [[ -n $legacy_pending ]]; then touch "$legacy_pending/legacy-slurm/new-core-ready"; fi
        exit 0
    fi
    (( attempt < 30 )) || die "ノードが GPU 3 枚で利用可能になりません。状態・Reason と journalctl -u slurmd を確認してください: $registration"
    sleep 1
done
