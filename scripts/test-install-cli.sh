#!/bin/sh
# Offline checks for the macOS/Linux CLI installer using a mocked curl.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/install.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/duet-cli-install-test-XXXXXX")"
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT INT TERM

fail() {
  printf '[test-install-cli] FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf '[test-install-cli] PASS: %s\n' "$*"
}

command -v python3 >/dev/null 2>&1 || fail "python3 is required to build mock release metadata"
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  fail "sha256sum or shasum is required to verify the mock binary"
fi

sh -n "$INSTALLER" || fail "sh -n install.sh failed"
bash -n "$INSTALLER" || fail "bash -n install.sh failed"
pass "sh -n and bash -n syntax checks"

STUB_DIR="$TMP_ROOT/stub"
WORK_DIR="$TMP_ROOT/work"
HOME_DIR="$TMP_ROOT/home"
MOCK_BIN_DIR="$TMP_ROOT/mock-bin"
PAYLOAD="$TMP_ROOT/duet-bun-linux-x64"
MANIFEST="$TMP_ROOT/versions.json"
CURL_LOG="$TMP_ROOT/curl.log"
mkdir -p "$STUB_DIR" "$WORK_DIR" "$HOME_DIR" "$MOCK_BIN_DIR"

cat > "$PAYLOAD" <<'EOF'
#!/bin/sh
case "${1:-}" in
  --version) printf 'duet test 1.2.3\n' ;;
  --help) printf 'Duet test binary\n' ;;
  *) exit 0 ;;
esac
EOF
chmod 0755 "$PAYLOAD"

if command -v sha256sum >/dev/null 2>&1; then
  PAYLOAD_SHA="$(sha256sum "$PAYLOAD" | awk '{print $1}')"
else
  PAYLOAD_SHA="$(shasum -a 256 "$PAYLOAD" | awk '{print $1}')"
fi

cat > "$MANIFEST" <<EOF
{"assets":{"linux-x64":{"file":"duet-bun-linux-x64","sha256":"$PAYLOAD_SHA"}}}
EOF

cat > "$STUB_DIR/curl" <<'EOF'
#!/bin/sh
out=""
url=""
https_only="0"
redirect_https_only="0"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --proto) shift; [ "${1:-}" = "=https" ] && https_only="1" ;;
    --proto-redir) shift; [ "${1:-}" = "=https" ] && redirect_https_only="1" ;;
    -o) shift; out="${1:-}" ;;
    https://*) url="$1" ;;
  esac
  shift
done

printf '%s %s %s\n' "$https_only" "$redirect_https_only" "$url" >> "$MOCK_CURL_LOG"
if [ "${MOCK_MODE:-}" = "fail-latest" ]; then
  exit 7
fi
if [ "${MOCK_MODE:-}" = "foreign-latest" ]; then
  printf 'https://github.com/other-org/other-repo/releases/tag/duet-v9.9.9'
  exit 0
fi
case "$url" in
  */versions.json) cp "$MOCK_MANIFEST" "$out" ;;
  */duet-bun-linux-x64) cp "$MOCK_PAYLOAD" "$out" ;;
  *) [ -z "$out" ] || printf 'unexpected request\n' > "$out" ;;
esac
printf '200'
EOF
chmod 0755 "$STUB_DIR/curl"

run_installer() {
  env -i \
    HOME="$HOME_DIR" \
    PATH="$STUB_DIR:$PATH" \
    SHELL="/bin/bash" \
    TMPDIR="$WORK_DIR" \
    DUET_BIN_DIR="$MOCK_BIN_DIR" \
    MOCK_CURL_LOG="$CURL_LOG" \
    MOCK_MANIFEST="$MANIFEST" \
    MOCK_PAYLOAD="$PAYLOAD" \
    MOCK_MODE="${MOCK_MODE:-}" \
    "$@" /bin/sh "$INSTALLER"
}

# A valid mock release installs the executable and compatibility aliases.
: > "$CURL_LOG"
run_installer DUET_VERSION=duet-v1.2.3 > "$TMP_ROOT/success.log" 2>&1 || fail "valid mock release did not install"
[ -x "$MOCK_BIN_DIR/duet" ] || fail "duet executable was not installed"
[ "$(readlink "$MOCK_BIN_DIR/fable")" = "duet" ] || fail "fable compatibility alias is missing"
[ "$(readlink "$MOCK_BIN_DIR/tera")" = "duet" ] || fail "tera compatibility alias is missing"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "2" ] || fail "expected manifest and binary downloads"
if ! awk '$1 != "1" || $2 != "1" { bad=1 } END { exit bad }' "$CURL_LOG"; then
  fail "installer did not require HTTPS for requests and redirects"
fi
pass "mocked release installs binary and aliases over HTTPS-only curl"

# A manifest cannot make the installer download a path outside its temp dir.
cat > "$MANIFEST" <<'EOF'
{"assets":{"linux-x64":{"file":"../outside","sha256":"0000000000000000000000000000000000000000000000000000000000000000"}}}
EOF
: > "$CURL_LOG"
if run_installer DUET_VERSION=duet-v1.2.3 > "$TMP_ROOT/traversal.log" 2>&1; then
  fail "path traversal manifest unexpectedly installed"
fi
grep -Fq 'invalid file name' "$TMP_ROOT/traversal.log" || fail "path traversal was not rejected clearly"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "1" ] || fail "binary download was attempted for an invalid filename"
pass "manifest path traversal is rejected before binary download"

# Leading-dash filenames must also be rejected before binary download.
cat > "$MANIFEST" <<'EOF'
{"assets":{"linux-x64":{"file":"-bad-file","sha256":"0000000000000000000000000000000000000000000000000000000000000000"}}}
EOF
: > "$CURL_LOG"
if run_installer DUET_VERSION=duet-v1.2.3 > "$TMP_ROOT/dashfile.log" 2>&1; then
  fail "leading-dash filename unexpectedly installed"
fi
grep -Fq 'invalid file name' "$TMP_ROOT/dashfile.log" || fail "leading-dash filename was not rejected clearly"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "1" ] || fail "binary download was attempted for a leading-dash filename"
pass "leading-dash manifest filename is rejected before binary download"

# Malformed SHA-256 digests in the manifest are rejected before binary download.
cat > "$MANIFEST" <<'EOF'
{"assets":{"linux-x64":{"file":"duet-bun-linux-x64","sha256":"not-a-sha256"}}}
EOF
: > "$CURL_LOG"
if run_installer DUET_VERSION=duet-v1.2.3 > "$TMP_ROOT/badsha.log" 2>&1; then
  fail "malformed sha256 unexpectedly proceeded"
fi
grep -Fq 'invalid SHA-256 checksum' "$TMP_ROOT/badsha.log" || fail "malformed sha256 was not rejected clearly"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "1" ] || fail "binary download was attempted for a malformed sha256"
pass "malformed manifest SHA-256 is rejected before binary download"

# Checksum mismatch fails closed and installs nothing.
MISMATCH_BIN_DIR="$TMP_ROOT/mismatch-bin"
mkdir -p "$MISMATCH_BIN_DIR"
cat > "$MANIFEST" <<'EOF'
{"assets":{"linux-x64":{"file":"duet-bun-linux-x64","sha256":"0000000000000000000000000000000000000000000000000000000000000000"}}}
EOF
: > "$CURL_LOG"
if run_installer DUET_BIN_DIR="$MISMATCH_BIN_DIR" DUET_VERSION=duet-v1.2.3 > "$TMP_ROOT/mismatch.log" 2>&1; then
  fail "checksum mismatch unexpectedly installed"
fi
grep -Fq 'could not be verified. Nothing was installed' "$TMP_ROOT/mismatch.log" || fail "checksum mismatch did not fail closed clearly"
[ ! -e "$MISMATCH_BIN_DIR/duet" ] || fail "checksum mismatch still installed duet binary"
pass "SHA-256 mismatch fails closed without installing"

# Invalid tags (path traversal, dot segments, leading dash) must not hit the network.
for bad_tag in "../outside" ".." "-bad"; do
  : > "$CURL_LOG"
  if run_installer DUET_VERSION="$bad_tag" > "$TMP_ROOT/tag.log" 2>&1; then
    fail "invalid release tag '$bad_tag' unexpectedly proceeded"
  fi
  grep -Fq 'DUET_VERSION must be a release tag' "$TMP_ROOT/tag.log" || fail "invalid release tag '$bad_tag' was not rejected clearly"
  [ ! -s "$CURL_LOG" ] || fail "network request was made for invalid release tag '$bad_tag'"
done
pass "invalid release tags (traversal, dot-segment, leading dash) are rejected before network access"

# A failed latest lookup must not silently choose an older hard-coded release.
: > "$CURL_LOG"
MOCK_MODE="fail-latest"
if run_installer > "$TMP_ROOT/latest.log" 2>&1; then
  fail "latest-release lookup failure unexpectedly proceeded"
fi
MOCK_MODE=""
grep -Fq "couldn't determine the latest Duet release" "$TMP_ROOT/latest.log" || fail "latest lookup failure did not produce a clear message"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "1" ] || fail "installer continued after latest-release lookup failed"
pass "latest-release lookup fails closed without an old-version fallback"

# A latest-release redirect to a foreign repository must fail closed.
: > "$CURL_LOG"
MOCK_MODE="foreign-latest"
if run_installer > "$TMP_ROOT/foreign.log" 2>&1; then
  fail "foreign-repo latest redirect unexpectedly proceeded"
fi
MOCK_MODE=""
grep -Fq "couldn't determine the latest Duet release" "$TMP_ROOT/foreign.log" || fail "foreign-repo redirect did not fail closed"
[ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = "1" ] || fail "installer fetched manifest after foreign-repo redirect"
pass "latest-release redirect to a foreign repository fails closed"

printf '[test-install-cli] ALL CHECKS PASSED\n'
