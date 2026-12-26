#!/usr/bin/env bash
# =============================================================
# backup.sh — Prometheus/Loki 데이터 백업 단일 진입점 (T3)
# (plg-stack: specs/001-prometheus-loki-backup-recovery)
# =============================================================
# 사용법:
#   ./backup.sh [--target=prometheus|loki|both] [--retention-days=N] [--dry-run] [--debug]
#
# 기본값: --target=both, --retention-days=BACKUP_RETENTION_DAYS(.env)
#   --retention-days: 보관 기간(일) override. 저장소 압박 시 개발자가 판단해 단축하는 레버.
#
# 흐름:
#   1) .env 로드 + 필수 검증
#   2) --target 별 handler 호출 (독립 시도, 하나 실패해도 다른 것 계속)
#      업로드 직전 ensure_capacity가 전 버킷 합산을 상한 이하로 맞춘다
#   3) retention_cleanup (FR-008): 7일 초과 객체 자동 삭제
#   4) 저장소 사용량 2단계 임계 알림 (80% 조기 / 90% 임박, FR-013)
#   5) textfile collector 메트릭 갱신 (FR-010, T5에서 활성화됨)
#   6) 하나라도 실패했으면 Slack ERROR + exit 1
#
# 무결성 노선: 별도 해시 검증 계층을 두지 않는다 — 전송은 TLS가, 저장은 OCI 서버측
# 체크섬(11 nines + 자동 복구)이 검증한다. 백업의 온전함은 GameDay 복원 리허설로 증명.
#
# 대응 FR: 001, 002, 003, 004, 007, 008, 010, 012, 013

set -euo pipefail

# ─── 경로 계산 ───
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITORING_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/backup-common.sh
source "${SCRIPT_DIR}/lib/backup-common.sh"

# ─── 인자 파싱 ───
TARGET="both"
DRY_RUN=0
DEBUG=0
RETENTION_DAYS_ARG=""

while (( $# > 0 )); do
    case "$1" in
        --target=*)         TARGET="${1#--target=}" ;;
        --retention-days=*) RETENTION_DAYS_ARG="${1#--retention-days=}" ;;
        --dry-run)  DRY_RUN=1 ;;
        --debug)    DEBUG=1 ;;
        -h|--help)
            grep -E '^# ' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            log ERROR "알 수 없는 옵션: $1"
            exit 2
            ;;
    esac
    shift
done

case "$TARGET" in
    prometheus|loki|both) ;;
    *)
        log ERROR "--target 값 오류: '$TARGET' (허용: prometheus|loki|both)"
        exit 2
        ;;
esac

(( DEBUG )) && set -x

# ─── 환경 로드 + 필수 검증 ───
load_env "$MONITORING_DIR"

# --retention-days는 .env의 BACKUP_RETENTION_DAYS보다 우선한다 (개발자 판단 override).
if [[ -n "$RETENTION_DAYS_ARG" ]]; then
    if [[ ! "$RETENTION_DAYS_ARG" =~ ^[0-9]+$ ]] || (( RETENTION_DAYS_ARG < 1 )); then
        log ERROR "--retention-days 값 오류: '${RETENTION_DAYS_ARG}' (1 이상의 정수 필요)"
        exit 2
    fi
    export BACKUP_RETENTION_DAYS="$RETENTION_DAYS_ARG"
    log INFO "보관 기간 override: ${BACKUP_RETENTION_DAYS}일 (--retention-days)"
fi

require_env \
    OCI_BUCKET_NAME \
    OCI_WRITER_PROFILE \
    BACKUP_RETENTION_DAYS

require_cmd oci curl jq tar gzip awk rsync

ensure_tmp_dir

# ─── 공통 상수 ───
TIMESTAMP="$(date -u +%Y%m%d-%H%M)"
BUCKET="$OCI_BUCKET_NAME"
WRITER="$OCI_WRITER_PROFILE"
COMPOSE_FILE="${MONITORING_DIR}/docker-compose.yml"

# 결과 누적 (메트릭 조립용)
declare -A STORE_STATUS STORE_SIZE STORE_DURATION STORE_DOWNTIME

# 저장소 임계 (tenancy 전체 사용량 vs 무료 한도 — 2단계 경고)
BACKUP_FREE_LIMIT_BYTES="${BACKUP_FREE_LIMIT_BYTES:-20000000000}"  # 20 GB (OCI 무료 한도, 전 버킷 합산)
# 총량 조회 전용 프로필: 'read buckets' 권한(버킷 목록+approximateSize). BACKUP_* 스코프로는 불가.
USAGE_OCI_PROFILE="${USAGE_OCI_PROFILE:-BACKUP_USAGE_READER}"
# 업로드 상한: 업로드 후 총량이 이 값을 넘지 않도록 오래된 백업부터 정리한다(ensure_capacity).
# 무료 한도와의 차이 2 GB는 PLG 백업 사이에 쌓이는 MySQL 백업 몫이다.
BACKUP_STORAGE_CAP_BYTES="${BACKUP_STORAGE_CAP_BYTES:-18000000000}"
BACKUP_MIN_KEEP="${BACKUP_MIN_KEEP:-1}"   # 상한 정리가 남겨 두는 스토어별 최신 백업 수
STORAGE_WARN_RATIO="0.80"   # 조기 경고 (여유 축소 — 백업 주기 늘리기 검토)
STORAGE_CRIT_RATIO="0.90"   # 임박 경고 (즉시 조치)
STORAGE_USAGE_BYTES=0
STORAGE_USAGE_RATIO=0

# ═══════════════════════════════════════════════════════════
# Prometheus 핸들러
# ═══════════════════════════════════════════════════════════

backup_prometheus() {
    local store="prometheus"
    local start_ts snap_json snap_id snap_dir tar_file key size
    start_ts=$SECONDS

    log INFO "===== Prometheus 백업 시작 (ts=${TIMESTAMP}) ====="

    # 0) 누출 스냅샷 방어 청소
    #    스냅샷 생성(1)~로컬 정리(4) 사이에 프로세스가 강제 종료(OOM·Ctrl-C·크래시)되면
    #    스냅샷이 남아 이후 원본 블록의 retention 삭제를 하드링크로 붙들어 디스크가 안 비워진다.
    #    1시간 이상 된 것만 지워 방금 다른 실행이 만든 스냅샷과의 레이스를 피한다(flock에 더한 이중 안전).
    find /mnt/monitoring/prometheus/snapshots -mindepth 1 -maxdepth 1 -type d \
        -mmin +60 -exec rm -rf {} + 2>/dev/null || true

    # 1) snapshot API 호출
    snap_json="$(curl -sf -X POST http://localhost:9090/api/v1/admin/tsdb/snapshot)"
    snap_id="$(echo "$snap_json" | jq -r '.data.name')"
    if [[ -z "$snap_id" || "$snap_id" == "null" ]]; then
        log ERROR "Prometheus snapshot 실패. 응답: ${snap_json}"
        return 1
    fi
    snap_dir="/mnt/monitoring/prometheus/snapshots/${snap_id}"
    log INFO "snapshot 생성: ${snap_dir}"

    # 2) tar+gzip
    # 주의: 핸들러가 `if ! backup_prometheus` 문맥에서 불려 set -e가 꺼지므로,
    # 실패를 조용히 지나치지 않도록 단계마다 명시적으로 return 1 한다.
    tar_file="${BACKUP_TMP_DIR}/prometheus-${TIMESTAMP}.tar.gz"
    log INFO "tar+gzip: ${tar_file}"
    if ! tar -czf "$tar_file" -C "/mnt/monitoring/prometheus/snapshots" "$snap_id"; then
        log ERROR "Prometheus tar 생성 실패"
        rm -rf "$snap_dir"; rm -f "$tar_file"
        return 1
    fi

    size="$(stat -c '%s' "$tar_file")"
    log INFO "size=${size}B"

    # 3) upload
    key="prometheus/${TIMESTAMP}-prometheus.tar.gz"

    if ! ensure_capacity "$WRITER" "$USAGE_OCI_PROFILE" "$BUCKET" "$size" \
        "$BACKUP_STORAGE_CAP_BYTES" "$BACKUP_MIN_KEEP" "$DRY_RUN"; then
        log ERROR "Prometheus 업로드 중단: 저장소 상한 (${key})"
        notify_slack ERROR "storage-cap" "저장소 상한 ${BACKUP_STORAGE_CAP_BYTES} bytes를 지킬 수 없어 업로드하지 않음: ${key}"
        rm -rf "$snap_dir"; rm -f "$tar_file"
        return 1
    fi

    if (( DRY_RUN )); then
        log WARN "[DRY-RUN] upload 스킵: ${key}"
    elif ! upload_object "$WRITER" "$BUCKET" "$key" "$tar_file"; then
        log ERROR "Prometheus 업로드 실패: ${key}"
        rm -rf "$snap_dir"; rm -f "$tar_file"
        return 1
    fi

    # 4) 로컬 cleanup
    rm -rf "$snap_dir"
    rm -f "$tar_file"
    log INFO "로컬 정리 완료"

    # 5) 결과 기록
    STORE_STATUS[$store]=1
    STORE_SIZE[$store]=$size
    STORE_DURATION[$store]=$(( SECONDS - start_ts ))

    log INFO "===== Prometheus 백업 완료 (${STORE_DURATION[$store]}s) ====="
    return 0
}

# ═══════════════════════════════════════════════════════════
# Loki 핸들러
# ═══════════════════════════════════════════════════════════

backup_loki() {
    local store="loki"
    local start_ts stage_dir tar_file key size loki_dir rc
    start_ts=$SECONDS

    log INFO "===== Loki 백업 시작 (ts=${TIMESTAMP}) ====="

    loki_dir="/mnt/monitoring/loki"

    # 0) 누출 staging 방어 청소 — 이전 실행이 중단돼 남은 하드링크 staging은 chunks
    #    retention을 붙들어 디스크를 안 비운다(1시간+ 된 것만, flock 이중 안전).
    find "$BACKUP_TMP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'loki-*' \
        -mmin +60 -exec rm -rf {} + 2>/dev/null || true

    # 1) flush — 인메모리 청크를 디스크의 read-only 청크 파일로 봉인.
    #    봉인된 청크는 write-once라 불변. 단 Loki는 계속 수집하므로 "아직 쓰이는 중인
    #    새 청크"가 chunks/에 있을 수 있다(fs 클라이언트는 비원자적 제자리 쓰기).
    #    그 in-flight 청크는 3)의 나이 기반 배제로 뺀다 — flush만으로는 안전하지 않다.
    curl -sf -X POST http://localhost:3100/flush >/dev/null \
        || log WARN "Loki flush API 응답 이상, 계속 진행"
    sleep 3

    # 2) 불변 오브젝트 스토어만 하드링크 staging (정지 없음 = 다운타임 0)
    #    chunks/ = 청크 데이터 + shipped tsdb 인덱스(chunks/index/) — 전부 write-once.
    #    wal/·tsdb-shipper-active/·compactor/(가변)는 제외: 복원 시 Loki가 shipped
    #    인덱스로부터 재생성한다. rules/(ruler 규칙)는 있으면 포함.
    #    rsync --link-dest로 하드링크(cp -al과 동일, mtime 보존). 단 라이브 compactor가
    #    retention으로 청크를 삭제하는 중이면 원본이 사라질 수 있는데, rsync는 이를
    #    관대히 넘기고(exit 24 = vanished, 무해 — 어차피 만료 대상) 나머지를 계속 처리한다.
    stage_dir="${BACKUP_TMP_DIR}/loki-${TIMESTAMP}"
    rm -rf "$stage_dir"; mkdir -p "${stage_dir}/chunks"
    rc=0
    rsync -a --link-dest="${loki_dir}/chunks/" "${loki_dir}/chunks/" "${stage_dir}/chunks/" || rc=$?
    if (( rc != 0 && rc != 24 )); then
        log ERROR "Loki chunks staging(rsync) 실패 (rc=${rc})"
        rm -rf "$stage_dir"
        return 1
    fi
    if [[ -d "${loki_dir}/rules" ]]; then
        mkdir -p "${stage_dir}/rules"
        rsync -a --link-dest="${loki_dir}/rules/" "${loki_dir}/rules/" "${stage_dir}/rules/" || true
    fi

    # 3) 나이 기반 배제 — 쓰기 중일 수 있는 최신 청크 제거.
    #    Loki filesystem 클라이언트는 청크를 제자리(O_CREATE|O_TRUNC)로 써 원자적이지
    #    않다 → 라이브 캡처가 반쯤 쓰인 청크를 잡으면 복원 후 "invalid chunk checksum"
    #    으로 쿼리가 깨질 수 있다. 청크는 write-once라 쓰기가 밀리초면 끝나므로
    #    "1분 이상 미수정 = 완성 확정". 최근 1분 내 수정분을 staging에서 빼면
    #    torn-chunk를 정지 없이 provable 0으로 만든다(제외분은 다음 회차 + WAL에 존재).
    find "$stage_dir" -type f -mmin -1 -delete 2>/dev/null || true
    # 배제로 비게 된 디렉토리 정리 (staging 루트는 -mindepth 1로 보존)
    find "$stage_dir" -mindepth 1 -type d -empty -delete 2>/dev/null || true

    # 4) tar+gzip (staging을 압축 — 라이브 Loki와 무관. 실패 시 명시적 return 1)
    tar_file="${BACKUP_TMP_DIR}/loki-${TIMESTAMP}.tar.gz"
    log INFO "tar+gzip: ${tar_file}"
    if ! tar -czf "$tar_file" -C "$BACKUP_TMP_DIR" "loki-${TIMESTAMP}"; then
        log ERROR "Loki tar 생성 실패"
        rm -rf "$stage_dir"; rm -f "$tar_file"
        return 1
    fi

    size="$(stat -c '%s' "$tar_file")"
    log INFO "size=${size}B"

    # 4) upload
    key="loki/${TIMESTAMP}-loki.tar.gz"

    if ! ensure_capacity "$WRITER" "$USAGE_OCI_PROFILE" "$BUCKET" "$size" \
        "$BACKUP_STORAGE_CAP_BYTES" "$BACKUP_MIN_KEEP" "$DRY_RUN"; then
        log ERROR "Loki 업로드 중단: 저장소 상한 (${key})"
        notify_slack ERROR "storage-cap" "저장소 상한 ${BACKUP_STORAGE_CAP_BYTES} bytes를 지킬 수 없어 업로드하지 않음: ${key}"
        rm -rf "$stage_dir"; rm -f "$tar_file"
        return 1
    fi

    if (( DRY_RUN )); then
        log WARN "[DRY-RUN] upload 스킵: ${key}"
    elif ! upload_object "$WRITER" "$BUCKET" "$key" "$tar_file"; then
        log ERROR "Loki 업로드 실패: ${key}"
        rm -rf "$stage_dir"; rm -f "$tar_file"
        return 1
    fi

    # 5) 로컬 cleanup (staging은 하드링크라 원본 손상 없음)
    rm -rf "$stage_dir"
    rm -f "$tar_file"
    log INFO "로컬 정리 완료"

    # 6) 결과 기록 (라이브 백업 — 다운타임 0)
    STORE_STATUS[$store]=1
    STORE_SIZE[$store]=$size
    STORE_DOWNTIME[$store]=0
    STORE_DURATION[$store]=$(( SECONDS - start_ts ))

    log INFO "===== Loki 백업 완료 (${STORE_DURATION[$store]}s, 다운타임 0) ====="
    return 0
}

# 현재 백업 주기를 실제 설정에서 읽어 라벨 생성 (하드코딩 방지 — 주기 바꾸면 메시지도 바뀜).
current_schedule_label() {
    local dropin=/etc/systemd/system/oci-mysql-backup.timer.d/10-schedule.conf
    local base=/etc/systemd/system/oci-mysql-backup.timer
    local src="$base"
    [[ -f "$dropin" ]] && grep -qE '^OnCalendar=.*[0-9]' "$dropin" 2>/dev/null && src="$dropin"
    local hours mysql_lbl="?"
    hours="$(grep -oE '[0-9]{2}(,[0-9]{2})*:00:00' "$src" 2>/dev/null | tail -1 | sed 's/:00:00//')"
    if [[ -n "$hours" ]]; then
        local cnt; cnt="$(awk -F, '{print NF}' <<<"$hours")"
        (( cnt > 0 )) && mysql_lbl="$(( 24 / cnt ))시간"
    fi
    local dom plg_lbl="?"
    dom="$(grep -E 'backup\.sh --target=both' /etc/cron.d/q-asker-backup 2>/dev/null | awk '{print $3}' | head -1)"
    case "$dom" in
        '*')   plg_lbl="매일 03:00" ;;
        '*/'*) plg_lbl="${dom#*/}일마다 03:00" ;;
    esac
    echo "MySQL ${mysql_lbl} · PLG ${plg_lbl}(KST)"
}

# ═══════════════════════════════════════════════════════════
# 저장소 임계 확인 (FR-013) — 2단계 경고
#   80% 조기 경고 → 90% 임박 경고. warn/crit 단계면 매 실행마다 발송(재발송 억제 안 함).
#   대응은 개발자가 백업 주기 늘리기(cron 조정)로 판단.
# ═══════════════════════════════════════════════════════════

check_storage_threshold() {
    log INFO "===== 저장소 사용량 확인 ====="

    # approximateSize는 직전 업로드·삭제를 늦게 반영하므로 이 버킷은 객체 크기를 직접 합산한다.
    # 어느 한쪽이라도 조회에 실패하면 0(조회 실패)으로 둔다.
    local others own
    others="$(get_other_buckets_usage_bytes "$USAGE_OCI_PROFILE" "$BUCKET")" || others=""
    own="$(get_bucket_usage_bytes "$WRITER" "$BUCKET")" || own=0
    if [[ -n "$others" ]] && (( own > 0 )); then
        STORAGE_USAGE_BYTES=$(( others + own ))
    else
        log WARN "사용량 조회 실패 — 임계 판정 불가"
        STORAGE_USAGE_BYTES=0
    fi

    STORAGE_USAGE_RATIO="$(awk -v u="$STORAGE_USAGE_BYTES" -v l="$BACKUP_FREE_LIMIT_BYTES" \
        'BEGIN { if (l > 0) printf "%.4f", u/l; else print "0" }')"

    log INFO "사용량: ${STORAGE_USAGE_BYTES} bytes / 한도 ${BACKUP_FREE_LIMIT_BYTES} bytes (ratio=${STORAGE_USAGE_RATIO})"

    # 현재 단계 판정 (crit > warn > ok)
    local cur_tier
    cur_tier="$(awk -v r="$STORAGE_USAGE_RATIO" -v w="$STORAGE_WARN_RATIO" -v c="$STORAGE_CRIT_RATIO" \
        'BEGIN { if (r >= c) print "crit"; else if (r >= w) print "warn"; else print "ok" }')"

    # 재발송 억제 안 함: warn/crit 단계면 매 실행마다 경고 발송.
    # 단계 전환 시점 추적은 대시보드 사용률 추이·Slack 타임라인으로 충분해 상태 파일을 두지 않는다.
    if [[ "$cur_tier" != "ok" ]]; then
        if (( DRY_RUN )); then
            log WARN "[DRY-RUN] 저장소 ${cur_tier} 경고 스킵"
        else
            local pct headroom headroom_mb
            pct="$(awk -v r="$STORAGE_USAGE_RATIO" 'BEGIN { printf "%.1f", r*100 }')"
            headroom=$(( BACKUP_FREE_LIMIT_BYTES - STORAGE_USAGE_BYTES ))
            headroom_mb="$(awk -v b="$headroom" 'BEGIN { printf "%.0f", b/1024/1024 }')"
            if [[ "$cur_tier" == "crit" ]]; then
                notify_slack ERROR "storage-threshold" \
                    "🚨 *저장소 총량 ${pct}% 임박* (잔여 *${headroom_mb} MB*)
즉시 조치: PLG 백업 주기 늘리기(\`/etc/cron.d/q-asker-backup\`) / 오래된 아카이브 정리 / 유료 전환 판단"
            else
                notify_slack WARN "storage-threshold" \
                    "⚠️ *저장소 총량 ${pct}% 도달* (잔여 *${headroom_mb} MB*)
백업 주기 재조정을 추천합니다 — 현재 $(current_schedule_label)"
            fi
        fi
    fi
}

# ═══════════════════════════════════════════════════════════
# 메트릭 조립
# ═══════════════════════════════════════════════════════════

emit_metrics() {
    local now_epoch
    now_epoch="$(date -u +%s)"

    local content
    content=""
    content+="# HELP q_asker_backup_last_success_timestamp Last successful backup epoch seconds"$'\n'
    content+="# TYPE q_asker_backup_last_success_timestamp gauge"$'\n'
    content+="# HELP q_asker_backup_duration_seconds Backup duration seconds"$'\n'
    content+="# TYPE q_asker_backup_duration_seconds gauge"$'\n'
    content+="# HELP q_asker_backup_size_bytes Backup tar.gz size bytes"$'\n'
    content+="# TYPE q_asker_backup_size_bytes gauge"$'\n'
    content+="# HELP q_asker_backup_loki_downtime_seconds Loki backup downtime seconds (always 0 — live backup)"$'\n'
    content+="# TYPE q_asker_backup_loki_downtime_seconds gauge"$'\n'
    content+="# HELP q_asker_backup_storage_usage_bytes Bucket usage in bytes"$'\n'
    content+="# TYPE q_asker_backup_storage_usage_bytes gauge"$'\n'
    content+="# HELP q_asker_backup_storage_usage_ratio Usage / free-tier limit"$'\n'
    content+="# TYPE q_asker_backup_storage_usage_ratio gauge"$'\n'
    content+="# HELP q_asker_backup_storage_limit_bytes Configured free-tier limit"$'\n'
    content+="# TYPE q_asker_backup_storage_limit_bytes gauge"$'\n'

    local s
    for s in prometheus loki; do
        if [[ "${STORE_STATUS[$s]:-0}" == "1" ]]; then
            content+="q_asker_backup_last_success_timestamp{store=\"${s}\"} ${now_epoch}"$'\n'
            content+="q_asker_backup_duration_seconds{store=\"${s}\"} ${STORE_DURATION[$s]}"$'\n'
            content+="q_asker_backup_size_bytes{store=\"${s}\"} ${STORE_SIZE[$s]}"$'\n'
        fi
    done

    if [[ -n "${STORE_DOWNTIME[loki]:-}" ]]; then
        content+="q_asker_backup_loki_downtime_seconds ${STORE_DOWNTIME[loki]}"$'\n'
    fi

    content+="q_asker_backup_storage_usage_bytes ${STORAGE_USAGE_BYTES}"$'\n'
    content+="q_asker_backup_storage_usage_ratio ${STORAGE_USAGE_RATIO}"$'\n'
    content+="q_asker_backup_storage_limit_bytes ${BACKUP_FREE_LIMIT_BYTES}"$'\n'

    write_metrics_atomic "$content"
}

# ═══════════════════════════════════════════════════════════
# 메인 실행 (독립 시도 + 실패 취합)
# ═══════════════════════════════════════════════════════════

TOTAL_START=$SECONDS
declare -i failures=0

# trap ERR로 예외 상황도 Slack에 알림
trap 'log ERROR "예상치 못한 오류 (line=$LINENO)"; notify_slack ERROR "backup" "예상치 못한 오류 line=$LINENO"' ERR

if [[ "$TARGET" == "prometheus" || "$TARGET" == "both" ]]; then
    if ! backup_prometheus; then
        log ERROR "Prometheus 백업 실패"
        STORE_STATUS[prometheus]=0
        failures=$((failures + 1))
        notify_slack ERROR "prometheus" "백업 실패. TIMESTAMP=${TIMESTAMP}"
    fi
fi

if [[ "$TARGET" == "loki" || "$TARGET" == "both" ]]; then
    if ! backup_loki; then
        log ERROR "Loki 백업 실패"
        STORE_STATUS[loki]=0
        failures=$((failures + 1))
        notify_slack ERROR "loki" "백업 실패. TIMESTAMP=${TIMESTAMP}"
    fi
fi

# ─── retention 정리 (실패해도 백업 자체가 성공했으면 exit 0 유지) ───
if (( DRY_RUN )); then
    log WARN "[DRY-RUN] retention_cleanup 스킵"
else
    for prefix in prometheus/ loki/; do
        retention_cleanup "$WRITER" "$BUCKET" "$prefix" "$BACKUP_RETENTION_DAYS" \
            || log WARN "retention_cleanup 실패: ${prefix} (계속 진행)"
    done
fi

# ─── 저장소 임계 확인 ───
check_storage_threshold || log WARN "저장소 임계 확인 실패 (계속 진행)"

# ─── 메트릭 노출 (관측 부가 단계 — 실패해도 백업·알림은 계속) ───
emit_metrics || log WARN "메트릭 노출 실패 (계속 진행)"

TOTAL_DURATION=$(( SECONDS - TOTAL_START ))
log INFO "총 소요: ${TOTAL_DURATION}s, 실패 store: ${failures}"

if (( failures > 0 )); then
    exit 1
fi

log INFO "backup.sh 정상 종료"
# 경고가 아니어도 현재 총량을 성공 메시지에 항상 표기 (조회 실패=0바이트면 생략)
# "사용 / 한도 GB (%)" 형태 (GB는 10^9 기준, 한도와 일치)
STORAGE_LINE=""
if (( ${STORAGE_USAGE_BYTES:-0} > 0 )); then
    STORAGE_LABEL="$(awk -v u="$STORAGE_USAGE_BYTES" -v l="$BACKUP_FREE_LIMIT_BYTES" \
        'BEGIN { printf "%.1f / %.0f GB (%.1f%%)", u/1e9, l/1e9, (l>0 ? u/l*100 : 0) }')"
    STORAGE_LINE="
• 저장소 *${STORAGE_LABEL}*"
fi
notify_slack SUCCESS "backup" "*백업 완료*
• 대상 *${TARGET}* · 시각 \`${TIMESTAMP}\`
• 소요 ${TOTAL_DURATION}s${STORAGE_LINE}"
exit 0
