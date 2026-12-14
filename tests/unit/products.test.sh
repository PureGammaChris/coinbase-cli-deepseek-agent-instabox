#!/usr/bin/env bash
# cb-products.sh 的行为测试。全部离线，coinbase 由桩模拟。
set -uo pipefail
. "$(dirname "$0")/../helper.sh"
setup
S="$ROOT/scripts/cb-products.sh"

BTC='{"product_id":"BTC-USD","price":"77254.49","price_percentage_change_24h":-1.3911,"volume_24h":9084.4,"product_type":"SPOT","quote_currency_id":"USD","base_currency_id":"BTC","base_increment":"0.00000001","quote_increment":"0.01","base_min_size":"0.00000001","base_max_size":3400,"quote_min_size":1,"quote_max_size":150000000,"status":"online"}'
LIST='{"products":[
{"product_id":"BTC-USD","quote_currency_id":"USD"},
{"product_id":"ETH-USD","quote_currency_id":"USD"},
{"product_id":"SOL-USD","quote_currency_id":"USD"},
{"product_id":"ETH-BTC","quote_currency_id":"BTC"},
{"product_id":"CBETH-ETH","quote_currency_id":"ETH"}
],"num_products":5}'

# ---------- 详情 ----------
out=$(STUB_PRODUCT="$BTC" bash "$S" BTC-USD 2>&1); rc=$?
assert_exit "$rc" 0 "详情：退出码 0"
assert_contains "$out" "BTC-USD" "详情：有产品名"
assert_contains "$out" "SPOT" "详情：有产品类型"
assert_contains "$out" "77,254.49" "详情：价格有千分位"
assert_contains "$out" "-1.39%" "详情：带符号的 24h 涨跌"
assert_contains "$out" "最小下单" "详情：有最小下单量"

# 涨跌为零/缺失时不能崩
out=$(STUB_PRODUCT='{"product_id":"X-USD","price":"1","product_type":"SPOT"}' bash "$S" X-USD 2>&1); rc=$?
assert_exit "$rc" 0 "详情：字段缺失不影响退出码"
assert_contains "$out" "X-USD" "详情：字段缺失时仍打印产品名"

# ---------- --ticker ----------
out=$(STUB_PRODUCT="$BTC" bash "$S" --ticker BTC-USD 2>&1)
assert_eq "$out" "77254.49" "--ticker：只输出价格，没有别的字"

# ---------- --search ----------
out=$(STUB_PRODUCTS="$LIST" bash "$S" --search eth 2>&1)
assert_contains "$out" "ETH-USD" "--search：命中 ETH-USD"
assert_contains "$out" "CBETH-ETH" "--search：命中 CBETH-ETH"
assert_not_contains "$out" "BTC-USD" "--search：不出现不匹配的 BTC-USD"
assert_contains "$out" "3 个" "--search：统计到 3 个"

# ---------- --quote ----------
out=$(STUB_PRODUCTS="$LIST" bash "$S" --quote USD 2>&1)
assert_contains "$out" "BTC-USD" "--quote USD：含 BTC-USD"
assert_not_contains "$out" "ETH-BTC" "--quote USD：不含以 BTC 计价的"
assert_contains "$out" "3 个" "--quote USD：统计到 3 个"

# ---------- -n 限制 ----------
out=$(STUB_PRODUCTS="$LIST" bash "$S" --quote USD -n 2 2>&1)
assert_contains "$out" "只显示前" "-n：提示这是截断后的结果"
assert_contains "$out" "3 个" "-n：总数仍然是全量"
# 截断后只应出现 2 个产品名
cnt=$(printf '%s' "$out" | grep -oE '[A-Z]+-USD' | sort -u | wc -l | tr -d ' ')
assert_eq "$cnt" "2" "-n 2：实际只列了 2 个"

# ---------- --json ----------
out=$(STUB_PRODUCT="$BTC" bash "$S" --json BTC-USD 2>&1)
assert_eq "$out" "$BTC" "--json：原样输出 API 返回"

# ---------- 查不到的产品 ----------
out=$(STUB_PRODUCT_MISSING="FOO-BAR" bash "$S" FOO-BAR 2>&1); rc=$?
assert_exit "$rc" 3 "不存在的产品：退出码 3"
assert_contains "$out" "查不到产品" "不存在的产品：说清是查不到而不是接口故障"
assert_contains "$out" "not supported for trading" "不存在的产品：带上服务端原话"

out=$(STUB_PRODUCT_MISSING="FOO-BAR" bash "$S" --ticker FOO-BAR 2>&1); rc=$?
assert_exit "$rc" 3 "--ticker 查不到：退出码 3"

# ---------- 参数校验 ----------
out=$(bash "$S" --nope 2>&1); rc=$?
assert_exit "$rc" 2 "未知参数：退出码 2"
assert_contains "$out" "未知参数" "未知参数：给出提示"

# 真实产品目录可能超过 Linux 的单参数长度限制；桩从文件读，避免测试自己先撞限。
mkdir "$TESTDIR/catalog-bin"
cat > "$TESTDIR/catalog-bin/coinbase" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "products list" ] || exit 1
if [ -n "${CATALOG_WARNING:-}" ]; then printf '%s\n' "$CATALOG_WARNING" >&2; fi
cat "$CATALOG_FILE"
exit "${CATALOG_EXIT:-0}"
STUB
chmod +x "$TESTDIR/catalog-bin/coinbase"
export CATALOG_FILE="$TESTDIR/catalog.json"
python3 - "$CATALOG_FILE" <<'FIXTURE'
import json, sys
with open(sys.argv[1], "w") as f:
    json.dump({"products": [
        {"product_id": f"TEST{i:05}-USD", "quote_currency_id": "USD"}
        for i in range(5000)
    ]}, f)
FIXTURE
out=$(PATH="$TESTDIR/catalog-bin:$PATH" bash "$S" --search TEST04999 2>&1); rc=$?
assert_exit "$rc" 0 "大目录也能搜索"
assert_contains "$out" "TEST04999-USD" "能找到大目录末尾的产品"

for payload in '{"error":"temporarily unavailable"}' '{"errorType":"unavailable","products":[]}' \
    '{"accounts":[]}' '{"products":null}' '{"products":[null]}' '{"products":[{}]}' '[]' 'not json'; do
  for mode in --quote --json; do
    args=(--quote USD)
    if [ "$mode" = --json ]; then args+=(--json); fi
    STUB_PRODUCTS="$payload" bash "$S" "${args[@]}" > "$TESTDIR/out" 2> "$TESTDIR/err"; rc=$?
    assert_exit "$rc" 4 "${mode}：无效的产品列表应标记为接口失败（${payload}）"
    assert_eq "$(cat "$TESTDIR/out")" "" "${mode}：失败时 stdout 为空"
    assert_contains "$(cat "$TESTDIR/err")" "产品列表" "${mode}：stderr 指出查询失败"
  done
done

printf '%s\n' '{ "products": [] }' > "$CATALOG_FILE"
PATH="$TESTDIR/catalog-bin:$PATH" CATALOG_WARNING="CLI warning" bash "$S" --json --quote USD \
  > "$TESTDIR/empty" 2> "$TESTDIR/warning"; rc=$?
assert_exit "$rc" 0 "空目录与 stderr 警告可以同时出现"
assert_eq "$(cat "$TESTDIR/empty")" '{ "products": [] }' "JSON 模式原样输出合法空目录"
assert_contains "$(cat "$TESTDIR/warning")" "CLI warning" "保留 CLI 的 stderr 诊断"

# JSON 输出保留原始字节；先经过 shell 变量会丢掉 NUL 和末尾换行。
printf '%s' '{"products":[]}' > "$CATALOG_FILE"
PATH="$TESTDIR/catalog-bin:$PATH" bash "$S" --json --quote USD > "$TESTDIR/out"; rc=$?
assert_exit "$rc" 0 "无末尾换行的 JSON 合法"
cmp -s "$CATALOG_FILE" "$TESTDIR/out"; rc=$?
assert_exit "$rc" 0 "JSON 输出与 CLI 字节完全一致"

printf '%s\000' '{"products":[]}' > "$CATALOG_FILE"
for mode in --quote --json; do
  args=(--quote USD)
  if [ "$mode" = --json ]; then args+=(--json); fi
  PATH="$TESTDIR/catalog-bin:$PATH" bash "$S" "${args[@]}" > "$TESTDIR/out" 2> "$TESTDIR/err"; rc=$?
  assert_exit "$rc" 4 "${mode}：JSON 后的 NUL 必须被拒绝"
  assert_eq "$(cat "$TESTDIR/out")" "" "${mode}：不返回经过修改的目录"
done

for mode in --quote --json; do
  args=(--quote USD)
  if [ "$mode" = --json ]; then args+=(--json); fi
  for limit in invalid -1; do
    PATH="$TESTDIR/catalog-bin:$PATH" CATALOG_EXIT=1 bash "$S" "${args[@]}" --limit "$limit" > "$TESTDIR/out" 2> "$TESTDIR/err"; rc=$?
    assert_exit "$rc" 2 "${mode}：无效 --limit $limit 优先返回用法错误"
    assert_eq "$(cat "$TESTDIR/out")" "" "${mode}：无效 --limit 不输出目录"
  done
done
bash "$S" --limit > "$TESTDIR/out" 2> "$TESTDIR/err"; rc=$?
assert_exit "$rc" 2 "缺少 --limit 参数返回用法错误"

printf '%s\n' '{ "products": [] }' > "$CATALOG_FILE"
PATH="$TESTDIR/catalog-bin:$PATH" CATALOG_EXIT=1 bash "$S" --json --quote USD \
  > "$TESTDIR/out" 2> "$TESTDIR/err"; rc=$?
assert_exit "$rc" 4 "CLI 失败即使输出了合法 JSON 也要退出 4"
assert_eq "$(cat "$TESTDIR/out")" "" "CLI 失败时不暴露部分目录结果"

finish
