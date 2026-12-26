#!/usr/bin/env bash
# =============================================================
# backup-common.sh — Prometheus/Loki 백업·복구 공통 함수 라이브러리
# (plg-stack: specs/001-prometheus-loki-backup-recovery)
# =============================================================
# 사용법:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/backup-common.sh"
#
# 이 파일은 스탠드얼론 실행하지 않는다. backup.sh / restore.sh가
# source 로 불러다 쓴다.
#
# 의존:
#   - bash 4+
#   - oci CLI (--profile 기능)
#   - curl, jq, tar, gzip
#
# 규칙:
#   - bash -euo pipefail (호출 스크립트가 설정)
#   - snake_case, 4-space indentation, shellcheck 호환
#   - 한국어 주석
#   - 표준 출력에는 스크립트 결과만, 로그는 stderr로 (Alloy가 stdout/stderr 모두 수집)

# ═══════════════════════════════════════════════════════════
# 상수 (호출 스크립트가 override 가능)
# ═══════════════════════════════════════════════════════════

: "${BACKUP_TMP_DIR:=/mnt/monitoring/backup-tmp}"
: "${TEXTFILE_DIR:=/var/lib/node_exporter/textfile_collector}"
: "${OCI_RETRY_MAX:=3}"
: "${OCI_RETRY_BASE_SLEEP:=5}"

# ═══════════════════════════════════════════════════════════
# ① 로깅
# ═══════════════════════════════════════════════════════════

# log <LEVEL> <MSG...>
# 표준 에러로 [ISO8601 UTC] [LEVEL] [pid] MSG 형식 출력
log() {
    local level="$1"; shift
    local msg="$*"
    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '[%s] [%-5s] [pid=%d] %s\n' "$ts" "$level" "$$" "$msg" >&2
}

# ═══════════════════════════════════════════════════════════
# ② 환경 변수 검증
# ═══════════════════════════════════════════════════════════

# require_env VAR1 VAR2 ...
# 미설정 변수가 있으면 로그 남기고 exit 1
require_env() {
    local missing=()
    local v
    for v in "$@"; do
        if [[ -z "${!v:-}" ]]; then
            missing+=("$v")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        log ERROR "필수 환경 변수 누락: ${missing[*]}"
        return 1
    fi
}

# require_cmd CMD1 CMD2 ...
# 명령이 PATH에 없으면 exit 1
require_cmd() {
    local missing=()
    local c
    for c in "$@"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            missing+=("$c")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        log ERROR "필수 명령 미설치: ${missing[*]}"
        return 1
    fi
}

# ═══════════════════════════════════════════════════════════
# ③ 재시도 유틸
# ═══════════════════════════════════════════════════════════

# run_with_retry <max_attempts> <cmd...>
# 실패 시 지수 백오프. 최종 실패 시 마지막 exit code 리턴.
run_with_retry() {
    local max="$1"; shift
    local attempt=1
    local sleep_sec="$OCI_RETRY_BASE_SLEEP"
    local rc=0

    while (( attempt <= max )); do
        # 주의: `if "$@"; then ...; fi` 다음의 $?는 if문(=0)을 잡아 실패를 은폐한다.
        # `"$@" && return 0` 형태로 명령의 실제 종료코드를 rc에 담는다.
        "$@" && return 0
        rc=$?
        if (( attempt < max )); then
            log WARN "명령 실패 (exit=$rc, 시도 $attempt/$max), ${sleep_sec}s 후 재시도: $*"
            sleep "$sleep_sec"
            sleep_sec=$(( sleep_sec * 2 ))
        fi
        attempt=$(( attempt + 1 ))
    done
    log ERROR "명령 최종 실패 (${max}회 시도): $*"
    return "$rc"
}

# ═══════════════════════════════════════════════════════════
# ④ OCI Object Storage 래퍼
# ═══════════════════════════════════════════════════════════

# _oci_call <profile> <cmd...>
# oci CLI 호출을 재시도로 감싸는 내부 함수
_oci_call() {
    local profile="$1"; shift
    run_with_retry "$OCI_RETRY_MAX" oci --profile "$profile" "$@"
}

# upload_object <profile> <bucket> <key> <local_file>
upload_object() {
    local profile="$1" bucket="$2" key="$3" file="$4"
    log INFO "업로드: ${bucket}/${key} ← ${file}"
    _oci_call "$profile" os object put \
        --bucket-name "$bucket" \
        --name "$key" \
        --file "$file" \
        --force >/dev/null
}

# download_object <profile> <bucket> <key> <local_file>
#   실패 판정 강화 (T8 후속 개선):
#   1. oci 명령 non-zero exit → 실패
#   2. 결과 파일이 비어있음(0 byte) → 실패 (일부 실패 케이스에서 빈 파일이 남는 경우)
#   backup.sh / restore.sh 모두 이 함수 결과에 의존하므로 여기서 정확히 걸러야
#   상위 조기 return이 의도대로 작동한다.
download_object() {
    local profile="$1" bucket="$2" key="$3" file="$4"
    log INFO "다운로드: ${bucket}/${key} → ${file}"
    if ! _oci_call "$profile" os object get \
        --bucket-name "$bucket" \
        --name "$key" \
        --file "$file" >/dev/null; then
        log ERROR "다운로드 실패 (oci 명령 오류): ${bucket}/${key}"
        rm -f "$file"
        return 1
    fi
    if [[ ! -s "$file" ]]; then
        log ERROR "다운로드 결과 파일 비어있음: ${file}"
        rm -f "$file"
        return 1
    fi
    return 0
}

# delete_object <profile> <bucket> <key>
delete_object() {
    local profile="$1" bucket="$2" key="$3"
    log INFO "삭제: ${bucket}/${key}"
    _oci_call "$profile" os object delete \
        --bucket-name "$bucket" \
        --name "$key" \
        --force >/dev/null
}

# list_object_keys <profile> <bucket> <prefix>
# stdout: 객체 키를 한 줄에 하나씩 (jq로 안전 파싱)
list_object_keys() {
    local profile="$1" bucket="$2" prefix="$3"
    _oci_call "$profile" os object list \
        --bucket-name "$bucket" \
        --prefix "$prefix" \
        --all \
        --output json 2>/dev/null \
        | jq -r '.data[]?.name // empty' \
        || true
}

# ═══════════════════════════════════════════════════════════
# ⑤ Slack 알림 (SLACK_BACKUP_WEBHOOK_URL 부재 시 로그만 남기고 스킵)
# ═══════════════════════════════════════════════════════════

# notify_slack <status> <target> <detail>
#   status: SUCCESS|WARN|ERROR
notify_slack() {
    local status="$1" target="$2" detail="$3"

    if [[ -z "${SLACK_BACKUP_WEBHOOK_URL:-}" ]]; then
        log WARN "SLACK_BACKUP_WEBHOOK_URL 미설정 — Slack 알림 스킵: [${status}] ${target} — ${detail}"
        return 0
    fi

    local emoji="ℹ️"
    case "$status" in
        SUCCESS) emoji="✅" ;;
        WARN)    emoji="⚠️" ;;
        ERROR)   emoji="❌" ;;
    esac

    local host
    host="$(hostname -s)"

    local payload
    payload=$(jq -n \
        --arg text "${emoji} *[q-asker-backup]* ${status} — ${target}" \
        --arg detail "${detail}" \
        --arg host "${host}" \
        '{
            text: $text,
            attachments: [{
                color: (if $text | contains("ERROR") then "#e01e5a"
                        elif $text | contains("WARN") then "#ecb22e"
                        else "#2eb67d" end),
                mrkdwn_in: ["fields"],
                fields: [
                    {title: "Host",   value: $host, short: true},
                    {title: "Detail", value: $detail, short: false}
                ]
            }]
        }')

    curl -sf -X POST \
        -H 'Content-Type: application/json' \
        --data "$payload" \
        "$SLACK_BACKUP_WEBHOOK_URL" >/dev/null \
        || log WARN "Slack 알림 전송 실패 (webhook 응답 이상)"
}

# ═══════════════════════════════════════════════════════════
# ⑥ Prometheus textfile collector 메트릭 노출
# ═══════════════════════════════════════════════════════════

# write_metrics_atomic <metrics_content> [filename]
#   TEXTFILE_DIR/<filename> 을 atomic write.
#   filename 기본값: q_asker_backup.prom (backup.sh 산출물).
#   filename 파라미터로 다른 파일명을 지정하면 파일 쓰기 충돌 없이 확장 가능.
write_metrics_atomic() {
    local content="$1"
    local filename="${2:-q_asker_backup.prom}"
    local target="${TEXTFILE_DIR}/${filename}"
    local tmp

    if [[ ! -d "$TEXTFILE_DIR" ]]; then
        log WARN "TEXTFILE_DIR 부재 (${TEXTFILE_DIR}) — 메트릭 노출 스킵. T5에서 alloy volume 마운트 필요."
        return 0
    fi

    tmp="$(mktemp "${target}.XXXXXX")"
    printf '%s\n' "$content" > "$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$target"
    log INFO "메트릭 갱신: ${target}"
}

# ═══════════════════════════════════════════════════════════
# ⑦ 보존 정리 (FR-008: 7일 초과 객체 자동 삭제)
# ═══════════════════════════════════════════════════════════

# retention_cleanup <profile> <bucket> <prefix> <days>
#   객체 키의 <YYYYMMDD>-<HHMM> 접두 날짜 기준으로 <days>일 초과 객체 삭제.
retention_cleanup() {
    local profile="$1" bucket="$2" prefix="$3" days="$4"

    local cutoff
    cutoff="$(date -u -d "${days} days ago" +%Y%m%d 2>/dev/null || true)"
    if [[ -z "$cutoff" ]]; then
        log ERROR "cutoff 계산 실패 (GNU date 필요)."
        return 1
    fi

    log INFO "retention 정리: prefix=${prefix}, cutoff=${cutoff}, days=${days}"

    local deleted=0
    local key date_part
    while IFS= read -r key; do
        [[ -z "$key" ]] && continue

        date_part="$(echo "$key" | grep -oE '[0-9]{8}-[0-9]{4}' | head -1 | cut -d- -f1)"
        if [[ -z "$date_part" ]]; then
            log WARN "날짜 파싱 실패, 스킵: ${key}"
            continue
        fi

        if [[ "$date_part" < "$cutoff" ]]; then
            delete_object "$profile" "$bucket" "$key" || {
                log WARN "삭제 실패 계속 진행: ${key}"
                continue
            }
            deleted=$(( deleted + 1 ))
        fi
    done < <(list_object_keys "$profile" "$bucket" "$prefix")

    log INFO "retention 완료: ${deleted}개 객체 삭제"
    return 0
}

# ═══════════════════════════════════════════════════════════
# ⑧ 복원용 유틸 (restore.sh)
# ═══════════════════════════════════════════════════════════

# health_poll <url> <max_attempts> <sleep_sec>
#   curl -sf 성공까지 폴링. 매 시도 사이에 sleep_sec 대기.
health_poll() {
    local url="$1"
    local max_attempts="$2"
    local sleep_sec="$3"
    local attempt

    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        if curl -sf --max-time 5 "$url" >/dev/null 2>&1; then
            log INFO "헬스 OK (${url}, ${attempt}/${max_attempts})"
            return 0
        fi
        (( attempt < max_attempts )) && sleep "$sleep_sec"
    done
    log ERROR "헬스 미도달 (${url}, ${max_attempts}회 × ${sleep_sec}s)"
    return 1
}

# list_available_snapshots <profile> <bucket> <store>
#   stdout: 해당 스토어의 스냅샷 timestamp(YYYYMMDD-HHMM)를 정렬해 한 줄에 하나씩.
list_available_snapshots() {
    local profile="$1"
    local bucket="$2"
    local store="$3"

    list_object_keys "$profile" "$bucket" "${store}/" \
        | grep -E "\.tar\.gz$" \
        | grep -oE '[0-9]{8}-[0-9]{4}' \
        | sort -u
}

# get_bucket_usage_bytes <profile> <bucket>
#   stdout: 버킷의 사용 용량 (bytes). 오류 시 0.
#   backup.sh의 저장소 사용량 임계 알림 및 메트릭용.
#
#   OCI의 approximate-size는 활동 활발한 버킷에서 null을 지연 반환하는 경우가 있어
#   (실측 확인) 실시간 정확값을 위해 object list --all로 각 객체 size를 합산한다.
#   매일 backup.sh 실행 시 요청 1건 소비 (무료 한도 여유).
get_bucket_usage_bytes() {
    local profile="$1"
    local bucket="$2"

    _oci_call "$profile" os object list \
        --bucket-name "$bucket" \
        --all \
        --output json 2>/dev/null \
        | jq -r '[.data[]?.size // 0] | add // 0' \
        || echo 0
}

# get_total_usage_bytes <usage_profile> <ref_bucket>
#   tenancy(compartment) 전체 Object Storage 사용량 합(bytes). 무료 20GB는 전 버킷 합산이라
#   개별 버킷이 아닌 총량을 감시해야 정확하다.
#   usage_profile은 'read buckets' 권한 필요(버킷 목록 + approximateSize). BACKUP_* 스코프
#   프로필로는 불가하므로 compartment 읽기 전용 프로필(BACKUP_USAGE_READER)을 쓴다.
#   approximateSize는 OCI가 계산한 근사값(실측 대비 ~1% 이내). 조회 실패 시 0 + 비치명.
get_total_usage_bytes() {
    local profile="$1" ref_bucket="$2"

    local comp
    comp="$(_oci_call "$profile" os bucket get --bucket-name "$ref_bucket" --output json 2>/dev/null \
        | jq -r '.data."compartment-id" // empty')"
    if [[ -z "$comp" ]]; then
        log WARN "총량 조회 실패: compartment 확인 불가 (프로필 ${profile}의 'read buckets' 권한 확인)"
        echo 0
        return 1
    fi

    local total
    total="$(_oci_call "$profile" os bucket list --compartment-id "$comp" --output json 2>/dev/null \
        | jq -r '.data[]?.name // empty' \
        | while IFS= read -r name; do
              [[ -z "$name" ]] && continue
              _oci_call "$profile" os bucket get --bucket-name "$name" --fields approximateSize \
                  --output json 2>/dev/null | jq -r '.data."approximate-size" // 0'
          done \
        | jq -s 'add // 0')"

    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    echo "$total"
}

# get_other_buckets_usage_bytes <usage_profile> <own_bucket>
#   stdout: own_bucket을 뺀 나머지 버킷의 approximateSize 합(bytes).
#   하나라도 조회에 실패하면 return 1 (과소 집계로 상한을 넘기지 않기 위함).
get_other_buckets_usage_bytes() {
    local profile="$1" own_bucket="$2"
    local comp names name size total=0

    comp="$(_oci_call "$profile" os bucket get --bucket-name "$own_bucket" --output json \
        | jq -er '.data."compartment-id"')" || return 1
    names="$(_oci_call "$profile" os bucket list --compartment-id "$comp" --all --output json \
        | jq -er '.data[].name')" || return 1

    while IFS= read -r name; do
        [[ "$name" == "$own_bucket" ]] && continue
        size="$(_oci_call "$profile" os bucket get --bucket-name "$name" --fields approximateSize \
            --output json </dev/null | jq -er '.data."approximate-size"')" || return 1
        total=$(( total + size ))
    done <<< "$names"
    echo "$total"
}

# ensure_capacity <writer_profile> <usage_profile> <bucket> <new_bytes> <cap_bytes> <min_keep> <dry_run>
#   업로드 전에 호출. (전 버킷 합산 + new_bytes)가 cap_bytes 이하가 될 때까지
#   prometheus/·loki/ 백업을 오래된 것부터 삭제한다.
#   - 스토어별 최신 min_keep개는 지우지 않는다.
#   - monthly-archive/·quarantine/·다른 버킷은 지우지 않는다.
#   - 그래도 넘치거나 사용량을 확인할 수 없으면 아무것도 지우지 않고 return 1 (호출자는 업로드하지 않는다).
ensure_capacity() {
    local writer="$1" usage_profile="$2" bucket="$3" new_bytes="$4" cap="$5" min_keep="$6" dry_run="$7"
    local others raw objects own victim key size
    local victims=()

    if ! others="$(get_other_buckets_usage_bytes "$usage_profile" "$bucket")"; then
        log ERROR "상한 확인 실패: 다른 버킷 사용량 조회 불가 (프로필 ${usage_profile})"
        return 1
    fi
    # approximateSize는 직전 업로드·삭제를 늦게 반영하므로 이 버킷은 객체 크기를 직접 합산한다.
    if ! raw="$(_oci_call "$writer" os object list --bucket-name "$bucket" --all \
        --fields name,size --output json)"; then
        log ERROR "상한 확인 실패: ${bucket} 객체 목록 조회 불가"
        return 1
    fi
    [[ -n "$raw" ]] || raw='{"data":[]}'   # 빈 버킷이면 CLI가 아무것도 출력하지 않는다
    objects="$(jq -c '[.data[]? | {name, size}]' <<< "$raw")" || return 1

    while :; do
        own="$(jq '[.[].size] | add // 0' <<< "$objects")" || return 1
        if (( others + own + new_bytes <= cap )); then
            break
        fi

        victim="$(jq -r --argjson keep "$min_keep" '
            [.[] | select(.name | test("^(prometheus|loki)/[0-9]{8}-[0-9]{4}-"))]
            | group_by(.name | split("/")[0])
            | map(sort_by(.name) | .[:([length - $keep, 0] | max)])
            | add // []
            | sort_by(.name | split("/")[1]) | .[0] // empty
            | "\(.name)\t\(.size)"' <<< "$objects")" || return 1
        if [[ -z "$victim" ]]; then
            log ERROR "상한 초과: 최소 보관분만 남겨도 $(( others + own + new_bytes )) / ${cap} bytes (삭제 없음)"
            return 1
        fi
        victims+=("$victim")
        key="${victim%%$'\t'*}"
        objects="$(jq -c --arg k "$key" 'map(select(.name != $k))' <<< "$objects")" || return 1
    done

    # 상한을 맞출 수 있다고 확인된 뒤에만 지운다.
    for victim in ${victims[@]+"${victims[@]}"}; do
        IFS=$'\t' read -r key size <<< "$victim"
        if (( dry_run )); then
            log WARN "[DRY-RUN] 상한 정리 대상: ${key} (${size}B)"
        else
            log INFO "상한 정리: ${key} (${size}B)"
            delete_object "$writer" "$bucket" "$key" || return 1
        fi
    done
    log INFO "상한 확인 OK: 업로드 후 $(( others + own + new_bytes )) / ${cap} bytes"
}

# ═══════════════════════════════════════════════════════════
# ⑨ 초기화
# ═══════════════════════════════════════════════════════════

# ensure_tmp_dir
#   BACKUP_TMP_DIR 없으면 생성 (호출 스크립트 시작 시)
ensure_tmp_dir() {
    if [[ ! -d "$BACKUP_TMP_DIR" ]]; then
        mkdir -p "$BACKUP_TMP_DIR"
        log INFO "임시 디렉토리 생성: $BACKUP_TMP_DIR"
    fi
}

# load_env <monitoring_dir>
#   monitoring/.env 파일을 export 형태로 로드. 파일 부재 시 스킵.
#   bash source 방식은 값에 `(`, `` ` ``, `$` 같은 특수문자가 있을 때
#   subshell로 해석되어 syntax error를 낸다 (예: MYSQL_DSN=user:pw@tcp(host:3306)/db).
#   정규식 라인 파싱으로 값 원문 그대로 export 하여 특수문자 안전.
load_env() {
    local mon_dir="$1"
    local env_file="${mon_dir}/.env"

    if [[ ! -f "$env_file" ]]; then
        log WARN "환경 파일 부재: ${env_file}"
        return 0
    fi

    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        # 주석·빈 라인 스킵
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line//[[:space:]]/}" ]] && continue
        # KEY=VALUE 패턴만 수용
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            # 양끝 큰따옴표/작은따옴표 제거 (있으면)
            if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then
                value="${BASH_REMATCH[1]}"
            fi
            export "$key=$value"
        fi
    done < "$env_file"
    log INFO "환경 파일 로드: ${env_file}"
}
