#!/usr/bin/env bash
# scripts/cli_e2e_mock.sh — zlstack-cli 端到端契约验收（对 mock daemon 跑真实二进制）
#
# 为什么存在：单元测试用回放替身验渲染，但“退出码契约 + 跨仓键名 + 旧 daemon 降级”这三类
# 缺陷只在真实进程 + 真实 UDS 上才会暴露。本脚本把已修复的行为固化为断言：
#   视图渲染 / JSON 信封 7 键 / 子段非 JSON 降级 / runtime 未就绪横幅不得当遥测 /
#   全命令冒烟（文本+-j）/ log-level 写命令 / 身份缺失告警 /
#   lend 未下发不得伪造数值 / 退出码 0·2·3·4 / --output 覆盖保护（--force 才截断）/
#   单源失效点名 + n-a 不伪造（MOCK_FAIL_CMDS）/ 选项作用域守卫 / ss 过滤计数 /
#   USAGE与补全单一来源 / --watch-diff 基线与增量（MOCK_STEP）。
# mock daemon 的键集严格取自 zlstack 真实 mgmt_server 输出；伪造零值会让跨仓差集门禁失真。
#
# 用法: scripts/cli_e2e_mock.sh [zlstack_cli_bin]
#   缺省用 ../zig-out/bin/zlstack-cli（不存在则先 zig build）
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CLI="${1:-${REPO_ROOT}/zig-out/bin/zlstack-cli}"
MOCK="${SCRIPT_DIR}/mock_daemon.py"
SOCK="${TMPDIR:-/tmp}/zlstack-cli-e2e-$$.sock"
W="$(mktemp -d)"
trap 'rm -rf "$W" "$SOCK" "$SOCK".* 2>/dev/null' EXIT

if [[ ! -x "$CLI" ]]; then
  echo "二进制不存在，先构建: $CLI"
  (cd "$REPO_ROOT" && zig build) || { echo "构建失败"; exit 1; }
fi
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  [OK]   $*"; }
bad() { fail=$((fail+1)); echo "  [FAIL] $*"; }

start_mock() { # $1 = 环境变量赋值串（可空，如 "MOCK_NO_LEND=1"）；$2 = socket 后缀
  local sock="${SOCK}${2:-}"
  rm -f "$sock"
  # shellcheck disable=SC2086
  env $1 python3 "$MOCK" "$sock" >"$W/mock.out" 2>&1 &
  MOCK_PID=$!
  MOCK_SOCK="$sock"
  for _ in $(seq 1 50); do [[ -S "$sock" ]] && break; sleep 0.1; done
  [[ -S "$sock" ]] || { echo "mock daemon 未就绪: $sock"; cat "$W/mock.out"; exit 1; }
}
stop_mock() { kill "${MOCK_PID:-}" 2>/dev/null; wait "${MOCK_PID:-}" 2>/dev/null; }

expect_rc() { # label want_rc cmd...
  local label="$1" want="$2"; shift 2
  local out rc
  out=$("$@" 2>&1); rc=$?
  echo "$out" > "$W/last.out"
  if [[ "$rc" == "$want" ]]; then ok "$label (rc=$rc)"
  else bad "$label 期望 rc=$want 实际 rc=$rc"; sed 's/^/      | /' "$W/last.out" | head -8; fi
}
expect_grep() { # label pattern [file]
  local label="$1" pat="$2" file="${3:-$W/last.out}"
  if grep -qE "$pat" "$file"; then ok "$label"
  else bad "$label 未命中 /$pat/"; sed 's/^/      | /' "$file" | head -12; fi
}
expect_ngrep() { # label pattern [file] —— 断言“不该出现”（默认查 $W/last.out，与 expect_grep 同口径）
  local label="$1" pat="$2" file="${3:-$W/last.out}"
  if grep -qE "$pat" "$file"; then bad "$label 出现了 /$pat/"; sed 's/^/      | /' "$file" | head -8
  else ok "$label"; fi
}
json_ok() { # label file —— 每行都必须是带齐 7 个契约键的合法信封
  local label="$1" file="$2"
  if python3 - "$file" <<'PYEOF'
import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    o = json.loads(line)
    for k in ("schema", "command", "sample_mode", "truncated", "instance", "ts_ms", "data"):
        assert k in o, "信封缺键 " + k
    assert o["schema"] == "zlstack.cli/v1", o["schema"]
PYEOF
  then ok "$label"; else bad "$label —— 输出不是合法信封 JSON"; fi
}

echo "== 1. 常规视图渲染（mock 键集与真实 daemon 对齐）=="
start_mock ""
expect_rc "workers 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color workers
expect_grep "workers 渲染分片表" 'SHARD'
expect_grep "workers 判定分流偏斜" '(偏斜|imbalanced|不均)'
expect_grep "workers 判定空转队列" '(空转|idle|IDLE)'
expect_rc "io-plane 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color io-plane
expect_grep "io-plane 渲染物理 owner" 'q0/owner1'
expect_rc "io-plane -j 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color -j io-plane
json_ok "io-plane -j 信封合法" "$W/last.out"
expect_rc "conn-stats 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color conn-stats
expect_grep "conn-stats 用真实计数（非伪造零值）" 'Alloc: 40'
expect_rc "conn-stats -j 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color -j conn-stats
json_ok "conn-stats -j 信封合法" "$W/last.out"
expect_rc "cc-stats -j 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color -j cc-stats
json_ok "cc-stats -j 信封合法（分段构造）" "$W/last.out"
expect_rc "bpf-state 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color bpf-state
expect_rc "flow -j 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color -j flow
json_ok "flow -j 信封合法（子段 JSON 直通）" "$W/last.out"
# 环水线走「真数据」：mock 的 show queue 与真实 daemon 同形（kv 键）。
# 历史事故：fixture 写成表头形态，nic/ring-depth 解析不到任何键，所有 mock 用例里
# 环占用恒为 0、“容量未知”分支从没被跑过——百分比这条真实路径反而一直裸奔。
expect_rc "nic 退出码 0（全源健康）" 0 "$CLI" -s "$MOCK_SOCK" --no-color nic
expect_grep "nic 环容量取自 daemon 下发" '容量来源: daemon show queue 实时下发 RX=2048'
expect_grep "nic 渲染真实环占用与百分比" 'RX Ring .*512.*25\.0%'
expect_rc "ring-depth 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color ring-depth
expect_grep "ring-depth 环占用与容量同源" 'RX Ring .*512.*\[.*%'
# 冒烟：以下入口以前从没被 e2e 跑过——rc 漂移与信封崩坏没有任何东西拦得住。
# 逐个跑「文本 + -j」两路，并保证信封含 7 个契约键（json_ok）。
for c in stats all latency drop tx capacity diag-latency diag-drop diag-capacity metrics; do
  expect_rc "$c 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color "$c"
  if "$CLI" -s "$MOCK_SOCK" --no-color -j "$c" >"$W/smoke_$c.json" 2>/dev/null; then
    ok "$c -j 退出码 0"
  else
    bad "$c -j 退出码非 0"
  fi
  json_ok "$c -j 信封合法" "$W/smoke_$c.json"
done
# drop fixture 保真修正后的正例：归因树的协议层那一层现在能从 show pipeline 真读到值
# （旧 fixture 把 app_runtime_* 塞进 show drop，daemon 从不那样下发）。
"$CLI" -s "$MOCK_SOCK" --no-color drop >"$W/drop.out" 2>&1
expect_grep "drop 归因树从 show pipeline 读到协议层丢弃" 'invalid_frame\)?:? +1' "$W/drop.out"
expect_grep "drop 归因树 errors 行取自 show drop（补齐后不再 n/a）" '硬件错误 \(errors\): +0' "$W/drop.out"
# 时延分位数只能来自 show prometheus 的直方图导出：stage-json 是平铺累计计数器，
# 从不包含 p50/p99。旧实现拿伪造的 {"handler":{...}} 形态自证清白，对着真 daemon 是一张零行空表。
"$CLI" -s "$MOCK_SOCK" --no-color latency >"$W/latency.out" 2>&1
expect_grep "latency 表里有真实导出的阶段行" 'handler .*22\.1 us' "$W/latency.out"
expect_grep "latency 标明分位数出处" 'zlstack_latency_' "$W/latency.out"
expect_grep "latency 说明未列出的阶段是零样本" '零样本' "$W/latency.out"
"$CLI" -s "$MOCK_SOCK" -j latency >"$W/latency.json" 2>/dev/null
json_ok "latency -j 信封合法" "$W/latency.json"
expect_grep "latency -j 给出结构化 stages" '"histogram_available":true' "$W/latency.json"
expect_grep "latency -j 不把 prometheus 文本塞进 data" '"stage":"handler"' "$W/latency.json"
# top 的时延摘要与饥饿违例：stage/prometheus 两份 fixture 保真后必须走实测分支
"$CLI" -s "$MOCK_SOCK" --no-color top >"$W/top.out" 2>&1
expect_grep "top 饥饿违例取到实测 0（不再只能报未下发）" '饥饿违例: 0' "$W/top.out"
expect_grep "top 时延节用 prometheus 分位数" 'handler .*22\.1' "$W/top.out"

# fixture 保真门禁：独立 *-json 曾经一律回 {"mock":true}，于是 CLI 里所有**解析**这些 JSON 的
# 路径（diag-latency / diag-capacity / nic -j）在门禁里恒为 null——"一串 n/a + INDETERMINATE"
# 被当成正常输出固化下来。下面按 daemon 的键集合与取值逐视图核对，形态漂回伪造就红。
for c in tx pipeline capacity drop nic; do
  "$CLI" -s "$MOCK_SOCK" -j "$c" >"$W/fidelity_$c.json" 2>/dev/null
done
if python3 - "$W" <<'PYFID'
import json, pathlib, sys
w = pathlib.Path(sys.argv[1])


def data(name):
    return json.load(open(w / ("fidelity_%s.json" % name), encoding="utf-8"))["data"]


tx = data("tx")
assert tx["tx_packets"] == 900 and tx["tx_ring_occupancy"] == 100, tx
# lend 在 JSON 里是嵌套对象（writeTxJsonBody 形态），flat lend_* 键只属于文本视图
assert tx["lend"] == {"active": True, "mode": 1, "free": 1200, "count": 2048,
                      "high": 1536, "low": 512, "switches": 3}, tx["lend"]
for k in ("copy_len_le_64", "copy_len_65_128", "copy_len_129_512", "copy_len_gt_512",
          "delivery_queue_depth_max", "delivery_queue_depth_samples"):
    assert k in tx, k

pl = data("pipeline")
for k in ("spsc_rx_depth", "spsc_rx_packets", "spsc_completion_depth", "accept_publish",
          "accept_consume", "execution_typed", "cq_completion"):
    assert k in pl, k
assert pl["spsc_rx_depth"] == 10 and pl["tx_submit"] == 900, pl
# 与 show pipeline 文本夹具同值：同一个量在两个视图给出两个数字，说明 fixture 又分叉了
assert pl["conn_established"] == 38 and pl["execution_typed"] == 880, pl

cap = data("capacity")
# bottleneck_stage 是枚举下标(int)，bottleneck 是裸阶段名；stages 覆盖 daemon 的 8 级
assert cap["bottleneck_stage"] == 2 and cap["bottleneck"] == "af_xdp_rx", cap
assert len(cap["stages"]) == 8, len(cap["stages"])
assert [st["stage"] for st in cap["stages"]] == ["accept_ingress", "register_routing", "af_xdp_rx",
    "shm_fwd", "protocol_engine", "app_http", "app_send_tx", "nic_tx_completion"], cap["stages"]
assert cap["stages"][2] == {"stage": "af_xdp_rx", "arrival_rate": 12000.0,
    "processed_rate": 11000.0, "utilization": 91, "queue_depth_p50": 40,
    "queue_depth_max": 128}, cap["stages"][2]

dr = data("drop")
assert dr["drop_total"] == 3 and dr["errors"] == 0 and dr["rx_queue_drop"] == 1, dr

nic = data("nic")
assert nic["flow"]["ingress_packets"] == 1000, nic["flow"]
assert nic["batch"]["avg_batch"] == 16 and nic["wakeup"]["poll_calls"] == 5000, nic
assert nic["unavailable_sources"] == [], nic["unavailable_sources"]
PYFID
then ok "逐视图 *-json 与 daemon 形态同形（解析路径不再恒 null）"; else bad "fixture 漂回伪造形态（*-json 键集合与 daemon 不一致）"; fi
# 解析型消费者必须给出实测读数，而不是一串 n/a
"$CLI" -s "$MOCK_SOCK" --no-color diag-latency >"$W/fidelity_diaglat.out" 2>&1
expect_grep "diag-latency 采到 SPSC 深度实测值" 'SPSC 深度: 10' "$W/fidelity_diaglat.out"
expect_grep "diag-latency 依据实测信号给出结论" 'HEALTHY' "$W/fidelity_diaglat.out"
expect_ngrep "diag-latency 不再列出缺失信号" '缺失信号' "$W/fidelity_diaglat.out"
"$CLI" -s "$MOCK_SOCK" -j diag-capacity >"$W/fidelity_diagcap.json" 2>/dev/null
expect_grep "diag-capacity 的 system_capacity 取到实测值" '"system_capacity":11000' "$W/fidelity_diagcap.json"
expect_grep "diag-capacity 缺失信号为空" '"missing":\[\]' "$W/fidelity_diagcap.json"
# capacity 文本视图必须吃到 daemon 真实的 " | " 单行形态（旧 fixture 自创的换行形态从不出现）
"$CLI" -s "$MOCK_SOCK" --no-color capacity >"$W/fidelity_cap.out" 2>&1
expect_grep "capacity 文本视图列出真实阶段名" 'af_xdp_rx\[arr=' "$W/fidelity_cap.out"
expect_grep "capacity 文本视图给出 bottleneck~<stage>" 'bottleneck~af_xdp_rx' "$W/fidelity_cap.out"

stop_mock

echo "== 1b. 旧 daemon 把 *-json 当未知命令（回纯文本）时的降级 =="
start_mock "EXPECT_TEXT_JSON=1" ".txt"
# stdout/stderr 必须分开捕：json_ok 逐行解析，混进 stderr 文案就不是合法 JSON 流。
"$CLI" -s "$MOCK_SOCK" --no-color -j flow >"$W/flowtxt.out" 2>"$W/flowtxt.err"; nr_rc=$?
json_ok "daemon 回文本时 flow -j 仍是合法信封" "$W/flowtxt.out"
# daemon 明说「Unknown command」时，成因就是 unknown_command（比旧的
# daemon_response_not_json 更精确：不是响应格式错，是这条命令在这个 daemon 上不存在）。
expect_grep "非 JSON 子段被显式标记而非拼进输出" '(unknown_command|daemon_response_not_json)' "$W/flowtxt.out"
if [[ "$nr_rc" == 2 ]]; then ok "全部查询被拒 → 2 (rc=$nr_rc)"; else bad "全部查询被拒期望 rc=2 实际 rc=$nr_rc"; fi
expect_grep "拒答与连不上分开定性" 'daemon 可达但拒答这些命令' "$W/flowtxt.err"
# 单源直通的 -j（top/drop/pipeline/tx/capacity）同样必须过 jsonSection：
# 旧实现把 daemon 文本原样塞进信封，整份 JSON 不可解析（脚本侧 json.loads 直接抛）。
for c in top drop pipeline tx capacity; do
  "$CLI" -s "$MOCK_SOCK" --no-color -j "$c" >"$W/txtj_$c.out" 2>/dev/null
  json_ok "daemon 回文本时 $c -j 仍是合法信封" "$W/txtj_$c.out"
  expect_ngrep "$c -j 未把 daemon 文本原样塞进 JSON" 'Unknown command' "$W/txtj_$c.out"
done
stop_mock

# queryUds 在解析前拒绝非 JSON，JSON 信封携带可机读的失败原因。
echo "== 1b-2. daemon 回非 JSON 文本但不说 Unknown =="
start_mock "EXPECT_TEXT_REPLY=1" ".badjson"
for c in top drop pipeline tx capacity; do
  "$CLI" -s "$MOCK_SOCK" --no-color -j "$c" >"$W/bad_$c.out" 2>/dev/null
  rc=$?
  if [[ "$rc" == 2 ]]; then ok "$c 无可用数据时退出 2"; else bad "$c 期望退出 2，实际 $rc"; fi
  json_ok "回文本时 $c -j 仍是合法信封" "$W/bad_$c.out"
  expect_grep "$c -j 返回 invalid_json_payload" '"reason":"invalid_json_payload"' "$W/bad_$c.out"
  expect_ngrep "$c -j 未泄露非 JSON 原文" 'rx_packets=1000' "$W/bad_$c.out"
done
stop_mock

for scenario in missing invalid inconsistent; do
  start_mock "MOCK_INCOMPLETE_CONN_STATS=$scenario" ".$scenario"
  expect_rc "conn-stats $scenario 降级退出" 3 "$CLI" -s "$MOCK_SOCK" --no-color -j conn-stats
  expect_grep "conn-stats $scenario 标记无效遥测" '"error":"invalid_telemetry"'
  expect_ngrep "conn-stats $scenario 不输出伪造 live" '"conn_lifecycle"'
  expect_rc "conn-stats 文本 $scenario 降级退出" 3 "$CLI" -s "$MOCK_SOCK" --no-color conn-stats
  expect_ngrep "conn-stats 文本 $scenario 不报健康" 'HEALTHY'
  stop_mock
done
start_mock "MOCK_INCOMPLETE_CONN_STATS=truncated" ".truncated"
expect_rc "conn-stats 截断时降级退出" 3 "$CLI" -s "$MOCK_SOCK" --no-color -j conn-stats
expect_grep "conn-stats 截断标记" '"reason":"truncated_response"'
expect_ngrep "conn-stats 截断时不输出 live" '"conn_lifecycle"'
stop_mock

echo "== 1c. daemon 可达但 runtime 未初始化（未就绪横幅不是遥测）=="
# 真实语义：zlstackd 已起、第一个 App 尚未注册时，mgmt_server 对非 runtime-free 的
# show 子命令回一行 `runtime not initialized; waiting for first App registration`。
# 这是**非空文本**：旧 CLI 把它当数据解析 → 渲染一屏 0 并以 rc=0 退出（伪健康）。
# stats/prometheus 属 runtime-free，该窗口内确实有数据，不能被一并判成不可达。
start_mock "MOCK_NOT_READY=1" ".nr"
expect_rc "stats（runtime-free）仍可用 → 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color stats
# 真实口径：prometheus 本身是 runtime-free 的，但未就绪时 daemon 只回
# 「# runtime not initialized…」+ zlstack_runtime_initialized 0（mgmt_server 的 else 分支），
# 不会凭空给出业务时序。把这一点固死，防止 fixture 又变成“未就绪也满屏指标”。
expect_grep "未就绪时 prometheus 只有 runtime_initialized 占位" 'zlstack_runtime_initialized 0'
expect_ngrep "未就绪时不得凭空渲染业务时序" 'zlstack_rx_packets'
expect_rc "metrics（runtime-free）→ 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color metrics
# latency：分位数唯一的出处被占位行占了 → 必须说清成因，不能留一张看起来正常的空表
expect_rc "latency 部分降级 → 3" 3 "$CLI" -s "$MOCK_SOCK" --no-color latency
expect_grep "latency 说清分位数不可得的成因" '分位数不可得: daemon runtime 未初始化'
# 离线快照兜底时也必须带成因：daemon 会把 /tmp/zlstack_latency.json 写成一组 count=0，
# 只递快照不递成因的话，-j 消费方读到的就是「全链路 0 延迟」这种伪健康读数。
printf '{"latency_us": {"handler": {"count": 0, "avg": 0.0, "p50": 0.0, "p90": 0.0, "p99": 0.0, "p999": 0.0, "max": 0.0}}}\n' > "$W/zero_latency.json"
"$CLI" -s "$MOCK_SOCK" --no-color latency --latency-file "$W/zero_latency.json" -j >"$W/nr_latency.json" 2>/dev/null
json_ok "未就绪时 latency -j 仍是合法信封" "$W/nr_latency.json"
expect_grep "latency -j 标明数据来自离线快照" '"data_source":"file:offline"' "$W/nr_latency.json"
expect_grep "latency -j 同时交出实时直方图不可得的成因码" '"realtime_reason":"daemon_runtime_not_initialized"' "$W/nr_latency.json"
expect_rc "drop 全部问不到 → 2（不是 0）" 2 "$CLI" -s "$MOCK_SOCK" --no-color drop
expect_grep "未就绪被点名（不是数据为 0）" 'runtime 未初始化'
expect_ngrep "不得把未就绪渲染成零丢包健康" 'HEALTHY'
expect_grep "stdout 也要声明降级（--output 只留 stdout）" '无法判定'
expect_grep "读数用 n/a 占位，不伪造 0" 'n/a'
"$CLI" -s "$MOCK_SOCK" --no-color -j drop >"$W/nr_drop.json" 2>/dev/null
json_ok "未就绪时 -j 仍是合法信封" "$W/nr_drop.json"
expect_grep "JSON 成因精确到 runtime 未初始化" '"reason":"daemon_runtime_not_initialized"' "$W/nr_drop.json"
# top 混源：stats/queue/batch 是 runtime-free → 部分成功部分失败，必须走 rc=3
expect_rc "top 部分降级 → 3" 3 "$CLI" -s "$MOCK_SOCK" --no-color top
expect_grep "部分降级也给出成因" 'runtime not initialized|runtime 未初始化'
stop_mock

echo "== 2. log-level 写命令 =="
start_mock ""
expect_rc "log-level warn 退出码 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color log-level warn
expect_grep "log-level 回显 daemon 应答" 'Log level set to warn'
expect_rc "log-level 非法级别 → 用法错误 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color log-level nope
stop_mock

echo "== 3. 跨仓版本/schema 漂移告警（daemon 不下发 Version/MgmtSchema）=="
start_mock "MOCK_OLD_INFO=1"
expect_rc "旧 daemon 下查询仍可用 → 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color pipeline
expect_grep "身份缺失被显式告警（不静默当成一致）" '(未下发 Version|版本较旧|无法校验字段口径)'
stop_mock

echo "== 4. fail-closed：lend 字段缺失不得伪造数值 =="
start_mock "MOCK_NO_LEND=1"
expect_rc "cc-stats（无 lend）daemon 可达 → 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color cc-stats
expect_grep "lend 段标注未下发" '(daemon_not_published|未下发 lend 遥测)'
expect_ngrep "lend 段不得渲染伪水位" 'Free: 0 +Count: 0'
"$CLI" -s "$MOCK_SOCK" --no-color -j cc-stats >"$W/cc_nl.out" 2>&1
if python3 - "$W/cc_nl.out" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]["lend_arbitration"]
assert d["present"] is False, d
assert d["reason"] == "daemon_not_published", d
for k in ("free", "count", "high", "low", "switches", "free_ratio", "hit_ratio"):
    assert d[k] is None, (k, d[k])
PYEOF
then ok "JSON lend 全字段 null + reason（无伪零值）"; else bad "JSON lend 字段被伪造"; fi

# tx -j 直通的是 daemon 的 JSON 形态：lend 未发布时必须是 null（消费方据此判"取不到"），
# 凭 0 填出一个水位等于把"没有这组计数器"伪装成"池已耗尽"。
"$CLI" -s "$MOCK_SOCK" -j tx >"$W/tx_nl.json" 2>/dev/null
if python3 - "$W/tx_nl.json" <<'PYLEND'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
assert d["lend"] is None, d["lend"]
assert d["tx_packets"] == 900, d
PYLEND
then ok "tx -j：lend 未发布回 null，其余字段仍取实测值"; else bad "tx -j 的 lend 被伪造成数值"; fi
stop_mock

echo "== 5. 退出码契约（daemon 缺席）=="
rm -f "$SOCK"
expect_rc "查询不可达 → 2" 2 "$CLI" -s "$SOCK" --no-color io-plane
# 全失败汇总必须把成因钉到 errno：只说「不可达」分不清「路径不存在」与「文件在但无人监听」
# （后者是测试套件重跑后留下的孤儿 socket，daemon 本体往往还活着，处置完全相反）
expect_grep "不可达汇总行本身指名成因与 errno" '个查询全部失败.*errno=2'
# latency 自己的降级行同样要带 errno（双源视图不走 warnDaemonUnreachable 横幅）
"$CLI" -s "$SOCK" --no-color --latency-file "$W/no_such_latency.json" latency >"$W/lat_unreach.out" 2>&1
expect_grep "latency 把「问不到」的成因钉到 errno" '问不到.*errno=2' "$W/lat_unreach.out"
expect_rc "未知子命令 → 4" 4 "$CLI" -s "$SOCK" --no-color bogus-command
expect_rc "--help → 0" 0 "$CLI" --help
expect_rc "doctor：daemon 缺席降级码 2（不是 panic）" 2 "$CLI" -s "$SOCK" --no-color doctor
expect_rc "doctor -j：daemon 缺席降级码 2" 2 "$CLI" -s "$SOCK" --no-color -j doctor

echo "== 5b. daemon 不承认 show prometheus：成因来自回复分类，不是 errno =="
# 早于分位数导出的 daemon 回 "Unknown command"：连接层完全成功（errno=.SUCCESS），queryUds
# 却拿不到数据。只按 errno 归因会印出「问不到：无错误（errno=0）」——自相矛盾且不可行动
# （处置是升级 daemon，而不是查 socket）。
start_mock "EXPECT_NO_PROM=1" ".noprom"
"$CLI" -s "$MOCK_SOCK" --no-color --latency-file "$W/no_such_latency.json" latency >"$W/lat_noprom.out" 2>&1
expect_rc "latency（分位数源被 daemon 拒认）→ 3 部分降级" 3 "$CLI" -s "$MOCK_SOCK" --no-color --latency-file "$W/no_such_latency.json" latency
expect_grep "latency 说明这条命令不被 daemon 承认" '问不到：daemon 不承认这条命令' "$W/lat_noprom.out"
if grep -q '无错误（errno=0）' "$W/lat_noprom.out"; then bad "latency 拿 errno=0 当成因（自相矛盾文案回归）"; else ok "latency 不把 errno=0 写成成因"; fi
"$CLI" -s "$MOCK_SOCK" --no-color -j latency --latency-file "$W/no_such_latency.json" >"$W/lat_noprom.json" 2>/dev/null
json_ok "daemon 拒认 prometheus 时 latency -j 仍是合法信封" "$W/lat_noprom.json"
expect_grep "latency -j 成因码与文本同源" '"reason":"source_unreachable"' "$W/lat_noprom.json"
expect_grep "latency -j reason_detail 交代版本不认" '不承认这条命令' "$W/lat_noprom.json"
stop_mock

echo "== 6. --output 覆盖保护 =="
start_mock ""
NONEMPTY="$W/nonempty.txt"; printf 'PREVIOUS-DATA\n' > "$NONEMPTY"
expect_rc "--output 指向非空文件默认拒绝 → 4" 4 "$CLI" -s "$MOCK_SOCK" --output "$NONEMPTY" workers
if grep -q PREVIOUS-DATA "$NONEMPTY"; then ok "被拒绝的 --output 未截断原文件"; else bad "原文件被截断"; fi
expect_rc "--output --force 允许覆盖 → 0" 0 "$CLI" -s "$MOCK_SOCK" --output "$NONEMPTY" --force workers
if grep -q PREVIOUS-DATA "$NONEMPTY"; then bad "--force 未生效（旧内容仍在）"; else ok "--force 覆盖写入生效"; fi
expect_grep "--force 后文件含 workers 表" 'SHARD' "$NONEMPTY"
EMPTY="$W/empty.txt"; : > "$EMPTY"
expect_rc "--output 指向空文件无需 --force → 0" 0 "$CLI" -s "$MOCK_SOCK" --output "$EMPTY" workers
stop_mock

echo "== 7. 单源降级：报「不可用」而不是 0，退出码 3 =="
start_mock "MOCK_FAIL_CMDS=show_queue"
expect_rc "nic（show queue 失效）→ 3 部分降级" 3 "$CLI" -s "$MOCK_SOCK" --no-color nic
expect_grep "失效源被点名" '数据源.*不可达.*show queue'
expect_grep "不可达时给占位值说明" '占位值'
expect_rc "nic -j（show queue 失效）→ 3" 3 "$CLI" -s "$MOCK_SOCK" --no-color -j nic
"$CLI" -s "$MOCK_SOCK" --no-color -j nic >"$W/nic_fail.json" 2>"$W/nic_fail.err"
if python3 - "$W/nic_fail.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
# 不可达的子段必须是 null（不是 {}），且 unavailable_sources 用 data 字段名点名
assert d["queue"] is None, d
assert "queue" in d["unavailable_sources"], d
# 存活的子段不得被误报为失效
assert "flow" not in d["unavailable_sources"], d
assert d["flow"] is not None, d
PYEOF
then ok "JSON 不可达子段=null 且 unavailable_sources 点名 queue"; else bad "JSON 未上报失效源"; fi
expect_rc "watch-diff 遇到单源降级时退出 3" 3 "$CLI" -s "$MOCK_SOCK" --no-color -j --watch 1 --count 1 --watch-diff nic
expect_grep "watch-diff 不用降级样本建立基线" '本轮遥测不完整，基线保持不变'
expect_ngrep "watch-diff 未输出降级基线" '全量快照作为基线'
stop_mock

echo "== 8. 选项作用域裁决（静默忽略等于骗调用方）=="
start_mock ""
expect_rc "--limit 用在非 ss → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color --limit 3 top
expect_rc "--state 用在非 ss → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color --state estab ring-depth
expect_rc "--watch-diff 缺 --watch → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color --watch-diff -j top
expect_rc "--watch-diff 缺 -j → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color --watch-diff --watch 1 top
expect_rc "--sort 未知键 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color ss --sort recv_q
expect_rc "mirror 未知动作 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color mirror nope
expect_rc "stats 拼错的子参数 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color stats --verify-shmm
expect_rc "stats 陌生位置参数 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color metrics nope
expect_rc "--drift-tolerance 缺取值 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color stats --drift-tolerance
expect_rc "--drift-tolerance= 空取值 → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color stats --drift-tolerance=
expect_rc "completion 未知 shell → 4" 4 "$CLI" -s "$MOCK_SOCK" --no-color completion powershell
expect_rc "completion fish → 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color completion fish
# 合法写法不能被新校验误伤：全局选项跟在子命令后面仍须生效
expect_rc "stats -j（全局选项后置）→ 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color stats -j
# --verify-shm 的对账结果取决于本机是否真有 stats.bin（漂移时 rc=3），不稳定的码不能写进断言；
# 这里只断言「两个子参数都被接受」——即不得是用法错误 4。
"$CLI" -s "$MOCK_SOCK" --no-color stats --verify-shm --drift-tolerance 0.5 >/dev/null 2>&1
vs_rc=$?
if [[ "$vs_rc" != 4 ]]; then ok "stats --verify-shm --drift-tolerance 0.5 被接受 (rc=$vs_rc)"
else bad "stats 合法子参数被判为用法错误 4"; fi
"$CLI" -s "$MOCK_SOCK" --no-color -j mirror nope >"$W/mirror.json" 2>"$W/mirror.err"
expect_grep "mirror 未知动作在 JSON 里也说清" 'unknown_action' "$W/mirror.json"

echo "== 9. ss 过滤参数（命中数与返回数分开）=="
expect_rc "ss --limit 1 → 0" 0 "$CLI" -s "$MOCK_SOCK" --no-color ss --limit 1
expect_grep "过滤模式自渲染并给出命中/原始/显示" '命中 .* / 原始'
"$CLI" -s "$MOCK_SOCK" --no-color -j ss --sort recvq --limit 1 >"$W/ss_j.json" 2>"$W/ss_j.err"
if python3 - "$W/ss_j.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
assert "sort=recvq" in d["selector"], d["selector"]
assert "limit=1" in d["selector"], d["selector"]
assert d["sockets_truncated"] is True or d["socket_matched"] <= 1, d
assert d["socket_total"] >= d["socket_matched"], d
PYEOF
then ok "ss JSON 回显 selector + total/matched 不串位"; else bad "ss JSON 选择子回显或计数不对"; fi
expect_rc "ss --state 非法值不报错但命中 0 行" 0 "$CLI" -s "$MOCK_SOCK" --no-color ss --state nosuchstate

echo "== 10. 帮助/补全单一来源 =="
"$CLI" --help >"$W/help.out" 2>&1
"$CLI" completion zsh >"$W/zsh.out" 2>&1
"$CLI" completion fish >"$W/fish.out" 2>&1
# 子命令名必须作为独立单词出现在 --help 里。不拆「命令列」是因为那一列带别名与
# 参数占位（`flow, nic`、`dump-parse <file>`），列切分本身就是一种双维护；
# 逐列对应关系已由 `zig build test` 里的 USAGE 结构断言锁住。
help_missing=0
for c in top ss nic ring-depth bpf-state cc-stats conn-stats dump-parse mirror completion doctor; do
  grep -qw -- "$c" "$W/help.out" || { bad "--help 里没有子命令 ${c}"; help_missing=$((help_missing+1)); }
  grep -qE "'${c}:" "$W/zsh.out" || { bad "zsh 补全里没有子命令 ${c}"; help_missing=$((help_missing+1)); }
  grep -qE -- "-a \"${c}\"" "$W/fish.out" || { bad "fish 补全里没有子命令 ${c}"; help_missing=$((help_missing+1)); }
done
[[ $help_missing == 0 ]] && ok "USAGE 与 zsh/fish 补全都覆盖全子命令清单（单一来源生效）"
for opt in --watch-diff --limit --state --sort; do
  if grep -qF -- "$opt" "$W/help.out"; then ok "--help 说明了选项 $opt"; else bad "--help 缺选项 $opt 的说明"; fi
done
stop_mock

echo "== 11. --watch-diff 增量（MOCK_STEP 驱动计数器上涨）=="
start_mock "MOCK_STEP=50"
"$CLI" -s "$MOCK_SOCK" --no-color -j --watch 1 --count 2 --watch-diff top >"$W/wd.out" 2>&1
expect_grep "首轮建立基线" '全量快照作为基线' "$W/wd.out"
expect_grep "次轮只报变化项" '第 2 轮增量' "$W/wd.out"
# 断言路径用 daemon 真实形态的键（writeAllJson 的 data.flow.ingress_packets）：
# 旧的 throughput.rx_packets 是 fixture 自创的顶层表，跟着假形态断言等于自证清白。
expect_grep "入向包数的正增量被列出" 'data\.flow\.ingress_packets.*Δ[1-9]' "$W/wd.out"
# 首轮没有基线：只能说「全量快照」，不能报出一个所自不明的 Δ/速率
if grep -q '第 1 轮增量' "$W/wd.out"; then bad "首轮不应出现增量表"; sed 's/^/      | /' "$W/wd.out" | head -8
else ok "首轮只给基线快照，不出增量表"; fi
expect_rc "all -j --watch-diff 可捕获聚合视图" 0 "$CLI" -s "$MOCK_SOCK" --no-color -j --watch 1 --count 1 --watch-diff all
expect_grep "all 聚合视图可建立基线" '全量快照作为基线'
stop_mock

echo "== 12. README 与 --help 的选项面同源 =="
# 文档口径必须是实际代码：--help 里能用的选项在 README 里没记上，就等于让下一个运维
# 拿一份过时的文档做判断。只取「全局选项:」那一段（避免把子命令说明里提到的词当成选项面）。
README_MD="$(cd "$(dirname "$0")/.." && pwd)/README.md"
"$CLI" --help >"$W/help.out" 2>&1
opts=$(awk '/^全局选项:/{f=1;next} f && /^[[:space:]]*$/{exit} f' "$W/help.out" | grep -oE -- '--[a-z][a-z-]*' | sort -u)
n_opt=0; n_miss=0
for o in $opts; do
  n_opt=$((n_opt+1))
  grep -qF -- "$o" "$README_MD" || { bad "README 未记录选项 $o"; n_miss=$((n_miss+1)); }
done
# 提取异常也不能算绿：只抓到 3 项就“全部命中”是假绿
if [[ $n_opt -lt 20 ]]; then bad "README 选项面提取异常（只取到 $n_opt 项）"
elif [[ $n_miss -eq 0 ]]; then ok "README 覆盖 --help 全部长选项（$n_opt 项）"; fi

echo
echo "== E2E 汇总: pass=${pass} fail=${fail} =="
[[ $fail == 0 ]] || exit 1
