#!/usr/bin/env bash
# cb-x402.sh — x402 付费数据服务：先看目录，再决定花多少
#
# 为什么要包一层：`coinbase x402 resources` 返回 127 条资源，每条带一段
# 英文描述和 6 位原子单位的价格（10000 = 0.01 USDC）。直接看是一屏 JSON，
# 而真正要决定的是"这条多少钱、值不值"。
#
# 用法:
#   cb-x402.sh                             # 等于 resources
#   cb-x402.sh resources [--search 词]     # 按 URL/描述过滤
#   cb-x402.sh resources --limit 20        # 只看前 20 条（默认 20）
#   cb-x402.sh resources --json            # 原样输出接口 JSON
#   cb-x402.sh fetch <url> [--max-amount 0.05]        # 只打印将要做什么（不花钱）
#   cb-x402.sh fetch <url> --max-amount 0.05 --commit # 真的付并取回
#
# 关于钱：x402 是从 Base USDC 余额里按次扣费，`--max-amount` 是单次上限。
# 默认不付 —— fetch 不加 --commit 时只打印命令。加 --commit 也仍然要过
# cb-risk.sh 的闸门（kill switch / 单笔上限 / 每日上限），因为这也是花钱。
#
# 退出码: 0 成功 / 2 用法错 / 4 被风控拒绝 / 5 返回不是 JSON / 6 接口失败

set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/config.sh
. "$HERE/lib/config.sh"

usage() { awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 && !/^#/ { exit }' "$0"; }

MODE="resources"
[ $# -gt 0 ] && case "$1" in resources|fetch) MODE=$1; shift ;; esac

SEARCH=""
LIMIT=20
AS_JSON=0
URL=""
MAX_AMOUNT=""
COMMIT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --search)     SEARCH=${2:?--search 需要值}; shift 2 ;;
    --limit)      LIMIT=${2:?--limit 需要值}; shift 2 ;;
    --json)       AS_JSON=1; shift ;;
    --max-amount) MAX_AMOUNT=${2:?--max-amount 需要值}; shift 2 ;;
    --commit)     COMMIT=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           printf '错误: 未知参数 %s（--help 看用法）\n' "$1" >&2; exit 2 ;;
    *)            if [ -z "$URL" ]; then URL=$1; else
                    printf '错误: 多余的参数 %s\n' "$1" >&2; exit 2
                  fi; shift ;;
  esac
done

case "$LIMIT" in ''|*[!0-9]*) printf '错误: --limit 要是正整数\n' >&2; exit 2 ;; esac

cb_need coinbase
cb_ensure_node_options

if [ "$MODE" = "resources" ]; then
  out=$(coinbase x402 resources 2>&1) || cb_die "查询 x402 目录失败：${out}" 6
  if [ "$AS_JSON" -eq 1 ]; then
    printf '%s\n' "$out"
    exit 0
  fi
  RENDER=$(cat <<'PYX'
import json, sys
search, limit = sys.argv[1], int(sys.argv[2])
raw = sys.stdin.read()
try:
    data = json.loads(raw)
except Exception:
    print("返回内容不是 JSON，原样贴在下面：")
    print(raw[:2000])
    sys.exit(5)
res = data.get("resources") or []
if search:
    q = search.lower()
    res = [r for r in res if q in (r.get("resource") or "").lower() or q in (r.get("description") or "").lower()]
if not res:
    print("没有匹配的资源%s。" % ("（关键词：%s）" % search if search else ""))
    sys.exit(0)


def price_usdc(r):
    acc = r.get("accepts") or []
    if not acc:
        return "-"
    amt = acc[0].get("amount")
    try:
        return "%.4f USDC" % (int(amt) / 1_000_000)
    except Exception:
        return str(amt)


print("%-16s %s" % ("价格", "资源"))
print("-" * 78)
for r in res[:limit]:
    url = r.get("resource") or "?"
    desc = (r.get("description") or "").strip().replace("\n", " ")
    if len(desc) > 60:
        desc = desc[:59] + "…"
    print("%-16s %s" % (price_usdc(r), url))
    if desc:
        print("%-16s %s" % ("", desc))
if len(res) > limit:
    print()
    print("（还有 %d 条，用 --limit 或 --search 缩小）" % (len(res) - limit))
PYX
)
  printf '%s' "$out" | python3 -c "$RENDER" "$SEARCH" "$LIMIT"
  exit $?
fi

# ---------- fetch ----------
[ -n "$URL" ] || cb_die "fetch 需要一个资源 URL（先跑 cb-x402.sh resources 看目录）"
case "$URL" in
  http://*|https://*) ;;
  *) cb_die "资源 URL 必须带 http(s)://" ;;
esac

# 没给上限就按 0.01 USDC。下发给 CLI 的额度必须和本地预留完全一致。
EFFECTIVE_MAX=${MAX_AMOUNT:-0.01}
ATOMIC_MAX=$(python3 - "$EFFECTIVE_MAX" <<'PYAMOUNT'
import re
import sys

value = sys.argv[1]
if not re.fullmatch(r"(?:[0-9]{1,10}(?:\.[0-9]{0,6})?|\.[0-9]{1,6})", value):
    sys.exit(1)
whole, _, frac = value.partition(".")
atomic = int(whole or "0") * 1_000_000 + int(frac.ljust(6, "0"))
if atomic > (1 << 53) - 1:
    sys.exit(1)
print(atomic)
PYAMOUNT
) || cb_die "--max-amount 必须为有效 USDC 金额，最多 6 位小数" 2

HOST=$(printf '%s' "$URL" | sed -e 's#^https\{0,1\}://##' -e 's#/.*##')
PRODUCT="X402:${HOST}"
CMD=(coinbase x402 fetch "resource=${URL}" "max_amount=${ATOMIC_MAX}")

if [ "$COMMIT" -eq 0 ]; then
  printf '%s将要执行（还没花钱）%s\n' "$CB_C_DIM" "$CB_C_OFF"
  printf '  资源    %s\n' "$URL"
  printf '  上限    %s USDC\n' "$EFFECTIVE_MAX"
  printf '  命令    %s\n' "${CMD[*]}"
  printf '确认要付就加 --commit；这笔会过风控闸门（kill switch / 单笔上限）。\n'
  exit 0
fi

# 付费提交必须先在共享账本原子校验并持久化预留；不可回退到只检查额度。
# shellcheck source=lib/risk.sh
. "$HERE/lib/risk.sh" || cb_die "无法加载风控，未发起支付" 4
RESERVATION=$(cb_risk_reserve "$PRODUCT" BUY "$EFFECTIVE_MAX" x402 cb-x402) ||
  cb_die "风控拒绝或未能持久预留额度，未发起支付" 4
RESERVATION_ID=$(printf '%s' "$RESERVATION" | cb_json_get reservation_id) || exit 4
[ -n "$RESERVATION_ID" ] || cb_die "风控未返回预留编号，未发起支付" 4
RESERVATION_META=$(printf '%s' "$RESERVATION" | python3 -c 'import json,sys; print(json.dumps({"reservation_id":json.load(sys.stdin)["reservation_id"]}))') || exit 4
printf '风控预留 %s；执行后请核对账单再 reconcile。\n' "$RESERVATION_ID" >&2

out=$("${CMD[@]}" 2>&1); rc=$?
result=ok
if [ "$rc" -ne 0 ]; then result=error; fi
# 无论 CLI 返回何值，只有显式核对才能释放预留；关联审计不会重复计数。
cb_risk_journal_add exec "$PRODUCT" BUY x402 "$EFFECTIVE_MAX" "$result" "CLI 退出码 ${rc}；保留预留直至核对" "$RESERVATION_META" ||
  cb_die "请求已提交，但结果未能写入账本；预留仍在，请核对后再操作" 6
if [ "$rc" -ne 0 ]; then
  cb_die "x402 支付/取回失败（退出码 ${rc}）：${out}" 6
fi
printf '%s\n' "$out"
