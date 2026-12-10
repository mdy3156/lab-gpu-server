"""Render the local Slurm and hardware snapshot without browser-side scripts."""
from datetime import datetime, timedelta
from html import escape
import json
from pathlib import Path
import socket
import subprocess

from status_gpus import measurements


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def card(label, percent, detail):
    meter = ""
    value = "取得不可"
    if percent is not None:
        percent = min(100, max(0, percent))
        meter = f'<progress max="100" value="{percent:.2f}" aria-label="{escape(label)}"></progress>'
        value = f"{percent:.1f}%"
    return f'<article><h3>{escape(label)}</h3><strong>{value}</strong>{meter}<small>{escape(detail)}</small></article>'


def amount(value):
    try:
        return float(value.split()[0])
    except (AttributeError, ValueError, IndexError):
        return None


def ssd_usage(rows, devices=Path("/sys/block")):
    for disk in rows:
        dev = disk["disk_device"]
        rotational = devices / dev / "queue/rotational"
        if dev.startswith(("loop", "dm-", "ram", "zram")) or not rotational.is_file():
            continue
        if rotational.read_text().strip() == "0":
            yield dev, float(disk["util"])


def main():
    now = datetime.now().astimezone()
    nodes = run("sinfo", "--Node", "--Format=NodeList:18,StateLong:15,CPUsState:20,Memory:12,AllocMem:12,Gres:24,GresUsed:80")
    node_rows = nodes.splitlines()[1:]
    cpu = run("mpstat", "1", "1")
    sample = next(line.split() for line in cpu.splitlines() if line.startswith("Average:") and line.split()[1] == "all")
    memory = {k: int(v.split()[0]) for k, v in (line.split(":", 1) for line in Path("/proc/meminfo").read_text().splitlines())}
    total, available = memory["MemTotal"], memory["MemAvailable"]
    print('''<!doctype html><html lang="ja"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>計算資源の使用状況</title><style>
*{box-sizing:border-box}body{margin:0 auto;padding:clamp(1rem,4vw,3rem);max-width:78rem;background:#f2f5f7;color:#162938;font:1rem/1.5 Inter,system-ui,sans-serif}
a{color:#135b78}header{border-bottom:2px solid #244f62;padding-bottom:1rem}h1{margin:.4rem 0}h2{margin:1.7rem 0 .6rem}h3{margin:0;font-size:1rem}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(16rem,100%),1fr));gap:.8rem}article,pre{padding:1rem;background:white;border:1px solid #c9d6dc;border-radius:.5rem}
strong{display:block;font:600 1.9rem/1.5 system-ui;font-variant-numeric:tabular-nums}progress{width:100%;height:.75rem;accent-color:#10755d}small{display:block;margin-top:.5rem;overflow-wrap:anywhere}
pre{overflow:auto}summary{cursor:pointer}h2+small{margin-bottom:.6rem}
</style><header><a href="/hub/status/">Slurm-web に戻る</a><h1>計算資源の使用状況</h1>''')
    uptime = timedelta(seconds=int(float(Path("/proc/uptime").read_text().split()[0])))
    print(f'{escape(socket.gethostname())} · {now:%Y-%m-%d %H:%M:%S %Z} · 稼働 {uptime.days}日 {uptime.seconds//3600}時間 · 約1分ごとに更新</header>')
    if len(node_rows) == 1:
        node = node_rows[0].split()
        if len(node) == 7:
            allocated, idle, other, cores = map(int, node[2].split("/"))
            print('<h2>Slurm の割り当て</h2><div class="grid">')
            print(card("CPU 割り当て", 100*allocated/cores if cores else None, f"{allocated} / {cores} CPU · 空き {idle} · その他 {other}"))
            capacity, used = map(int, node[3:5])
            print(card("RAM 割り当て", 100*used/capacity if capacity else None, f"{used:,} / {capacity:,} MiB"))
            print('</div>')
    print('<h2>CPU・RAM の実使用率</h2><div class="grid">')
    print(card("CPU 実行中", 100-float(sample[-1])-float(sample[5])-float(sample[8]), "1秒間の平均 · I/O 待ち・steal を除く"))
    print(card("RAM 使用中", 100*(total-available)/total, f"{(total-available)/2**20:.1f} / {total/2**20:.1f} GiB · 利用可能量から計算"))
    print('</div><h2>GPU</h2><div class="grid">')
    for idx, allocation, minor, gpu in measurements(node_rows):
        status = {"allocated":"割り当て済み","unallocated":"未割り当て","unknown":"割り当て不明"}[allocation]
        model = gpu.findtext("product_name", "不明")
        uuid = gpu.findtext("uuid", "")
        label = f"GPU {idx} · {status}"
        print(card(label, amount(gpu.findtext("utilization/gpu_util")), f"{model} · /dev/nvidia{minor} · {uuid}"))
        used = amount(gpu.findtext("fb_memory_usage/used"))
        size = amount(gpu.findtext("fb_memory_usage/total"))
        print(card(f"GPU {idx} VRAM", 100*used/size if size and used is not None else None,
                   f"{used:,.0f} / {size:,.0f} MiB" if size and used is not None else "容量不明"))
    print('</div><h2>ストレージ</h2><div class="grid">')
    for row in run("df", "-l", "-B1", "--output=source,size,used,pcent,target").splitlines()[1:]:
        device, size, used, percent, mount = row.split(maxsplit=4)
        if mount == "/" or (device.startswith("/dev/") and not device.startswith("/dev/loop")):
            print(card(f"{mount} 容量", amount(percent.rstrip("%")), f"{int(used)/2**30:.1f} / {int(size)/2**30:.1f} GiB · {device}"))
    disks = json.loads(run("iostat", "-dx", "-y", "-o", "JSON", "1", "1"))
    drives = list(ssd_usage(disks["sysstat"]["hosts"][0]["statistics"][-1]["disk"]))
    for dev, util in drives:
        print(card(f"{dev} I/O 稼働率", util, "1秒間に I/O 処理中だった時間の割合"))
    if not drives:
        print("<article><h3>SSD I/O 稼働率</h3><p>この環境では非回転ディスクの計測値を取得できません。</p></article>")
    print("</div>")
    for title, report in (
        ("ノードの割り当て詳細", nodes),
        ("現在のジョブ", run("squeue", "--format=%.16i %.20u %.14T %.12Q %.14q %.15M %.6C")),
        ("直近7日のジョブ履歴", run("sacct", "--allusers", "--allocations",
         "--starttime="+(now-timedelta(days=7)).strftime("%FT%T"),
         "--format=JobID,User%20,State%20,QOS,Elapsed,Start,End,AllocTRES%60")),
    ):
        print(f"<h2>{title}</h2><pre>{escape(report)}</pre>")
    print("</html>")


if __name__ == "__main__":
    main()
