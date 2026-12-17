#!/usr/bin/env bash
set -euo pipefail
sinfo -o '%P %G %c %m %D %N'
scontrol show node
sacctmgr show qos format=Name,Priority,Preempt,PreemptMode,Flags,MaxTRESPU%40
sacctmgr show assoc format=Cluster,Account,User,DefaultQOS,QOS
sshare -l
squeue -o '%.12i %.12u %.12T %.12q %.12Q %.12M %R'
