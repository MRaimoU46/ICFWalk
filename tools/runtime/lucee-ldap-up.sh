#!/usr/bin/env bash
# Starts the application on Lucee in LDAP sign-in mode (ICFWALK_SSO_MODE=ldap) against the local test
# directory, for local verification of LDAP sign-in. Run tools/runtime/ldap-up.sh first.
#
# Everything else comes from <repo>/.env as usual; the variables exported here win over it for this
# process only, so .env keeps its development settings for the regular runs. The JVM trusts the test
# directory's certificate through .runtime/ldap/truststore.p12 (the JVM's own CA certificates plus
# the test one), the same step a deployment takes with the district's CA certificate.
#
# Then: npm run test:ldap        (tests/node/ldap-sign-in.test.mjs and browser-sign-in.test.mjs)
# Back to development mode: tools/runtime/lucee-down.sh && tools/runtime/lucee-up.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LDAP_ENV="$ROOT/.runtime/ldap.env"
[ -f "$LDAP_ENV" ] || { echo "Run tools/runtime/ldap-up.sh first ($LDAP_ENV is missing)." >&2; exit 1; }
set -a
# shellcheck disable=SC1090
source "$LDAP_ENV"
set +a
export ICFWALK_SSO_MODE=ldap
export ICFWALK_LDAP_HOST="$ICFWALK_TEST_LDAP_HOST"
export ICFWALK_LDAP_PORT="$ICFWALK_TEST_LDAP_PORT"
export ICFWALK_LDAP_BASE_DN="$ICFWALK_TEST_LDAP_BASE_DN"
export ICFWALK_LDAP_BIND_DN="$ICFWALK_TEST_LDAP_BIND_DN"
export ICFWALK_LDAP_BIND_PASSWORD="$ICFWALK_TEST_LDAP_BIND_PASSWORD"
export ICFWALK_LDAP_TIMEOUT_SECONDS="${ICFWALK_LDAP_TIMEOUT_SECONDS:-5}"
ICFWALK_JAVA_OPTS="$(cat "$ROOT/.runtime/ldap/java-opts")"
export ICFWALK_JAVA_OPTS
"$ROOT/tools/runtime/lucee-down.sh" >/dev/null 2>&1 || true
exec "$ROOT/tools/runtime/lucee-up.sh"
