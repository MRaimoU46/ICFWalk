#!/usr/bin/env bash
# Starts a throwaway LDAPS test directory for ICFWalk's LDAP sign-in (ICFWALK_SSO_MODE=ldap), for
# local verification only. It never runs in a deployment.
#
#   - downloads the UnboundID LDAP SDK from Maven Central into .runtime/jars;
#   - generates, once, random passwords (.runtime/ldap/secrets.env, git-ignored), a self-signed
#     certificate for "localhost" that the test trust store holds, and a second certificate that it
#     does not hold;
#   - builds .runtime/ldap/truststore.p12: the JVM's own CA certificates plus the test certificate
#     (the same step a deployment takes with the district's CA certificate);
#   - starts tools/runtime/ldap/TestDirectory.java on 127.0.0.1 with the entries in
#     tests/fixtures/ldap/directory.ldif, and writes .runtime/ldap.env, which the tests read.
#
# The CFML engine must trust the test certificate. Start Lucee with the trust store:
#   ICFWALK_JAVA_OPTS="$(cat .runtime/ldap/java-opts)" tools/runtime/lucee-up.sh
#
# Usage: tools/runtime/ldap-up.sh        Stop it with tools/runtime/ldap-down.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNTIME="$ROOT/.runtime"
LDAP="$RUNTIME/ldap"
JARS="$RUNTIME/jars"
mkdir -p "$LDAP" "$JARS"
PORT="${ICFWALK_TEST_LDAP_PORT:-10636}"
UNTRUSTED_PORT="${ICFWALK_TEST_LDAP_UNTRUSTED_PORT:-10637}"
SDK_VERSION="${UNBOUNDID_LDAPSDK_VERSION:-7.0.7}"
JAR="$JARS/unboundid-ldapsdk.jar"

if [ ! -s "$JAR" ]; then
  for base in "https://repo1.maven.org/maven2" "https://repo.maven.apache.org/maven2"; do
    if curl -sS -L --fail --max-time 300 -o "$JAR.part" "$base/com/unboundid/unboundid-ldapsdk/$SDK_VERSION/unboundid-ldapsdk-$SDK_VERSION.jar"; then
      mv "$JAR.part" "$JAR"; echo "Downloaded unboundid-ldapsdk-$SDK_VERSION.jar from $base"; break
    fi
    rm -f "$JAR.part"
  done
  [ -s "$JAR" ] || { echo "Could not download the UnboundID LDAP SDK" >&2; exit 1; }
fi

random() { head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
SECRETS="$LDAP/secrets.env"
if [ ! -f "$SECRETS" ]; then
  {
    printf "ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD='%s'\n" "$(random 24)"
    printf "ICFWALK_TEST_LDAP_BIND_PASSWORD='%s'\n" "$(random 24)"
    # A user password with characters a form, a JSON body and the directory must all carry unchanged.
    printf "ICFWALK_TEST_LDAP_USER_PASSWORD='%s'\n" "Pw \"$(random 16)\\#;:%&+="
  } > "$SECRETS"
  chmod 600 "$SECRETS"
fi
set -a
# shellcheck disable=SC1090
source "$SECRETS"
set +a
export ICFWALK_TEST_LDAP_BIND_DN="CN=ICFWalk Directory Reader,OU=Service,DC=icfwalk,DC=test"

KEYTOOL=(keytool)
make_keystore() { # make_keystore <file> <cn>
  [ -s "$1" ] && return 0
  "${KEYTOOL[@]}" -genkeypair -alias directory -keyalg RSA -keysize 2048 -validity 3650 \
    -dname "CN=$2" -ext "SAN=dns:$2" -keystore "$1" -storetype PKCS12 \
    -storepass "$ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD" -keypass "$ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD" >/dev/null 2>&1
}
make_keystore "$LDAP/directory.p12" localhost
make_keystore "$LDAP/untrusted.p12" localhost
if [ ! -s "$LDAP/truststore.p12" ]; then
  "${KEYTOOL[@]}" -exportcert -alias directory -keystore "$LDAP/directory.p12" -storetype PKCS12 \
    -storepass "$ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD" -rfc -file "$LDAP/directory.crt" >/dev/null 2>&1
  JAVA_HOME_DIR="$(java -XshowSettings:properties -version 2>&1 | awk -F'= ' '/^ *java.home =/ {print $2}')"
  "${KEYTOOL[@]}" -importkeystore -srckeystore "$JAVA_HOME_DIR/lib/security/cacerts" -srcstorepass changeit \
    -destkeystore "$LDAP/truststore.p12" -deststoretype PKCS12 -deststorepass changeit -noprompt >/dev/null 2>&1
  "${KEYTOOL[@]}" -importcert -alias icfwalk-test-directory -file "$LDAP/directory.crt" \
    -keystore "$LDAP/truststore.p12" -storetype PKCS12 -storepass changeit -noprompt >/dev/null 2>&1
fi
printf '%s' "-Djavax.net.ssl.trustStore=$LDAP/truststore.p12 -Djavax.net.ssl.trustStorePassword=changeit -Djavax.net.ssl.trustStoreType=PKCS12" > "$LDAP/java-opts"

mkdir -p "$LDAP/classes"
javac -d "$LDAP/classes" -cp "$JAR" "$ROOT/tools/runtime/ldap/TestDirectory.java" 2>&1 | grep -v "Picked up" || true

if [ -f "$LDAP/server.pid" ] && kill -0 "$(cat "$LDAP/server.pid")" 2>/dev/null; then
  echo "Test directory already running (pid $(cat "$LDAP/server.pid"))."
else
  nohup java -cp "$JAR:$LDAP/classes" TestDirectory "$ROOT/tests/fixtures/ldap/directory.ldif" "$PORT" "$UNTRUSTED_PORT" \
    "$LDAP/directory.p12" "$LDAP/untrusted.p12" "$LDAP/access.log" > "$LDAP/server.log" 2>&1 &
  echo $! > "$LDAP/server.pid"
  for i in $(seq 1 60); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then break; fi
    sleep 1
    if [ "$i" = "60" ]; then echo "The test directory did not start; see $LDAP/server.log" >&2; exit 1; fi
  done
  grep -v "Picked up" "$LDAP/server.log" || true
fi

cat > "$RUNTIME/ldap.env" <<EOF
# Written by tools/runtime/ldap-up.sh for the local test directory. Git-ignored; not a deployment file.
ICFWALK_TEST_LDAP_HOST=localhost
ICFWALK_TEST_LDAP_PORT=$PORT
ICFWALK_TEST_LDAP_UNTRUSTED_PORT=$UNTRUSTED_PORT
ICFWALK_TEST_LDAP_BASE_DN='OU=Staff,OU=Users,DC=icfwalk,DC=test'
ICFWALK_TEST_LDAP_BIND_DN='$ICFWALK_TEST_LDAP_BIND_DN'
ICFWALK_TEST_LDAP_BIND_PASSWORD='$ICFWALK_TEST_LDAP_BIND_PASSWORD'
ICFWALK_TEST_LDAP_USER_PASSWORD='$ICFWALK_TEST_LDAP_USER_PASSWORD'
EOF
# Readable by the ColdFusion container's own user (acf-up.sh mounts the repository read-only), which
# LdapDirectoryTest needs; it holds only this throwaway directory's generated passwords.
chmod 644 "$RUNTIME/ldap.env"
echo "Test directory on ldaps://localhost:$PORT; settings in $RUNTIME/ldap.env."
echo "Start the CFML engine with: ICFWALK_JAVA_OPTS=\"\$(cat $LDAP/java-opts)\""
