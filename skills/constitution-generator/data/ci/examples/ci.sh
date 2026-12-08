#!/usr/bin/env bash
# ============================================================
# 本地双层 CI 编排脚本示例（慢层 gate + 合干层 all）
# 核心特性：
#   1. 动态资源感知调度：5s 后台采样器 + 滞回带闭环调档（内存 <2GB 红线降 1 槽）
#   2. 多 worktree 执行区隔离：四变量全设/全不设 fail-fast 断言，按区派生质量库/Redis DB/冒烟端口
#   3. 覆盖率分层：gate/单栈跳过覆盖率控时长；all 强制 ≥80% 行覆盖率
#   4. Windows 进程树杀：失败时经 /proc/<pid>/winpid + taskkill /F /T 清理孤儿进程
# 使用时按项目实际服务名、容器名、库名、JDK 路径裁剪。
# ============================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="${ROOT_DIR}/scripts/logs"
ENV_FILE="${ROOT_DIR}/deploy/.env"
PG_CONTAINER="${CI_PG_CONTAINER:-app-pg}"
PG_USER="${CI_PG_USER:-app}"
REDIS_CONTAINER="${CI_REDIS_CONTAINER:-app-redis}"

# ---------- 动态资源感知开关 ----------
CI_DYNAMIC="${CI_DYNAMIC:-1}"
CI_JOBS_EXPLICIT=0; [[ -n "${CI_JOBS+x}" ]] && CI_JOBS_EXPLICIT=1
CI_JOBS="${CI_JOBS:-2}"
CI_VITEST_WORKERS_EXPLICIT=0; [[ -n "${CI_VITEST_WORKERS+x}" ]] && CI_VITEST_WORKERS_EXPLICIT=1
CI_VITEST_WORKERS="${CI_VITEST_WORKERS:-2}"

# ---------- 执行区四变量隔离断言（全设或全不设） ----------
read_env_var() {
  (grep -E "^$1=" "${ENV_FILE}" 2>/dev/null || true) | head -1 | cut -d= -f2- | tr -d '\r'
}

EXEC_AREA="$(read_env_var EXEC_AREA)"
CI_SMOKE_PORT_RAW="$(read_env_var CI_SMOKE_PORT)"
CI_TEST_DB_JAVA_RAW="$(read_env_var CI_TEST_DB_JAVA)"
CI_TEST_DB_AI_RAW="$(read_env_var CI_TEST_DB_AI)"

EXEC_AREA_CONF=()
[[ -n "${EXEC_AREA}" ]] && EXEC_AREA_CONF+=("${EXEC_AREA}")
[[ -n "${CI_SMOKE_PORT_RAW}" ]] && EXEC_AREA_CONF+=("${CI_SMOKE_PORT_RAW}")
[[ -n "${CI_TEST_DB_JAVA_RAW}" ]] && EXEC_AREA_CONF+=("${CI_TEST_DB_JAVA_RAW}")
[[ -n "${CI_TEST_DB_AI_RAW}" ]] && EXEC_AREA_CONF+=("${CI_TEST_DB_AI_RAW}")
if (( ${#EXEC_AREA_CONF[@]} != 0 && ${#EXEC_AREA_CONF[@]} != 4 )); then
  echo "[CI 失败] deploy/.env 执行区四变量（EXEC_AREA/CI_SMOKE_PORT/CI_TEST_DB_JAVA/CI_TEST_DB_AI）须全设或全不设，当前仅设 ${#EXEC_AREA_CONF[@]} 个" >&2
  exit 1
fi

CI_SMOKE_PORT="${CI_SMOKE_PORT_RAW:-9300}"
CI_TEST_DB_JAVA="${CI_TEST_DB_JAVA_RAW:-2}"
CI_TEST_DB_AI="${CI_TEST_DB_AI_RAW:-3}"
QUALITY_JAVA_DB="app_quality_java${EXEC_AREA:+_${EXEC_AREA}}"
QUALITY_AI_DB="app_quality_ai${EXEC_AREA:+_${EXEC_AREA}}"

source "${ROOT_DIR}/scripts/lib/ci_change.sh"

STAGE_NO=0
stage() { STAGE_NO=$((STAGE_NO + 1)); echo; echo "======== [${STAGE_NO}] $1 ========"; }
fail()  { echo "[CI 失败] $1（阶段 ${STAGE_NO}）" >&2; exit 1; }

# ---------- 质量库 URL 末段替换（防静默失配直连开发库） ----------
ci_db_url() {
  local key="$1" db="$2" url replaced
  url="$(read_env_var "${key}")"
  [[ -z "${url}" ]] && fail "deploy/.env 缺少 ${key}"
  replaced="$(printf '%s' "${url}" | sed -E "s#/[^/?]+([?].*)?\$#/${db}\\1#")"
  [[ "${replaced}" == "${url}" ]] && fail "${key} 未能替换为质量库 ${db}（URL 末段无法识别）"
  printf '%s' "${replaced}"
}

ensure_quality_db() {
  local db="$1" create_out
  if docker exec -i "${PG_CONTAINER}" psql -U "${PG_USER}" -d postgres -tAc \
    "SELECT 1 FROM pg_database WHERE datname='${db}';" 2>/dev/null | grep -q 1; then
    return 0
  fi
  if create_out="$(docker exec -i "${PG_CONTAINER}" psql -U "${PG_USER}" -d postgres -c "CREATE DATABASE \"${db}\" OWNER ${PG_USER};" 2>&1)"; then
    return 0
  fi
  # 并行首跑竞态容忍：psql 默认 verbosity 输出 "already exists"（不含 SQLSTATE 42P04）
  printf '%s' "${create_out}" | grep -q "already exists" && return 0
  fail "质量库 ${db} 创建失败：${create_out}"
}

# ---------- 动态资源感知调度器 ----------
CI_RES_STATE="${LOG_DIR}/ci-res.state"
CI_RES_MON_PID=""
CI_PERMITS=2; CI_MAX_JOBS=4; CI_LOAD=50; CI_AVAIL=999999

ci_sample_load_pct() {
  local v=""
  if command -v wmic >/dev/null 2>&1; then
    v="$(wmic CPU get LoadPercentage 2>/dev/null | grep -Eo '[0-9]+' | head -1)"
  elif [[ -r /proc/stat ]]; then
    v="$(awk '/^cpu /{u=$2+$4; t=$2+$4+$5; if(t>0) printf "%d", u*100/t}' /proc/stat)"
  fi
  [[ "${v}" =~ ^[0-9]+$ ]] || v=50
  printf '%s' "${v}"
}

ci_sample_avail_mb() {
  local kb=""
  if command -v wmic >/dev/null 2>&1; then
    kb="$(wmic OS get FreePhysicalMemory 2>/dev/null | grep -Eo '[0-9]+' | head -1)"
  elif [[ -r /proc/meminfo ]]; then
    kb="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
  fi
  [[ "${kb}" =~ ^[0-9]+$ ]] || kb=0
  printf '%s' "$(( kb / 1024 ))"
}

ci_res_monitor_start() {
  (
    while true; do
      printf '%s\n%s\n' "$(ci_sample_load_pct)" "$(ci_sample_avail_mb)" > "${CI_RES_STATE}.tmp" 2>/dev/null
      mv -f "${CI_RES_STATE}.tmp" "${CI_RES_STATE}" 2>/dev/null
      sleep 5
    done
  ) &
  CI_RES_MON_PID=$!
}

ci_res_monitor_stop() {
  [[ -n "${CI_RES_MON_PID}" ]] && { kill "${CI_RES_MON_PID}" 2>/dev/null || true; wait "${CI_RES_MON_PID}" 2>/dev/null || true; CI_RES_MON_PID=""; }
}

ci_read_res() {
  CI_LOAD=50; CI_AVAIL=999999
  if [[ -f "${CI_RES_STATE}" ]]; then
    CI_LOAD="$(sed -n '1p' "${CI_RES_STATE}" 2>/dev/null || echo 50)"
    CI_AVAIL="$(sed -n '2p' "${CI_RES_STATE}" 2>/dev/null || echo 999999)"
    [[ "${CI_LOAD}" =~ ^[0-9]+$ ]] || CI_LOAD=50
    [[ "${CI_AVAIL}" =~ ^[0-9]+$ ]] || CI_AVAIL=999999
  fi
}

ci_adjust_permits() {
  ci_read_res
  local p
  if (( CI_AVAIL < 2048 || CI_LOAD >= 90 )); then p=1
  elif (( CI_LOAD >= 75 )); then p=$(( CI_PERMITS > 1 ? CI_PERMITS - 1 : 1 ))
  elif (( CI_LOAD <= 45 && CI_AVAIL >= 6144 )); then p=$(( CI_PERMITS < CI_MAX_JOBS ? CI_PERMITS + 1 : CI_MAX_JOBS ))
  else p="${CI_PERMITS}"; fi
  (( p > CI_MAX_JOBS )) && p="${CI_MAX_JOBS}"; (( p < 1 )) && p=1
  if (( p != CI_PERMITS )); then
    echo "  [调档] 并行槽 ${CI_PERMITS}→${p}（CPU ${CI_LOAD}% / 可用 ${CI_AVAIL}MB）"
    CI_PERMITS="${p}"
  fi
}

ci_vitest_workers_now() {
  ci_read_res
  local cores="${NUMBER_OF_PROCESSORS:-$(nproc 2>/dev/null || echo 8)}"
  local free=$(( cores * (100 - CI_LOAD) / 100 ))
  local w=$(( free - ${1:-0} - 1 ))
  (( w > 4 )) && w=4; (( w < 1 )) && w=1
  printf '%s' "${w}"
}

# ---------- 并行池（含 Windows 进程树杀） ----------
run_parallel() {
  local mode="$1"; shift
  local -a queue=("$@")
  local jobs="${CI_JOBS}"
  CI_PERMITS="${jobs}"; CI_MAX_JOBS="${jobs}"
  rm -f "${CI_RES_STATE}" 2>/dev/null || true

  if (( CI_DYNAMIC == 1 && CI_JOBS_EXPLICIT == 0 )); then
    local cores="${NUMBER_OF_PROCESSORS:-$(nproc 2>/dev/null || echo 8)}"
    CI_LOAD="$(ci_sample_load_pct)"; CI_AVAIL="$(ci_sample_avail_mb)"
    local usable=$(( cores * (100 - CI_LOAD) * 75 / 10000 )); (( usable < 1 )) && usable=1
    local mem_slots=$(( CI_AVAIL / 2500 )); (( mem_slots < 1 )) && mem_slots=1
    jobs=$(( usable < mem_slots ? usable : mem_slots ))
    (( jobs > 4 )) && jobs=4; (( jobs < 1 )) && jobs=1
    CI_PERMITS="${jobs}"; CI_MAX_JOBS=4
    ci_res_monitor_start
    echo "  [动态] 初始并行槽 ${jobs}（${cores} 核，CPU ${CI_LOAD}% / 可用 ${CI_AVAIL}MB）"
  fi

  local -A pid_stack=() start_ts=()
  local running=0 failed=0
  mkdir -p "${LOG_DIR}"
  rm -f "${LOG_DIR}"/ci-*.status "${LOG_DIR}"/ci-*.time

  launch() {
    local s="$1" pid
    if (( CI_DYNAMIC == 1 && CI_VITEST_WORKERS_EXPLICIT == 0 )); then
      case "${s}" in user-web | admin-web) export CI_VITEST_WORKERS="$(ci_vitest_workers_now "${running}")" ;; esac
    fi
    start_ts["${s}"]="$(date +%s)"
    ( run_stack "${s}" "${mode}" ) >"${LOG_DIR}/ci-${s}.log" 2>&1 &
    pid=$!; pid_stack["${pid}"]="${s}"; running=$((running + 1))
    echo "  [启动] ${s}（pid ${pid}）"
  }

  reap() {
    local done_pid="" st=0 stack="" elapsed=0
    wait -n -p done_pid || st=$?
    [[ -z "${done_pid}" ]] && return 1
    stack="${pid_stack[${done_pid}]:-unknown}"; unset "pid_stack[${done_pid}]" 2>/dev/null || true
    running=$((running - 1)); elapsed=$(( $(date +%s) - ${start_ts[${stack}]:-$(date +%s)} ))
    echo "${st}" >"${LOG_DIR}/ci-${stack}.status"; echo "${elapsed}" >"${LOG_DIR}/ci-${stack}.time"
    if (( st != 0 )); then
      echo "[失败] ${stack}（退出码 ${st}，耗时 ${elapsed}s）" >&2
      tail -40 "${LOG_DIR}/ci-${stack}.log" >&2 || true; failed=1
    else
      echo "[通过] ${stack}（耗时 ${elapsed}s）"
    fi
  }

  local stack pid
  for stack in "${queue[@]}"; do
    (( failed )) && break
    while (( running >= CI_PERMITS )); do
      reap || break; (( failed )) && break
      (( CI_DYNAMIC == 1 && CI_JOBS_EXPLICIT == 0 )) && ci_adjust_permits
    done
    (( failed )) && break
    launch "${stack}"
  done
  while (( running > 0 )); do reap || break; (( failed )) && break; done
  ci_res_monitor_stop

  if (( failed )); then
    for pid in "${!pid_stack[@]}"; do
      local winpid; winpid="$(cat "/proc/${pid}/winpid" 2>/dev/null || true)"
      [[ -n "${winpid}" ]] && command -v taskkill >/dev/null 2>&1 && taskkill //F //T //PID "${winpid}" >/dev/null 2>&1 || true
      kill "${pid}" 2>/dev/null || true
    done
    wait 2>/dev/null || true
    return 1
  fi
}

# run_stack() 按项目实际栈实现（参考 data/ci/{java,python,typescript}.md）
