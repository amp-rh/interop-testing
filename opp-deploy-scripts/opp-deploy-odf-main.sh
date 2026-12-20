#!/bin/bash
set -euo pipefail
shopt -s inherit_errexit
# bash >= 5.2: '&' in ${var//pat/repl} expands to the match; we need literal
# ampersands in the XML escapes below.
shopt -u patsub_replacement 2>/dev/null || true

# INTEROP-9710 workaround: install ODF (odf-operator) plus the StorageCluster,
# NooBaa BackingStore and BucketClass directly via OLM on OCP 5.x lanes, where
# ACM 2.17's governance-policy-addon-controller gates OperatorPolicy on
# openshiftVersion-major == "4" (no Subscription -> no CSV -> no StorageCluster
# CRD -> no ODF). Replicates policy-odf.yaml (namespace/OperatorGroup/
# Subscription), policy-odf-cluster.yaml (StorageCluster ocs-storagecluster,
# incl. the noobaa-* resource requests/limits and the 100Gi/Block deviceset)
# and policy-odf-noobaa.yaml (BackingStore noobaa-pv-backing-store,
# BucketClass noobaa-default-bucket-class) object-for-object, so the
# downstream interop-opp-odf-health step finds identical objects.
#
# Capture/JUnit contract (same shape as interop-opp-deploy-acs, authority
# opp-interop-testing docs/design/acs-deploy-evidence.md):
#   * Single preserved suite/testcase id (odf-deploy /
#     lp-interop--OPP--odf-deploy); classification appears only in the
#     failure type/message attributes.
#   * A default-failing JUnit case is pre-seeded on disk before any work and
#     replaced in place at completion (atomic mktemp+mv), so a SIGKILL still
#     leaves a failing case (missing JUnit reads as unknown, never green).
#   * Self-disable: when operatorpolicy-odf-operator is Compliant with a
#     matching channel, the live odf-operator Subscription runs that same
#     channel (an unreadable/absent Subscription is unknown and does not block
#     the self-disable on its own), the CSV is Succeeded AND StorageCluster
#     ocs-storagecluster is phase Ready, emit workaround_removal_ready=true
#     and exit 0.
#   * Create-if-absent only: an existing object is adopted, never overwritten
#     (the OperatorPolicy owns it once ACM 2.17.z carrying
#     stolostron/governance-policy-addon-controller#1397 ships).

# --- Trace-to-file: always capture, dump on failure only ---
_xtrace_log="/tmp/xtrace-$(basename "$0" .sh).log"
exec {_xtrace_fd}>"${_xtrace_log}"
BASH_XTRACEFD=${_xtrace_fd}
set -x

# shellcheck disable=SC2154
# Once-flagged like _junit_emit: a TERM/INT trap runs _on_exit -> exit, which
# fires the EXIT trap -> _on_exit again; without this guard the redaction/copy
# below (and its TRACE line) would run twice.
_cleanup_done=0
_opp_cleanup() {
  # Save xtrace log with credentials scrubbed when the step exits non-zero.
  # Takes the recorded exit status explicitly: $? here is unreliable (callers
  # run other commands first).
  local _exit_code="${1:-0}"
  if (( _cleanup_done )); then return 0; fi
  _cleanup_done=1
  set +x 2>/dev/null
  # Scrub credentials into a separate file and publish only that copy: if
  # the rewrite fails, the unredacted trace is never uploaded, and the save
  # line is logged only after the copy succeeds.
  if [[ ${_exit_code} -ne 0 && -n "${ARTIFACT_DIR:-}" ]]; then
    local _xtrace_redacted="${_xtrace_log}.redacted"
    if sed -E \
      -e 's/(password|token|secret|key|credential)=[^ ]*/\1=REDACTED/gi' \
      -e "s/(password|token|secret|key|credential)=[^']*/\1=REDACTED/gi" \
      -e 's/Bearer [A-Za-z0-9._~+\/=-]+/Bearer [REDACTED]/g' \
      -e 's/password=[^ &]+/password=[REDACTED]/g' \
      -e 's/token=[^ &]+/token=[REDACTED]/g' \
      -e 's|://[^:@/]*:[^:@/]*@|://[REDACTED]:[REDACTED]@|g' \
      "${_xtrace_log}" > "${_xtrace_redacted}"; then
      if cp "${_xtrace_redacted}" "${ARTIFACT_DIR}/$(basename "${_xtrace_log}").redacted"; then
        echo ">>> TRACE: xtrace log saved to artifacts (exit code ${_exit_code})" >&2
      else
        echo ">>> TRACE: could not copy the xtrace log to artifacts" >&2
      fi
    else
      echo ">>> TRACE: redaction failed; the trace is NOT published" >&2
    fi
    rm -f "${_xtrace_redacted}"
  fi
  # The raw trace held credentials; it is removed on every exit (publication
  # stays restricted to failures, removal does not).
  rm -f "${_xtrace_log}" 2>/dev/null || true
}

ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"
if [[ -f "${SHARED_DIR:-/nonexistent}/kubeconfig" ]]; then
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
fi

# Every oc call gets a request timeout so a hung API call cannot consume the
# step budget.
oc() {
  command oc --request-timeout=20s "$@"
}

# --- Classification state (single writer: _junit_emit) ---
_jn="odf-deploy"
_jsuite="lp-interop--OPP--${_jn}"
_jfile="${ARTIFACT_DIR}/junit_lp-interop--OPP--${_jn}.xml"
_class="odf-unclassified:no-classification"
_class_detail="no classification recorded"
_junit_start=$(date +%s)
_junit_done=0
_props="${ARTIFACT_DIR}/odf-deploy-properties.txt"

# --- Shared work deadline (single wall-clock authority) ---
# The step ref.yaml timeout minus its grace_period is the work budget. Setup,
# precondition, every wait, classification, and diagnostics all charge against
# this ONE deadline, so a slow setup or an oc request that straddles a poll
# deadline cannot push classification/JUnit past the budget (and so cannot
# leave TERM to record StepTerminated in place of a real class).
# Reserves subtracted from the deadline when capping a phase:
#   _diag_reserve        bounded diagnostics (6 x 20s request-timeout) + JUnit
#   _oc_overrun_reserve  one in-flight 20s oc request at a phase deadline
_work_budget=4020
_diag_reserve=120
_oc_overrun_reserve=25
_work_deadline=$(( _junit_start + _work_budget ))

# _classify <type> <detail>: record the failure classification (first match
# wins; called in precedence order by the detection code).
_classify() {
  if [[ "${_class}" == "odf-unclassified:no-classification" ]]; then
    _class="${1}"
    _class_detail="${2}"
  fi
}

# _prop <key> <value>: append one provenance property.
_prop() {
  echo "$1=${2:-unknown}" >> "${_props}"
}

# _clamp_deadline <epoch>: cap a phase deadline at the shared work deadline
# minus the diagnostics and one-in-flight-request reserves. An oc request
# started just before the returned deadline (<=20s) therefore finishes before
# _work_deadline - _diag_reserve, leaving that reserve for classification,
# diagnostics, and JUnit. Prints the (possibly lowered) deadline.
_clamp_deadline() {
  local _cap=$(( _work_deadline - _diag_reserve - _oc_overrun_reserve ))
  if (( $1 > _cap )); then printf '%s' "${_cap}"; else printf '%s' "$1"; fi
}

# _xml_escape <string>: escape XML special characters for attribute/body
# interpolation (raw oc error output can contain quotes and ampersands).
_xml_escape() {
  # Escape XML specials and drop bytes XML 1.0 forbids (C0 controls other
  # than tab, newline and carriage return): a detail string carrying one
  # would make the whole report unparseable. sed keeps the replacements
  # literal regardless of the shell's patsub_replacement behavior.
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' | sed \
    -e 's/&/\&amp;/g' \
    -e 's/</\&lt;/g' \
    -e 's/>/\&gt;/g' \
    -e 's/"/\&quot;/g' \
    -e "s/'/\&apos;/g"
}

# _junit_seed: write the default-FAILING case before any work, atomically.
_junit_seed() {
  mkdir -p "$(dirname "${_jfile}")" || true
  local _tmp
  _tmp=$(mktemp "$(dirname "${_jfile}")/.junit-XXXXXX")
  cat > "${_tmp}" <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jsuite}" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="${_jn}" classname="lp-interop.OPP.${_jn}" time="0">
    <failure message="step terminated before completion" type="StepTerminated">pre-seeded default failure; the step did not reach a terminal classification</failure>
  </testcase>
</testsuite>
JUNITEOF
  mv -f "${_tmp}" "${_jfile}"
}

# _junit_emit <exit-code> [signal]: replace the seeded case IN PLACE (same
# testcase id, never appended). tests>=1 always; exit!=0 implies >=1
# failure/error. Atomic write; sha256 and byte count logged.
_junit_emit() {
  if (( _junit_done )); then return 0; fi
  _junit_done=1
  local _jr="${1:-0}"
  local _signal="${2:-}"
  local _je
  _je=$(date +%s) || _je=${_junit_start}
  local _jd=$((_je - _junit_start))
  local _fc=0 _ec=0 _fx=""
  local _type _msg _edetail
  if [[ -n "${_signal}" ]]; then
    _type="StepTerminated"
    _msg="step terminated by signal ${_signal} after ${_jd}s"
    _fc=1
    _fx="<failure message=\"${_msg}\" type=\"${_type}\">${_msg}; classification at termination: ${_class}</failure>"
  elif (( _jr != 0 )); then
    _type="${_class}"
    _msg=$(_xml_escape "${_jn} failed: ${_class_detail}")
    _edetail=$(_xml_escape "${_class_detail}")
    if [[ "${_class}" == odf-unclassified:* ]]; then
      _ec=1
      _fx="<error message=\"${_msg}\" type=\"${_type}\">${_edetail}</error>"
    else
      _fc=1
      _fx="<failure message=\"${_msg}\" type=\"${_type}\">${_edetail}</failure>"
    fi
  else
    _fx=""
  fi
  local _tmp
  _tmp=$(mktemp "$(dirname "${_jfile}")/.junit-XXXXXX")
  if ! cat > "${_tmp}" <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jsuite}" tests="1" failures="${_fc}" errors="${_ec}" skipped="0" time="${_jd}">
  <testcase name="${_jn}" classname="lp-interop.OPP.${_jn}" time="${_jd}">
    ${_fx}
  </testcase>
</testsuite>
JUNITEOF
  then
    echo ">>> JUNIT CONTRACT VIOLATION: could not write the report to ${_tmp}" >&2
    rm -f "${_tmp}"
    return 1
  fi
  # Validate the candidate BEFORE installing or sharing it: an XML-invalid
  # byte in a failure detail must not reach either destination.
  # Post-condition: tests>=1 and exit!=0 implies >=1 failure/error, and
  # exit==0 implies none.
  local _counts
  _counts=$(python3 - "${_tmp}" <<'PYEOF' || echo "0 0 0"
import sys, xml.etree.ElementTree as ET
try:
    r = ET.parse(sys.argv[1]).getroot()
    print(r.get("tests", "0"), r.get("failures", "0"), r.get("errors", "0"))
except Exception:
    print("0", "0", "0")
PYEOF
)
  local _t _f _e
  read -r _t _f _e <<<"${_counts}"
  if (( _t < 1 )) || { (( _jr != 0 )) && (( _f + _e < 1 )); } || { (( _jr == 0 )) && (( _f + _e > 0 )); }; then
    echo ">>> JUNIT CONTRACT VIOLATION: tests=${_t} failures=${_f} errors=${_e} exit=${_jr}" >&2
    rm -f "${_tmp}"
    return 1
  fi
  # OpenShift CI transfers only files at the root of SHARED_DIR, so the shared
  # copy is a root-level file (never under junit/), staged to a hidden
  # temporary file and renamed into place (a reader never sees a partial
  # report). The shared copy is published from the VALIDATED candidate BEFORE
  # the local report is installed, so a passing report never sits installed
  # while its shared publication failed: on shared failure the local report
  # is installed with a failing publication row instead, and a local-install
  # failure removes the shared copy so no passing report outlives the failed
  # publication.
  if [[ -n "${SHARED_DIR:-}" ]]; then
    local _shared_tmp=""
    _shared_tmp="$(mktemp "${SHARED_DIR}/.junit-shared-XXXXXX")"
    if ! cp "${_tmp}" "${_shared_tmp}" || ! mv -fT -- "${_shared_tmp}" "${SHARED_DIR}/$(basename "${_jfile}")"; then
      rm -f "${_shared_tmp}" 2>/dev/null || true
      echo ">>> JUNIT CONTRACT VIOLATION: could not publish the shared report to ${SHARED_DIR}" >&2
      # The local report carries the publication failure, not a passing row,
      # and the fallback is validated before it is installed.
      local _pub_msg=""
      _pub_msg="$(_xml_escape "${_jn}: could not publish the shared report to ${SHARED_DIR}")"
      _fx="<failure message=\"${_pub_msg}\" type=\"junit-publication\">the step failed to publish its JUnit report to the shared directory</failure>"
      cat > "${_tmp}" <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jsuite}" tests="1" failures="1" errors="0" skipped="0" time="${_jd}">
  <testcase name="${_jn}" classname="lp-interop.OPP.${_jn}" time="${_jd}">
    ${_fx}
  </testcase>
</testsuite>
JUNITEOF
      if python3 - "${_tmp}" <<'PYEOF' >/dev/null 2>&1
import sys, xml.etree.ElementTree as ET
try:
    r = ET.parse(sys.argv[1]).getroot()
    sys.exit(0 if int(r.get("failures", "0")) >= 1 else 1)
except Exception:
    sys.exit(1)
PYEOF
      then
        if ! mv -fT -- "${_tmp}" "${_jfile}"; then
          rm -f "${_tmp}" 2>/dev/null || true
          echo ">>> JUNIT CONTRACT VIOLATION: could not install the publication-failure report ${_jfile}" >&2
        fi
      else
        rm -f "${_tmp}"
        echo ">>> JUNIT CONTRACT VIOLATION: the publication-failure report failed validation; nothing is published" >&2
      fi
      return 1
    fi
  fi
  if ! mv -fT -- "${_tmp}" "${_jfile}"; then
    echo ">>> JUNIT CONTRACT VIOLATION: could not install the report ${_jfile}" >&2
    rm -f "${_tmp}"
    if [[ -n "${SHARED_DIR:-}" ]]; then
      rm -f "${SHARED_DIR}/$(basename "${_jfile}")" 2>/dev/null || true
    fi
    return 1
  fi
  echo ">>> JUNIT: ${_jfile} sha256=$(sha256sum "${_jfile}" | cut -d' ' -f1) bytes=$(wc -c < "${_jfile}") job=${PROW_JOB_ID:-local}"
  return 0
}

# _on_exit <recorded-status> [signal]: once-flagged handler; TERM/INT variants
# pass an explicit signal and ignore $?.
# One finalizer owns both the report and the exit status: while it runs, a
# TERM/INT must not change the committed outcome, and a successful run that
# cannot publish its passing report cannot report success.
_finishing=0
_on_exit() {
  local _rc="${1:-0}"
  _finishing=1
  set +e
  if ! _junit_emit "${_rc}" "${2:-}"; then
    if (( _rc == 0 )); then
      _rc=1
    fi
  fi
  _opp_cleanup "${_rc}"
  exit "${_rc}"
}
_on_signal() {
  if (( _finishing )); then
    # The finalizer is already committing the recorded outcome; the signal
    # cannot change the exit status or replace the committed report.
    return 0
  fi
  _on_exit "$1" "$2"
}
trap '_on_exit $? ""' EXIT
trap '_on_signal 143 TERM' TERM
trap '_on_signal 130 INT' INT

# _poll_jsonpath <resource> <name> <namespace> <jsonpath> <want> [fail-value]
#                 [label]
# Polls one jsonpath value until it equals <want> ("@any" accepts any
# non-empty value; "@contains:<substr>" accepts any value containing <substr>). Uses the caller-set global _poll_deadline (absolute epoch).
# Sets _poll_last to the last observed value. Returns:
#   0 matched | 1 deadline | 2 three consecutive query failures
#   3 observed the <fail-value> terminal state
# An object that does not exist yet ("not found") is absence, not an API
# error: it is waited out and never classified as a query failure.
_po_poll_interval=10
# Stderr of the polled oc calls is kept out of the captured value (a warning
# on a successful read must not pollute the jsonpath result) and retained in
# this file for the failure classification below.
_po_err_log="/tmp/opp-deploy-poll-stderr.$$.log"
_poll_jsonpath() {
  local _res=$1 _name=$2 _ns=$3 _jp=$4 _want=$5
  local _failval="${6:-}" _label="${7:-poll}"
  local _out="" _fails=0 _left=0 _n=0
  local -a _nsa=()
  if [[ -n "${_ns}" ]]; then _nsa=(-n "${_ns}"); fi
  _poll_last=""
  while :; do
    # Check the deadline before each request: the overrun reserve at the
    # deadline covers a request already in flight, not a new one.
    _left=$(( _poll_deadline - $(date +%s) ))
    if (( _left <= 0 )); then return 1; fi
    : > "${_po_err_log}"
    if _out=$(oc get "${_res}" "${_name}" ${_nsa[@]+"${_nsa[@]}"} -o jsonpath="${_jp}" 2>"${_po_err_log}"); then
      _fails=0
      _poll_last="${_out}"
      if [[ "${_want}" == "@any" ]]; then
        if [[ -n "${_out}" ]]; then return 0; fi
      elif [[ "${_want}" == @contains:* ]]; then
        if [[ "${_out}" == *"${_want#@contains:}"* ]]; then return 0; fi
      elif [[ "${_out}" == "${_want}" ]]; then
        return 0
      fi
      if [[ -n "${_failval}" && "${_out}" == "${_failval}" ]]; then return 3; fi
    else
      _poll_last=""
      _err="$(cat "${_po_err_log}" 2>/dev/null)"
      if grep -qF '(NotFound)' <<<"${_err}"; then
        # Confirmed absence also ends any query-failure streak: the contract
        # counts three CONSECUTIVE query failures.
        _fails=0
      else
        (( _fails += 1 )) || true
        if (( _fails >= 3 )); then
          echo ">>> ${_label}: 3 consecutive queries failed (last: $(printf '%s' "${_err}" | head -1))" >&2
          return 2
        fi
      fi
    fi
    _left=$(( _poll_deadline - $(date +%s) ))
    if (( _left <= 0 )); then return 1; fi
    (( _n += 1 )) || true
    if (( _n % 3 == 0 )); then
      echo ">>> ${_label} poll: ${_left}s left, observed '${_poll_last:-absent}'"
    fi
    if (( _left < _po_poll_interval )); then sleep "${_left}"; else sleep "${_po_poll_interval}"; fi
  done
}

# --- Pre-seed the default-failing JUnit case and the property file ---
_junit_seed
: > "${_props}"
# --- Environment (step-declared; ref.yaml is the single default authority) ---
# ODF_CHANNEL is accepted as a legacy alias so an existing lane override keeps
# working; INTEROP__OPP__ODF__OPERATOR_CHANNEL wins when both are set.
: "${INTEROP__OPP__ODF__OPERATOR_CHANNEL:=${ODF_CHANNEL:-}}"
: "${INTEROP__OPP__ODF__OPERATOR_CHANNEL:?}"
: "${INTEROP__OPP__ODF__NAMESPACE:?}"
: "${INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT:?}"
: "${INTEROP__OPP__ODF__INSTALL_TIMEOUT:?}"
: "${INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT:?}"
: "${INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT:?}"
INTEROP__OPP__ODF__DEVICESET_STORAGECLASS="${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS:-}"  # empty means auto-detect; keep :- to allow empty
: "${INTEROP__OPP__ODF__REPORT_ONLY:?}"
# Report-only starts only on the exact value 1; any other non-empty value
# would silently run the mutating install path a caller meant to be
# read-only, so the input is rejected before any cluster call.
if [[ "${INTEROP__OPP__ODF__REPORT_ONLY}" != "0" && "${INTEROP__OPP__ODF__REPORT_ONLY}" != "1" ]]; then
  echo "ERROR: INTEROP__OPP__ODF__REPORT_ONLY must be 0 or 1 (got '${INTEROP__OPP__ODF__REPORT_ONLY}')"
  _classify "odf-invalid-input" "INTEROP__OPP__ODF__REPORT_ONLY failed validation"
  exit 2
fi

if ! [[ "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "ERROR: invalid INTEROP__OPP__ODF__OPERATOR_CHANNEL '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}'"
  _classify "odf-invalid-input" "INTEROP__OPP__ODF__OPERATOR_CHANNEL failed validation"
  exit 2
fi
if ! [[ "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*)?$ ]]; then
  echo "ERROR: invalid INTEROP__OPP__ODF__DEVICESET_STORAGECLASS '${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}'"
  _classify "odf-invalid-input" "INTEROP__OPP__ODF__DEVICESET_STORAGECLASS failed validation"
  exit 2
fi
for _v in INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT INTEROP__OPP__ODF__INSTALL_TIMEOUT INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT; do
  _v_raw="${!_v}"
  # Bounded to 9 digits so the 10# conversion below cannot wrap a 64-bit
  # integer into the accepted range.
  if ! [[ "${_v_raw}" =~ ^[0-9]{1,9}$ ]]; then
    echo "ERROR: ${_v} must be integer seconds in 1..2700 (got '${_v_raw}')"
    _classify "odf-invalid-input" "${_v} failed validation"
    exit 2
  fi
  # Normalize to decimal before any arithmetic sees it: bash reads a
  # leading-zero literal as OCTAL ("0600" is 384s) and "0900" aborts the
  # script outright.
  printf -v "${_v}" '%d' "$(( 10#${_v_raw} ))"
  if (( ${!_v} < 1 || ${!_v} > 2700 )); then
    echo "ERROR: ${_v} must be integer seconds in 1..2700 (got '${_v_raw}')"
    _classify "odf-invalid-input" "${_v} failed validation"
    exit 2
  fi
done

# Budget invariant (ref.yaml: timeout 70m = 4200s, grace_period 180s => 4020s
# work; overhead 180s + precondition <=120s + diagnostics <=120s => phase
# budget 3600s). ODF is the slowest of the three installs: a 3 x 100Gi gp3
# deviceset plus Ceph and NooBaa convergence is 15-25 minutes on AWS, so the
# StorageCluster wait alone defaults to 1800s. The four waits are sequential
# and each independently bounded, so the SUM must multiply out; per-variable
# 1..2700 alone admits 4 x 2700s and would let TERM record StepTerminated
# instead of a real classification. Fail-fast half (exit 2); the runtime half
# is _work_deadline, which charges elapsed setup and caps every phase deadline.
# The CSV-stack wait shares the INSTALL window with the named-CSV wait (the
# stack deadline is the same absolute deadline), and the fixed 300s CRD wait
# is its own phase, so the guard counts it explicitly.
_phase_sum=$(( INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT + INTEROP__OPP__ODF__INSTALL_TIMEOUT + INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT + INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT + 300 ))
if [[ "${INTEROP__OPP__ODF__REPORT_ONLY}" != "1" ]] && (( INTEROP__OPP__ODF__INSTALL_TIMEOUT < 40 )); then
  # Report-only mode never runs the CSV-stack stability check, so the floor
  # applies only to the install path.
  echo "ERROR: INTEROP__OPP__ODF__INSTALL_TIMEOUT must be >= 40s (the CSV-stack stability check needs two observations at least 30s apart)"
  _classify "odf-invalid-input" "INSTALL_TIMEOUT below the CSV-stack stability interval"
  exit 2
fi
if (( _phase_sum > 3600 )); then
  echo "ERROR: phase waits sum to ${_phase_sum}s, must be <= 3600s (work budget 4020s - overhead 180s - precondition 120s - diagnostics 120s; includes the 300s CRD wait)"
  _classify "odf-invalid-input" "phase wait sum ${_phase_sum}s exceeds the step work budget"
  exit 2
fi

echo ">>> PHASE: deploy ODF (channel: ${INTEROP__OPP__ODF__OPERATOR_CHANNEL}, namespace: ${INTEROP__OPP__ODF__NAMESPACE}, CSV name wait: ${INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT}s, CSV wait: ${INTEROP__OPP__ODF__INSTALL_TIMEOUT}s, StorageCluster wait: ${INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT}s, BackingStore wait: ${INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT}s)"

# --- Diagnostics: bounded (last 50 events, <=256KiB/object) ---
_dump_diagnostics() {
  echo ">>> DIAG: Subscription (OLM, fully-qualified):"
  oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o yaml 2>&1 | head -c 262144 || true
  echo
  echo ">>> DIAG: events in ${INTEROP__OPP__ODF__NAMESPACE} (last 50):"
  oc get events -n "${INTEROP__OPP__ODF__NAMESPACE}" --sort-by='.lastTimestamp' 2>&1 | tail -50 || true
  echo ">>> DIAG: events in openshift-marketplace (last 50):"
  oc get events -n openshift-marketplace --sort-by='.lastTimestamp' 2>&1 | tail -50 || true
  echo ">>> DIAG: CSVs in ${INTEROP__OPP__ODF__NAMESPACE}:"
  oc get csv -n "${INTEROP__OPP__ODF__NAMESPACE}" 2>&1 | head -50 || true
  echo ">>> DIAG: StorageCluster ocs-storagecluster status:"
  oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" -o yaml 2>&1 | head -c 262144 || true
  echo
  echo ">>> DIAG: noobaa CRs in ${INTEROP__OPP__ODF__NAMESPACE}:"
  oc get backingstores.noobaa.io,bucketclasses.noobaa.io,noobaa.noobaa.io -n "${INTEROP__OPP__ODF__NAMESPACE}" 2>&1 | head -50 || true
}

if [[ "${INTEROP__OPP__ODF__REPORT_ONLY}" == "1" ]]; then
  # Detection, not gating: report object states and exit 0. Runs before the
  # packagemanifest precondition on purpose (detection must work when the
  # catalog is absent or erroring) and before the self-disable check so the
  # full property set is recorded even when an OperatorPolicy owns the install.
  # A failed read is kept as its own state (undecided), never folded into the
  # absent/empty answer: detection output must not report an API or RBAC error
  # as an object state.
  # A confirmed NotFound is absence: named reads use --ignore-not-found and
  # the CSV list read uses a range expression, so an empty successful result
  # is reported as absent, not as an index error. Other failures stay
  # undecided.
  : > "${_po_err_log}"
  if _sub_json=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
    _sub=$(printf '%s' "${_sub_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    if not d:
        print("absent")
    else:
        ch = (d.get("spec") or {}).get("channel") or ""
        print(ch if ch else "pending")
except Exception:
    print("undecided")
') || _sub="undecided"
  else
    if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
      _sub="absent"
    else
      _sub="undecided"
    fi
  fi
  : > "${_po_err_log}"
  if _csvp_json=$(oc get csv -n "${INTEROP__OPP__ODF__NAMESPACE}" -l "operators.coreos.com/odf-operator.${INTEROP__OPP__ODF__NAMESPACE}=" -o json 2>"${_po_err_log}"); then
    _csvp=$(printf '%s' "${_csvp_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    items = d.get("items") or []
    if not items:
        print("absent")
    else:
        phase = (items[0].get("status") or {}).get("phase") or ""
        print(phase if phase else "pending")
except Exception:
    print("undecided")
') || _csvp="undecided"
  else
    _csvp="undecided"
  fi
  : > "${_po_err_log}"
  if _scp_json=$(oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
    _scp=$(printf '%s' "${_scp_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    if not d:
        print("absent")
    else:
        phase = (d.get("status") or {}).get("phase") or ""
        print(phase if phase else "pending")
except Exception:
    print("undecided")
') || _scp="undecided"
  else
    if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
      _scp="absent"
    else
      _scp="undecided"
    fi
  fi
  _pm=$(oc get packagemanifest odf-operator -n openshift-marketplace --ignore-not-found -o name) || _pm="undecided"
  if [[ "${_pm}" == "undecided" ]]; then
    _pm_state="undecided"
  elif [[ -n "${_pm}" ]]; then
    _pm_state="present"
  else
    _pm_state="absent"
  fi
  _prop "report_only" "true"
  _prop "channel_observed" "${_sub:-absent}"
  _prop "csv_phase" "${_csvp:-absent}"
  _prop "storagecluster_phase" "${_scp:-absent}"
  _prop "packagemanifest" "${_pm_state}"
  echo ">>> REPORT_ONLY: channel=${_sub:-absent} csv=${_csvp:-absent} storagecluster=${_scp:-absent} packagemanifest=${_pm_state}"
  exit 0
fi

# --- Self-disable predicate ---
# operatorpolicy-odf-operator Compliant AND subscription channel matches AND
# CSV Succeeded AND StorageCluster ocs-storagecluster phase Ready.
# Queried cluster-wide by name (ACM installs the OperatorPolicy in the managed
# cluster namespace, local-cluster) and the observed namespace is recorded.
_prop "channel_requested" "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
if oc get crd operatorpolicies.policy.open-cluster-management.io >/dev/null 2>&1; then
  _op_status=$(oc get operatorpolicies.policy.open-cluster-management.io -A -o json) || _op_status="undecided"
  if [[ "${_op_status}" == "undecided" ]]; then
    # A failed read is not "no policy". The self-disable verdict is withheld
    # (the install path runs and the policy is never patched) and the state is
    # reported instead of read as an absence.
    echo ">>> NOTE: operatorpolicy list read failed (API/RBAC error); self-disable withheld, install path runs"
  elif [[ -n "${_op_status}" ]]; then
    typeset _sd_policy="operatorpolicy-odf-operator"
    _sd_out=$(printf '%s' "${_op_status}" | python3 -c '
import json, sys
name, requested = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
    items = d.get("items", [d])
    for i in items:
        if i.get("metadata", {}).get("name") != name:
            continue
        conds = i.get("status", {}).get("conditions", [])
        compliant = any(c.get("type") == "Compliant" and c.get("status") == "True" for c in conds)
        spec_ch = ((i.get("spec", {}).get("subscription") or {}).get("channel") or "")
        ns = i.get("metadata", {}).get("namespace") or ""
        # A policy that omits the channel constrains nothing: the channel term
        # of the predicate is vacuously satisfied and is recorded as "-".
        if compliant and (spec_ch == "" or spec_ch == requested):
            print("true " + ns + " " + (spec_ch or "-"))
        else:
            print("false " + ns + " " + (spec_ch or "-"))
        break
    else:
        print("absent - -")
except Exception:
    # An unparseable list is undecided, never confirmed absence.
    print("err - -")
' "${_sd_policy}" "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}") || _sd_out="err - -"
    _sd_ok="absent" _sd_ns="-" _sd_ch="-"
    read -r _sd_ok _sd_ns _sd_ch <<<"${_sd_out}"
    if [[ "${_sd_ok}" == "err" ]]; then
      _sd_ok="undecided"
      _prop "operatorpolicy_state" "undecided"
      echo ">>> NOTE: operatorpolicy list could not be parsed; self-disable withheld, install path runs"
    fi
    _prop "operatorpolicy_namespace" "${_sd_ns:-unknown}"
    _prop "operatorpolicy_channel" "${_sd_ch:-unknown}"
    # The policy's spec channel is the REQUESTED channel, not the live one, so
    # a cluster whose Subscription already runs a different channel must not
    # self-disable (that would leave the requested channel uninstalled). The
    # Subscription is named for the package, not derivable from the policy name
    # in general, so the name is literal here and matches the create-if-absent
    # and REPORT_ONLY reads. It is read in the operator namespace the
    # OperatorPolicy places it in, falling back to the policy namespace.
    # Absent/unreadable is recorded as unknown and does not withhold the
    # self-disable on its own.
    typeset _sd_sub="odf-operator"
    typeset _live_ch=""
    _live_ch=$(oc get subscription.operators.coreos.com "${_sd_sub}" -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.spec.channel}') || _live_ch=""
    if [[ -z "${_live_ch}" && "${_sd_ns}" != "-" && "${_sd_ns}" != "${INTEROP__OPP__ODF__NAMESPACE}" ]]; then
      _live_ch=$(oc get subscription.operators.coreos.com "${_sd_sub}" -n "${_sd_ns}" -o jsonpath='{.spec.channel}') || _live_ch=""
    fi
    _prop "live_subscription_channel" "${_live_ch:-unknown}"
    if [[ "${_sd_ok}" == "true" && ( -z "${_live_ch}" || "${_live_ch}" == "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" ) ]]; then
      # The channel and the target CSV come from ONE Subscription response:
      # reading them separately lets a writer change the channel between the
      # reads and self-disable against the wrong channel. The readiness CSV
      # is that response's status.currentCSV (the same target the install
      # path waits for), never the first label-matched CSV. An unresolved
      # target or a not-yet-created target object withholds the self-disable.
      _sd_fields=""
      typeset -i _sd_xtrace_was_on=0
      if [[ "$-" == *x* ]]; then _sd_xtrace_was_on=1; fi
      set +x
      _sd_fields=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>>"${_po_err_log}") || _sd_fields=""
      if [[ -n "${_sd_fields}" ]]; then
        _sd_fields=$(printf '%s' "${_sd_fields}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(((d.get("spec") or {}).get("channel") or ""))
    print("===CUR===")
    print(((d.get("status") or {}).get("currentCSV") or ""))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _sd_fields=""
      fi
      _sd_live_ch=""
      _sd_target=""
      if [[ -n "${_sd_fields}" ]]; then
        # The sentinel keeps an empty currentCSV distinguishable from the
        # channel line after command-substitution newline stripping.
        _sd_live_ch="${_sd_fields%%$'\n'*}"
        _sd_rest="${_sd_fields#*$'\n'}"
        _sd_target="${_sd_rest#===CUR===$'\n'}"
        [[ "${_sd_target}" == "${_sd_rest}" ]] && _sd_target=""
      fi
      if (( _sd_xtrace_was_on )); then set -x; fi
      if [[ -z "${_sd_live_ch}" || "${_sd_live_ch}" != "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" ]]; then
        # The live Subscription's channel is unresolved or moved to another
        # channel between the earlier read and this one: the CSV below could
        # be a previous channel's, so the self-disable is withheld.
        echo ">>> NOTE: live Subscription channel '${_sd_live_ch:-unresolved}' != requested '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}' at the CSV check: self-disable withheld, install path runs (existing Subscription adopted, not patched)"
        _prop "channel_self_disable_withheld" "${_sd_live_ch:-unresolved}!=${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
        _existing_csv="undecided"
      elif [[ -z "${_sd_target}" ]]; then
        _existing_csv="undecided"
      else
        _existing_csv=$(oc get csv "${_sd_target}" -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null) || _existing_csv=""
        [[ -n "${_existing_csv}" ]] || _existing_csv="undecided"
      fi
      _sc_phase=$(oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.phase}') || _sc_phase="undecided"
      if [[ "${_existing_csv}" == "Succeeded" && "${_sc_phase}" == "Ready" ]]; then
        echo ">>> workaround_removal_ready=true (OperatorPolicy Compliant, channel ${_sd_ch}, CSV Succeeded, StorageCluster Ready) - not installing"
        _prop "workaround_removal_ready" "true"
        _prop "odf_subscription" "adopted"
        _prop "csv_phase" "Succeeded"
        _prop "storagecluster_phase" "Ready"
        exit 0
      elif [[ "${_existing_csv}" == "undecided" || "${_sc_phase}" == "undecided" ]]; then
        # A failed read is not "not Succeeded" or "not Ready": the self-disable
        # is withheld (the install path below is create-if-absent) and the state
        # is reported instead of read as a definite negative.
        echo ">>> NOTE: CSV phase or StorageCluster phase read failed (API/RBAC error); self-disable withheld, install path runs"
      fi
    elif [[ "${_sd_ok}" == "true" ]]; then
      # Policy Compliant on the requested channel, but the live Subscription
      # runs a different one: the CSV below would be another channel's, so it
      # must not stand in for this channel's install. The install path is
      # create-if-absent, so an existing Subscription is adopted as-is (never
      # patched: a live OperatorPolicy owns it) and the mismatch is recorded as
      # channel_self_disable_withheld; the requested channel is not installed over it.
      echo ">>> NOTE: live Subscription channel '${_live_ch}' != requested '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}': self-disable withheld, install path runs (existing Subscription adopted, not patched)"
      _prop "channel_self_disable_withheld" "${_live_ch}!=${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
    elif [[ "${_sd_ch}" != "-" && "${_sd_ch}" != "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" ]]; then
      echo ">>> NOTE: OperatorPolicy channel '${_sd_ch}' != requested '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}': self-disable withheld, installing"
      _prop "channel_self_disable_withheld" "${_sd_ch}!=${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
    fi
  fi
fi

# Exactly one workaround_removal_ready line is emitted per run: the true
# branch exits above, so a run that reaches this point is installing.
_prop "workaround_removal_ready" "false"

# --- Fail-fast precondition: packagemanifest must exist and list the
#     requested channel. Three-way classify with bounded retry; a query error
#     is NEVER classified as catalog-missing. ---
_precondition_ok=false
_pm_raw=""
for _attempt in 1 2 3; do
  : > "${_po_err_log}"
  # The catalog is selected by label, not by a named GET: OLM enforces name
  # uniqueness only inside one catalog, so a same-named manifest from another
  # catalog must not answer for redhat-operators. A successful read with no
  # matching item is the typed absence; every read failure retries.
  if _pm_raw=$(oc get packagemanifests -n openshift-marketplace -l catalog=redhat-operators -o json 2>"${_po_err_log}"); then
    _precondition_ok=true
    break
  fi
  _pm_err="$(cat "${_po_err_log}" 2>/dev/null)"
  _backoff=$(( _attempt == 1 ? 5 : _attempt == 2 ? 15 : 30 ))
  echo ">>> precondition query failed (attempt ${_attempt}/3), retrying in ${_backoff}s: $(printf '%s' "${_pm_err}" | head -1)"
  sleep "${_backoff}"
done
if [[ "${_precondition_ok}" != "true" ]]; then
  _classify "odf-catalog-query-failed" "packagemanifest query errored after 3 attempts (non-reverting class): $(printf '%s' "${_pm_err:-undisclosed stderr}" | head -1)"
  echo "ERROR: ${_class_detail}"
  exit 1
fi
_channel_ok=$(printf '%s' "${_pm_raw}" | python3 -c '
import json, sys
try:
    ch, pkg = sys.argv[1], sys.argv[2]
    d = json.load(sys.stdin)
    # The package server can answer a matching selector with "items": null;
    # treat that as an empty list, not as a parse failure.
    items = d.get("items") or []
    item = next((i for i in items if i.get("metadata", {}).get("name") == pkg), None)
    if item is None:
        print("absent -")
    else:
        chans = (item.get("status") or {}).get("channels", [])
        names = [c.get("name") for c in chans if c.get("name")]
        head = next((c.get("currentCSV") for c in chans if c.get("name") == ch), None)
        print("ok " + str(head) if ch in names else "absent " + ",".join(names[:8]))
except Exception:
    print("error")
' "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" "odf-operator") || _channel_ok="error"
case "${_channel_ok}" in
  absent*)
    _classify "odf-catalog-missing" "channel '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}' not listed for odf-operator in the redhat-operators catalog (${_channel_ok#absent })"
    echo "ERROR: ${_class_detail}"
    exit 1
    ;;
  error)
    _classify "odf-catalog-query-failed" "packagemanifest channel listing unparseable (query succeeded but returned non-JSON)"
    echo "ERROR: ${_class_detail}"
    exit 1
    ;;
esac
echo ">>> precondition: odf-operator present; channel ${INTEROP__OPP__ODF__OPERATOR_CHANNEL} head: ${_channel_ok#ok }"

# --- Create-if-absent: namespace (policy-odf.yaml carries the
#     cluster-monitoring label set on the create request; an adopted
#     namespace keeps its existing labels) ---
if oc get namespace "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
  _prop "odf_namespace" "adopted"
else
  # The monitoring label rides the create request: a namespace this step
  # creates gets the required value, while an adopted (or concurrently
  # created) namespace keeps its existing configuration per the
  # no-overwrite contract.
  if cat <<EOF | oc create -f - 2>&1
apiVersion: v1
kind: Namespace
metadata:
  name: "${INTEROP__OPP__ODF__NAMESPACE}"
  labels:
    openshift.io/cluster-monitoring: "true"
EOF
  then
    _prop "odf_namespace" "created"
  elif oc get namespace "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
    _prop "odf_namespace" "race-tolerated"
  else
    _classify "odf-namespace-error" "failed to create namespace ${INTEROP__OPP__ODF__NAMESPACE}"
    echo "ERROR: ${_class_detail}"
    exit 1
  fi
fi

# --- Create-if-absent: OperatorGroup (name openshift-storage-operatorgroup,
#     targetNamespaces [openshift-storage]; any existing group is adopted; a
#     second group in one namespace puts CSVs into TooManyOperatorGroups).
#     oc create, not apply: if a second writer (a live OperatorPolicy) wins the
#     race, create fails AlreadyExists and we adopt; never overwrite the
#     existing spec.targetNamespaces. ---
_og_list=""
_og_rc=0
_og_list=$(oc get operatorgroups.operators.coreos.com -n "${INTEROP__OPP__ODF__NAMESPACE}" -o name 2>/dev/null) || _og_rc=$?
if (( _og_rc != 0 )); then
  _classify "odf-operatorgroup-query-failed" "could not list OperatorGroups in ${INTEROP__OPP__ODF__NAMESPACE} (list rc=${_og_rc})"
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
if [[ -n "${_og_list}" ]]; then
  _prop "odf_operatorgroup" "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-storage-operatorgroup
  namespace: "${INTEROP__OPP__ODF__NAMESPACE}"
spec:
  targetNamespaces:
    - "${INTEROP__OPP__ODF__NAMESPACE}"
EOF
  then
    : > "${_po_err_log}"
    _og_recovery_out=""
    if _og_recovery_out=$(oc get operatorgroups.operators.coreos.com -n "${INTEROP__OPP__ODF__NAMESPACE}" -o name 2>"${_po_err_log}") && [[ -n "${_og_recovery_out}" ]]; then
      _prop "odf_operatorgroup" "race-tolerated"
      echo ">>> NOTE: OperatorGroup created concurrently by another writer - adopting"
    elif ! grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
      _classify "odf-operatorgroup-query-failed" "the OperatorGroup could not be re-read after the create attempt ($(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    else
      _classify "odf-operatorgroup-create-error" "failed to create OperatorGroup openshift-storage-operatorgroup in ${INTEROP__OPP__ODF__NAMESPACE}"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "odf_operatorgroup" "created"
  fi
fi

# _record_channel_state <provenance>: record the live Subscription channel and
# its mismatch with the requested channel. The mismatch is compared only
# after a successful read: an unreadable channel records channel_observed
# unknown and never fabricates a mismatch. Both adoption paths use it, so a
# concurrently created Subscription gets the same check.
_record_channel_state() {
  local _ch="" _ch_rc=0
  _ch=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.spec.channel}') || _ch_rc=$?
  _prop "odf_subscription" "$1"
  if (( _ch_rc != 0 )); then
    _prop "channel_observed" "unknown"
    return 0
  fi
  _prop "channel_observed" "${_ch:-empty}"
  if [[ -n "${_ch}" && "${_ch}" != "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}" ]]; then
    echo ">>> NOTE: existing Subscription channel '${_ch}' != requested '${INTEROP__OPP__ODF__OPERATOR_CHANNEL}' - adopting, not overwriting (a live OperatorPolicy is the owner)"
    _prop "channel_mismatch" "${_ch}!=${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
  fi
}

# --- Create-if-absent: Subscription (oc create, not apply: if a second writer
#     (a live OperatorPolicy) wins the race, create fails AlreadyExists and
#     we adopt; never overwrite) ---
: > "${_po_err_log}"
if _sub_create_out=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" 2>"${_po_err_log}"); then
  _record_channel_state "adopted"
else
  if ! grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
    _classify "odf-subscription-query-failed" "the odf-operator Subscription could not be read before the create decision ($(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1)); presence is unknown, so no create is attempted"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: odf-operator
  namespace: "${INTEROP__OPP__ODF__NAMESPACE}"
spec:
  channel: "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
  installPlanApproval: Automatic
  name: odf-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
  then
    if oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
      _record_channel_state "race-tolerated"
      echo ">>> NOTE: Subscription created concurrently by another writer - adopting"
    else
      _classify "odf-subscription-create-error" "failed to create Subscription odf-operator"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "odf_subscription" "created"
    _prop "channel_observed" "${INTEROP__OPP__ODF__OPERATOR_CHANNEL}"
  fi
fi

# --- Wait for the CSV name (read status.currentCSV; the patch version is
#     never hardcoded). Elapsed-time deadline, so a slow-but-successful
#     response is charged against the budget. ---
echo ">>> PHASE: waiting for the odf-operator CSV name (timeout: ${INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT}s)"
_csv_name=""
_csv_want=$(( $(date +%s) + INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_csv_want}")
if (( _poll_deadline < _csv_want )); then
  echo ">>> NOTE: CSV-name wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
if _poll_jsonpath subscription.operators.coreos.com odf-operator "${INTEROP__OPP__ODF__NAMESPACE}" '{.status.currentCSV}' '@any' '' "odf-operator currentCSV"; then
  _csv_name="${_poll_last}"
  _prop "csv_name" "${_csv_name}"
else
  _prc=$?
  # The conditions read is skipped when its result is unused: on three
  # consecutive query failures (_prc == 2) the conditions classify branch
  # below never runs, and an extra 20s read here can push diagnostics past
  # the reserved budget.
  _cond="undecided"
  # The conditions read stays out of the diagnostics reserve: skip it when
  # the remaining budget cannot cover the request.
  if (( _prc != 2 )) && (( $(date +%s) + 20 < _work_deadline - _diag_reserve )); then
    _cond=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason} {end}') || _cond="undecided"
  fi
  if (( _prc == 2 )); then
    _classify "odf-subscription-query-failed" "3 consecutive subscription queries failed (rc captured; API/RBAC error, not absence)"
  else
    case "${_cond}" in
      *CatalogSourcesUnhealthy=True*) _classify "odf-catalog-missing" "Subscription condition CatalogSourcesUnhealthy=True" ;;
      *ConstraintsNotSatisfiable*)    _classify "odf-subscription-unsatisfiable" "Subscription condition ConstraintsNotSatisfiable" ;;
      *InstallPlanMissing*)           _classify "odf-installplan-missing" "Subscription condition InstallPlanMissing" ;;
      *InstallPlanFailed*)            _classify "odf-installplan-failed" "Subscription condition InstallPlanFailed" ;;
      *)                              _classify "odf-csv-timeout" "no currentCSV after ${INTEROP__OPP__ODF__CSV_WAIT_TIMEOUT}s (conditions: ${_cond:-none})" ;;
    esac
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
echo ">>> odf-operator CSV: ${_csv_name}"

# --- Wait for CSV Succeeded (a not-yet-created CSV object is waited out, not
#     classified as an API failure). ---
echo ">>> PHASE: waiting for CSV ${_csv_name} Succeeded (timeout: ${INTEROP__OPP__ODF__INSTALL_TIMEOUT}s)"
# One shared INSTALL window covers the named-CSV wait and the CSV-stack wait
# below: the stack deadline is the same absolute deadline, so the guard's
# single INSTALL_TIMEOUT term reflects what a run can actually request.
_install_want=$(( $(date +%s) + INTEROP__OPP__ODF__INSTALL_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_install_want}")
if (( _poll_deadline < _install_want )); then
  echo ">>> NOTE: CSV-Succeeded wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__ODF__INSTALL_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
if _poll_jsonpath clusterserviceversions.operators.coreos.com "${_csv_name}" "${INTEROP__OPP__ODF__NAMESPACE}" '{.status.phase}' Succeeded Failed "CSV ${_csv_name} phase"; then
  _prop "csv_phase" "Succeeded"
else
  _prc=$?
  if (( _prc == 3 )); then
    _classify "odf-csv-failed" "CSV ${_csv_name} reached phase Failed"
  elif (( _prc == 2 )); then
    _classify "odf-subscription-query-failed" "3 consecutive CSV queries for ${_csv_name} failed (API/RBAC error, not absence)"
  else
    _classify "odf-csv-timeout" "CSV ${_csv_name} not Succeeded after ${INTEROP__OPP__ODF__INSTALL_TIMEOUT}s (phase: ${_poll_last:-unknown})"
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
echo ">>> odf-operator CSV Succeeded"

# --- Wait for the rest of the ODF operator stack. On ODF 5.x the
#     odf-operator CSV Succeeds well before rook-ceph-operator,
#     ocs-operator and mcg-operator install, and the storageclusters CRD
#     only appears once the later operators are up. Creating the
#     StorageCluster while rook-ceph-operator is not yet Succeeded makes
#     the ocs-operator reconcile fail ("no rook-ceph-operator CSV found in
#     Succeeded phase") and the StorageCluster enter phase Error. Wait
#     until every CSV in the namespace reports Succeeded with a stable CSV
#     set: the same CSV name-set, all Succeeded, on two reads at least 30s
#     apart, AND with a rook-ceph-operator CSV present. The name is pinned
#     deliberately (it is what the ocs-operator reconcile looks up, per its
#     own error message); without it the check passes vacuously between
#     OLM's dependent-CSV installs: the first CSV Succeeds, the next CSVs
#     have not been created as objects yet, and "all CSVs that exist are
#     Succeeded" is true before the storage operator exists. ---
echo ">>> PHASE: waiting for every CSV in ${INTEROP__OPP__ODF__NAMESPACE} to be Succeeded (remaining INSTALL window: $(( _poll_deadline - $(date +%s) ))s)"
if (( _poll_deadline - $(date +%s) < 40 )); then
  echo ">>> NOTE: the remaining INSTALL window is shorter than the CSV-stack stability interval (two observations 30s apart); the stack check may still succeed if the first sample starts immediately"
  _prop "csv_stack_window_short" "true"
fi
# The stack wait reuses the named-CSV wait's absolute deadline: the two
# together may request no more than one INSTALL_TIMEOUT, which is what the
# budget guard accepted.
_stack_stable=0
_stack_anchor=""
_stack_anchor_t=0
_stack_rook_ok=0
_stack_rook_seen=0
_stack_fails=0
_stack_n=0
while :; do
  # No new request once the phase deadline is spent: the reserve covers a
  # request already in flight, not a new one.
  if (( $(date +%s) >= _poll_deadline )); then
    : # fall through to the timeout classification below
  else
  if (( $(date +%s) < _poll_deadline )); then
    _tgt_probe=""
    _tgt_probe=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.currentCSV}' 2>/dev/null) || _tgt_probe=""
    if [[ -n "${_tgt_probe}" && "${_tgt_probe}" != "${_csv_name}" ]]; then
      echo ">>> NOTE: Subscription target moved from ${_csv_name} to ${_tgt_probe} during the stack wait; restarting the stability sample for the new target"
      _csv_name="${_tgt_probe}"
      _stack_stable=0
      _stack_anchor=""
    fi
  fi
  if (( $(date +%s) >= _poll_deadline )); then
    continue
  fi
  : > "${_po_err_log}"
  if _csvs=$(oc get clusterserviceversions.operators.coreos.com -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}{"\n"}{end}' 2>"${_po_err_log}"); then
    _stack_fails=0
    _names=$(printf '%s\n' "${_csvs}" | sed 's/=.*//' | sort | tr '\n' ' ')
    # Rook presence is computed from the CURRENT name set on every successful
    # read (ready or not): a Rook CSV that appeared once and then disappeared
    # must not keep the guard open, and a not-yet-ready stack must not freeze
    # a stale presence. The seen-once flag stays diagnostic only.
    typeset _nm=""
    typeset -i _rook_here=0
    for _nm in ${_names}; do
      if [[ "${_nm}" == rook-ceph-operator.* ]]; then
        _rook_here=1
        break
      fi
    done
    if (( _rook_here )); then
      _stack_rook_ok=1
      _stack_rook_seen=1
    else
      _stack_rook_ok=0
    fi
    if [[ -z "${_csvs}" ]] || grep -qv '=Succeeded$' <<<"${_csvs}"; then
      _stack_stable=0
    else
      # A qualifying observation requires the Subscription's target CSV
      # itself: without it, "every CSV that exists is Succeeded" can hold
      # vacuously between OLM's dependent installs while the target is still
      # Pending or absent.
      if grep -Fxq -- "${_csv_name}=Succeeded" <<<"${_csvs}"; then
        if (( _stack_stable )) && [[ "${_names}" == "${_stack_anchor}" ]] && (( _stack_rook_ok )) && (( $(date +%s) - _stack_anchor_t >= 30 )); then
          # The Subscription target can move between the named wait and this
          # acceptance (OLM advancing currentCSV from A to B while A stays
          # Succeeded): confirm the target is still the one this stack
          # proves. An UNREADABLE or UNRESOLVED target never accepts the
          # stack: retry within the deadline; a confirmed move restarts the
          # stability sample for the new target. No new GET once the phase
          # deadline is spent.
          if (( $(date +%s) >= _poll_deadline )); then
            _stack_stable=0
          else
          _stack_target_now=""
          _stack_target_now=$(oc get subscription.operators.coreos.com odf-operator -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.currentCSV}' 2>/dev/null) || _stack_target_now=""
          if [[ -z "${_stack_target_now}" ]]; then
            # Unreadable or unresolved: do not accept; the sample is not
            # verified and must not anchor a stability interval.
            _stack_stable=0
            _stack_anchor=""
          elif [[ "${_stack_target_now}" != "${_csv_name}" ]]; then
            echo ">>> NOTE: Subscription target moved from ${_csv_name} to ${_stack_target_now} during the stack wait; restarting the stability sample for the new target"
            _csv_name="${_stack_target_now}"
            _stack_stable=0
            _stack_anchor=""
          else
            break
          fi
          fi
        fi
      else
        _stack_stable=0
      fi
      if (( _stack_stable == 0 )) || [[ "${_names}" != "${_stack_anchor}" ]]; then
        _stack_stable=1
        _stack_anchor="${_names}"
        _stack_anchor_t=$(date +%s)
      fi
    fi
  else
    (( _stack_fails += 1 )) || true
    if (( _stack_fails >= 3 )); then
      _classify "odf-stack-csv-query-failed" "3 consecutive CSV-list queries failed (last: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  fi
  fi
  if (( $(date +%s) >= _poll_deadline )); then
    _classify "odf-stack-csv-timeout" "not every CSV in ${INTEROP__OPP__ODF__NAMESPACE} is Succeeded (stable set with rook-ceph-operator CSV) after ${INTEROP__OPP__ODF__INSTALL_TIMEOUT}s (rook-ceph-operator CSV in the current set: $(( _stack_rook_ok ? 1 : 0 )), seen this run: $(( _stack_rook_seen ? 1 : 0 )), last: $(printf '%s' "${_csvs}" | tr '\n' ' '))"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  (( _stack_n += 1 )) || true
  if (( _stack_n % 3 == 0 )); then
    echo ">>> CSV-stack poll: $(( _poll_deadline - $(date +%s) ))s left, observed '$(printf '%s' "${_csvs}" | tr '\n' ' ')'"
  fi
  # Clamp the sleep to the deadline like the poll helper does: a full
  # interval slept past the deadline would start the timeout branch's
  # diagnostics outside the reserved window.
  _stack_left=$(( _poll_deadline - $(date +%s) ))
  if (( _stack_left < _po_poll_interval )); then
    sleep "$(( _stack_left > 0 ? _stack_left : 0 ))"
  else
    sleep "${_po_poll_interval}"
  fi
done
_prop "csv_stack" "succeeded"
echo ">>> ODF operator stack CSVs Succeeded"

# _sc_check_storageclass: one existence check for the deviceset class with
# the read failure classified separately from confirmed absence (a failed
# read must not tell the user to change the class).
_sc_check_storageclass() {
  : > "${_po_err_log}"
  if ! oc get storageclass "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}" 2>"${_po_err_log}" >/dev/null; then
    local _sc_err
    _sc_err="$(cat "${_po_err_log}" 2>/dev/null)"
    if grep -qF '(NotFound)' <<<"${_sc_err}"; then
      _classify "odf-storageclass-missing" "StorageClass ${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS} does not exist on this cluster (confirmed absence; set INTEROP__OPP__ODF__DEVICESET_STORAGECLASS for non-AWS/non-vSphere platforms)"
    else
      _classify "odf-storageclass-query-failed" "StorageClass ${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS} could not be read ($(printf '%s' "${_sc_err}" | head -1))"
    fi
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
}

# --- Deviceset storage class (policy-odf-cluster.yaml): VSphere uses
#     thin-csi-odf (and the policy creates that StorageClass), every other
#     platform the AWS lane runs on uses gp3-csi. INTEROP__OPP__ODF__DEVICESET_STORAGECLASS
#     overrides the computed value. ---
_platform=$(oc get infrastructure cluster -o jsonpath='{.status.platform}') || _platform="undecided"
_platform_spec=$(oc get infrastructure cluster -o jsonpath='{.spec.platformSpec.type}') || _platform_spec="undecided"
_prop "platform" "${_platform:-unknown}"
_is_vsphere=0
if [[ "${_platform_spec}" == "VSphere" || "${_platform}" == "VSphere" ]]; then
  _is_vsphere=1
fi
if [[ -z "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}" ]]; then
  # Auto-detection needs the platform: an unknown platform must not pick the
  # wrong default class. An EXPLICIT class needs no platform answer, so the
  # gate applies only to the auto-detection path; the vSphere class-creation
  # path below still requires a known platform when it applies.
  if [[ "${_platform}" == "undecided" && ( -z "${_platform_spec}" || "${_platform_spec}" == "undecided" ) ]]; then
    _classify "odf-platform-query-failed" "both infrastructure/cluster platform reads failed (API/RBAC error, not an absent platform) and no explicit INTEROP__OPP__ODF__DEVICESET_STORAGECLASS was provided"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  if (( _is_vsphere == 1 )); then
    INTEROP__OPP__ODF__DEVICESET_STORAGECLASS="thin-csi-odf"
  else
    INTEROP__OPP__ODF__DEVICESET_STORAGECLASS="gp3-csi"
  fi
fi
_prop "deviceset_storageclass" "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}"
echo ">>> deviceset storage class: ${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS} (platform: ${_platform:-unknown})"
if (( _is_vsphere == 1 )) && [[ "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}" == "thin-csi-odf" ]]; then
  : > "${_po_err_log}"
  _tsc_out=""
  if _tsc_out=$(oc get storageclass thin-csi-odf 2>"${_po_err_log}"); then
    _prop "thin_csi_odf_storageclass" "adopted"
  elif ! grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
    _classify "odf-storageclass-query-failed" "StorageClass thin-csi-odf could not be read on the vSphere path ($(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1)); presence is unknown, so no create is attempted"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  else
    # Create-if-absent only, like every other object this step creates: oc
    # apply would overwrite a StorageClass another writer (the OperatorPolicy)
    # created between the existence check above and this call. A create that
    # fails because the class appeared meanwhile is adopted, not an error.
    if cat <<EOF | oc create -f - 2>&1
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "false"
  name: thin-csi-odf
parameters:
  StoragePolicyName: "vSAN Default Storage Policy"
provisioner: csi.vsphere.vmware.com
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
    then
      _prop "thin_csi_odf_storageclass" "created"
    elif oc get storageclass thin-csi-odf >/dev/null 2>&1; then
      _prop "thin_csi_odf_storageclass" "adopted"
    else
      _classify "odf-storageclass-missing" "StorageClass thin-csi-odf could not be created and is still absent"
      echo "ERROR: ${_class_detail}"
      exit 1
    fi
  fi
  _sc_check_storageclass
else
  _sc_check_storageclass
fi

# --- StorageCluster ocs-storagecluster (policy-odf-cluster.yaml): one
#     ocs-deviceset, replica 3, portable, 100Gi ReadWriteOnce Block, plus the
#     noobaa-* resource requests/limits. ---
_crd_want=$(( $(date +%s) + 300 ))
_poll_deadline=$(_clamp_deadline "${_crd_want}")
if _poll_jsonpath customresourcedefinitions storageclusters.ocs.openshift.io "" '{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' '@contains:Established=True' '' "storagecluster CRD"; then
  :
else
  _prc=$?
  if (( _prc == 2 )); then
    _classify "odf-storagecluster-query-failed" "3 consecutive CRD queries failed (API/RBAC error, not absence)"
  else
    _classify "odf-storagecluster-crd-missing" "CRD storageclusters.ocs.openshift.io not established within 300s of the operator stack being Succeeded"
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
if oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
  _prop "odf_storagecluster" "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
  name: ocs-storagecluster
  namespace: "${INTEROP__OPP__ODF__NAMESPACE}"
spec:
  resources:
    mds: {}
    mgr: {}
    mon: {}
    noobaa-core:
      limits:
        cpu: 2
        memory: 8Gi
      requests:
        cpu: 1
        memory: 4Gi
    noobaa-db:
      limits:
        cpu: 2
        memory: 8Gi
      requests:
        cpu: 1
        memory: 4Gi
    noobaa-endpoint:
      limits:
        cpu: 2
        memory: 4Gi
      requests:
        cpu: 1
        memory: 2Gi
    rgw: {}
  storageDeviceSets:
  - count: 1
    dataPVCTemplate:
      spec:
        accessModes:
        - ReadWriteOnce
        resources:
          requests:
            storage: "100Gi"
        storageClassName: "${INTEROP__OPP__ODF__DEVICESET_STORAGECLASS}"
        volumeMode: Block
    name: ocs-deviceset
    placement: {}
    portable: true
    replica: 3
    resources: {}
EOF
  then
    if oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
      _prop "odf_storagecluster" "race-tolerated"
    else
      _classify "odf-storagecluster-create-error" "failed to create StorageCluster ocs-storagecluster in ${INTEROP__OPP__ODF__NAMESPACE}"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "odf_storagecluster" "created"
  fi
fi

# --- Wait for StorageCluster Ready (phase, not a condition). An Error
#     phase is only fatal when it is not the known transient reconciler
#     error: a StorageCluster instantiated before rook-ceph-operator
#     Succeeded (by this step under a lost race, or by the live
#     OperatorPolicy ahead of this step) enters phase Error with "no
#     rook-ceph-operator CSV found in Succeeded ..." while the stack is
#     still installing; the ocs-operator re-reconciles on CSV events and
#     recovers once the CSV Succeeds, so that specific error is polled
#     through, bounded to 600s past first sight. ---
echo ">>> PHASE: waiting for StorageCluster ocs-storagecluster Ready (timeout: ${INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT}s)"
_sc_want=$(( $(date +%s) + INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_sc_want}")
if (( _poll_deadline < _sc_want )); then
  echo ">>> NOTE: StorageCluster wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
_sc_transient='no rook-ceph-operator CSV found in Succeeded'
_sc_err_at=0
_sc_fails=0
_sc_n=0
_sc_phase="unknown"
while :; do
  # No new request once the phase deadline is spent.
  if (( $(date +%s) >= _poll_deadline )); then
    : # fall through to the timeout classification below
  else
  # Phase and conditions come from ONE successful GET: a second request
  # could miss the transient Error the first one saw (or fail and erase the
  # message), and it would also spend a second in-flight request this
  # branch's reserve does not cover. A failed GET or a failed parse counts
  # as a query failure - never as absence: only a typed (NotFound) on stderr
  # reads absent, so an unparseable response cannot end the failure streak
  # or report the cluster missing.
  : > "${_po_err_log}"
  if _sc_out=$(oc get storageclusters.ocs.openshift.io ocs-storagecluster -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
    # The sentinel line survives command-substitution newline stripping, so a
    # successfully parsed, still-empty status is distinguishable from a parse
    # failure (python exit status): pending keeps polling, a parse failure
    # counts toward the query-failure streak.
    _sc_parsed=$(printf '%s' "${_sc_out}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    st = d.get("status") or {}
    phase = st.get("phase", "") or ""
    msgs = [c.get("message", "") for c in st.get("conditions", []) if c.get("message")]
    print(phase)
    print("===MSGS===")
    print("\n".join(msgs))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _sc_parsed=""
    if [[ -z "${_sc_parsed}" ]]; then
      _sc_fails=$((_sc_fails + 1))
      if (( _sc_fails >= 3 )); then
        _classify "odf-storagecluster-query-failed" "3 consecutive StorageCluster queries failed (unparseable status)"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
      # An unparseable response proves nothing about presence: the recorded
      # phase stays unknown so a timeout after it cannot read as absence.
      _sc_phase="unknown"
    else
      _sc_fails=0
      _sc_phase="${_sc_parsed%%$'\n'*}"
      # An existing StorageCluster whose phase is not set yet is pending, not
      # absent; only a confirmed NotFound reads absent (the else branch).
      [[ -n "${_sc_phase}" ]] || _sc_phase="pending"
      _sc_rest="${_sc_parsed#*$'\n'}"
      _sc_msg="${_sc_rest#===MSGS===$'\n'}"
      [[ "${_sc_msg}" == "${_sc_rest}" ]] && _sc_msg=""
    fi
    if [[ "${_sc_phase}" == "Ready" ]]; then
      _prop "storagecluster_phase" "Ready"
      break
    fi
    if [[ "${_sc_phase}" == "Error" ]]; then
      if grep -qF "${_sc_transient}" <<<"${_sc_msg}"; then
        if (( _sc_err_at == 0 )); then
          _sc_err_at=$(date +%s)
          _prop "storagecluster_transient_error_seen" "true"
          echo ">>> NOTE: StorageCluster phase Error carries the known transient reconciler error (rook-ceph-operator CSV not Succeeded when the StorageCluster appeared); ocs-operator re-reconciles as the CSV stack lands, polling through (bounded to 600s)"
        fi
        if (( $(date +%s) - _sc_err_at >= 600 )); then
          _classify "odf-storagecluster-error-persistent" "StorageCluster ocs-storagecluster still in status.phase Error with the known rook-ceph-operator reconciler error 600s after first sight"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
      else
        _classify "odf-storagecluster-failed" "StorageCluster ocs-storagecluster reached status.phase Error (conditions: $(printf '%s' "${_sc_msg}" | tr '\n' ' ' | cut -c1-300))"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
    fi
  else
    _sc_err="$(cat "${_po_err_log}" 2>/dev/null)"
    if grep -qF '(NotFound)' <<<"${_sc_err}"; then
      _sc_phase="absent"
      # Confirmed absence also ends any failure streak: the contract counts
      # three CONSECUTIVE query failures.
      _sc_fails=0
    else
      _sc_phase="unknown"
      (( _sc_fails += 1 )) || true
      if (( _sc_fails >= 3 )); then
        _classify "odf-storagecluster-query-failed" "3 consecutive StorageCluster queries failed (API/RBAC error, not absence)"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
    fi
  fi
  fi
  if (( $(date +%s) >= _poll_deadline )); then
    _classify "odf-storagecluster-timeout" "StorageCluster ocs-storagecluster not Ready after ${INTEROP__OPP__ODF__STORAGECLUSTER_TIMEOUT}s (phase: ${_sc_phase})"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  (( _sc_n += 1 )) || true
  if (( _sc_n % 3 == 0 )); then
    echo ">>> StorageCluster ocs-storagecluster phase poll: $(( _poll_deadline - $(date +%s) ))s left, observed '${_sc_phase}'"
  fi
  sleep "${_po_poll_interval}"
done
echo ">>> StorageCluster ocs-storagecluster Ready"
echo ">>> StorageCluster ocs-storagecluster Ready"

# --- NooBaa BackingStore noobaa-pv-backing-store + BucketClass
#     noobaa-default-bucket-class (policy-odf-noobaa.yaml; the BucketClass
#     overrides the auto-created aws-s3 default so only pv-pool is used) ---
if oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
  _prop "odf_backingstore" "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: noobaa.io/v1alpha1
kind: BackingStore
metadata:
  name: noobaa-pv-backing-store
  namespace: "${INTEROP__OPP__ODF__NAMESPACE}"
spec:
  type: pv-pool
  pvPool:
    numVolumes: 3
    resources:
      limits:
        cpu: "2"
        memory: 8Gi
      requests:
        cpu: "1"
        memory: 4Gi
        storage: 100Gi
    storageClass: ocs-storagecluster-ceph-rbd
EOF
  then
    if oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
      _prop "odf_backingstore" "race-tolerated"
    else
      _classify "odf-backingstore-create-error" "failed to create BackingStore noobaa-pv-backing-store in ${INTEROP__OPP__ODF__NAMESPACE}"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "odf_backingstore" "created"
  fi
fi
# The pv-pool guarantee starts at the type: a Ready BackingStore that merely
# carries the expected name (another writer's aws-s3 store) must not be
# adopted as the PV pool. The check runs after the create-if-absent block, so
# it also covers a concurrent create; the existing object is never
# overwritten, only reported.
# The PV-pool type is ENFORCED on the PV path (the post-Ready confirmation
# below requires type pv-pool and phase Ready from one GET). This early read
# only RECORDS a name/type conflict: a deployment whose placement settles on
# the operator default never loads the PV store, so an existing foreign-typed
# object under this name must not fail it here.
_bs_type=$(oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.spec.type}' 2>/dev/null) || _bs_type=""
if [[ -n "${_bs_type}" && "${_bs_type}" != "pv-pool" ]]; then
  _prop "backingstore_type_conflict" "${_bs_type}"
  echo ">>> NOTE: BackingStore noobaa-pv-backing-store exists with type ${_bs_type} (expected pv-pool); the existing object is not overwritten, and the PV path below fails if the placement requires it"
fi

if oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
  _prop "odf_bucketclass" "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: noobaa.io/v1alpha1
kind: BucketClass
metadata:
  name: noobaa-default-bucket-class
  namespace: "${INTEROP__OPP__ODF__NAMESPACE}"
spec:
  placementPolicy:
    tiers:
      - backingStores:
          - noobaa-pv-backing-store
EOF
  then
    if oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" >/dev/null 2>&1; then
      _prop "odf_bucketclass" "race-tolerated"
    else
      _classify "odf-bucketclass-create-error" "failed to create BucketClass noobaa-default-bucket-class in ${INTEROP__OPP__ODF__NAMESPACE}"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "odf_bucketclass" "created"
  fi
fi

# --- Validate the placement of noobaa-default-bucket-class (adopted,
#     race-tolerated or created): MCG/ODF can already own that name against
#     its own default backing store (type aws-s3 on AWS), and the adoption
#     above never overwrites it. Without this check the step would report
#     odf_bucketclass=adopted and bucket claims would silently use the default
#     store instead of the pv-pool this step provisions. On MCG 5.0.x the
#     operator manages the default class's placement itself: it accepts the
#     pv-pool store as a tier and merges in its own default store as an
#     additional tier, settling the placement some time after the class
#     object exists (a freshly adopted class can read with an empty
#     placement for minutes while noobaa-default-backing-store Comes up).
#     So: wait (bounded to 300s) for the operator to settle a non-empty
#     placement, then require noobaa-pv-backing-store to be a member of the
#     settled placement; forcing it to be the only tier by overwriting the
#     class would fight the operator's own reconcile, so membership is the
#     enforceable guarantee. ---
# _read_bucketclass_stores: print the placement's backing-store names, ONE
# PER STORE, from a single successful JSON read (a multi-store tier must not
# collapse onto one line, or the whole-line membership test would reject
# valid members). Empty output is a settled-empty placement; a nonzero
# return is a failed read, never an absence answer.
_read_bucketclass_stores() {
  local _j=""
  : > "${_po_err_log}"
  _j=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}") || return 1
  printf '%s' "${_j}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    for t in tiers:
        for s in (t.get("backingStores") or []):
            print(s)
except Exception:
    sys.exit(1)
'
}
# _read_bucketclass_tier1: like _read_bucketclass_stores, but only the FIRST
# tier's stores. The fallback patch prepends the PV tier, so the persistence
# check on that path requires the PV store to remain tier 1, not merely a
# member somewhere.
_read_bucketclass_tier1() {
  local _j=""
  : > "${_po_err_log}"
  _j=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}") || return 1
  printf '%s' "${_j}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    for s in ((tiers[0] if tiers else {}) or {}).get("backingStores") or []:
        print(s)
except Exception:
    sys.exit(1)
'
}
_bc_deadline=$(_clamp_deadline $(( $(date +%s) + 300 )))
_bc_stores=""
_bc_full=""
_bc_read_failed=0
_bc_read_done=0
while :; do
  # No new request once the phase deadline is spent; classify from the LAST
  # read outcome, and never before at least one successful read.
  if (( $(date +%s) >= _bc_deadline )); then
    if (( ! _bc_read_done )); then
      _classify "odf-bucketclass-query-failed" "BucketClass noobaa-default-bucket-class placement could not be read within 300s (no successful read before the deadline; last: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
    if (( _bc_read_failed )); then
      _classify "odf-bucketclass-query-failed" "BucketClass noobaa-default-bucket-class placement could not be read within 300s (last: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
    else
      _classify "odf-bucketclass-placement-error" "BucketClass noobaa-default-bucket-class placement still empty after 300s (MCG default store not reconciled in)"
    fi
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  if _bc_full=$(_read_bucketclass_stores); then
    _bc_read_failed=0
    _bc_read_done=1
    if [[ -n "${_bc_full}" ]]; then
      break
    fi
  else
    _bc_read_failed=1
  fi
  if (( $(date +%s) >= _bc_deadline )); then
    if (( _bc_read_failed )); then
      _classify "odf-bucketclass-query-failed" "BucketClass noobaa-default-bucket-class placement could not be read within 300s (last: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
    else
      _classify "odf-bucketclass-placement-error" "BucketClass noobaa-default-bucket-class placement still empty after 300s (MCG default store not reconciled in)"
    fi
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  _bc_left=$(( _bc_deadline - $(date +%s) ))
  if (( _bc_left < _po_poll_interval )); then
    sleep "$(( _bc_left > 0 ? _bc_left : 0 ))"
  else
    sleep "${_po_poll_interval}"
  fi
done
_prop "bucketclass_placement" "$(printf '%s' "${_bc_full}" | tr '\n' ' ')"
# Convergence decision (2026-12-10): attempt the operator default first.
# Membership of the pv-pool store is whole-word per line, so a longer store
# name containing the target, or a substring of it, cannot pass.
_bc_pv_required=0
if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_full}"; then
  _prop "bucketclass_owner" "step-or-merged"
  _prop "bucketclass_backingstore" "noobaa-pv-backing-store"
  _bc_pv_required=1
else
  # The operator default governs the placement. Accept it only if its
  # backing stores become Ready (on AWS that is the cloud-credential s3
  # path; a missing credential keeps the store off Ready). If they do
  # not, fall back to patching the pv-pool store in as tier 1 and verify
  # the patched placement persists against the operator's reconcile.
  echo ">>> NOTE: BucketClass placement governed by the operator default; requiring its backing stores Ready (fallback: patch tier 1 to noobaa-pv-backing-store)"
  _def_deadline=$(_clamp_deadline $(( $(date +%s) + 600 )))
  _def_accept=0
  _def_unknown=0
  _def_switched_pv=0
  _def_detail=""
  while :; do
    _def_ok=1
    _def_unknown=0
    _def_detail=""
    # Re-read the placement every iteration: a store that became unreadable
    # must not pin the loop when the operator has already moved the placement
    # to a different, readable set.
    if (( $(date +%s) < _def_deadline )); then
      _bc_read_ok=0
      if _bc_full_now=$(_read_bucketclass_stores); then
        _bc_read_ok=1
      else
        _bc_full_now=""
      fi
      if (( _bc_read_ok )); then
        # Every successful read replaces the cached placement, including an
        # empty one: a cleared placement must not keep authorizing GETs for
        # stores it no longer names.
        if [[ "${_bc_full_now}" != "${_bc_full}" ]]; then
          _bc_full="${_bc_full_now}"
          echo ">>> NOTE: BucketClass placement changed while waiting for the operator default; re-evaluating the new placement"
        fi
        if [[ -z "${_bc_full}" ]]; then
          # The placement is empty: nothing to check this pass.
          if (( $(date +%s) >= _def_deadline )); then
            break
          fi
          _def_left=$(( _def_deadline - $(date +%s) ))
          if (( _def_left < _po_poll_interval )); then
            sleep "$(( _def_left > 0 ? _def_left : 0 ))"
          else
            sleep "${_po_poll_interval}"
          fi
          continue
        fi
        if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_full}"; then
          # The placement switched to the PV store: it must satisfy the PV
          # checks (BackingStore Ready plus publish-time membership), not the
          # operator-default acceptance.
          _def_switched_pv=1
          break
        fi
      fi
    fi
    if [[ -z "${_bc_full}" ]]; then
      # The operator cleared the placement between reads: an empty placement
      # authorizes nothing and accepts nothing; wait (bounded by this
      # deadline) for it to settle again.
      if (( $(date +%s) >= _def_deadline )); then
        break
      fi
      _def_left=$(( _def_deadline - $(date +%s) ))
      if (( _def_left < _po_poll_interval )); then
        sleep "$(( _def_left > 0 ? _def_left : 0 ))"
      else
        sleep "${_po_poll_interval}"
      fi
      if (( $(date +%s) < _def_deadline )); then
        if ! _bc_full=$(_read_bucketclass_stores); then
          _bc_full=""
          _def_unknown=1
        fi
        # A placement that now carries the PV store routes to the PV checks.
        if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_full}"; then
          _def_switched_pv=1
          break
        fi
      fi
      continue
    fi
    while IFS= read -r _st; do
      [[ -z "${_st}" ]] && continue
      # No new request once the phase deadline is spent.
      if (( $(date +%s) >= _def_deadline )); then
        _def_unknown=1
        _def_ok=0
        break
      fi
      : > "${_po_err_log}"
      _st_phase=""
      _st_rc=0
      _st_phase=$(oc get backingstores.noobaa.io "${_st}" -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.phase}' 2>"${_po_err_log}") || _st_rc=$?
      if (( _st_rc != 0 )); then
        # A confirmed NotFound is a known-absent store (MCG still bringing it
        # up); any other read failure leaves readiness UNKNOWN, and the
        # fallback patch below is not authorized on unknown readiness.
        if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
          _def_detail="${_def_detail}${_st}=absent "
          _def_ok=0
        else
          _def_detail="${_def_detail}${_st}=unknown "
          _def_unknown=1
        fi
      else
        _def_detail="${_def_detail}${_st}=${_st_phase:-absent} "
        if [[ "${_st_phase}" != "Ready" ]]; then
          _def_ok=0
        fi
      fi
    done <<< "${_bc_full}"
    if (( _def_ok )) && (( ! _def_unknown )) && [[ -n "${_bc_full}" ]]; then
      # The last COMPLETED readiness result is preserved: a verified Ready
      # set feeds one final live-placement re-read even at the deadline, so
      # a complete pass is never discarded just because the clock ran out
      # mid-revalidation.
      typeset _def_last_ok=""
      _def_last_ok="${_bc_full}"
      if (( $(date +%s) >= _def_deadline )); then
        # Deadline reached before the re-read: the last COMPLETED readiness
        # pass decides. Accept only when that pass verified every store Ready
        # (the _def_ok guard on entry to this block) AND the live placement
        # still matches it; a PV placement routes to PV confirmation.
        if (( $(date +%s) >= _def_deadline )); then
          break
        fi
        if _bc_last=$(_read_bucketclass_stores) && [[ "${_bc_last}" == "${_def_last_ok}" ]]; then
          if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_last}"; then
            _def_switched_pv=1
          else
            _def_accept=1
          fi
        fi
        break
      fi
      if _bc_full2=$(_read_bucketclass_stores); then
        if [[ -n "${_bc_full2}" && "${_bc_full2}" == "${_bc_full}" ]]; then
          _def_accept=1
          break
        fi
        _bc_full="${_bc_full2}"
        # EVERY observed placement that now carries the PV store routes to
        # the PV checks (BackingStore type and phase plus publish-time
        # membership), never to the operator-default acceptance - the
        # operator can merge the PV tier in while its own store converges.
        if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_full}"; then
          _def_switched_pv=1
          break
        fi
      else
        _def_unknown=1
      fi
    fi
    if (( $(date +%s) >= _def_deadline )); then
      break
    fi
    _def_left=$(( _def_deadline - $(date +%s) ))
    if (( _def_left < _po_poll_interval )); then
      sleep "$(( _def_left > 0 ? _def_left : 0 ))"
    else
      sleep "${_po_poll_interval}"
    fi
  done
  if (( _def_switched_pv )); then
    _prop "bucketclass_owner" "step-or-merged"
    _prop "bucketclass_backingstore" "noobaa-pv-backing-store"
    _bc_pv_required=1
  elif (( _def_accept )); then
    _prop "bucketclass_owner" "operator-default"
    _prop "bucketclass_backingstore" "$(printf '%s' "${_bc_full}" | sort -u | tr '\n' ' ')"
    echo ">>> BucketClass placement accepted on the operator default (backing stores Ready, placement re-verified live)"
  elif (( _def_unknown )); then
    # The fallback patch modifies the BucketClass; it is authorized only on
    # reads that confirm the default stores are non-Ready, never on reads
    # whose readiness is unknown.
    _classify "odf-bucketclass-query-failed" "operator default backing stores could not be read within 600s (${_def_detail% }); readiness unknown, so the fallback patch is not authorized"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  else
    echo ">>> NOTE: operator default backing stores not Ready after 600s (cloud-credential s3 path missing?); patching noobaa-default-bucket-class tier 1 to noobaa-pv-backing-store"
    # The patch is built only from a successful JSON read, serialized by jq
    # (string surgery on the jsonpath text breaks on empty or multi-tier
    # arrays), and guarded by the observed resourceVersion: a concurrent
    # tier change fails the test op atomically instead of being dropped.
    _bc_patch_ok=0
    _bc_preempted=0
    _bc_default_recovered=0
    _pt_deadline=$(_clamp_deadline $(( $(date +%s) + 300 )))
    for _bc_attempt in 1 2 3; do
      # No new request once the phase deadline is spent.
      if (( $(date +%s) >= _pt_deadline )); then
        break
      fi
      : > "${_po_err_log}"
      _bc_json=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}") || _bc_json=""
      _bc_rv=$(printf '%s' "${_bc_json}" | python3 -c 'import json, sys; print(json.load(sys.stdin)["metadata"]["resourceVersion"])' 2>/dev/null) || _bc_rv=""
      _bc_tiers=$(printf '%s' "${_bc_json}" | jq -c '.spec.placementPolicy.tiers // []' 2>/dev/null) || _bc_tiers=""
      _bc_stores=$(printf '%s' "${_bc_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    for t in tiers:
        for s in (t.get("backingStores") or []):
            print(s)
except Exception:
    sys.exit(1)
' 2>/dev/null) || _bc_stores=""
      if [[ -z "${_bc_rv}" || -z "${_bc_tiers}" || -z "${_bc_stores}" ]]; then
        echo ">>> NOTE: fallback patch read failed (attempt ${_bc_attempt}/3): $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1)"
        sleep 5
        continue
      fi
      if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_stores}"; then
        # The placement being patched already carries the PV store (a
        # concurrent writer): prepending would duplicate it, and NooBaa
        # rejects a store name appearing twice in one BucketClass. The
        # persistence verification below takes over instead.
        _bc_patch_ok=1
        _bc_preempted=1
        break
      fi
      # The patch must be authorized by the placement it modifies: if every
      # store in THIS version is Ready, the operator default now works and
      # the placement is accepted unmodified; unknown readiness withholds
      # the patch; only a known non-Ready store authorizes the prepend.
      _bc_st_state=0
      while IFS= read -r _st; do
        [[ -z "${_st}" ]] && continue
        if (( $(date +%s) >= _pt_deadline )); then
          _bc_st_state=2
          break
        fi
        : > "${_po_err_log}"
        _st_phase=""
        _st_rc=0
        _st_phase=$(oc get backingstores.noobaa.io "${_st}" -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.phase}' 2>"${_po_err_log}") || _st_rc=$?
        if (( _st_rc != 0 )); then
          if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
            _bc_st_state=1
          else
            _bc_st_state=2
            break
          fi
        elif [[ "${_st_phase}" != "Ready" ]]; then
          _bc_st_state=1
        fi
      done <<< "${_bc_stores}"
      if (( _bc_st_state == 0 )); then
        # The placement that would have been patched became Ready. Accept it
        # only if the LIVE placement still matches the version whose stores
        # were just verified: the operator can move the placement between the
        # version read and this decision, and accepting a stale set publishes
        # an unverified placement.
        if (( $(date +%s) >= _pt_deadline )); then
          echo ">>> NOTE: deadline reached while revalidating the recovered default placement (attempt ${_bc_attempt}/3)"
          sleep 5
          continue
        fi
        if _bc_live=$(_read_bucketclass_stores); then
          if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_live}"; then
            # The live placement now carries the PV store: it must satisfy
            # the PV checks, not the operator-default acceptance.
            _bc_patch_ok=1
            _bc_preempted=1
            echo ">>> NOTE: the live placement picked up the PV store while the default stores converged; routing it through PV confirmation"
            break
          fi
          if [[ "${_bc_live}" == "${_bc_stores}" ]]; then
            # Not PV-required: the pv store is not in this placement, so the
            # PV wait below must not run.
            _bc_patch_ok=1
            _bc_default_recovered=1
            echo ">>> NOTE: the placement being patched became Ready and is still live; accepting it as the operator default without the fallback prepend"
            break
          fi
          echo ">>> NOTE: the placement changed while its stores were being revalidated (attempt ${_bc_attempt}/3); re-evaluating"
          continue
        fi
        # Unreadable live placement: unknown, do not accept and do not patch.
        echo ">>> NOTE: the live placement could not be re-read after the recovered stores (attempt ${_bc_attempt}/3); witholding the fallback patch"
        sleep 5
        continue
      fi
      if (( _bc_st_state == 2 )); then
        echo ">>> NOTE: store readiness in the current placement is unknown (attempt ${_bc_attempt}/3); the fallback patch is withheld"
        sleep 5
        continue
      fi
      # The prepend writes the PV store as tier 1: confirm its type now (a
      # pre-existing foreign-typed store under this name must not become the
      # tier), and revalidate the non-Ready store that authorizes the patch
      # (a store that became Ready while the others were queried makes the
      # patch unnecessary).
      if (( $(date +%s) >= _pt_deadline )); then
        echo ">>> NOTE: deadline reached before the fallback patch could be applied (attempt ${_bc_attempt}/3)"
        sleep 5
        continue
      fi
      : > "${_po_err_log}"
      # The type gate fails closed on every state but a confirmed pv-pool:
      # a foreign type refuses the patch, a confirmed NotFound refuses it
      # (the patch must not prepend a store that does not exist), and an
      # unreadable store withholds it.
      : > "${_po_err_log}"
      _pv_type_rc=0
      _pv_type=""
      _pv_type=$(oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.spec.type}' 2>"${_po_err_log}") || _pv_type_rc=$?
      if (( _pv_type_rc == 0 )) && [[ -n "${_pv_type}" && "${_pv_type}" != "pv-pool" ]]; then
        _classify "odf-backingstore-type-error" "BackingStore noobaa-pv-backing-store reports type ${_pv_type}, expected pv-pool; the fallback patch is refused rather than making a foreign store tier 1"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
      if (( _pv_type_rc != 0 )); then
        if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
          _classify "odf-backingstore-missing" "BackingStore noobaa-pv-backing-store does not exist; the fallback patch is refused rather than prepending a missing store"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
        echo ">>> NOTE: the PV BackingStore type could not be read (attempt ${_bc_attempt}/3); the fallback patch is withheld"
        sleep 5
        continue
      fi
      if [[ -z "${_pv_type}" ]]; then
        # The store exists but reports no type: unreadable for this purpose.
        echo ">>> NOTE: the PV BackingStore reported no type (attempt ${_bc_attempt}/3); the fallback patch is withheld"
        sleep 5
        continue
      fi
      # Revalidate every non-Ready store from the version being patched.
      # Revalidate EVERY store: recovery requires all of them Ready, not
      # the first. Unknown readiness withholds the patch; a confirmed
      # non-Ready store retains the fallback authorization.
      typeset -i _bc_reval_all=0 _bc_reval_any_notready=0
      _bc_reval=0
      while IFS= read -r _st; do
        [[ -z "${_st}" ]] && continue
        if (( $(date +%s) >= _pt_deadline )); then
          _bc_reval=2
          break
        fi
        : > "${_po_err_log}"
        _rv_phase=""
        _rv_rc=0
        _rv_phase=$(oc get backingstores.noobaa.io "${_st}" -n "${INTEROP__OPP__ODF__NAMESPACE}" -o jsonpath='{.status.phase}' 2>"${_po_err_log}") || _rv_rc=$?
        if (( _rv_rc != 0 )); then
          if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
            # Confirmed missing: a default store that vanished is NOT Ready.
            _bc_reval_any_notready=1
          else
            _bc_reval=2
            break
          fi
        elif [[ "${_rv_phase}" != "Ready" ]]; then
          _bc_reval_any_notready=1
        fi
      done <<< "${_bc_stores}"
      if (( _bc_reval == 0 && _bc_reval_any_notready == 0 )); then
        _bc_reval=1
      fi
      if (( _bc_reval == 1 )); then
        # The default stores recovered: accept only when the LIVE placement
        # still matches the version whose stores were just revalidated. A
        # changed placement re-enters the loop; PV membership routes to PV
        # confirmation. Terminal for this attempt either way.
        if (( $(date +%s) >= _pt_deadline )); then
          echo ">>> NOTE: deadline reached before the recovery placement re-read (attempt ${_bc_attempt}/3)"
          sleep 5
          continue
        fi
        if _bc_live=$(_read_bucketclass_stores); then
          if [[ "${_bc_live}" == "${_bc_stores}" ]]; then
            _bc_patch_ok=1
            _bc_default_recovered=1
            echo ">>> NOTE: the default stores became Ready before the patch and the placement is unchanged; accepting the operator default without the prepend"
            break
          fi
          if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_live}"; then
            _bc_patch_ok=1
            _bc_preempted=1
            echo ">>> NOTE: the live placement picked up the PV store while the default stores converged; routing it through PV confirmation"
            break
          fi
          echo ">>> NOTE: the placement changed while its stores were being revalidated (attempt ${_bc_attempt}/3); re-evaluating"
          continue
        fi
        # Unreadable live placement: withhold the patch and the recovery.
        echo ">>> NOTE: the live placement could not be re-read after the recovered stores (attempt ${_bc_attempt}/3); the fallback patch is withheld"
        sleep 5
        continue
      fi
      if (( _bc_reval == 2 )); then
        echo ">>> NOTE: store readiness could not be revalidated (attempt ${_bc_attempt}/3); the fallback patch is withheld"
        sleep 5
        continue
      fi
      _bc_patch=$(jq -nc \
        --arg rv "${_bc_rv}" \
        --argjson tiers "${_bc_tiers}" \
        '[{op: "test", path: "/metadata/resourceVersion", value: $rv},
          {op: "replace", path: "/spec/placementPolicy/tiers",
           value: [{backingStores: ["noobaa-pv-backing-store"]}] + $tiers}]')
      : > "${_po_err_log}"
      if oc patch bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" --type=json -p "${_bc_patch}" 2>"${_po_err_log}"; then
        _bc_patch_ok=1
        break
      fi
      echo ">>> NOTE: fallback patch attempt ${_bc_attempt}/3 failed: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1)"
      # A concurrent writer may have changed the placement: if it now meets
      # the policy, the patch is unnecessary and the placement is accepted.
      # No new request once the phase deadline is spent.
      if (( $(date +%s) < _pt_deadline )); then
        if _bc_full=$(_read_bucketclass_stores); then
          if grep -qx 'noobaa-pv-backing-store' <<<"${_bc_full}"; then
            _bc_patch_ok=1
            _bc_preempted=1
            break
          fi
        fi
      fi
      sleep 5
    done
    if (( ! _bc_patch_ok )); then
      _classify "odf-bucketclass-placement-error" "fallback patch of BucketClass noobaa-default-bucket-class failed after 3 attempts (operator default stores not Ready: ${_def_detail% }; the placement changed under the patch reads or could not be revalidated; last error: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
    if (( _bc_default_recovered )); then
      # The verified placement IS the live placement: the recovery branch
      # re-read it and matched before accepting. One report, no extra read.
      _prop "bucketclass_placement" "$(printf '%s' "${_bc_stores}" | tr '\n' ' ')"
      _prop "bucketclass_owner" "operator-default-recovered"
      _prop "bucketclass_backingstore" "$(printf '%s' "${_bc_stores}" | sort -u | tr '\n' ' ')"
      echo ">>> BucketClass placement accepted on the operator default (stores became Ready during the fallback)"
    elif (( _bc_preempted )); then
      _prop "bucketclass_owner" "concurrent-writer"
      _prop "bucketclass_backingstore" "noobaa-pv-backing-store"
    fi
    if (( _bc_default_recovered )); then
      _prop "bucketclass_placement" "$(printf '%s' "${_bc_stores}" | tr '\n' ' ')"
    else
    if (( _bc_preempted )); then
      # A concurrent writer added the PV store (possibly not as tier 1):
      # membership is the guarantee, and the PV confirmation below checks
      # type, phase and instance. The 60-second tier-one persistence loop
      # applies only to a patch THIS run applied.
      _prop "bucketclass_owner" "concurrent-writer"
      _prop "bucketclass_backingstore" "noobaa-pv-backing-store"
      _bc_pv_required=1
    else
    _pt_good=0
    _pt_first_t=0
    _pt_full=""
    _pt_t1=""
    while :; do
      if (( $(date +%s) >= _pt_deadline )); then
        _classify "odf-bucketclass-placement-error" "patched BucketClass noobaa-default-bucket-class placement did not persist with noobaa-pv-backing-store as tier 1 (last: $(printf '%s' "${_pt_full}" | tr '\n' ' '))"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
      # One BucketClass response feeds the whole persistence sample: separate
      # requests for the full placement and tier 1 could straddle a reconcile
      # and combine two different placements.
      _pt_read_ok=0
      : > "${_po_err_log}"
      if _pt_json=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
        _pt_pair=$(printf '%s' "${_pt_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    all_stores = []
    for t in tiers:
        for s in (t.get("backingStores") or []):
            all_stores.append(s)
    t1 = ((tiers[0] if tiers else {}) or {}).get("backingStores") or []
    print("===ALL===")
    for s in all_stores:
        print(s)
    print("===T1===")
    for s in t1:
        print(s)
except Exception:
    sys.exit(1)
' 2>/dev/null) || _pt_pair=""
        if [[ -n "${_pt_pair}" ]]; then
          _pt_full="${_pt_pair#*===ALL===$'\n'}"
          _pt_full="${_pt_full%%===T1===*}"
          _pt_t1="${_pt_pair#*===T1===}"
          _pt_read_ok=1
        fi
      fi
      if (( _pt_read_ok )); then
        # This loop runs only on the fallback-patched path, where the PV
        # tier was prepended as tier 1: persistence requires tier 1, not
        # merely membership somewhere.
        if grep -qx 'noobaa-pv-backing-store' <<<"${_pt_t1}"; then
          if (( _pt_good )); then
            # The confirmation interval is measured from the first positive
            # read: a shorter sleep budget cannot shorten the required 60s.
            if (( $(date +%s) - _pt_first_t >= 60 )); then
              break
            fi
          else
            _pt_good=1
            _pt_first_t=$(date +%s)
          fi
        else
          _pt_good=0
        fi
      else
        # An unreadable sample proves nothing about persistence: the 60s
        # confirmation interval restarts rather than running on a hole.
        _pt_good=0
        _pt_full=""
      fi
      _pt_left=$(( _pt_deadline - $(date +%s) ))
      if (( _pt_good )); then
        # Sleep at most the remainder of the 60s confirmation interval, but
        # never below the polling interval when the confirmation read failed,
        # and never more than 30s in one sleep so tier-1 placement is
        # sampled during the interval rather than only at its ends.
        _pt_wait=$(( _pt_first_t + 60 - $(date +%s) ))
        if (( _pt_wait > _pt_left )); then
          _pt_wait=_pt_left
        fi
        if (( _pt_wait > 30 )); then
          _pt_wait=30
        fi
        if (( _pt_read_ok )); then
          if (( _pt_wait > 0 )); then
            sleep "${_pt_wait}"
          fi
        elif (( _pt_wait < _po_poll_interval )); then
          sleep "${_po_poll_interval}"
        else
          sleep "${_pt_wait}"
        fi
      elif (( _pt_left < _po_poll_interval )); then
        sleep "$(( _pt_left > 0 ? _pt_left : 0 ))"
      else
        sleep "${_po_poll_interval}"
      fi
    done
    if (( ! _bc_preempted )); then
      _prop "bucketclass_owner" "patched-fallback"
      _prop "bucketclass_backingstore" "noobaa-pv-backing-store"
      _bucketclass_owner="patched-fallback"
      _bucketclass_tier_note=" tier 1"
    fi
    _prop "bucketclass_placement" "$(printf '%s' "${_pt_full}" | tr '\n' ' ')"
    _bc_pv_required=1
    fi
    fi
  fi
fi

# --- Wait for BackingStore Ready, when the placement requires the pv
#     pool (the pv store is in the placement or the fallback patched it
#     in; under an accepted operator default it is not load-bearing). It
#     is bounded: the pv-pool provisions 3 x 100Gi RBD volumes after Ceph
#     and NooBaa are up) ---
if (( _bc_pv_required )); then
echo ">>> PHASE: waiting for BackingStore noobaa-pv-backing-store Ready (timeout: ${INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT}s)"
_bs_want=$(( $(date +%s) + INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_bs_want}")
if (( _poll_deadline < _bs_want )); then
  echo ">>> NOTE: BackingStore wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
if _poll_jsonpath backingstores.noobaa.io noobaa-pv-backing-store "${INTEROP__OPP__ODF__NAMESPACE}" '{.status.phase}' Ready Rejected "BackingStore noobaa-pv-backing-store phase"; then
  _prop "backingstore_phase" "Ready"
else
  _prc=$?
  if (( _prc == 3 )); then
    _classify "odf-backingstore-failed" "BackingStore noobaa-pv-backing-store reached status.phase Rejected"
  elif (( _prc == 2 )); then
    _classify "odf-backingstore-query-failed" "3 consecutive BackingStore queries failed (API/RBAC error, not absence)"
  else
    _classify "odf-backingstore-timeout" "BackingStore noobaa-pv-backing-store not Ready after ${INTEROP__OPP__ODF__NOOBAA_BACKINGSTORE_TIMEOUT}s (phase: ${_poll_last:-unknown})"
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
echo ">>> BackingStore noobaa-pv-backing-store Ready"
# PV-backed success is published only after one successful GET confirms BOTH
# spec.type=pv-pool and status.phase=Ready: the early type check can be
# skipped by a read failure, and a replacement store can appear under the
# same name during the wait. The confirmed instance is then bracketed around
# the placement read (the UID is re-read after it): a store replaced between
# the two reads restarts the confirmation instead of publishing against a
# stale instance. Failed reads retry inside a bounded window; the type is
# never inferred from the name.
_bs_confirm_deadline=$(_clamp_deadline $(( $(date +%s) + 60 )))
_bs_type_ok=0
while :; do
  # No new GET once the confirmation window is spent (both the type/phase
  # read and the bracket re-check below).
  if (( $(date +%s) >= _bs_confirm_deadline )); then
    _classify "odf-backingstore-query-failed" "the BackingStore confirmation window closed before its type and phase could be confirmed"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  : > "${_po_err_log}"
  if _bs_tp=$(oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
    _bs_pair=$(printf '%s' "${_bs_tp}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print("TYPE:" + ((d.get("spec") or {}).get("type") or ""))
    print("PHASE:" + ((d.get("status") or {}).get("phase") or ""))
    print("UID:" + ((d.get("metadata") or {}).get("uid") or ""))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _bs_pair=""
    if [[ -n "${_bs_pair}" ]]; then
      _bs_t="$(printf '%s\n' "${_bs_pair}" | sed -n 's/^TYPE://p')"
      _bs_p="$(printf '%s\n' "${_bs_pair}" | sed -n 's/^PHASE://p')"
      _bs_uid="$(printf '%s\n' "${_bs_pair}" | sed -n 's/^UID://p')"
      if [[ -n "${_bs_t}" && "${_bs_t}" != "pv-pool" ]]; then
        _classify "odf-backingstore-type-error" "BackingStore noobaa-pv-backing-store reports type ${_bs_t}, expected pv-pool; not publishing PV-backed success"
        echo "ERROR: ${_class_detail}"
        _dump_diagnostics
        exit 1
      fi
      if [[ "${_bs_t}" == "pv-pool" && "${_bs_p}" == "Ready" ]]; then
        # The membership check must still hold at publish time: the operator
        # reconciles this BucketClass, and a reconcile during the BackingStore
        # wait can drop the PV tier while the store itself reaches Ready. An
        # unreadable placement is retried inside this confirmation window
        # rather than failing the step outright.
        # No new GET once the confirmation window is spent.
        if (( $(date +%s) >= _bs_confirm_deadline )); then
          _classify "odf-bucketclass-query-failed" "the BackingStore confirmation window closed before the publish-time placement check completed"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
        : > "${_po_err_log}"
        if ! _pub_json=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
          if (( $(date +%s) >= _bs_confirm_deadline )); then
            _classify "odf-bucketclass-query-failed" "the BucketClass placement could not be re-read before publishing within the confirmation window (BackingStore Ready)"
            echo "ERROR: ${_class_detail}"
            _dump_diagnostics
            exit 1
          fi
          sleep 5
          continue
        fi
        _pub_pair=$(printf '%s' "${_pub_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    all_stores = []
    for t in tiers:
        for s in (t.get("backingStores") or []):
            all_stores.append(s)
    t1 = ((tiers[0] if tiers else {}) or {}).get("backingStores") or []
    print("===ALL===")
    for s in all_stores:
        print(s)
    print("===T1===")
    for s in t1:
        print(s)
except Exception:
    sys.exit(1)
' 2>/dev/null) || _pub_pair=""
        if [[ -z "${_pub_pair}" ]]; then
          if (( $(date +%s) >= _bs_confirm_deadline )); then
            _classify "odf-bucketclass-query-failed" "the BucketClass placement could not be parsed before publishing within the confirmation window (BackingStore Ready)"
            echo "ERROR: ${_class_detail}"
            _dump_diagnostics
            exit 1
          fi
          sleep 5
          continue
        fi
        _pub_full="${_pub_pair#*===ALL===$'\n'}"
        _pub_full="${_pub_full%%===T1===*}"
        _pub_t1="${_pub_pair#*===T1===}"
        # Membership is the publish-time guarantee on merged placements; the
        # fallback-patched placement additionally requires tier 1.
        if ! grep -qx 'noobaa-pv-backing-store' <<<"${_pub_full}" \
           || { [[ "${_bucketclass_owner:-}" == "patched-fallback" ]] && ! grep -qx 'noobaa-pv-backing-store' <<<"${_pub_t1}"; }; then
          _classify "odf-bucketclass-placement-error" "the PV tier left the BucketClass placement${_bucketclass_tier_note:-} while the BackingStore reached Ready (last: $(printf '%s' "${_pub_full}" | tr '\n' ' '))"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
        # Bracket: the confirmed instance must still be the live, Ready one.
        # No new GET once the confirmation window is spent.
        if (( $(date +%s) >= _bs_confirm_deadline )); then
          _classify "odf-backingstore-query-failed" "the BackingStore confirmation window closed before the bracket store re-check"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
        : > "${_po_err_log}"
        if _bs_pair2=$(oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
          _bs_chk=$(printf '%s' "${_bs_pair2}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print("TYPE:" + ((d.get("spec") or {}).get("type") or ""))
    print("PHASE:" + ((d.get("status") or {}).get("phase") or ""))
    print("UID:" + ((d.get("metadata") or {}).get("uid") or ""))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _bs_chk=""
          if [[ -n "${_bs_chk}" ]]; then
            _bs_t2="$(printf '%s\n' "${_bs_chk}" | sed -n 's/^TYPE://p')"
            _bs_p2="$(printf '%s\n' "${_bs_chk}" | sed -n 's/^PHASE://p')"
            _bs_u2="$(printf '%s\n' "${_bs_chk}" | sed -n 's/^UID://p')"
            if [[ "${_bs_t2}" == "pv-pool" && "${_bs_p2}" == "Ready" && "${_bs_u2}" == "${_bs_uid}" ]]; then
              # The store held through the placement read; the placement is
              # re-read once more so the LAST cluster read is the placement
              # the step publishes against.
              if (( $(date +%s) >= _bs_confirm_deadline )); then
                # The window expired: the bracket held but the final
                # placement check cannot run, and success cannot be claimed
                # on an unverified publish-time placement.
                _classify "odf-bucketclass-query-failed" "the BackingStore confirmation window closed before the final placement check completed"
                echo "ERROR: ${_class_detail}"
                _dump_diagnostics
                exit 1
              fi
              : > "${_po_err_log}"
              if _pub2_json=$(oc get bucketclasses.noobaa.io noobaa-default-bucket-class -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}"); then
                _pub2_pair=$(printf '%s' "${_pub2_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    tiers = ((d.get("spec") or {}).get("placementPolicy") or {}).get("tiers", [])
    all_stores = []
    for t in tiers:
        for s in (t.get("backingStores") or []):
            all_stores.append(s)
    t1 = ((tiers[0] if tiers else {}) or {}).get("backingStores") or []
    print("===ALL===")
    for s in all_stores:
        print(s)
    print("===T1===")
    for s in t1:
        print(s)
except Exception:
    sys.exit(1)
' 2>/dev/null) || _pub2_pair=""
                if [[ -n "${_pub2_pair}" ]]; then
                  _pub2="${_pub2_pair#*===ALL===$'\n'}"
                  _pub2="${_pub2%%===T1===*}"
                  _pub2_t1="${_pub2_pair#*===T1===}"
                fi
                if [[ -n "${_pub2_pair}" ]] && grep -qx 'noobaa-pv-backing-store' <<<"${_pub2}" \
                   && { [[ "${_bucketclass_owner:-}" != "patched-fallback" ]] || grep -qx 'noobaa-pv-backing-store' <<<"${_pub2_t1}"; }; then
                  # Bracket: the store held through this placement sample -
                  # re-check it once more so the sample cannot combine with
                  # a replaced store under the same name.
                  : > "${_po_err_log}"
                  _pub2_bs=$(oc get backingstores.noobaa.io noobaa-pv-backing-store -n "${INTEROP__OPP__ODF__NAMESPACE}" -o json 2>"${_po_err_log}") || _pub2_bs=""
                  _pub2_chk=""
                  if [[ -n "${_pub2_bs}" ]]; then
                    _pub2_chk=$(printf '%s' "${_pub2_bs}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print("TYPE:" + ((d.get("spec") or {}).get("type") or ""))
    print("PHASE:" + ((d.get("status") or {}).get("phase") or ""))
    print("UID:" + ((d.get("metadata") or {}).get("uid") or ""))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _pub2_chk=""
                  fi
                  _pub2_t=""
                  _pub2_p=""
                  _pub2_u=""
                  if [[ -n "${_pub2_chk}" ]]; then
                    _pub2_t="$(printf '%s\n' "${_pub2_chk}" | sed -n 's/^TYPE://p')"
                    _pub2_p="$(printf '%s\n' "${_pub2_chk}" | sed -n 's/^PHASE://p')"
                    _pub2_u="$(printf '%s\n' "${_pub2_chk}" | sed -n 's/^UID://p')"
                  fi
                  if [[ "${_pub2_t}" == "pv-pool" && "${_pub2_p}" == "Ready" && "${_pub2_u}" == "${_bs_uid}" ]]; then
                    _pub_full="${_pub2}"
                    _bs_type_ok=1
                    break
                  fi
                  # The store changed under the name: restart the confirmation.
                  echo ">>> NOTE: BackingStore noobaa-pv-backing-store changed during the final placement sample; re-confirming"
                  continue
                fi
                if [[ -n "${_pub2_pair}" ]]; then
                  _classify "odf-bucketclass-placement-error" "the PV tier left the BucketClass placement while the BackingStore was being bracket-confirmed (last: $(printf '%s' "${_pub2}" | tr '\n' ' '))"
                  echo "ERROR: ${_class_detail}"
                  _dump_diagnostics
                  exit 1
                fi
                # An unreadable placement inside the window is retried; at
                # the deadline it classifies as a query failure (unknown),
                # never as a PV removal.
                if (( $(date +%s) < _bs_confirm_deadline )); then
                  sleep 5
                  continue
                fi
                _classify "odf-bucketclass-query-failed" "the BucketClass placement could not be re-read within the BackingStore confirmation window"
                echo "ERROR: ${_class_detail}"
                _dump_diagnostics
                exit 1
                _classify "odf-bucketclass-placement-error" "the PV tier left the BucketClass placement while the BackingStore was being bracket-confirmed (last: $(printf '%s' "${_pub2}" | tr '\n' ' '))"
                echo "ERROR: ${_class_detail}"
                _dump_diagnostics
                exit 1
              fi
              # Unreadable placement: retry the confirmation.
              continue
            fi
          fi
        fi
        # The store changed under the name (replaced, or no longer Ready):
        # restart the confirmation, bounded by the deadline below.
        if (( $(date +%s) >= _bs_confirm_deadline )); then
          _classify "odf-backingstore-query-failed" "the BackingStore noobaa-pv-backing-store did not hold type pv-pool, phase Ready and a stable instance through the placement confirmation window"
          echo "ERROR: ${_class_detail}"
          _dump_diagnostics
          exit 1
        fi
        echo ">>> NOTE: BackingStore noobaa-pv-backing-store changed while its placement was being confirmed; re-confirming"
        sleep 5
        continue
      fi
    fi
  fi
  if (( $(date +%s) >= _bs_confirm_deadline )); then
    _classify "odf-backingstore-query-failed" "could not confirm type pv-pool and phase Ready for noobaa-pv-backing-store within the confirmation window of the Ready wait (last: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
    echo "ERROR: ${_class_detail}"
    _dump_diagnostics
    exit 1
  fi
  sleep 5
done
else
  echo ">>> NOTE: BackingStore noobaa-pv-backing-store wait skipped (placement accepted on the operator default; the pv store is not load-bearing this run)"
fi

_prop "odf_deployed" "true"
echo ">>> PHASE: ODF deployed (operator + StorageCluster + NooBaa backing store and bucket class)"
true
