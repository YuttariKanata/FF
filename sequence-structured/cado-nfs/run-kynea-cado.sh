#!/usr/bin/env bash
set -euo pipefail

FAMILY_JSON=""
MODE="SNFS"
THREADS=8
RUN_LABEL="snfs-deg4"
RESUME=0

while (($#)); do
    case "$1" in
        --family-json)
            FAMILY_JSON="$2"; shift 2 ;;
        --mode)
            MODE="$2"; shift 2 ;;
        --threads)
            THREADS="$2"; shift 2 ;;
        --run-label)
            RUN_LABEL="$2"; shift 2 ;;
        --resume)
            RESUME=1; shift ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2 ;;
    esac
done

if [[ -z "$FAMILY_JSON" ]]; then
    echo "--family-json is required." >&2
    exit 2
fi
if [[ "$MODE" != "SNFS" && "$MODE" != "GNFS" ]]; then
    echo "--mode must be SNFS or GNFS." >&2
    exit 2
fi
if ! [[ "$THREADS" =~ ^[1-9][0-9]*$ ]] || (( THREADS > 16 )); then
    echo "--threads must be between 1 and 16." >&2
    exit 2
fi
if ! [[ "$RUN_LABEL" =~ ^[A-Za-z0-9_-]{1,32}$ ]]; then
    echo "--run-label may contain only ASCII letters, digits, underscore, and hyphen." >&2
    exit 2
fi
if [[ ! -f "$FAMILY_JSON" ]]; then
    echo "Family JSON not found: $FAMILY_JSON" >&2
    exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PREPARE_SCRIPT="$SCRIPT_DIR/prepare_kynea_cado.py"
CADO_HOME="${CADO_NFS_HOME:-$HOME/src/cado-nfs}"
CADO_SCRIPT="$CADO_HOME/cado-nfs.py"

if [[ ! -f "$CADO_SCRIPT" ]]; then
    echo "CADO-NFS was not found at $CADO_HOME." >&2
    echo "Run Install-CadoNfsWsl.ps1 from PowerShell first." >&2
    exit 1
fi
if ! python3 -c 'import flask, requests' >/dev/null 2>&1; then
    echo "CADO-NFS Python requirements are missing. Re-run Install-CadoNfsWsl.ps1." >&2
    exit 1
fi

INPUT_DIR="$HOME/.local/share/ff-cado/kynea244/$RUN_LABEL"
mkdir -p "$INPUT_DIR"
POLY_FILE="$INPUT_DIR/kynea244.poly"
MANIFEST_FILE="$INPUT_DIR/target.json"

python3 "$PREPARE_SCRIPT" \
    --family-json "$FAMILY_JSON" \
    --poly-out "$POLY_FILE" \
    --manifest-out "$MANIFEST_FILE"

TARGET_N="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["cofactor_decimal"])' "$MANIFEST_FILE")"
COFACTOR_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["cofactor_fid"])' "$MANIFEST_FILE")"
INDEX="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["index"])' "$MANIFEST_FILE")"

WORK_DIR="$HOME/.local/state/ff-cado/kynea$INDEX/$MODE/$RUN_LABEL"
CONSOLE_LOG="$WORK_DIR.console.log"

if [[ -e "$WORK_DIR" && "$RESUME" -eq 0 ]]; then
    echo "Workspace already exists: $WORK_DIR" >&2
    echo "Choose another --run-label, or pass --resume to continue the same CADO-NFS run." >&2
    exit 1
fi
if [[ ! -e "$WORK_DIR" && "$RESUME" -eq 1 ]]; then
    echo "Cannot resume; workspace does not exist: $WORK_DIR" >&2
    exit 1
fi
mkdir -p "$(dirname "$WORK_DIR")"

ARGS=("$TARGET_N" -t "$THREADS" "tasks.workdir=$WORK_DIR")
if [[ "$MODE" == "SNFS" ]]; then
    ARGS+=(
        "tasks.polyselect.import=$POLY_FILE"
        "tasks.polyselect.admin=0"
        "tasks.polyselect.admax=0"
        "tasks.polyselect.adrange=0"
        "tasks.polyselect.degree=4"
        "tasks.sieve.sqside=0"
    )
fi

echo
echo "CADO-NFS source: $CADO_HOME"
echo "Mode:            $MODE"
echo "FactorDB ID:     $COFACTOR_ID"
echo "Cofactor digits: ${#TARGET_N}"
echo "Threads:         $THREADS"
echo "Work directory:  $WORK_DIR"
if [[ "$MODE" == "SNFS" ]]; then
    echo "Imported poly:   $POLY_FILE"
    echo "Polynomial:      x^4 + 2*x^2 - 1"
    echo "Common root:     2^122"
    echo "Rational side:   -x + 2^122"
else
    echo "Polynomial:      CADO-NFS default GNFS selection"
fi
if [[ "$RESUME" -eq 1 ]]; then
    echo "Resume:          using existing CADO-NFS work directory"
else
    echo "Resume:          no (new work directory)"
fi
echo
printf 'Command: python3 %q' "$CADO_SCRIPT"
printf ' %q' "${ARGS[@]}"
printf '\n\n'

set +e
python3 "$CADO_SCRIPT" "${ARGS[@]}" 2>&1 | tee -a "$CONSOLE_LOG"
status=${PIPESTATUS[0]}
set -e

echo
echo "CADO-NFS exit code: $status"
echo "Console log:        $CONSOLE_LOG"
echo "Work directory:     $WORK_DIR"
echo "Nothing was submitted to FactorDB."
exit "$status"
