#!/usr/bin/env bash
# Tests for run_me.sh.
#
# Each case runs run_me.sh in an isolated temp directory with a fake `aws`
# command first on PATH, so no AWS credentials are needed and no real keys
# are created. If `jq` is not installed, a minimal Python stand-in for the
# one filter run_me.sh uses is put on PATH too.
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
  mkdir -p "${WORK}/infra" "${WORK}/bin"

  # Fake aws: logs its arguments and prints a create-access-key response
  # built from FAKE_KEY_ID / FAKE_SECRET, or fails if FAKE_AWS_FAIL is set.
  cat > "${WORK}/bin/aws" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_AWS_LOG}"
if [[ -n "${FAKE_AWS_FAIL:-}" ]]; then
  echo "An error occurred (LimitExceeded)" >&2
  exit 255
fi
printf '{"AccessKey": {"UserName": "cloud_user", "AccessKeyId": "%s", "Status": "Active", "SecretAccessKey": "%s"}}\n' \
  "${FAKE_KEY_ID}" "${FAKE_SECRET}"
EOF
  chmod +x "${WORK}/bin/aws"

  if ! command -v jq >/dev/null 2>&1; then
    cat > "${WORK}/bin/jq" <<'EOF'
#!/usr/bin/env bash
# Stand-in for: jq '."AccessKey" | "AccessKeyId: \(.AccessKeyId), SecretAccessKey: \(.SecretAccessKey)"'
python -c 'import sys, json
k = json.load(sys.stdin)["AccessKey"]
print(json.dumps("AccessKeyId: %s, SecretAccessKey: %s" % (k["AccessKeyId"], k["SecretAccessKey"])))'
EOF
    chmod +x "${WORK}/bin/jq"
  fi

  export FAKE_AWS_LOG="${WORK}/aws.log" FAKE_KEY_ID="${KEY_ID}" FAKE_SECRET="${SECRET}"
  unset FAKE_AWS_FAIL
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
  (cd "${WORK}" && PATH="${WORK}/bin:${PATH}" bash "${RUN_ME}") > "${WORK}/out.log" 2>&1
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

aws_called_once() {
  [[ -f "${FAKE_AWS_LOG}" && "$(wc -l < "${FAKE_AWS_LOG}")" -eq 1 ]] &&
    grep -qxF "iam create-access-key --user-name cloud_user" "${FAKE_AWS_LOG}"
}

fails_and_template_untouched() {
  ! run_script && grep -q '<ACCESS_KEY_ID_PLACEHOLDER>' "${WORK}/infra/template.yml"
}

# --- Cases ------------------------------------------------------------------

test_creates_and_injects_keys() {
  setup; write_template
  run_script
  check "fresh keys are created and injected" injected_ok
  check "aws iam create-access-key is called once for cloud_user" aws_called_once
  teardown
}

test_stale_keys_file_is_replaced() {
  setup; write_template
  printf 'AccessKeyId: AKIASTALESTALESTALE0\nSecretAccessKey: staleSecret\n' > "${WORK}/access-keys.txt"
  run_script
  check "existing access-keys.txt is replaced, not reused" injected_ok
  check "keys are created even when access-keys.txt exists" aws_called_once
  teardown
}

test_sed_special_chars_in_secret() {
  setup; write_template
  # Real secrets use [A-Za-z0-9/+]; & and | are the sed-special chars the
  # script escapes.
  local tricky='ab/c+d&e|f'
  export FAKE_SECRET="${tricky}"
  run_script
  check "secret with / + & | is written literally" injected_ok "${tricky}"
  teardown
}

test_aws_failure_fails() {
  setup; write_template
  export FAKE_AWS_FAIL=1
  check "aws failure exits non-zero and leaves template untouched" fails_and_template_untouched
  teardown
}

test_missing_placeholder_fails() {
  setup
  echo "Resources: {}" > "${WORK}/infra/template.yml"
  check "template without placeholders exits non-zero" bash -c "! (cd '${WORK}' && PATH='${WORK}/bin':\"\${PATH}\" bash '${RUN_ME}') >'${WORK}/out.log' 2>&1"
  teardown
}

# Guards the contract between run_me.sh and the lab template it edits.
test_real_lab_template() {
  setup
  cp "${LAB_DIR}/infra/template.yml" "${WORK}/infra/template.yml"
  run_script
  check "placeholders in infra/template.yml are found and replaced" injected_ok
  teardown
}

test_creates_and_injects_keys
test_stale_keys_file_is_replaced
test_sed_special_chars_in_secret
test_aws_failure_fails
test_missing_placeholder_fails
test_real_lab_template

echo
echo "${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
