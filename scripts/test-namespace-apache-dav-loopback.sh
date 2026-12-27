#!/bin/bash
# Namespace qualification against the Apache mod_dav shipped with macOS.
# mod_dav omits ETag from PUT responses and reports a weak ETag for about a
# second after each write, which synthetic fixtures do not reproduce.
# Uses only a fresh loopback root; no File Provider or user vault is accessed.
set -euo pipefail
cd "$(dirname "$0")/.."
runner="${CD_TEST_PREBUILT_RUNNER:-$PWD/.build/out/Products/Debug/CloudDriveTestsRunner}"
[[ -x "$runner" ]] || { echo "Missing Debug runner: $runner" >&2; exit 2; }
fixture="$(mktemp -d /private/tmp/cd-namespace-apache.XXXXXX)"
mkdir "$fixture/webdav" "$fixture/shared"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
htpasswd -bc "$fixture/users" fixture fixturepass 2>/dev/null
{
  echo "ServerRoot /usr"
  echo "ServerName localhost"
  echo "Listen 127.0.0.1:$port"
  echo "PidFile $fixture/httpd.pid"
  echo "ErrorLog $fixture/error.log"
  for module in mpm_prefork unixd authn_core authn_file authz_core authz_user auth_basic log_config dav dav_fs; do
    echo "LoadModule ${module}_module libexec/apache2/mod_${module}.so"
  done
  echo "LogFormat \"%t %m %U %>s\" fixture"
  echo "CustomLog $fixture/access.log fixture"
  echo "DavLockDB $fixture/lock"
  echo "DocumentRoot $fixture/webdav"
  echo "<Directory $fixture/webdav>"
  echo "  Dav On"
  echo "  AuthType Basic"
  echo "  AuthName fixture"
  echo "  AuthUserFile $fixture/users"
  echo "  Require valid-user"
  echo "</Directory>"
} >"$fixture/httpd.conf"
# httpd signals its whole process group on shutdown, so give it its own.
set -m
/usr/sbin/httpd -f "$fixture/httpd.conf" -DFOREGROUND >"$fixture/server.log" 2>&1 &
server=$!
set +m
finish() {
  rc=$?
  trap - EXIT
  kill "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  if [[ "$rc" = 0 ]]; then rm -rf "$fixture"; else echo "Failure evidence retained: $fixture" >&2; fi
  exit "$rc"
}
trap finish EXIT
ready=0
for _ in {1..40}; do
  if curl -sS --max-time 1 -o /dev/null -u fixture:fixturepass "http://127.0.0.1:$port/" 2>/dev/null; then ready=1; break; fi
  sleep 0.1
done
[[ "$ready" = 1 ]] || { cat "$fixture/server.log" "$fixture/error.log" >&2; exit 1; }
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$fixture/shared"
export CD_TEST_WEBDAV_PORT="$port"
unset CD_TEST_FINDER_NAMESPACE_ONLY CD_TEST_VAULT_TRASH_ONLY CD_TEST_DIRECTORY_MOVE_ONLY
case "${1:-finder}" in
  finder) export CD_TEST_FINDER_NAMESPACE_ONLY=1 ;;
  trash) export CD_TEST_VAULT_TRASH_ONLY=1 ;;
  move) export CD_TEST_DIRECTORY_MOVE_ONLY=1 ;;
  *) echo "Usage: $0 [finder|trash|move]" >&2; exit 2 ;;
esac
export CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1
unset CD_TEST_S3_PORT CD_TEST_FTP_PORT CD_TEST_FTPS_PORT CD_TEST_SMB_PORT CD_TEST_NFS_PORT
"$runner" --standard-protocol-probe 2>&1 | tee "$fixture/qualification.log"
