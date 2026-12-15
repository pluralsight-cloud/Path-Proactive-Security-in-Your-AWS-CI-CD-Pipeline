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

  # Fake aws: logs every call to FAKE_AWS_LOG.
  #   configure get aws_access_key_id -> FAKE_CONFIGURED_KEY (fails if empty)
  #   iam list-access-keys            -> FAKE_EXISTING_KEYS (space-separated)
  #   iam delete-access-key           -> fails if FAKE_DELETE_FAIL is set
  #   iam create-access-key           -> FAKE_KEY_ID / FAKE_SECRET, or fails
  #                                      if FAKE_AWS_FAIL is set
  cat > "${WORK}/bin/aws" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_AWS_LOG}"
case "$1 $2" in
  "configure get")
    [[ -n "${FAKE_CONFIGURED_KEY:-}" ]] || exit 1
    echo "${FAKE_CONFIGURED_KEY}" ;;
  "iam list-access-keys")
    echo "${FAKE_EXISTING_KEYS:-}" | tr ' ' '\t' ;;
  "iam delete-access-key")
    if [[ -n "${FAKE_DELETE_FAIL:-}" ]]; then
      echo "An error occurred (AccessDenied)" >&2; exit 254
    fi ;;
  "iam create-access-key")
    if [[ -n "${FAKE_AWS_FAIL:-}" ]]; then
      echo "An error occurred (LimitExceeded)" >&2; exit 255
    fi
    printf '{"AccessKey": {"UserName": "cloud_user", "AccessKeyId": "%s", "Status": "Active", "SecretAccessKey": "%s"}}\n' \
      "${FAKE_KEY_ID}" "${FAKE_SECRET}" ;;
  *) echo "fake aws: unexpected call: $*" >&2; exit 2 ;;
esac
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
  unset FAKE_AWS_FAIL FAKE_DELETE_FAIL FAKE_EXISTING_KEYS FAKE_CONFIGURED_KEY
  # Never let the developer's real AWS credentials leak into a test.
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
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
  [[ -f "${FAKE_AWS_LOG}" ]] &&
    [[ "$(grep -c '^iam create-access-key' "${FAKE_AWS_LOG}")" -eq 1 ]] &&
    grep -qxF "iam create-access-key --user-name cloud_user" "${FAKE_AWS_LOG}"
}

# Keys passed to `aws iam delete-access-key`, in call order, space-separated.
deleted_keys() {
  sed -n 's/^iam delete-access-key --user-name cloud_user --access-key-id //p' "${FAKE_AWS_LOG}" | xargs
}

deletes_happen_before_create() {
  local last_delete first_create
  last_delete="$(grep -n '^iam delete-access-key' "${FAKE_AWS_LOG}" | tail -1 | cut -d: -f1)"
  first_create="$(grep -n '^iam create-access-key' "${FAKE_AWS_LOG}" | head -1 | cut -d: -f1)"
  [[ -n "${last_delete}" && -n "${first_create}" && "${last_delete}" -lt "${first_create}" ]]
}

deleted_exactly() {
  [[ "$(deleted_keys)" == "$1" ]]
}

no_create_and_template_untouched() {
  ! run_script &&
    ! grep -q '^iam create-access-key' "${FAKE_AWS_LOG}" &&
    grep -q '<ACCESS_KEY_ID_PLACEHOLDER>' "${WORK}/infra/template.yml"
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

test_deletes_old_keys_before_creating() {
  setup; write_template
  export FAKE_EXISTING_KEYS="AKIAOLDKEYONE0000000 AKIAOLDKEYTWO0000000"
  run_script
  check "all old keys of cloud_user are deleted" deleted_exactly "AKIAOLDKEYONE0000000 AKIAOLDKEYTWO0000000"
  check "old keys are deleted before the new key is created" deletes_happen_before_create
  check "new keys are injected after deleting old ones" injected_ok
  teardown
}

test_no_old_keys_deletes_nothing() {
  setup; write_template
  run_script
  check "no delete calls when cloud_user has no keys" deleted_exactly ""
  check "keys are still created when there is nothing to delete" injected_ok
  teardown
}

test_keeps_key_from_env() {
  setup; write_template
  export FAKE_EXISTING_KEYS="AKIAINUSEBYENV000000 AKIAOLDKEYONE0000000"
  export AWS_ACCESS_KEY_ID="AKIAINUSEBYENV000000"
  run_script
  check "key in AWS_ACCESS_KEY_ID is kept, others deleted" deleted_exactly "AKIAOLDKEYONE0000000"
  teardown
}

test_keeps_key_from_cli_config() {
  setup; write_template
  export FAKE_EXISTING_KEYS="AKIAOLDKEYONE0000000 AKIAINUSEBYCONFIG000"
  export FAKE_CONFIGURED_KEY="AKIAINUSEBYCONFIG000"
  run_script
  check "key from aws configure is kept, others deleted" deleted_exactly "AKIAOLDKEYONE0000000"
  teardown
}

test_delete_failure_stops_script() {
  setup; write_template
  export FAKE_EXISTING_KEYS="AKIAOLDKEYONE0000000"
  export FAKE_DELETE_FAIL=1
  check "failed delete stops before creating keys or touching template" no_create_and_template_untouched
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
test_deletes_old_keys_before_creating
test_no_old_keys_deletes_nothing
test_keeps_key_from_env
test_keeps_key_from_cli_config
test_delete_failure_stops_script
test_real_lab_template

echo
echo "${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
