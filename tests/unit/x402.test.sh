#!/usr/bin/env bash
# cb-x402.sh 的行为测试：目录过滤、价格换算、默认不花钱、花钱要走闸门。
set -uo pipefail
. "$(dirname "$0")/../helper.sh"
setup
X="$ROOT/scripts/cb-x402.sh"
R="$ROOT/scripts/cb-risk.sh"
export COINBASE_PORTFOLIO_ID="11111111-1111-1111-1111-111111111111"
export NO_COLOR=1

CATALOG='{"resources":[
 {"resource":"https://x402.glassnode.com/v1/metadata/assets","description":"Assets Metadata — Lists all assets known to Glassnode","accepts":[{"amount":"10000"}]},
 {"resource":"https://x402.other.io/v1/price/BTC","description":"BTC spot price","accepts":[{"amount":"50000"}]},
 {"resource":"https://x402.other.io/v1/nochan","description":"no accepts field"}]}'

# ---------- 目录 ----------
out=$(STUB_X402="$CATALOG" bash "$X" 2>&1); rc=$?
assert_exit "$rc" 0 "resources：退出码 0"
assert_contains "$out" "0.0100 USDC" "resources：10000 原子单位 = 0.01 USDC"
assert_contains "$out" "0.0500 USDC" "resources：50000 原子单位 = 0.05 USDC"
assert_contains "$out" "glassnode" "resources：资源 URL 出现"
assert_contains "$out" "Assets Metadata" "resources：描述出现"
assert_contains "$out" "x402.other.io/v1/nochan" "resources：缺 accepts 的条目也照样列出（不崩）"
assert_not_contains "$out" "还有 0 条" "resources：全显示时不提示剩余"

out=$(STUB_X402="$CATALOG" bash "$X" --search glassnode 2>&1)
assert_contains "$out" "glassnode" "resources --search：命中"
assert_not_contains "$out" "other.io" "resources --search：未命中的被过滤"

out=$(STUB_X402="$CATALOG" bash "$X" --limit 1 2>&1)
assert_contains "$out" "还有 2 条" "resources --limit：提示还有几条"

out=$(STUB_X402="$CATALOG" bash "$X" --search 不存在的词 2>&1)
assert_contains "$out" "没有匹配的资源" "resources --search：空结果说清楚"

out=$(STUB_X402="$CATALOG" bash "$X" --json 2>&1)
assert_contains "$out" '"resource":"https://x402.glassnode.com/v1/metadata/assets"' "--json：原样输出"

STUB_X402='not json'
out=$(STUB_X402="$STUB_X402" bash "$X" 2>&1); rc=$?
assert_exit "$rc" 5 "返回不是 JSON：退出码 5"

# ---------- fetch 默认不花钱 ----------
: > "$STUB_LOG"
out=$(bash "$X" fetch https://x402.glassnode.com/v1/metadata/assets --max-amount 0.05 2>&1); rc=$?
assert_exit "$rc" 0 "fetch 不加 --commit：退出码 0"
assert_contains "$out" "还没花钱" "fetch 不加 --commit：明确说没花钱"
assert_contains "$out" "0.05 USDC" "fetch：打印上限"
assert_contains "$out" "max_amount=50000" "fetch：USDC 换算成 6 位原子单位"
if grep -q "x402 fetch" "$STUB_LOG" 2>/dev/null; then
  bad "fetch 不加 --commit：不应该真的调用接口"
else
  ok "fetch 不加 --commit：没有调用接口"
fi

# ---------- kill switch 下即使 --commit 也不花 ----------
bash "$R" kill >/dev/null 2>&1
out=$(STUB_X402_FETCH='{"ok":true}' bash "$X" fetch https://x402.glassnode.com/v1/assets --max-amount 0.05 --commit 2>&1); rc=$?
assert_exit "$rc" 4 "kill switch 开着 --commit：退出码 4（被风控拒绝）"
assert_contains "$out" "风控" "kill switch 开着 --commit：说是被风控拒绝"
bash "$R" resume >/dev/null 2>&1

# ---------- 单笔上限也管 x402 ----------
bash "$R" set max_single_trade_usd 0.01 >/dev/null 2>&1
out=$(bash "$X" fetch https://x402.glassnode.com/v1/assets --max-amount 1 --commit 2>&1); rc=$?
assert_exit "$rc" 4 "超过单笔上限 --commit：退出码 4"
bash "$R" set max_single_trade_usd 100 >/dev/null 2>&1

# ---------- 放行时真的调用，并记账 ----------
: > "$STUB_LOG"
out=$(STUB_X402_FETCH='{"asset":"BTC"}' bash "$X" fetch https://x402.glassnode.com/v1/assets --max-amount 0.05 --commit 2>&1); rc=$?
assert_exit "$rc" 0 "放行 --commit：退出码 0"
assert_contains "$out" '"asset":"BTC"' "放行 --commit：把取回的内容原样输出"
assert_contains "$(cat "$STUB_LOG")" "x402 fetch" "放行 --commit：确实调用了接口"
JOURNAL=$(bash "$R" path)
python3 - "$JOURNAL" <<'PYROWS'
import json
import sys
from decimal import Decimal
from pathlib import Path

rows = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
reserved, outcome = [row for row in rows if row["event"] in {"reserve", "exec"}]
assert reserved["result"] == "pending" and outcome["result"] == "ok"
assert reserved["product"] == outcome["product"] == "X402:x402.glassnode.com"
assert reserved["reservation_id"] == outcome["reservation_id"]
assert Decimal(reserved["notional"]) == Decimal(outcome["notional"]) == Decimal("0.05")
PYROWS
assert_exit "$?" 0 "一次请求只预留一笔，结果审计链接到同一个预留"
used=$(bash -c '. "$1/scripts/lib/config.sh"; . "$1/scripts/lib/risk.sh"; cb_risk_ledger usage' _ "$ROOT")
assert_eq "$used" "0.05000000 1" "审计行不重复占用当天金额或每小时次数"

err=$(STUB_X402_FETCH_RC=7 bash "$X" fetch https://fixture.invalid/data --max-amount 0.01 --commit 2>&1); rc=$?
assert_exit "$rc" 6 "CLI 返回失败，包装命令仍返回失败"
assert_contains "$err" "退出码 7" "CLI 错误保留实际退出码"
used=$(bash -c '. "$1/scripts/lib/config.sh"; . "$1/scripts/lib/risk.sh"; cb_risk_ledger usage' _ "$ROOT")
assert_eq "$used" "0.06000000 2" "失败结果也保留预留，待人工核对"
out=$(bash "$R" verify 2>&1)
assert_exit "$?" 0 "含 x402 结果的账本哈希链校验通过"

# 独立的正常请求遇到不可写账本时不得委托到外部 CLI。
: > "$STUB_LOG"
blocked="$TESTDIR/unavailable/config.json"
mkdir -p "$TESTDIR/unavailable/journal.jsonl"
out=$(CB_CONFIG="$blocked" bash "$X" fetch https://fixture.invalid/data --max-amount 0.01 --commit 2>&1); rc=$?
assert_exit "$rc" 4 "储存失败时拒绝支付"
assert_eq "$(cat "$STUB_LOG")" "" "储存失败时没有调用支付 CLI"

out=$(bash "$X" fetch https://fixture.invalid/data --max-amount 0.0500001 2>&1); rc=$?
assert_exit "$rc" 2 "不接受会让预留额度和原子单位不一致的金额"

# 每组从空账本开始，两次请求共用同一配置和 CLI 桩调用日志。
check_cumulative_limit() {
  local limit_key=$1 limit_value=$2 first_cli_status=$3 first_exit=$4 reason=$5
  local case_dir="$TESTDIR/${limit_key}-${first_cli_status}"
  local CB_CONFIG="$case_dir/config.json" STUB_LOG="$case_dir/calls.log"
  export CB_CONFIG STUB_LOG
  local second_output rc
  mkdir -p "$case_dir"
  : > "$STUB_LOG"
  bash "$R" set "$limit_key" "$limit_value" >/dev/null 2>&1
  assert_exit "$?" 0 "${limit_key}：设置限额"

  STUB_X402_FETCH_RC="$first_cli_status" bash "$X" fetch https://fixture.invalid/first --max-amount 0.04 --commit >/dev/null 2>&1
  assert_exit "$?" "$first_exit" "${limit_key}：首次请求返回预期状态"
  second_output=$(bash "$X" fetch https://fixture.invalid/second --max-amount 0.04 --commit 2>&1); rc=$?
  assert_exit "$rc" 4 "${limit_key}：累计触及限额后拒绝第二次请求"
  assert_contains "$second_output" "$reason" "${limit_key}：报告实际触发的限额"
  assert_eq "$(cat "$STUB_LOG")" "x402 fetch resource=https://fixture.invalid/first max_amount=40000" "${limit_key}：只有首次请求到达 CLI 桩"
}
check_cumulative_limit max_daily_usd 0.05 0 0 "当日上限"
check_cumulative_limit max_orders_per_hour 1 0 0 "每小时上限"
check_cumulative_limit max_orders_per_hour 1 7 6 "每小时上限"

# ---------- 参数校验 ----------
out=$(bash "$X" fetch 2>&1); rc=$?
assert_exit "$rc" 2 "fetch 不带 URL：退出码 2"
out=$(bash "$X" fetch ftp://x/y 2>&1); rc=$?
assert_exit "$rc" 2 "非 http(s) URL：退出码 2"
out=$(bash "$X" --bogus 2>&1); rc=$?
assert_exit "$rc" 2 "未知参数：退出码 2"

finish
