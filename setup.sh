#!/usr/bin/env bash
set -euo pipefail
usage() {
  echo '使い方: ./setup.sh [--local]'
  echo 'main の最新版を取得し、管理者権限で新規セットアップまたは更新を行います。'
  echo '--local は Git を更新せず、作業コピーのコードを使います。'
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  ''|--local) ;;
  *) usage >&2; exit 2 ;;
esac
(( $# <= 1 )) || { usage >&2; exit 2; }
src=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
git_cmd=(git)
if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && $SUDO_USER != root && ! -O $src/.git ]]; then
  git_cmd=(sudo -H -u "$SUDO_USER" -- git)
fi
if [[ ${1:-} != --local ]]; then
  if [[ $src == /opt/lab-server ]]; then
    src=$(mktemp -d)
    trap 'rm -rf -- "$src"' EXIT
    git clone --depth=1 --branch main https://github.com/mdy3156/lab-gpu-server.git "$src"
  elif [[ -e "$src/.git" ]]; then
    repo_git=("${git_cmd[@]}" -C "$src")
    branch=$("${repo_git[@]}" branch --show-current)
    if [[ -n $branch && $branch != main ]] || [[ -n $("${repo_git[@]}" status --porcelain) ]]; then
      echo '作業中の変更・別ブランチがあります。保存して main でやり直すか、手元の版を使う場合は --local を指定してください。' >&2
      exit 1
    fi
    "${repo_git[@]}" fetch origin refs/heads/main
    "${repo_git[@]}" merge-base --is-ancestor HEAD FETCH_HEAD || {
      echo 'ローカル履歴が origin/main と分岐しています。自動更新を中止します。' >&2
      exit 1
    }
    "${repo_git[@]}" merge --ff-only FETCH_HEAD
    # Run the reviewed revision even if another admin updates this checkout during setup.
    stage=$(mktemp -d)
    trap 'rm -rf -- "$stage"' EXIT
    "${repo_git[@]}" archive HEAD | tar -xf - -C "$stage"
    src=$stage
  else
    echo 'Git の作業コピーから起動するか、手元の資材を使う場合は --local を指定してください。' >&2
    exit 1
  fi
elif [[ $src == /opt/lab-server ]]; then
  echo '--local は導入済みディレクトリの外にある作業コピーで指定してください。' >&2
  exit 1
fi
if (( EUID == 0 )); then
  bash "$src/scripts/setup-server.sh"
else
  sudo -- bash "$src/scripts/setup-server.sh"
fi
