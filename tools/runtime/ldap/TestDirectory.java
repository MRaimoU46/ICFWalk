/*
 * A throwaway LDAPS directory for verifying ICFWalk's LDAP sign-in (ICFWALK_SSO_MODE=ldap) on a
 * developer machine. It is not part of the application and never runs in a deployment.
 *
 * It behaves like the pieces of Active Directory the sign-in relies on:
 *   - LDAPS only (no plain listener), with the certificate from a PKCS12 key store;
 *   - anonymous searches are refused, so the application has to bind its service account first;
 *   - entries carry the AD attribute names the application reads (sAMAccountName, employeeID,
 *     displayName, mail, userAccountControl) without an AD schema (schema checking is off).
 *
 * A second LDAPS listener presents a different certificate that the application's trust store does
 * not hold, so the tests can prove an untrusted directory is refused.
 *
 * Passwords never come from the repository: the launcher (tools/runtime/ldap-up.sh) generates them
 * for each run and passes them in the environment. Every user entry gets the user password, and the
 * service account gets its own.
 *
 * Usage: java -cp <unboundid-ldapsdk.jar>:<classes> TestDirectory <ldif> <port> <untrustedPort>
 *            <keystore.p12> <untrustedKeystore.p12> <accessLog>
 * Environment: ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD, ICFWALK_TEST_LDAP_BIND_DN,
 *              ICFWALK_TEST_LDAP_BIND_PASSWORD, ICFWALK_TEST_LDAP_USER_PASSWORD
 */
import com.unboundid.ldap.listener.InMemoryDirectoryServer;
import com.unboundid.ldap.listener.InMemoryDirectoryServerConfig;
import com.unboundid.ldap.listener.InMemoryListenerConfig;
import com.unboundid.ldap.sdk.Entry;
import com.unboundid.ldap.sdk.OperationType;
import com.unboundid.ldif.LDIFReader;
import com.unboundid.util.ssl.KeyStoreKeyManager;
import com.unboundid.util.ssl.SSLUtil;

import java.io.File;
import java.net.InetAddress;
import java.util.logging.FileHandler;
import java.util.logging.SimpleFormatter;

public final class TestDirectory {

    private TestDirectory() {}

    public static void main(String[] args) throws Exception {
        if (args.length != 6) {
            System.err.println("usage: TestDirectory <ldif> <port> <untrustedPort> <keystore.p12> <untrustedKeystore.p12> <accessLog>");
            System.exit(2);
        }
        String ldif = args[0];
        int port = Integer.parseInt(args[1]);
        int untrustedPort = Integer.parseInt(args[2]);
        String keystore = args[3];
        String untrustedKeystore = args[4];
        String accessLog = args[5];
        char[] keystorePassword = required("ICFWALK_TEST_LDAP_KEYSTORE_PASSWORD").toCharArray();
        String bindDn = required("ICFWALK_TEST_LDAP_BIND_DN");
        String bindPassword = required("ICFWALK_TEST_LDAP_BIND_PASSWORD");
        String userPassword = required("ICFWALK_TEST_LDAP_USER_PASSWORD");

        InMemoryDirectoryServerConfig config = new InMemoryDirectoryServerConfig("DC=icfwalk,DC=test");
        config.setSchema(null);
        config.setAuthenticationRequiredOperationTypes(OperationType.SEARCH, OperationType.COMPARE);
        InetAddress loopback = InetAddress.getByName("127.0.0.1");
        SSLUtil trusted = new SSLUtil(new KeyStoreKeyManager(new File(keystore), keystorePassword, "PKCS12", "directory"), null);
        SSLUtil untrusted = new SSLUtil(new KeyStoreKeyManager(new File(untrustedKeystore), keystorePassword, "PKCS12", "directory"), null);
        config.setListenerConfigs(
            InMemoryListenerConfig.createLDAPSConfig("LDAPS", loopback, port, trusted.createSSLServerSocketFactory(), null),
            InMemoryListenerConfig.createLDAPSConfig("LDAPS-UNTRUSTED", loopback, untrustedPort, untrusted.createSSLServerSocketFactory(), null));
        FileHandler log = new FileHandler(accessLog, true);
        log.setFormatter(new SimpleFormatter());
        config.setAccessLogHandler(log);

        InMemoryDirectoryServer server = new InMemoryDirectoryServer(config);
        int users = 0;
        try (LDIFReader reader = new LDIFReader(ldif)) {
            Entry entry;
            while ((entry = reader.readEntry()) != null) {
                if (entry.hasObjectClass("user")) {
                    boolean service = entry.getDN().equalsIgnoreCase(bindDn);
                    entry.setAttribute("userPassword", service ? bindPassword : userPassword);
                    if (!service) users++;
                }
                server.add(entry);
            }
        }
        server.startListening();
        System.out.println("Test directory listening on 127.0.0.1:" + port + " (LDAPS) and :" + untrustedPort
            + " (LDAPS, untrusted certificate) with " + users + " user entries.");
        Thread.currentThread().join();
    }

    private static String required(String name) {
        String value = System.getenv(name);
        if (value == null || value.isEmpty()) {
            System.err.println(name + " is not set.");
            System.exit(2);
        }
        return value;
    }
}
