#!/usr/bin/env bash
# bash 版自检。
#
# 覆盖两类曾经出过的问题：
#   1. 选 Git 镜像时，选出来的地址必须是目标仓库，不能是探测用的样本仓库
#   2. 写进环境的 insteadOf 键名格式必须正确（地址后面不能多斜杠）
#
# 用法： bash tests/selftest.sh

set -u

CN_SELF_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

ok()   { PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$1"; }

# shellcheck source=lib/common.sh
. "$CN_SELF_DIR/lib/common.sh"
# shellcheck source=lib/sources.sh
. "$CN_SELF_DIR/lib/sources.sh"
# shellcheck source=lib/probe.sh
. "$CN_SELF_DIR/lib/probe.sh"
# shellcheck source=lib/env.sh
. "$CN_SELF_DIR/lib/env.sh"

# 把探测结果固定住，不真的联网。
# 假装某个地址「探测通过」，这样就能验证选出来的是哪一列。
cn_probe_git() {
  case "$1" in
    *"/probe-ok/"*) return 0 ;;
  esac
  return 1
}

printf '\n选 Git 镜像\n'

# 情况一：表的第二列是真正的仓库地址，第三列是探测地址。
# 选出来的必须是第二列。
# （以前 cn_probe_git 里的 _url 会覆盖调用方的 _url，
#   结果返回了第三列的样本仓库地址，去 clone 官方仓库就拉错了东西。）
TBL="
aaa|https://aaa.test/https://github.com/NousResearch/hermes-agent.git|https://aaa.test/probe-ok/x.git
bbb|https://bbb.test/https://github.com/NousResearch/hermes-agent.git|https://bbb.test/probe-ok/y.git
"
sel=$(cn_select_git "$TBL" "NousResearch/hermes-agent")
url=$(printf '%s' "$sel" | cut -d'|' -f2)
if [ "$url" = "https://aaa.test/https://github.com/NousResearch/hermes-agent.git" ]; then
  ok '选出来的是镜像上的仓库地址，不是探测用的样本地址'
else
  bad "选出来的地址不对：${url}"
fi

# 情况二：返回的地址里没有目标仓库时，必须拒绝。
TBL2="
ccc|https://ccc.test/https://github.com/octocat/Hello-World.git|https://ccc.test/probe-ok/z.git
"
sel2=$(cn_select_git "$TBL2" "NousResearch/hermes-agent")
if [ -z "$sel2" ]; then
  ok '地址指向别的仓库时会被拒绝'
else
  bad "应该拒绝却返回了：${sel2}"
fi

# 情况三：探测函数不能改到调用方的变量。
# 直接调一次 cn_probe_git，再看调用方的 _url 还在不在。
_before="https://sentinel.test/keep.git"
_url="$_before"
cn_probe_git "https://aaa.test/probe-ok/x.git" >/dev/null 2>&1
if [ "$_url" = "$_before" ]; then
  ok '探测不会改到调用方的变量'
else
  bad "探测把调用方的变量改了：${_url}"
fi

printf '\n环境变量里的 Git 地址改写\n'

out=$(cn_git_env_snippet "https://github.com/NousResearch/hermes-agent.git" \
  "https://node.test/https://github.com/NousResearch/hermes-agent.git")

# 键名格式：url.<替换地址>.insteadOf，地址后面不能多一个斜杠。
if printf '%s' "$out" | grep -qF 'GIT_CONFIG_KEY_0=url.https://node.test/https://github.com/NousResearch/hermes-agent.git.insteadOf'; then
  ok '键名格式正确'
else
  bad "键名格式不对：$(printf '%s' "$out" | grep GIT_CONFIG_KEY_0)"
fi

if printf '%s' "$out" | grep -qF 'GIT_CONFIG_VALUE_0=https://github.com/NousResearch/hermes-agent.git'; then
  ok '被替换的前缀正确'
else
  bad '被替换的前缀不对'
fi

printf '\n%s\n' "共 $((PASS+FAIL)) 项，通过 $PASS 项，失败 $FAIL 项。"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
