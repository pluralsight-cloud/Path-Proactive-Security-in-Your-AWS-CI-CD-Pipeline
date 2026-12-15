#!/usr/bin/env bash
# Tests for run_me.sh.
#
# Each case runs run_me.sh in an isolated temp directory with a pre-made
# access-keys.txt, so the `aws iam create-access-key` branch is never taken
# and no AWS credentials are needed.
#
# Usage: bash scripts/test_run_me.sh   (from anywhere)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(dirname "${SCRIPT_DIR}")"
RUN_ME="${SCRIPT_DIR}/run_me.sh"

# AWS's documented example credentials: not real, and ignored by scanners.
KEY_ID="AKIAIOSFODNN7EXAMPLE"
SECRET="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

PASS=0
FAIL=0
WORK=""

setup() {
  WORK="$(mktemp -d)"
  mkdir -p "${WORK}/infra"
}

teardown() {
  rm -rf "${WORK}"
}

write_template() {
  cat > "${WORK}/infra/template.yml" <<'EOF'
Resources:
  Fn:
    Properties:
      Environment:
        Variables:
          OUR_AWS_ACCESS_KEY_ID: <ACCESS_KEY_ID_PLACEHOLDER>
          OUR_AWS_SECRET_ACCESS_KEY: <SECRET_ACCESS_KEY_PLACEHOLDER>
EOF
}

run_script() {
  (cd "${WORK}" && bash "${RUN_ME}") > "${WORK}/out.log" 2>&1
}

check() {
  local name="$1"; shift
  if "$@"; then
    PASS=$((PASS + 1)); echo "PASS: ${name}"
  else
    FAIL=$((FAIL + 1)); echo "FAIL: ${name}"
    [[ -f "${WORK}/out.log" ]] && sed 's/^/    | /' "${WORK}/out.log" | grep -v '^    | :' | tail -5
  fi
}

injected_ok() {
  local secret="${1:-${SECRET}}"
  grep -qxF "          OUR_AWS_ACCESS_KEY_ID: ${KEY_ID}" "${WORK}/infra/template.yml" &&
    grep -qxF "          OUR_AWS_SECRET_ACCESS_KEY: ${secret}" "${WORK}/infra/template.yml" &&
    ! grep -q PLACEHOLDER "${WORK}/infra/template.yml" &&
    [[ ! -e "${WORK}/access-keys.txt" ]]
}

# --- Cases ------------------------------------------------------------------

test_single_line_jq_format() {
  setup; write_template
  echo "\"AccessKeyId: ${KEY_ID}, SecretAccessKey: ${SECRET}\"" > "${WORK}/access-keys.txt"
  run_script; check "single-line jq output is parsed and injected" injected_ok
  teardown
}

test_two_line_labeled_format() {
  setup; write_template
  printf 'AccessKeyId: %s\nSecretAccessKey: %s\n' "${KEY_ID}" "${SECRET}" > "${WORK}/access-keys.txt"
  run_script; check "two-line labeled file is parsed and injected" injected_ok
  teardown
}

test_two_line_bare_format() {
  setup; write_template
  printf '%s\n\n%s\n' "${KEY_ID}" "${SECRET}" > "${WORK}/access-keys.txt"
  run_script; check "two bare lines (with blank line) are parsed and injected" injected_ok
  teardown
}

test_sed_special_chars_in_secret() {
  setup; write_template
  # Real secrets use [A-Za-z0-9/+]; & and | are the sed-special chars the
  # script escapes. (Backslashes are not covered: xargs strips them, and
  # AWS never issues them.)
  local tricky='ab/c+d&e|f'
  printf '%s\n%s\n' "${KEY_ID}" "${tricky}" > "${WORK}/access-keys.txt"
  run_script; check "secret with / + & | is written literally" injected_ok "${tricky}"
  teardown
}

test_empty_keys_file_fails() {
  setup; write_template
  : > "${WORK}/access-keys.txt"
  check "empty access-keys.txt exits non-zero" bash -c "! (cd '${WORK}' && bash '${RUN_ME}') >'${WORK}/out.log' 2>&1"
  check "template left untouched on empty keys file" grep -q '<ACCESS_KEY_ID_PLACEHOLDER>' "${WORK}/infra/template.yml"
  teardown
}

test_missing_placeholder_fails() {
  setup
  echo "Resources: {}" > "${WORK}/infra/template.yml"
  printf '%s\n%s\n' "${KEY_ID}" "${SECRET}" > "${WORK}/access-keys.txt"
  check "template without placeholders exits non-zero" bash -c "! (cd '${WORK}' && bash '${RUN_ME}') >'${WORK}/out.log' 2>&1"
  teardown
}

# Guards the contract between run_me.sh and the lab template it edits.
test_real_lab_template() {
  setup
  cp "${LAB_DIR}/infra/template.yml" "${WORK}/infra/template.yml"
  printf '%s\n%s\n' "${KEY_ID}" "${SECRET}" > "${WORK}/access-keys.txt"
  run_script; check "placeholders in infra/template.yml are found and replaced" injected_ok
  teardown
}

test_single_line_jq_format
test_two_line_labeled_format
test_two_line_bare_format
test_sed_special_chars_in_secret
test_empty_keys_file_fails
test_missing_placeholder_fails
test_real_lab_template

echo
echo "${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
