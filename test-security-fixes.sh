#!/usr/bin/env bash
# Security review fixes (2026-12-01), without GCP or a VM:
#  - Instana keys with a space, quote, backslash, '$' or backtick are refused
#    (they would change env files / netrc / curl config); the value is never
#    printed; the admin password keeps any character.
#  - the download key is never on a command line (curl -u) and never sourced as
#    shell code on the VM (stanctl versions identify --env-file).
#  - a dry run leaves an existing .install-report.txt untouched.
#  - stanctl up is never built without a backend version (state restores it;
#    without one the run stops with HOW TO RESOLVE).
#  - UFW opens the connect port AND every port sshd listens on before enabling.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
cp -R "$SRC"/*.sh "$SRC"/providers "$TEST_DIR/"
OUT="$TEST_DIR/out"
fail() { echo "FAIL: $*" >&2; [[ -f "$OUT" ]] && sed 's/^/  | /' "$OUT" >&2; exit 1; }

# in_installer CODE — runs CODE with install.sh sourced, output in $OUT; returns its exit code.
in_installer() {
  local rc=0 code="$1"
  ( set -euo pipefail; cd "$TEST_DIR"; set --; source ./install.sh; eval "$code" ) > "$OUT" 2>&1 || rc=$?
  return "$rc"
}

# 1. Key validation.
for bad in 'ab cd' 'ab"cd' "ab'cd" 'ab\cd' 'ab$(id)' 'ab`id`' 'ab$X' $'ab\tcd'; do
  if in_installer "validate_secret $(printf '%q' "$bad") 'Download key'"; then fail "key [${bad}] accepted"; fi
  grep -q "Download key contains a space, quote, backslash" "$OUT" || fail "no reason for key [${bad}]"
  if grep -qF -- "$bad" "$OUT"; then fail "the rejected key value was printed"; fi
done
for good in 'AbC-123_x.y' 'Zm9vYmFy+/=='; do
  in_installer "validate_secret '$good' 'Sales key'" || fail "valid key [${good}] refused"
done
in_installer "validate_secret 'p a\$s\"w(o)rd' 'Admin password'" || fail "admin password with special characters refused"
if in_installer "input_check DOWNLOAD_KEY 'ab cd'"; then fail "--config/environment key with a space accepted"; fi
grep -q "Download key contains a space" "$OUT" || fail "--config key: no reason given"
echo "PASS: keys with shell/config meta characters are refused (value not shown); the password is free-form"

# 2. The key is never on a command line and never sourced on the VM.
if grep -nE 'curl[^|]*-u[[:space:]]+"_:\$\{?DOWNLOAD_KEY' "$SRC/install.sh"; then fail "download key passed to curl -u (visible in ps)"; fi
if grep -nE '\. /root/\.stanctl-version\.env|source /root/\.stanctl-version\.env' "$SRC/install.sh"; then fail "the key file is sourced as shell code on the VM"; fi
grep -q 'stanctl versions identify --env-file /root/.stanctl-version.env' "$SRC/install.sh" || fail "remote identify must read the key with --env-file"
grep -qx 'instana-config\*.json' "$SRC/.gitignore" || fail "exported config files (may hold keys) are not git-ignored"
echo "PASS: the download key goes through files/stdin only; exported configs are git-ignored"

# 3. A dry run never touches the saved report of a real deployment.
printf 'REAL REPORT\n' > "$TEST_DIR/.install-report.txt"
in_installer 'DRY_RUN=true; UNIT_NAME=u; TENANT_NAME=t; BASE_DOMAIN=example.com; print_local_access() { :; }; print_final_report 203.0.113.7' ||
  fail "print_final_report failed in a dry run"
[[ "$(cat "$TEST_DIR/.install-report.txt")" == "REAL REPORT" ]] || fail "dry run changed or removed .install-report.txt"
echo "PASS: a dry run leaves .install-report.txt untouched"

# 4. stanctl up needs an exact backend version.
printf '{"backend_version":"3.327.712-0"}\n' > "$TEST_DIR/.install-state.json"
in_installer 'INSTALL_MODE=online; BACKEND_VERSION=""; require_backend_version node0 z p; echo "BV=$BACKEND_VERSION"; stanctl_up_remote_cmd ""' ||
  fail "backend version from state not used"
grep -q "BV=3.327.712-0" "$OUT" || fail "BACKEND_VERSION not restored from state"
grep -q -- "--instana-version '3.327.712-0'" "$OUT" || fail "stanctl up command lacks --instana-version"
printf '{}\n' > "$TEST_DIR/.install-state.json"
if in_installer 'INSTALL_MODE=online; BACKEND_VERSION=""; require_backend_version node0 z p; echo REACHED'; then fail "run continued without a backend version"; fi
if grep -q REACHED "$OUT"; then fail "stanctl up would start unpinned"; fi
grep -q "No Instana backend version is selected for node0" "$OUT" || fail "no explanation"
grep -q "HOW TO RESOLVE" "$OUT" || fail "no HOW TO RESOLVE box"
grep -q "./install.sh --resume" "$OUT" || fail "no way to continue"
in_installer 'INSTALL_MODE=air-gapped; BACKEND_VERSION=""; require_backend_version node0 z p' || fail "air-gapped must not need a version flag"
grep -q 'BACKEND_VERSION=$(get_state backend_version)' "$SRC/multinode-resume.sh" || fail "three-node resume does not restore the backend version"
echo "PASS: stanctl up is never started without an exact backend version"

# 5. UFW: connect port plus every port sshd listens on (NAT / port forward).
mkdir -p "$TEST_DIR/fake"
printf '#!/usr/bin/env bash\nprintf "port 22\\nport 2200\\naddressfamily any\\n"\n' > "$TEST_DIR/fake/sshd"
printf '#!/usr/bin/env bash\necho "LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\\"sshd\\",pid=1,fd=3))"\necho "LISTEN 0 128 [::]:22 [::]:* users:((\\"sshd\\",pid=1,fd=4))"\necho "LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:((\\"nginx\\",pid=2,fd=6))"\n' > "$TEST_DIR/fake/ss"
printf '#!/usr/bin/env bash\necho "ufw $*" >> "%s/ufw.log"\n' "$TEST_DIR" > "$TEST_DIR/fake/ufw"
chmod +x "$TEST_DIR/fake"/*
in_installer 'provider_ssh_port() { echo 2222; }; ufw_allow_ssh_cmd' || fail "ufw_allow_ssh_cmd failed"
PATH="$TEST_DIR/fake:$PATH" bash -c "$(cat "$OUT")" > /dev/null
diff -u - "$TEST_DIR/ufw.log" <<'EXPECTED' || fail "UFW SSH ports"
ufw allow 22/tcp
ufw allow 2200/tcp
ufw allow 2222/tcp
EXPECTED
grep -q 'ALL OTHER incoming connections are blocked' "$SRC/providers/ssh.sh" || fail "the host plan does not say other inbound traffic is blocked"
echo "PASS: UFW opens the connect port and every sshd port; the plan says the rest is blocked"

echo "All security-fix tests passed."
