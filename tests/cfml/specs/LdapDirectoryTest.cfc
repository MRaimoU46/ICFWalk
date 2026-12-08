/**
 * LdapDirectory, the real LDAPS client, against the local test directory (tools/runtime/ldap-up.sh,
 * entries in tests/fixtures/ldap/directory.ldif). Skipped, with the reason, when that directory is
 * not running or the engine was not started with its trust store
 * (ICFWALK_JAVA_OPTS="$(cat .runtime/ldap/java-opts)").
 *
 * Proved here, on the wire: the service account's subtree search under the staff base; a DN with
 * a comma and parentheses binds as returned; students, computer accounts and other OUs are outside
 * the search; "*" and parentheses in a typed name match nothing; a duplicated employeeID is
 * counted; and the transport refuses an untrusted certificate, a certificate for another host
 * name, a wrong service password, a wrong base, and a server that never answers (bounded by the
 * timeout).
 */
component extends="icfwalktests.BaseSpec" output="false" {

	public string function skipReason() {
		var settings = directorySettings();
		if (structIsEmpty(settings)) return "the local test directory is not configured, or .runtime/ldap.env is not readable by the engine (run tools/runtime/ldap-up.sh)";
		try {
			var socket = createObject("java", "java.net.Socket").init();
			socket.connect(createObject("java", "java.net.InetSocketAddress").init("127.0.0.1", javaCast("int", settings.ICFWALK_TEST_LDAP_PORT)), javaCast("int", 2000));
			socket.close();
		} catch (any e) {
			return "the local test directory is not listening on port " & settings.ICFWALK_TEST_LDAP_PORT & " (run tools/runtime/ldap-up.sh)";
		}
		try {
			directory().lookup("patwalker");
		} catch (ICFWalk.Directory e) {
			return "the engine does not trust the test directory's certificate (start it with ICFWALK_JAVA_OPTS from .runtime/ldap/java-opts): " & e.errorcode;
		}
		return "";
	}

	public void function beforeAll() {
		variables.settings = directorySettings();
		variables.password = variables.settings.ICFWALK_TEST_LDAP_USER_PASSWORD;
	}

	/** The values tools/runtime/ldap-up.sh wrote, or {} when it has not run. */
	private struct function directorySettings() {
		var path = variables.c.repoRoot & ".runtime/ldap.env";
		if (!fileExists(path)) return {};
		var text = "";
		try {
			text = fileRead(path, "utf-8");
		} catch (any e) {
			return {}; // not readable by the engine's user: reported as not configured
		}
		var values = new icfwalk.config.ConfigLoader(variables.c.repoRoot).parseEnvText(text);
		for (var key in ["ICFWALK_TEST_LDAP_HOST", "ICFWALK_TEST_LDAP_PORT", "ICFWALK_TEST_LDAP_BASE_DN", "ICFWALK_TEST_LDAP_BIND_DN", "ICFWALK_TEST_LDAP_BIND_PASSWORD", "ICFWALK_TEST_LDAP_USER_PASSWORD"]) {
			if (!structKeyExists(values, key) || !len(values[key])) return {};
		}
		return values;
	}

	private struct function config(struct overrides = {}) {
		var s = structIsEmpty(variables) || !structKeyExists(variables, "settings") ? directorySettings() : variables.settings;
		var cfg = duplicate(variables.c.config);
		cfg["ssoMode"] = "ldap";
		cfg["ldapHosts"] = [s.ICFWALK_TEST_LDAP_HOST];
		cfg["ldapPort"] = val(s.ICFWALK_TEST_LDAP_PORT);
		cfg["ldapBaseDn"] = s.ICFWALK_TEST_LDAP_BASE_DN;
		cfg["ldapBindDn"] = s.ICFWALK_TEST_LDAP_BIND_DN;
		cfg["ldapBindPassword"] = s.ICFWALK_TEST_LDAP_BIND_PASSWORD;
		cfg["ldapLoginAttribute"] = "sAMAccountName";
		cfg["ldapSubjectAttribute"] = "employeeID";
		cfg["ldapNameAttribute"] = "displayName";
		cfg["ldapEmailAttribute"] = "mail";
		cfg["ldapUserFilter"] = "(&(objectCategory=person)(objectClass=user))";
		cfg["ldapTimeoutSeconds"] = 3;
		cfg["signInMaxFailures"] = 4;
		cfg["signInWindowMinutes"] = 15;
		for (var k in structKeyArray(arguments.overrides)) cfg[k] = arguments.overrides[k];
		return cfg;
	}

	private any function directory(struct overrides = {}) {
		return new icfwalk.identity.LdapDirectory(config(arguments.overrides), variables.c.logger);
	}

	// ---- lookup ------------------------------------------------------------------------------------

	public void function testAStaffAccountIsFoundWithItsAttributes() {
		var found = directory().lookup("patwalker");
		assertTrue(found.found);
		assertExactTextEquals("CN=Pat Walker,OU=Staff,OU=Users,DC=icfwalk,DC=test", found.dn);
		assertExactTextEquals("ldapfx-910001", found.subject);
		assertExactTextEquals("Pat Walker", found.displayName);
		assertExactTextEquals("pat.walker@icfwalk.test", found.email);
		assertFalse(found.disabled);
		assertEquals(1, found.subjectMatches);
		assertTrue(directory().lookup("PATWALKER").found, "the directory compares names without case");
	}

	public void function testTheSearchIsASubtreeOfTheStaffBaseOnly() {
		var nested = directory().lookup("kimnested");
		assertTrue(nested.found, "an account in an OU under the base");
		assertContains("OU=Elementary,OU=Staff", nested.dn);
		var student = directory().lookup("samstudent");
		assertFalse(student.found, "a student is outside the staff base");
		assertFalse(student.ambiguous);
		assertFalse(directory().lookup("walkcart01").found, "a computer account is not a person");
		assertFalse(directory().lookup("svc-icfwalk-read").found, "the service account is outside the base");
	}

	public void function testTypedFilterCharactersMatchNothing() {
		for (var typed in ["*", "pat*", "*walker", "patwalker)(sAMAccountName=*", "*)(employeeID=*", "\2a", "(patwalker)"]) {
			var answer = directory().lookup(typed);
			assertFalse(answer.found, "[" & typed & "] found an entry");
			assertFalse(answer.ambiguous, "[" & typed & "] widened the search");
		}
	}

	public void function testTheAttributesSignInChecksAreRead() {
		var dup = directory().lookup("daleduplicate");
		assertEquals(2, dup.subjectMatches, "two staff accounts share the employeeID");
		var noid = directory().lookup("leenoid");
		assertExactTextEquals("", noid.subject);
		assertEquals(0, noid.subjectMatches);
		assertTrue(directory().lookup("danadisabled").disabled, "userAccountControl 514 has ACCOUNTDISABLE");
		var plain = directory().lookup("nodisplay");
		assertExactTextEquals("", plain.displayName);
		assertExactTextEquals("Nodisplay Person", plain.commonName);
	}

	// ---- passwords ---------------------------------------------------------------------------------

	public void function testOnlyTheRightPasswordBinds() {
		var d = directory();
		var pat = d.lookup("patwalker");
		assertTrue(d.verifyPassword(pat.dn, variables.password).valid);
		var wrong = d.verifyPassword(pat.dn, variables.password & "x");
		assertFalse(wrong.valid);
		assertExactTextEquals("invalid_credentials", wrong.reason);
		assertFalse(d.verifyPassword(pat.dn, "").valid, "an empty password is never sent");
		var jo = d.lookup("josmith");
		assertContains("Smith\, Jo (Elementary)", jo.dn);
		assertTrue(d.verifyPassword(jo.dn, variables.password).valid, "a DN with a comma and parentheses binds as the search returned it");
	}

	public void function testTheAdapterSignsInEndToEnd() {
		var throttle = new icfwalk.identity.SignInThrottle(4, 900);
		var provider = new icfwalk.identity.LdapIdentityProvider(config(), variables.c.logger, new icfwalk.identity.LdapDirectory(config(), variables.c.logger), throttle);
		var pat = provider.authenticatePassword("ADMIN\patwalker", variables.password);
		assertExactTextEquals("ok", pat.outcome);
		assertExactTextEquals("ldapfx-910001", pat.subject);
		assertExactTextEquals("Pat Walker", pat.displayName);
		assertExactTextEquals("Jo Smith", provider.authenticatePassword("josmith", variables.password).displayName);
		assertExactTextEquals("invalid", provider.authenticatePassword("patwalker", "wrong").outcome);
		assertExactTextEquals("invalid", provider.authenticatePassword("samstudent", variables.password).outcome, "a student never signs in");
		assertExactTextEquals("subject_not_unique", provider.authenticatePassword("drewduplicate", variables.password).reason);
		assertExactTextEquals("subject_missing", provider.authenticatePassword("leenoid", variables.password).reason);
		assertExactTextEquals("account_disabled", provider.authenticatePassword("danadisabled", variables.password).reason);
	}

	// ---- transport ---------------------------------------------------------------------------------

	public void function testAnUntrustedCertificateIsRefused() {
		var untrusted = directory({ "ldapPort": val(variables.settings.ICFWALK_TEST_LDAP_UNTRUSTED_PORT) });
		assertThrows(function() { untrusted.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
	}

	public void function testACertificateForAnotherHostNameIsRefused() {
		// The test certificate names "localhost" only, so the same server reached as 127.0.0.1 does
		// not prove its identity: the JDK's endpoint identification refuses it.
		var byAddress = directory({ "ldapHosts": ["127.0.0.1"] });
		assertThrows(function() { byAddress.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
	}

	public void function testTheNextServerIsTriedWhenTheFirstDoesNotAnswer() {
		// 127.0.0.2 is loopback too, but the test directory listens on 127.0.0.1 only, so the first
		// server refuses the connection and the client moves on to the second, in the order listed.
		var failover = directory({ "ldapHosts": ["127.0.0.2", "localhost"] });
		assertTrue(failover.lookup("patwalker").found, "the second server answered");
		var none = directory({ "ldapHosts": ["127.0.0.2"] });
		assertThrows(function() { none.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
	}

	public void function testAWrongServicePasswordOrBaseIsUnavailable() {
		var wrongPassword = directory({ "ldapBindPassword": "not the password" });
		assertThrows(function() { wrongPassword.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
		var noPassword = directory({ "ldapBindPassword": "" });
		assertThrows(function() { noPassword.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
		var wrongBase = directory({ "ldapBaseDn": "OU=Nowhere,DC=icfwalk,DC=test" });
		assertThrows(function() { wrongBase.lookup("patwalker"); }, "ICFWalk.Directory", "search_failed");
	}

	public void function testAServerThatNeverAnswersCostsOnlyTheTimeout() {
		// A listening socket that never reads: the TCP connection opens, the TLS handshake gets no
		// answer, and the read timeout (2 seconds here) ends the attempt.
		var silent = createObject("java", "java.net.ServerSocket").init(javaCast("int", 0), javaCast("int", 5), createObject("java", "java.net.InetAddress").getByName("127.0.0.1"));
		try {
			var d = directory({ "ldapPort": silent.getLocalPort(), "ldapTimeoutSeconds": 2 });
			var started = getTickCount();
			assertThrows(function() { d.lookup("patwalker"); }, "ICFWalk.Directory", "service_bind_failed");
			var elapsed = getTickCount() - started;
			assertTrue(elapsed >= 1500, "the attempt waited for the timeout (" & elapsed & " ms)");
			assertTrue(elapsed < 10000, "the attempt ended at the timeout, not later (" & elapsed & " ms)");
		} finally {
			silent.close();
		}
	}

}
