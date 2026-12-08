#!/usr/bin/env bash
# ============================================================
# 改动栈识别示例库（供 scripts/ci.sh 的 gate 使用）
# 规则：
#   各子项目前缀 → 对应栈；纯文档/元数据 → 不触发代码栈；
#   scripts/**、deploy/**、.pre-commit-config.yaml 与未知路径 → 全栈（防「改脚本零检查」假绿）。
# 输出：全局变量 CI_STACKS 数组 + CI_* 标志位；调用方负责 ROOT_DIR 已定义。
# ============================================================

ALL_STACKS=(java ai user-web admin-web)

ci_add_stack() {
  local stack="$1" existing
  if (( ${#CI_STACKS[@]} > 0 )); then
    for existing in "${CI_STACKS[@]}"; do
      [[ "${existing}" == "${stack}" ]] && return 0
    done
  fi
  CI_STACKS+=("${stack}")
}

# 参数 base：git 基线引用；空串表示全量（--full / 无基线分支）
ci_compute_changes() {
  local base="${1:-}"
  CI_STACKS=()
  CI_INFRA_CHANGED=0
  CI_PRECOMMIT_CHANGED=0
  CI_MIGRATIONS_CHANGED=0
  CI_JAVA_SPEC_CHANGED=0
  CI_AI_SPEC_CHANGED=0

  if [[ -z "${base}" ]]; then
    CI_STACKS=("${ALL_STACKS[@]}")
    CI_INFRA_CHANGED=1
    CI_MIGRATIONS_CHANGED=1
    CI_JAVA_SPEC_CHANGED=1
    CI_AI_SPEC_CHANGED=1
    return 0
  fi

  if ! git -C "${ROOT_DIR}" rev-parse --verify "${base}" >/dev/null 2>&1; then
    echo "[CI 失败] 改动基线无效：${base}" >&2
    return 1
  fi

  # 已提交（base..HEAD）+ 工作区 + 未跟踪，排序去重
  local files
  files="$(
    {
      git -C "${ROOT_DIR}" diff --name-only "${base}"..HEAD 2>/dev/null || true
      git -C "${ROOT_DIR}" diff --name-only 2>/dev/null || true
      git -C "${ROOT_DIR}" ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  )"

  local f
  while IFS= read -r f; do
    [[ -z "${f}" ]] && continue
    case "${f}" in
      backend-java/*)
        ci_add_stack java
        [[ "${f}" == backend-java/src/main/resources/db/migration/* ]] && CI_MIGRATIONS_CHANGED=1
        [[ "${f}" == backend-java/docs/openapi/api.yaml ]] && CI_JAVA_SPEC_CHANGED=1
        ;;
      backend-ai/*)
        ci_add_stack ai
        [[ "${f}" == backend-ai/docs/openapi/ai.json ]] && CI_AI_SPEC_CHANGED=1
        ;;
      user-web/*)
        ci_add_stack user-web
        ;;
      admin-web/*)
        ci_add_stack admin-web
        ;;
      docs/* | *.md | .gitignore | .gitattributes | scripts/logs/*)
        # 纯文档/元数据：不触发代码栈
        ;;
      .pre-commit-config.yaml)
        CI_PRECOMMIT_CHANGED=1
        CI_INFRA_CHANGED=1
        ;;
      *)
        # scripts/**、deploy/** 与未知根路径：保守全量防假绿
        CI_INFRA_CHANGED=1
        ;;
    esac
  done <<<"${files}"

  if (( CI_INFRA_CHANGED )); then
    CI_STACKS=("${ALL_STACKS[@]}")
    CI_MIGRATIONS_CHANGED=1
    CI_JAVA_SPEC_CHANGED=1
    CI_AI_SPEC_CHANGED=1
  fi

  return 0
}
