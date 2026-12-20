#!/bin/bash
set -euo pipefail
shopt -s inherit_errexit
# bash >= 5.2: '&' in ${var//pat/repl} expands to the match; we need literal
# ampersands in the XML escapes below.
shopt -u patsub_replacement 2>/dev/null || true

# INTEROP-9710 workaround: install the compliance-operator directly via OLM on
# OCP 5.x lanes, where ACM 2.17's governance-policy-addon-controller gates
# OperatorPolicy on openshiftVersion-major == "4" (no Subscription -> no CSV ->
# no ScanSettingBinding/ComplianceSuite CRDs). Replicates
# policy-compliance-operator-install.yaml object-for-object (namespace
# openshift-compliance, OperatorGroup compliance-operator with
# targetNamespaces [openshift-compliance], Subscription compliance-operator on
# channel stable). No post-install CRs: the policy creates none, and the OPP
# bundle's compliance consumption is driven by ACM policy, not by this step.
#
# Capture/JUnit contract (same shape as interop-opp-deploy-acs, authority
# opp-interop-testing docs/design/acs-deploy-evidence.md):
#   * Single preserved suite/testcase id (compliance-deploy /
#     lp-interop--OPP--compliance-deploy); classification appears only in the
#     failure type/message attributes.
#   * A default-failing JUnit case is pre-seeded on disk before any work and
#     replaced in place at completion (atomic mktemp+mv), so a SIGKILL still
#     leaves a failing case (missing JUnit reads as unknown, never green).
#   * Self-disable: when operatorpolicy-comp-operator is Compliant with a
#     matching channel, the live compliance-operator Subscription runs that same
#     channel (an unreadable/absent Subscription is unknown and does not block
#     the self-disable on its own) AND the CSV is Succeeded, emit
#     workaround_removal_ready=true and exit 0.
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
# Stderr of polled oc calls is kept out of captured values (a warning on a
# successful read must not pollute the result) and retained in this file for
# failure classification and the JUnit validator below.
_po_err_log="/tmp/opp-deploy-compliance-poll-stderr.$$.log"
_jn="compliance-deploy"
_jsuite="lp-interop--OPP--${_jn}"
_jfile="${ARTIFACT_DIR}/junit_lp-interop--OPP--${_jn}.xml"
_class="compliance-unclassified:no-classification"
_class_detail="no classification recorded"
_junit_start=$(date +%s)
_junit_done=0
_props="${ARTIFACT_DIR}/compliance-deploy-properties.txt"

# --- Shared work deadline (single wall-clock authority) ---
# The step ref.yaml timeout minus its grace_period is the work budget. Setup,
# precondition, every wait, classification, and diagnostics all charge against
# this ONE deadline, so a slow setup or an oc request that straddles a poll
# deadline cannot push classification/JUnit past the budget (and so cannot
# leave TERM to record StepTerminated in place of a real class).
# Reserves subtracted from the deadline when capping a phase:
#   _diag_reserve        bounded diagnostics (4 x 20s request-timeout) + JUnit
#   _oc_overrun_reserve  one in-flight 20s oc request at a phase deadline
_work_budget=1650
_diag_reserve=120
_oc_overrun_reserve=25
_work_deadline=$(( _junit_start + _work_budget ))

# _classify <type> <detail>: record the failure classification (first match
# wins; called in precedence order by the detection code).
_classify() {
  if [[ "${_class}" == "compliance-unclassified:no-classification" ]]; then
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
    if [[ "${_class}" == compliance-unclassified:* ]]; then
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
  _counts=$(python3 - "${_tmp}" <<'PYEOF' 2>"${_po_err_log}" || echo "0 0 0"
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
    _shared_tmp="$(mktemp "${SHARED_DIR}/.junit-shared-XXXXXX")"
    if ! cp "${_tmp}" "${_shared_tmp}" || ! mv -fT -- "${_shared_tmp}" "${SHARED_DIR}/$(basename "${_jfile}")"; then
      rm -f "${_shared_tmp}" 2>/dev/null || true
      echo ">>> JUNIT CONTRACT VIOLATION: could not publish the shared report to ${SHARED_DIR}" >&2
      # The local report carries the publication failure, not a passing row,
      # and the fallback is validated before it is installed.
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
        mv -fT -- "${_tmp}" "${_jfile}" || echo ">>> JUNIT CONTRACT VIOLATION: could not install the publication-failure report ${_jfile}" >&2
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
_poll_jsonpath() {
  local _res=$1 _name=$2 _ns=$3 _jp=$4 _want=$5
  local _failval="${6:-}" _label="${7:-poll}"
  local _out="" _fails=0 _left=0 _n=0 _err=""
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
: "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL:?}"
: "${INTEROP__OPP__COMPLIANCE__NAMESPACE:?}"
: "${INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT:?}"
: "${INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT:?}"
: "${INTEROP__OPP__COMPLIANCE__REPORT_ONLY:?}"
# Report-only starts only on the exact value 1; any other non-empty value
# would silently run the mutating install path a caller meant to be
# read-only, so the input is rejected before any cluster call.
if [[ "${INTEROP__OPP__COMPLIANCE__REPORT_ONLY}" != "0" && "${INTEROP__OPP__COMPLIANCE__REPORT_ONLY}" != "1" ]]; then
  echo "ERROR: INTEROP__OPP__COMPLIANCE__REPORT_ONLY must be 0 or 1 (got '${INTEROP__OPP__COMPLIANCE__REPORT_ONLY}')"
  _classify "compliance-invalid-input" "INTEROP__OPP__COMPLIANCE__REPORT_ONLY failed validation"
  exit 2
fi

if ! [[ "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "ERROR: invalid INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL '${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}'"
  _classify "compliance-invalid-input" "INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL failed validation"
  exit 2
fi
for _v in INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT; do
  _v_raw="${!_v}"
  # Bounded to 9 digits so the 10# conversion below cannot wrap a 64-bit
  # integer into the accepted range.
  if ! [[ "${_v_raw}" =~ ^[0-9]{1,9}$ ]]; then
    echo "ERROR: ${_v} must be integer seconds in 1..900 (got '${_v_raw}')"
    _classify "compliance-invalid-input" "${_v} failed validation"
    exit 2
  fi
  # Normalize to decimal before any arithmetic sees it: bash reads a
  # leading-zero literal as OCTAL ("0600" is 384s) and "0900" aborts the
  # script outright.
  printf -v "${_v}" '%d' "$(( 10#${_v_raw} ))"
  if (( ${!_v} < 1 || ${!_v} > 900 )); then
    echo "ERROR: ${_v} must be integer seconds in 1..900 (got '${_v_raw}')"
    _classify "compliance-invalid-input" "${_v} failed validation"
    exit 2
  fi
done

# Budget invariant (ref.yaml: timeout 30m = 1800s, grace_period 150s => 1650s
# work; overhead 180s + precondition <=120s + diagnostics <=120s => phase
# budget 1230s). Same inequality as interop-opp-deploy-acs: the two waits are
# sequential and each independently bounded, so the SUM must multiply out.
# Fail-fast half (exit 2); the runtime half is _work_deadline, which charges
# elapsed setup and caps every phase deadline.
_phase_sum=$(( INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT + INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT ))
if (( _phase_sum > 1230 )); then
  echo "ERROR: INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT + INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT must be <= 1230s (work budget 1650s - overhead 180s - precondition 120s - diagnostics 120s); got ${_phase_sum}s"
  _classify "compliance-invalid-input" "wait sum ${_phase_sum}s exceeds the step work budget"
  exit 2
fi

echo ">>> PHASE: deploy compliance-operator (channel: ${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}, namespace: ${INTEROP__OPP__COMPLIANCE__NAMESPACE}, CSV name wait: ${INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT}s, CSV wait: ${INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT}s)"

# --- Diagnostics: bounded (last 50 events, <=256KiB/object) ---
_dump_diagnostics() {
  echo ">>> DIAG: Subscription (OLM, fully-qualified):"
  oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o yaml 2>&1 | head -c 262144 || true
  echo
  echo ">>> DIAG: events in ${INTEROP__OPP__COMPLIANCE__NAMESPACE} (last 50):"
  oc get events -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" --sort-by='.lastTimestamp' 2>&1 | tail -50 || true
  echo ">>> DIAG: events in openshift-marketplace (last 50):"
  oc get events -n openshift-marketplace --sort-by='.lastTimestamp' 2>&1 | tail -50 || true
  echo ">>> DIAG: CSVs in ${INTEROP__OPP__COMPLIANCE__NAMESPACE}:"
  oc get csv -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" 2>&1 | head -50 || true
}

if [[ "${INTEROP__OPP__COMPLIANCE__REPORT_ONLY}" == "1" ]]; then
  # Detection, not gating: report object states and exit 0. Runs before the
  # packagemanifest precondition on purpose (detection must work when the
  # catalog is absent or erroring) and before the self-disable check so the
  # full property set is recorded even when an OperatorPolicy owns the install.
  # A failed read is kept as its own state (undecided), never folded into the
  # absent/empty answer: detection output must not report an API or RBAC error
  # as an object state. A confirmed NotFound is absence: the named reads use
  # --ignore-not-found. The CSV phase is read for the Subscription's
  # status.currentCSV (the same target the install path waits for), so an
  # older CSV left Succeeded by an in-flight OLM upgrade cannot stand in for
  # the target CSV; an unresolved or not-yet-created target reports absent.
  # An existing object with no observed value is pending, not absent: a
  # Subscription with no spec.channel and a resolved target CSV whose phase
  # is unset are both distinguishable from a confirmed missing object.
  # Tracing is off across the full-document read and parse: the Subscription
  # body carries env-shaped values that xtrace would print.
  typeset -i _sub_xtrace_was_on=0
  if [[ "$-" == *x* ]]; then _sub_xtrace_was_on=1; fi
  set +x
  _sub_json=""
  _sub_json=$(oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o json 2>"${_po_err_log}") || _sub_json=""
  _sub="undecided"
  _csv_target="undecided"
  if [[ -n "${_sub_json}" ]]; then
    _sub_fields=$(printf '%s' "${_sub_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print("SUB:" + ((d.get("spec") or {}).get("channel") or ""))
    print("===CUR===")
    print(((d.get("status") or {}).get("currentCSV") or ""))
except Exception:
    sys.exit(1)
' 2>/dev/null) || _sub_fields=""
    if [[ -n "${_sub_fields}" ]]; then
      _sub="${_sub_fields%%$'\n'*}"
      _sub="${_sub#SUB:}"
      _sub_rest="${_sub_fields#*$'\n'}"
      _csv_target="${_sub_rest#===CUR===$'\n'}"
      [[ "${_csv_target}" == "${_sub_rest}" ]] && _csv_target=""
      [[ -n "${_sub}" ]] || _sub="pending"
    fi
    if (( _sub_xtrace_was_on )); then set -x; fi
  elif grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
    if (( _sub_xtrace_was_on )); then set -x; fi
  else
    if (( _sub_xtrace_was_on )); then set -x; fi
    _sub="absent"
    _csv_target=""
  fi
  if [[ "${_csv_target}" == "undecided" ]]; then
    _csvp="undecided"
  elif [[ -z "${_csv_target}" ]]; then
    _csvp="absent"
  else
    # Read the object, not just the phase: --ignore-not-found would collapse
    # a missing target CSV into an empty phase and read as pending. A missing
    # object reports absent; an existing object without a phase is pending.
    : > "${_po_err_log}"
    _csv_json=$(oc get csv "${_csv_target}" -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o json 2>>"${_po_err_log}") || _csv_json=""
    if [[ -z "${_csv_json}" ]]; then
      if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
        _csvp="absent"
      else
        _csvp="undecided"
      fi
    else
      _csvp=$(printf '%s' "${_csv_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    phase = (d.get("status") or {}).get("phase") or ""
    print(phase if phase else "pending")
except Exception:
    print("undecided")
') || _csvp="undecided"
    fi
  fi
  _pm=$(oc get packagemanifest compliance-operator -n openshift-marketplace --ignore-not-found -o name 2>>"${_po_err_log}") || _pm="undecided"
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
  _prop "packagemanifest" "${_pm_state}"
  echo ">>> REPORT_ONLY: channel=${_sub:-absent} csv=${_csvp:-absent} packagemanifest=${_pm_state}"
  exit 0
fi

# --- Self-disable predicate ---
# operatorpolicy-comp-operator Compliant AND subscription channel matches AND
# CSV Succeeded. No post-install CRs, so no further term.
# Queried cluster-wide by name (ACM installs the OperatorPolicy in the managed
# cluster namespace, local-cluster) and the observed namespace is recorded.
_prop "channel_requested" "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
if oc get crd operatorpolicies.policy.open-cluster-management.io >/dev/null 2>&1; then
  _op_status=$(oc get operatorpolicies.policy.open-cluster-management.io -A -o json) || _op_status="undecided"
  if [[ "${_op_status}" == "undecided" ]]; then
    # A failed read is not "no policy". The self-disable verdict is withheld
    # (the install path runs and the policy is never patched) and the state is
    # reported instead of read as an absence.
    echo ">>> NOTE: operatorpolicy list read failed (API/RBAC error); self-disable withheld, install path runs"
  elif [[ -n "${_op_status}" ]]; then
    typeset _sd_policy="operatorpolicy-comp-operator"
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
' "${_sd_policy}" "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}") || _sd_out="err - -"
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
    # (operatorpolicy-comp-operator manages the compliance-operator
    # Subscription), so the name is literal here and matches the
    # create-if-absent and REPORT_ONLY reads. It is read in the operator
    # namespace the OperatorPolicy places it in, falling back to the policy
    # namespace. Absent/unreadable is recorded as unknown and does not withhold
    # the self-disable on its own.
    typeset _sd_sub="compliance-operator"
    # The channel and the target CSV come from ONE Subscription response:
    # reading them separately lets a writer change the channel between the
    # reads and self-disable against the wrong channel. The fallback to the
    # policy namespace re-reads both fields together there too. The
    # sentinel keeps an empty currentCSV distinguishable from the channel
    # line after command-substitution newline stripping.
    typeset _live_ch="" _sd_target="" _sd_fields=""
    # Tracing is off across the full-document read and parse: the
    # Subscription body carries env-shaped values that xtrace would print.
    typeset -i _sd_xtrace_was_on=0
    if [[ "$-" == *x* ]]; then _sd_xtrace_was_on=1; fi
    set +x
    _sd_fields=$(oc get subscription.operators.coreos.com "${_sd_sub}" -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o json) || _sd_fields=""
    if [[ -z "${_sd_fields}" && "${_sd_ns}" != "-" && "${_sd_ns}" != "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" ]]; then
      _sd_fields=$(oc get subscription.operators.coreos.com "${_sd_sub}" -n "${_sd_ns}" -o json) || _sd_fields=""
    fi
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
    if [[ -n "${_sd_fields}" ]]; then
      _live_ch="${_sd_fields%%$'\n'*}"
      _sd_rest="${_sd_fields#*$'\n'}"
      _sd_target="${_sd_rest#===CUR===$'\n'}"
      [[ "${_sd_target}" == "${_sd_rest}" ]] && _sd_target=""
    fi
    if (( _sd_xtrace_was_on )); then set -x; fi
    _prop "live_subscription_channel" "${_live_ch:-unknown}"
    if [[ "${_sd_ok}" == "true" && ( -z "${_live_ch}" || "${_live_ch}" == "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}" ) ]]; then
      # The readiness CSV is that response's status.currentCSV (the same
      # target the install path waits for), never the first label-matched CSV:
      # during an OLM upgrade the older CSV can stay Succeeded while the
      # target is Pending or Failed, and items[0] could pick the older one.
      # An unresolved target or a not-yet-created target object withholds the
      # self-disable (the install path below waits for both correctly).
      # The target must belong to the SAME Subscription response that
      # supplied the channel: a CSV left Succeeded by a channel move-back
      # must not read as readiness for the requested channel. The merged
      # read above supplies both fields, so the check is one comparison.
      if [[ -z "${_sd_target}" ]]; then
        _existing_csv="undecided"
      else
        : > "${_po_err_log}"
        _sd_csv_json=""
        _sd_csv_json=$(oc get csv "${_sd_target}" -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o json 2>"${_po_err_log}") || _sd_csv_json=""
        if [[ -z "${_sd_csv_json}" ]]; then
          if grep -qF '(NotFound)' <<<"$(cat "${_po_err_log}" 2>/dev/null)"; then
            # The target CSV object does not exist yet: not ready.
            _existing_csv="undecided"
          else
            _existing_csv="undecided"
          fi
        else
          _existing_csv=$(printf '%s' "${_sd_csv_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    # Confirm the Subscription still names this CSV: the phase alone can
    # come from a stale target after a channel move-back.
    phase = (d.get("status") or {}).get("phase") or ""
    print(phase if phase else "undecided")
except Exception:
    print("undecided")
' 2>/dev/null) || _existing_csv="undecided"
          [[ -n "${_existing_csv}" ]] || _existing_csv="undecided"
        fi
      fi
      if [[ "${_existing_csv}" == "Succeeded" ]]; then
        echo ">>> workaround_removal_ready=true (OperatorPolicy Compliant, channel ${_sd_ch}, CSV Succeeded) - not installing"
        _prop "workaround_removal_ready" "true"
        _prop "compliance_subscription" "adopted"
        _prop "csv_phase" "Succeeded"
        exit 0
      elif [[ "${_existing_csv}" == "undecided" ]]; then
        # A failed read is not "not Succeeded": the self-disable is withheld
        # (the install path below is create-if-absent) and the state is reported
        # instead of read as a definite negative.
        echo ">>> NOTE: CSV phase read failed (API/RBAC error); self-disable withheld, install path runs"
      fi
    elif [[ "${_sd_ok}" == "true" ]]; then
      # Policy Compliant on the requested channel, but the live Subscription
      # runs a different one: the CSV below would be another channel's, so it
      # must not stand in for this channel's install. The install path is
      # create-if-absent, so an existing Subscription is adopted as-is (never
      # patched: a live OperatorPolicy owns it) and the mismatch is recorded as
      # channel_self_disable_withheld; the requested channel is not installed over it.
      echo ">>> NOTE: live Subscription channel '${_live_ch}' != requested '${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}': self-disable withheld, install path runs (existing Subscription adopted, not patched)"
      _prop "channel_self_disable_withheld" "${_live_ch}!=${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
    elif [[ "${_sd_ch}" != "-" && "${_sd_ch}" != "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}" ]]; then
      echo ">>> NOTE: OperatorPolicy channel '${_sd_ch}' != requested '${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}': self-disable withheld, installing"
      _prop "channel_self_disable_withheld" "${_sd_ch}!=${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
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
  _classify "compliance-catalog-query-failed" "packagemanifest query errored after 3 attempts (non-reverting class): $(printf '%s' "${_pm_err:-undisclosed stderr}" | head -1)"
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
' "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}" "compliance-operator") || _channel_ok="error"
case "${_channel_ok}" in
  absent*)
    _classify "compliance-catalog-missing" "channel '${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}' not listed for compliance-operator in the redhat-operators catalog (${_channel_ok#absent })"
    echo "ERROR: ${_class_detail}"
    exit 1
    ;;
  error)
    _classify "compliance-catalog-query-failed" "packagemanifest channel listing unparseable (query succeeded but returned non-JSON)"
    echo "ERROR: ${_class_detail}"
    exit 1
    ;;
esac
echo ">>> precondition: compliance-operator present; channel ${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL} head: ${_channel_ok#ok }"

# --- Create-if-absent: namespace (policy-compliance-operator-install.yaml) ---
if oc get namespace "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" >/dev/null 2>&1; then
  _prop "compliance_namespace" "adopted"
else
  if oc create namespace "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" 2>&1; then
    _prop "compliance_namespace" "created"
  elif oc get namespace "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" >/dev/null 2>&1; then
    _prop "compliance_namespace" "race-tolerated"
  else
    _classify "compliance-namespace-error" "failed to create namespace ${INTEROP__OPP__COMPLIANCE__NAMESPACE}"
    echo "ERROR: ${_class_detail}"
    exit 1
  fi
fi

# --- Create-if-absent: OperatorGroup (name compliance-operator,
#     targetNamespaces [openshift-compliance]; any existing group is adopted;
#     a second group in one namespace puts CSVs into TooManyOperatorGroups).
#     oc create, not apply: if a second writer (a live OperatorPolicy) wins the
#     race, create fails AlreadyExists and we adopt; never overwrite the
#     existing spec.targetNamespaces. ---
_og_list=""
_og_rc=0
: > "${_po_err_log}"
_og_list=$(oc get operatorgroups.operators.coreos.com -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o name 2>"${_po_err_log}") || _og_rc=$?
if (( _og_rc != 0 )); then
  _classify "compliance-operatorgroup-query-failed" "could not list OperatorGroups in ${INTEROP__OPP__COMPLIANCE__NAMESPACE} (list rc=${_og_rc}: $(printf '%s' "$(cat "${_po_err_log}" 2>/dev/null)" | head -1))"
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
if [[ -n "${_og_list}" ]]; then
  _prop "compliance_operatorgroup" "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: compliance-operator
  namespace: "${INTEROP__OPP__COMPLIANCE__NAMESPACE}"
spec:
  targetNamespaces:
    - "${INTEROP__OPP__COMPLIANCE__NAMESPACE}"
EOF
  then
    if [[ -n "$(oc get operatorgroups.operators.coreos.com -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o name)" ]]; then
      _prop "compliance_operatorgroup" "race-tolerated"
      echo ">>> NOTE: OperatorGroup created concurrently by another writer - adopting"
    else
      _classify "compliance-operatorgroup-create-error" "failed to create OperatorGroup compliance-operator in ${INTEROP__OPP__COMPLIANCE__NAMESPACE}"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "compliance_operatorgroup" "created"
  fi
fi

# _record_channel_state <provenance>: record the live Subscription channel and
# its mismatch with the requested channel. The mismatch is compared only
# after a successful read: an unreadable channel records channel_observed
# unknown and never fabricates a mismatch. Both adoption paths use it, so a
# concurrently created Subscription gets the same check.
_record_channel_state() {
  local _ch="" _ch_rc=0
  _ch=$(oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o jsonpath='{.spec.channel}') || _ch_rc=$?
  _prop "compliance_subscription" "$1"
  if (( _ch_rc != 0 )); then
    _prop "channel_observed" "unknown"
    return 0
  fi
  _prop "channel_observed" "${_ch:-empty}"
  if [[ -n "${_ch}" && "${_ch}" != "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}" ]]; then
    echo ">>> NOTE: existing Subscription channel '${_ch}' != requested '${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}' - adopting, not overwriting (a live OperatorPolicy is the owner)"
    _prop "channel_mismatch" "${_ch}!=${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
  fi
}

# --- Create-if-absent: Subscription (oc create, not apply: if a second writer
#     (a live OperatorPolicy) wins the race, create fails AlreadyExists and
#     we adopt; never overwrite) ---
if oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" >/dev/null 2>&1; then
  _record_channel_state "adopted"
else
  if ! cat <<EOF | oc create -f - 2>&1
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: compliance-operator
  namespace: "${INTEROP__OPP__COMPLIANCE__NAMESPACE}"
spec:
  channel: "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
  installPlanApproval: Automatic
  name: compliance-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
  then
    if oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" >/dev/null 2>&1; then
      _record_channel_state "race-tolerated"
      echo ">>> NOTE: Subscription created concurrently by another writer - adopting"
    else
      _classify "compliance-subscription-create-error" "failed to create Subscription compliance-operator"
      echo "ERROR: ${_class_detail}"
      _dump_diagnostics
      exit 1
    fi
  else
    _prop "compliance_subscription" "created"
    _prop "channel_observed" "${INTEROP__OPP__COMPLIANCE__OPERATOR_CHANNEL}"
  fi
fi

# --- Wait for the CSV name (read status.currentCSV; the patch version is
#     never hardcoded). Elapsed-time deadline, so a slow-but-successful
#     response is charged against the budget. ---
echo ">>> PHASE: waiting for the compliance-operator CSV name (timeout: ${INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT}s)"
_csv_name=""
_csv_want=$(( $(date +%s) + INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_csv_want}")
if (( _poll_deadline < _csv_want )); then
  echo ">>> NOTE: CSV-name wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
if _poll_jsonpath subscription.operators.coreos.com compliance-operator "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" '{.status.currentCSV}' '@any' '' "compliance-operator currentCSV"; then
  _csv_name="${_poll_last}"
  _prop "csv_name" "${_csv_name}"
else
  _prc=$?
  # The conditions read is skipped when its result is unused: on three
  # consecutive query failures (_prc == 2) the conditions classify branch
  # below never runs, and an extra 20s read here can push diagnostics past
  # the reserved budget.
  _cond="undecided"
  if (( _prc != 2 )); then
    _cond=$(oc get subscription.operators.coreos.com compliance-operator -n "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason} {end}') || _cond="undecided"
  fi
  if (( _prc == 2 )); then
    _classify "compliance-subscription-query-failed" "3 consecutive subscription queries failed (rc captured; API/RBAC error, not absence)"
  else
    case "${_cond}" in
      *CatalogSourcesUnhealthy=True*) _classify "compliance-catalog-missing" "Subscription condition CatalogSourcesUnhealthy=True" ;;
      *ConstraintsNotSatisfiable*)    _classify "compliance-subscription-unsatisfiable" "Subscription condition ConstraintsNotSatisfiable" ;;
      *InstallPlanMissing*)           _classify "compliance-installplan-missing" "Subscription condition InstallPlanMissing" ;;
      *InstallPlanFailed*)            _classify "compliance-installplan-failed" "Subscription condition InstallPlanFailed" ;;
      *)                              _classify "compliance-csv-timeout" "no currentCSV after ${INTEROP__OPP__COMPLIANCE__CSV_WAIT_TIMEOUT}s (conditions: ${_cond:-none})" ;;
    esac
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi
echo ">>> compliance-operator CSV: ${_csv_name}"

# --- Wait for CSV Succeeded (a not-yet-created CSV object is waited out, not
#     classified as an API failure). ---
echo ">>> PHASE: waiting for CSV ${_csv_name} Succeeded (timeout: ${INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT}s)"
_install_want=$(( $(date +%s) + INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT ))
_poll_deadline=$(_clamp_deadline "${_install_want}")
if (( _poll_deadline < _install_want )); then
  echo ">>> NOTE: CSV-Succeeded wait clamped to $(( _poll_deadline - $(date +%s) ))s (requested ${INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT}s) to stay inside the shared ${_work_budget}s work budget"
fi
if _poll_jsonpath clusterserviceversions.operators.coreos.com "${_csv_name}" "${INTEROP__OPP__COMPLIANCE__NAMESPACE}" '{.status.phase}' Succeeded Failed "CSV ${_csv_name} phase"; then
  _prop "csv_phase" "Succeeded"
else
  _prc=$?
  if (( _prc == 3 )); then
    _classify "compliance-csv-failed" "CSV ${_csv_name} reached phase Failed"
  elif (( _prc == 2 )); then
    _classify "compliance-subscription-query-failed" "3 consecutive CSV queries for ${_csv_name} failed (API/RBAC error, not absence)"
  else
    _classify "compliance-csv-timeout" "CSV ${_csv_name} not Succeeded after ${INTEROP__OPP__COMPLIANCE__INSTALL_TIMEOUT}s (phase: ${_poll_last:-unknown})"
  fi
  echo "ERROR: ${_class_detail}"
  _dump_diagnostics
  exit 1
fi

_prop "compliance_deployed" "true"
echo ">>> PHASE: compliance-operator deployed (CSV Succeeded; the policy creates no CRs, so this step creates none)"
