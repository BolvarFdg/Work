#!/usr/bin/env bash
# =============================================================================
# 并行拷贝脚本：把整个目录（如大模型目录）并行拷贝到目标路径，适合 NFS 等网络盘
#
# 用法一：直接修改下面「可配置项」里的变量，然后执行  ./parallel_copy.sh
# 用法二：用环境变量临时覆盖，不改文件
#   SRC=/data/models/Qwen3-32B DST=/nfs/models/Qwen3-32B PARALLEL=16 ./parallel_copy.sh
#
# 如需保存日志：  ./parallel_copy.sh 2>&1 | tee copy.log
# 中断后重新执行即可，已拷完的文件会自动跳过（按文件大小判断）
# =============================================================================
set -euo pipefail

# ============================== 可配置项 ==============================
SRC="${SRC:-/data/models/Qwen3-32B}"    # 源目录
DST="${DST:-/nfs/models/Qwen3-32B}"     # 目标目录（不存在会自动创建）
PARALLEL="${PARALLEL:-8}"               # 并发拷贝的文件数，建议 8~16
VERIFY="${VERIFY:-1}"                   # 拷完是否做 sha256 校验：1 是，0 否
SKIP_EXISTING="${SKIP_EXISTING:-1}"     # 目标已有同大小文件时跳过：1 是，0 否
# =====================================================================

log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die()  { log "错误: $*"; exit 1; }

# ------------------------------ 子任务入口 ------------------------------
# 主流程通过  <脚本绝对路径> --worker <文件>  并发调用，每处理一个文件打印一行进度
if [[ "${1:-}" == "--worker" ]]; then
  f="$2"; t0=$SECONDS; tag="完成"
  cd "$SRC"
  # 已存在且大小相同则跳过；stat 失败会直接报错退出，不会被误判为“大小相同”
  if [[ "$SKIP_EXISTING" == 1 && -f "$DST/$f" && -s "$f" ]]; then
    ssize=$(stat -c %s "$f") || exit 1
    dsize=$(stat -c %s "$DST/$f") || exit 1
    [[ "$ssize" == "$dsize" ]] && tag="跳过"
  fi
  if [[ "$tag" == "完成" ]]; then
    # 拷贝失败时立即打印原因，并记入失败清单，结束时统一汇总
    if ! err=$(cp --parents -t "$DST"/ "$f" 2>&1); then
      printf '[失败] %s: %s\n' "$f" "$err"
      printf '%s\t%s\n' "$f" "$err" >> "$DONE_DIR/failed.list"
      exit 1
    fi
  fi
  mkdir -p "$DONE_DIR"
  mktemp "$DONE_DIR/done.XXXXXX" >/dev/null   # 原子创建，天然并发安全
  n=$(find "$DONE_DIR" -type f | wc -l)
  printf '[%d/%d] %s %s (%ds)\n' "$n" "$TOTAL" "$tag" "$f" "$((SECONDS - t0))"
  exit 0
fi

# xargs 的子任务工作目录在源目录里，所以脚本路径必须转成绝对路径
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# ------------------------------ 参数检查 ------------------------------
[[ -d "$SRC" ]] || die "源目录不存在: $SRC"
[[ "$PARALLEL" =~ ^[1-9][0-9]*$ ]] || die "PARALLEL 必须是正整数，当前为: $PARALLEL"

SRC="$(cd "$SRC" && pwd)"
# 先把目标路径转成绝对路径并检查，再创建目录，避免误在源目录里建出空目录
[[ "$DST" == /* ]] || DST="$PWD/$DST"
DST="${DST%/}"
case "$DST/" in
  "$SRC"/*) die "目标目录不能放在源目录内部: $DST" ;;
esac
mkdir -p "$DST"
DST="$(cd "$DST" && pwd)"

# 检查目标盘剩余空间
NEED=$(du -sb "$SRC" | cut -f1)
AVAIL=$(df --output=avail -B1 "$DST" | tail -1)
(( AVAIL > NEED )) || die "目标盘空间不足: 需要 $((NEED / 1024 / 1024 / 1024)) GB，仅剩 $((AVAIL / 1024 / 1024 / 1024)) GB"

TOTAL=$(cd "$SRC" && find . -type f -print0 | tr -cd '\0' | wc -c)
DONE_DIR=$(mktemp -d)
TMP=""   # 校验阶段的临时目录，为空表示还没创建
trap 'rm -rf "$DONE_DIR" "$TMP"' EXIT

# 子任务会重新执行本脚本，这些变量通过环境变量传给它
export SRC DST TOTAL DONE_DIR SKIP_EXISTING

log "源目录  : $SRC"
log "目标目录: $DST"
log "文件数  : $TOTAL 个，共 $((NEED / 1024 / 1024 / 1024)) GB"
log "并发数  : $PARALLEL"

# ------------------------------ 开始拷贝 ------------------------------
log "开始拷贝..."
T0=$SECONDS
set +e
( cd "$SRC" && find . -type f -print0 | xargs -0 -P "$PARALLEL" -n 1 "$SELF" --worker )
XARGS_STATUS=$?
set -e
sync
ELAPSED=$((SECONDS - T0))

if (( XARGS_STATUS != 0 )); then
  log "有文件拷贝失败，以下为失败清单（文件 <TAB> 原因）："
  if [[ -f "$DONE_DIR/failed.list" ]]; then
    cat "$DONE_DIR/failed.list"
  else
    echo "  （没有记录到具体文件，xargs 状态码为 $XARGS_STATUS）"
  fi
  case "$XARGS_STATUS" in
    126|127) log "提示: 状态码 $XARGS_STATUS 表示脚本无法被执行，请执行 chmod +x $SELF 后重试" ;;
    124|125) log "提示: 状态码 $XARGS_STATUS 表示任务被中断或 xargs 自身出错，请检查上面 [失败] 开头的行" ;;
  esac
  die "重新执行本脚本会只补拷失败的文件"
fi
(( ELAPSED > 0 )) || ELAPSED=1
log "拷贝完成，用时 ${ELAPSED}s，平均速度 $((NEED / ELAPSED / 1024 / 1024)) MB/s"

# ------------------------------ 校验 ------------------------------
if [[ "$VERIFY" == 1 ]]; then
  log "开始 sha256 校验（需要完整读取两边文件，请稍候）..."
  TMP=$(mktemp -d)
  ( cd "$SRC" && find . -type f -print0 | xargs -0 -P "$PARALLEL" -n 1 sha256sum | sort -k2 ) > "$TMP/src.sha"
  ( cd "$DST" && find . -type f ! -name '.nfs*' -print0 | xargs -0 -P "$PARALLEL" -n 1 sha256sum | sort -k2 ) > "$TMP/dst.sha"
  if diff "$TMP/src.sha" "$TMP/dst.sha" >/dev/null; then
    log "校验通过：$TOTAL 个文件全部一致"
  else
    log "校验失败，以下文件不一致（< 源  > 目标）:"
    diff "$TMP/src.sha" "$TMP/dst.sha" | head -20
    exit 1
  fi
else
  log "已跳过校验（VERIFY=0）"
fi
