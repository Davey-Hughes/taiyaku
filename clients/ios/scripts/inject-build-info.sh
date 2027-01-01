#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "${IOS_DIR}/../.." && pwd)"
PLIST=""
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${INFOPLIST_PATH:-}" ]]; then
  PLIST="${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --plist)
      if [[ $# -lt 2 ]]; then
        echo "error: --plist requires a path" >&2
        exit 2
      fi
      PLIST="$2"
      shift 2
      ;;
    --repo)
      if [[ $# -lt 2 ]]; then
        echo "error: --repo requires a directory" >&2
        exit 2
      fi
      REPO_DIR="$2"
      shift 2
      ;;
    *)
      echo "usage: $(basename "$0") [--plist <path>] [--repo <dir>]" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${PLIST}" ]]; then
  echo "error: target Info.plist path is required via --plist or TARGET_BUILD_DIR/INFOPLIST_PATH" >&2
  exit 1
fi

if [[ ! -f "${PLIST}" ]]; then
  echo "error: target Info.plist not found at ${PLIST}" >&2
  exit 1
fi

# The lane goes into a PlistBuddy command, which drops a quoted value and still exits 0.
# Checked before the plist is touched.
if [[ -n "${TAIYAKU_TRY_LANE:-}" ]] && ! ( export LC_ALL=C; [[ "${TAIYAKU_TRY_LANE}" =~ ^[A-Za-z0-9._/-]+$ ]] ); then
  echo "error: TAIYAKU_TRY_LANE may hold only A-Z, a-z, 0-9, '.', '_', '/' and '-': ${TAIYAKU_TRY_LANE}" >&2
  exit 1
fi

# Only the exact word, so that no copy sells the unlock by accident.
IS_APP_STORE="false"
if [[ "${TAIYAKU_APP_STORE:-}" == "YES" ]]; then
  IS_APP_STORE="true"
fi
if [[ "${IS_APP_STORE}" == "true" && -n "${TAIYAKU_TRY_LANE:-}" ]]; then
  echo "error: TAIYAKU_APP_STORE=YES does not go with TAIYAKU_TRY_LANE: a try app sells nothing" >&2
  exit 1
fi

# Xcode takes whatever PNGs are there, and a try render that was cut short leaves its colour, or a mix.
# TARGET_BUILD_DIR is Xcode's: a plist given by hand comes with no icons.
if [[ -n "${TARGET_BUILD_DIR:-}" ]]; then
  APP="the regular app"
  REPAIR="run clients/ios/scripts/render-app-icon.sh and build again"
  if [[ -n "${TAIYAKU_TRY_LANE:-}" ]]; then
    APP="a try app"
    REPAIR="build it with scripts/try-app.mjs"
  fi
  COLOUR_FILE="${IOS_DIR}/.build/app-icon-colour"
  ICONS="an unfinished or older render"
  if [[ -f "${COLOUR_FILE}" ]]; then
    ICONS="the regular app"
    [[ -z "$(cat "${COLOUR_FILE}")" ]] || ICONS="a try app"
  fi
  if [[ "${ICONS}" != "${APP}" ]]; then
    echo "error: this is a build of ${APP}, and the app icons are those of ${ICONS}; ${REPAIR}" >&2
    exit 1
  fi
fi

PLIST_BUDDY="/usr/libexec/PlistBuddy"

# Clear stale metadata first so incremental builds never retain an old commit.
"${PLIST_BUDDY}" -c "Delete :TaiyakuGitCommit" "${PLIST}" 2>/dev/null || true
"${PLIST_BUDDY}" -c "Delete :TaiyakuGitDirty" "${PLIST}" 2>/dev/null || true
"${PLIST_BUDDY}" -c "Delete :TaiyakuTryLane" "${PLIST}" 2>/dev/null || true
"${PLIST_BUDDY}" -c "Delete :TaiyakuTryAccent" "${PLIST}" 2>/dev/null || true
"${PLIST_BUDDY}" -c "Delete :TaiyakuTryReaderAccent" "${PLIST}" 2>/dev/null || true
"${PLIST_BUDDY}" -c "Delete :TaiyakuAppStore" "${PLIST}" 2>/dev/null || true

is_full_hash() {
  ( export LC_ALL=C; [[ "$1" =~ ^[0-9a-f]{40}$ ]] )
}

# Strip inherited git env overrides and avoid taking optional index locks
# during concurrent builds, matching crates/taiyaku-serve/build.rs.
run_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR GIT_OPTIONAL_LOCKS=0 \
    git -C "${REPO_DIR}" "$@"
}

COMMIT_HASH=""
IS_DIRTY="false"

if is_full_hash "${TAIYAKU_COMMIT:-}"; then
  COMMIT_HASH="${TAIYAKU_COMMIT}"
  IS_DIRTY="false"
elif [[ -d "${REPO_DIR}" ]] && command -v git >/dev/null 2>&1; then
  CANONICAL_REPO_DIR="$(cd -P "${REPO_DIR}" && pwd -P)"
  TOPLEVEL="$(run_git rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -n "${TOPLEVEL}" && -d "${TOPLEVEL}" ]]; then
    CANONICAL_TOPLEVEL="$(cd -P "${TOPLEVEL}" && pwd -P)"
    if [[ "${CANONICAL_TOPLEVEL}" == "${CANONICAL_REPO_DIR}" ]]; then
      HEAD_HASH="$(run_git rev-parse HEAD 2>/dev/null || true)"
      if is_full_hash "${HEAD_HASH}"; then
        if STATUS_OUTPUT="$(run_git status --porcelain --untracked-files=no 2>/dev/null)"; then
          COMMIT_HASH="${HEAD_HASH}"
          if [[ -n "${STATUS_OUTPUT}" ]]; then
            IS_DIRTY="true"
          fi
        fi
      fi
    fi
  fi
fi

if [[ -n "${COMMIT_HASH}" ]]; then
  "${PLIST_BUDDY}" -c "Add :TaiyakuGitCommit string ${COMMIT_HASH}" "${PLIST}"
  "${PLIST_BUDDY}" -c "Add :TaiyakuGitDirty bool ${IS_DIRTY}" "${PLIST}"
fi

if [[ "${IS_APP_STORE}" == "true" ]]; then
  "${PLIST_BUDDY}" -c "Add :TaiyakuAppStore bool true" "${PLIST}"
fi

if [[ -n "${TAIYAKU_TRY_LANE:-}" ]]; then
  "${PLIST_BUDDY}" -c "Add :TaiyakuTryLane string ${TAIYAKU_TRY_LANE}" "${PLIST}"
  "${PLIST_BUDDY}" -c "Add :TaiyakuTryAccent string ${TAIYAKU_TRY_ACCENT:-}" "${PLIST}"
  "${PLIST_BUDDY}" -c "Add :TaiyakuTryReaderAccent string ${TAIYAKU_TRY_READER_ACCENT:-}" "${PLIST}"
  # A try app claims no links: two apps with one link scheme, and iOS opens either.
  "${PLIST_BUDDY}" -c "Delete :CFBundleURLTypes" "${PLIST}" 2>/dev/null || true
fi
