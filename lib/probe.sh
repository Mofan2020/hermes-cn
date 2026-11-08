#!/usr/bin/env bash
# 源探测与选择。
#
# 设计要点（全部来自实测教训）：
#
# 1. 探测必须串行。
#    之前对多个 Git 镜像并发 clone，结果把可用源误判为不可用；
#    而另一轮并发 ls-remote 又把不可用源误判为可用。
#    根因是并发争抢带宽/连接数，慢源在超时窗口内拿不到资源。
#    串行探测的结果才稳定。
#
# 2. Git 源必须用真 clone / 有 refs 的 ls-remote 判定，不能只看 HTTP 200。
#    gh-proxy.net 对 info/refs 返回 200，但响应体是 JS 反爬挑战页，
#    git clone 会得到空仓库。这种源必须判为不可用。
#
# 3. 判定标准要分层：连通性 -> 语义正确性（真的拿到 refs）-> 完整性。
#    只做第一层会误判。

# 探测超时（秒）。GitCode 的 ls-remote 实测需要 55 秒，所以给足时间。
#
# Git 镜像探测的是 hermes-agent 自己（不是小样本仓库），
# 节点现拉这个仓库实测要 95 秒，所以超时给到 180 秒。
CN_PROBE_TIMEOUT="${CN_PROBE_TIMEOUT:-25}"
CN_PROBE_GIT_TIMEOUT="${CN_PROBE_GIT_TIMEOUT:-180}"
CN_PROBE_CONNECT_TIMEOUT="${CN_PROBE_CONNECT_TIMEOUT:-8}"

# 探测一个 PyPI 镜像是否可用。
# 判定方式：GET 该镜像的 simple 索引下任意一个包页面。
# 不用 HEAD（华为云对 HEAD 返回 403），不用索引根路径
# （华为云根路径返回 429、中科大返回 403）。
cn_probe_pypi() {
  local _name="$1"; local _index="$2"
  local _pkg_url="${_index%/}/requests/"
  local _code=$(cn_http_code "$_pkg_url")
  if [ "$_code" = "200" ]; then
    return 0
  fi
  # 索引根路径可用也算通过（部分镜像根路径才响应）
  _code=$(cn_http_code "${_index%/}/")
  [ "$_code" = "200" ]
}

# 探测 PyPI 镜像是否真的携带 Hermes 需要的包。
# 传入的是 Hermes uv.lock 里一个真实制品的相对路径。
cn_probe_pypi_artifact() {
  local _packages_prefix="$1"; local _rel_path="$2"
  local _code=$(cn_http_code "${_packages_prefix}${_rel_path}")
  [ "$_code" = "200" ]
}

# 探测一个 Git 镜像。
# 判定方式：git ls-remote 必须返回非空 refs。
# 空输出（即使退出码为 0）判为不可用 —— 这正是 gh-proxy.net 的失败形态。
cn_probe_git() {
  # 必须用 local：调用方 cn_select_git 里也有一个 _url，
  # 不加 local 的话这里会把它覆盖掉，
  # 导致选出来的「镜像地址」变成探测用的样本仓库地址。
  local _url="$1"
  local _out=$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=echo GIT_SSH_COMMAND="ssh -o BatchMode=yes" \
    timeout "$CN_PROBE_GIT_TIMEOUT" git ls-remote "$_url" HEAD 2>/dev/null)
  local _rc=$?
  if [ $_rc -ne 0 ]; then
    return 1
  fi
  # 必须有非空 ref
  [ -n "$_out" ] || return 1
  # 反爬挑战页会返回 HTML，这里做一次内容合理性检查
  case "$_out" in
    *"<html"*|*"<!DOCTYPE"*|*"window.location"*) return 1 ;;
  esac
  return 0
}

# 探测结果缓存。
# Git 镜像的 ls-remote 实测要 40~95 秒，重复探测会让 doctor 慢到不可用。
# 同一个 URL 只探一次，之后直接复用结论。
CN_GIT_PROBE_CACHE=""

# 上次选中的 Git 镜像，记在文件里。
# 探测 hermes-agent 要 95 秒，每次启动都全量探测太慢了。
# 所以下次先直接试上次那个，通了就用，通不过再全量探测。
#
# 放在 ~/.hermes-cn/ 下，不用 TMPDIR：
# macOS 的 TMPDIR 是按会话隔离的，换个终端就找不到了。
CN_GIT_PICK_CACHE_FILE="${CN_GIT_PICK_CACHE_FILE:-$HOME/.hermes-cn/git-pick}"

_cn_probe_git_cached() {
  local _url="$1"
  case " ${CN_GIT_PROBE_CACHE} " in
    *" ${_url} "*) return 0 ;;   # 已判定为可用
  esac
  if cn_probe_git "$_url"; then
    CN_GIT_PROBE_CACHE="${CN_GIT_PROBE_CACHE} ${_url}"
    return 0
  fi
  return 1
}

# 记下上次选中的镜像
_cn_probe_git_remember() {
  mkdir -p "$(dirname "$CN_GIT_PICK_CACHE_FILE")" 2>/dev/null || true
  printf '%s\n' "$1" > "$CN_GIT_PICK_CACHE_FILE" 2>/dev/null || true
}

# 读出上次选中的镜像
_cn_probe_git_recall() {
  [ -f "$CN_GIT_PICK_CACHE_FILE" ] || return 1
  cat "$CN_GIT_PICK_CACHE_FILE" 2>/dev/null
}

# 探测一个 raw 代理是否可用。
cn_probe_raw() {
  local _prefix="$1"
  local _code=$(cn_http_code "${_prefix%/}/scripts/install.sh")
  [ "$_code" = "200" ]
}

# 从候选表里选出第一个可用源。
# 用法：cn_select_pypi "$CN_PYPI_CANDIDATES" "$CN_PYPI_CANDIDATES_EXTRA"
# 输出：<名称>|<simple 索引>|<packages 前缀>
# 找不到时返回 1。
cn_select_pypi() {
  local _table _oldifs _line _name _index _pkg
  for _table in "$@"; do
    [ -n "$_table" ] || continue
    _oldifs="$IFS"
    IFS='
'
    for _line in $_table; do
      IFS="$_oldifs"
      [ -n "$_line" ] || continue
      case "$_line" in \#*) continue ;; esac
      _name=$(printf '%s' "$_line" | cut -d'|' -f1)
      _index=$(printf '%s' "$_line" | cut -d'|' -f2)
      _pkg=$(printf '%s' "$_line" | cut -d'|' -f3)
      [ -n "$_name" ] && [ -n "$_index" ] || continue
      cn_log "探测 PyPI 镜像：${_name}"
      if cn_probe_pypi "$_name" "$_index"; then
        printf '%s|%s|%s' "$_name" "$_index" "$_pkg"
        IFS="$_oldifs"
        return 0
      fi
      cn_warn "${_name} 不可用"
      IFS='
'
    done
    IFS="$_oldifs"
  done
  return 1
}

# 选出第一个可用的 Git 镜像。
# 输出：<名称>|<clone URL 前缀>
#
# 可选第二个参数：期望的仓库标识（比如 NousResearch/hermes-agent）。
# 给了就会检查选出来的地址里确实有这个仓库。
# 这是防呆：万一变量写串了、返回了别的仓库的地址，
# 拿它去 clone 官方仓库就会拉到一个不相干的仓库去。
#
# 探测的是目标仓库本身（不是小样本仓库），
# 节点现拉要 95 秒，一次启动全量探测太慢。
# 所以先试上次选中的那个，通了直接用；
# 不通才挨个重新探。
cn_select_git() {
  local _table _oldifs _line _name _url _probe _expect _last _hit
  _expect="${2:-}"

  # ---- 先试上次选中的 ----
  _last=$(_cn_probe_git_recall 2>/dev/null) || _last=""
  if [ -n "$_last" ]; then
    _name=$(printf '%s' "$_last" | cut -d'|' -f1)
    _url=$(printf '%s' "$_last" | cut -d'|' -f2)
    if [ -n "$_name" ] && [ -n "$_url" ]; then
      if [ -n "$_expect" ]; then
        case "$_url" in
          *"${_expect}"*) ;;
          *) _url="" ;;
        esac
      fi
      if [ -n "$_url" ]; then
        cn_log "沿用上次的 Git 镜像：${_name}"
        # 试一下，通了就用
        if _cn_probe_git_cached "$_url"; then
          printf '%s|%s' "$_name" "$_url"
          return 0
        fi
        cn_warn "${_name} 这次不通，重新挑一个"
      fi
    fi
  fi

  for _table in "$@"; do
    [ -n "$_table" ] || continue
    # 最后一个参数是期望标识时，不当作表处理
    case "$_table" in
      *"|"*) ;;
      *) continue ;;
    esac
    _oldifs="$IFS"
    IFS='
'
    for _line in $_table; do
      IFS="$_oldifs"
      [ -n "$_line" ] || continue
      case "$_line" in \#*) continue ;; esac
      _name=$(printf '%s' "$_line" | cut -d'|' -f1)
      _url=$(printf '%s' "$_line" | cut -d'|' -f2)
      _probe=$(printf '%s' "$_line" | cut -d'|' -f3)
      [ -n "$_name" ] && [ -n "$_url" ] || continue
      [ -n "$_probe" ] || _probe="$_url"
      cn_log "探测 Git 镜像：${_name}"
      if _cn_probe_git_cached "$_probe"; then
        # 返回的是第二列（镜像上真正的仓库地址），
        # 第三列只是探测用的地址，不能拿回来当镜像地址。
        # 再核对一遍地址里有没有期望的仓库，防止选错。
        if [ -n "$_expect" ]; then
          case "$_url" in
            *"${_expect}"*) ;;
            *)
              cn_warn "${_name} 返回的地址不对，跳过"
              IFS='
'
              continue
              ;;
          esac
        fi
        _hit="${_name}|${_url}"
        _cn_probe_git_remember "$_hit"
        printf '%s' "$_hit"
        IFS="$_oldifs"
        return 0
      fi
      cn_warn "${_name} 不可用"
      IFS='
'
    done
    IFS="$_oldifs"
  done
  return 1
}

# 选出第一个可用的 raw 代理。
# 输出：<名称>|<URL 前缀>
cn_select_raw() {
  local _table="$1"
  local _oldifs="$IFS"
  local _line _name _prefix
  IFS='
'
  for _line in $_table; do
    IFS="$_oldifs"
    [ -n "$_line" ] || continue
    case "$_line" in \#*) continue ;; esac
    _name=$(printf '%s' "$_line" | cut -d'|' -f1)
    _prefix=$(printf '%s' "$_line" | cut -d'|' -f2)
    [ -n "$_name" ] && [ -n "$_prefix" ] || continue
    cn_log "探测文件下载代理：${_name}"
    if cn_probe_raw "$_prefix"; then
      printf '%s|%s' "$_name" "$_prefix"
      IFS="$_oldifs"
      return 0
    fi
    cn_warn "${_name} 不可用"
    IFS='
'
  done
  IFS="$_oldifs"
  return 1
}

# 探测一个 GitHub release / git 源代理是否可用。
#
# 判定分两层，都必须过：
#   1. release 直链必须返回真实的 zip 字节，且 sha256 与 Hermes lock 里
#      记录的哈希一致。只看 HTTP 200 会被反爬 HTML 页骗过去。
#   2. git 源必须能通过该代理拿到非空 refs。
#
# 任何一层不过，该代理就不能用于改写 lock 里的 GitHub 依赖。
cn_probe_gh_proxy() {
  local _prefix="$1"
  local _rel="/KittenML/KittenTTS/releases/download/0.8.1/kittentts-0.8.1-py3-none-any.whl"
  local _expected="482a436c4f1f3192153710376e459ff3689517ebcda7c2b051e2fd4187b41851"

  local _tmpdir=$(cn_new_tmp) || return 1
  local _f="$_tmpdir/rel.bin"
  if ! cn_http_get "${_prefix}${_rel}" -o "$_f" 2>/dev/null; then
    return 1
  fi
  local _actual=$(cn_file_sha256 "$_f")
  [ "$_actual" = "$_expected" ] || return 1

  # git 协议也要能用
  local _out=$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=echo \
    timeout "$CN_PROBE_GIT_TIMEOUT" git ls-remote "${_prefix}/giampaolo/psutil.git" HEAD 2>/dev/null)
  [ -n "$_out" ] || return 1
  case "$_out" in
    *"<html"*|*"<!DOCTYPE"*|*"window.location"*) return 1 ;;
  esac
  return 0
}

# 选出第一个可用的 GitHub 代理。
# 输出：<名称>|<URL 前缀>
cn_select_gh_release() {
  local _table="$1"
  local _oldifs="$IFS"
  local _line _name _prefix
  IFS='
'
  for _line in $_table; do
    IFS="$_oldifs"
    [ -n "$_line" ] || continue
    case "$_line" in \#*) continue ;; esac
    _name=$(printf '%s' "$_line" | cut -d'|' -f1)
    _prefix=$(printf '%s' "$_line" | cut -d'|' -f2)
    [ -n "$_name" ] && [ -n "$_prefix" ] || continue
    cn_log "探测 GitHub 代理：${_name}"
    if cn_probe_gh_proxy "$_prefix"; then
      printf '%s|%s' "$_name" "$_prefix"
      IFS="$_oldifs"
      return 0
    fi
    cn_warn "${_name} 不可用"
    IFS='
'
  done
  IFS="$_oldifs"
  return 1
}
