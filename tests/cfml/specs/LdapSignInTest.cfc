/**
 * LDAP sign-in (ICFWALK_SSO_MODE=ldap) without a directory: configuration rules, filter escaping,
 * username normalization, the per-username throttle, the adapter's outcomes over a FakeDirectory
 * that records every call, AuthenticationService.signInWithPassword against the database, and the
 * routes the router registers in each mode. LdapDirectoryTest runs the real client against the
 * local LDAPS test directory; tests/node/ldap-sign-in.test.mjs drives the running application.
 */
component extends="icfwalktests.BaseSpec" output="false" {

	public void function beforeAll() {
		variables.tag = "ldapspec-" & lCase(left(replace(createUUID(), "-", "", "all"), 8));
		variables.right = "right password";
	}

	public void function afterAll() {
		if (!schemaPresent()) return;
		var like = { "value": variables.tag & "-%", "cfsqltype": "cf_sql_nvarchar" };
		variables.c.db.run("DELETE e FROM [icf].[audit_event] e JOIN [icf].[app_user] u ON u.user_id = e.actor_user_id OR (e.entity_type = N'USER' AND e.entity_id = u.user_id) WHERE u.identity_subject LIKE :like", { "like": like });
		variables.c.db.run("DELETE FROM [icf].[app_user] WHERE identity_subject LIKE :like", { "like": like });
	}

	private struct function ldapConfig(struct overrides = {}) {
		var cfg = duplicate(variables.c.config);
		cfg["ssoMode"] = "ldap";
		cfg["ldapHosts"] = ["localhost"];
		cfg["ldapPort"] = 10699;
		cfg["ldapBaseDn"] = "OU=Staff,DC=fake,DC=test";
		cfg["ldapBindDn"] = "CN=Reader,OU=Service,DC=fake,DC=test";
		cfg["ldapBindPassword"] = "unused";
		cfg["ldapLoginAttribute"] = "sAMAccountName";
		cfg["ldapSubjectAttribute"] = "employeeID";
		cfg["ldapNameAttribute"] = "displayName";
		cfg["ldapEmailAttribute"] = "mail";
		cfg["ldapUserFilter"] = "(&(objectCategory=person)(objectClass=user))";
		cfg["ldapTimeoutSeconds"] = 2;
		cfg["signInMaxFailures"] = 3;
		cfg["signInWindowMinutes"] = 15;
		cfg["autoProvisionUsers"] = true;
		for (var k in structKeyArray(arguments.overrides)) cfg[k] = arguments.overrides[k];
		return cfg;
	}

	private any function fakeDirectory() {
		return createObject("component", "icfwalktests.support.FakeDirectory").init()
			.account("patwalker", { "subject": variables.tag & "-1001", "displayName": "Pat Walker", "email": "pat@fake.test" })
			.account("leenoid", { "displayName": "Lee Noid" })
			.account("daleduplicate", { "subject": variables.tag & "-1099", "subjectMatches": 2 })
			.account("danadisabled", { "subject": variables.tag & "-1005", "disabled": true })
			.account("controlid", { "subject": variables.tag & "-10" & chr(9) & "06" })
			.account("cnonly", { "subject": variables.tag & "-1007", "commonName": "Common Name Only", "email": "not an email" })
			.account("bare", { "subject": variables.tag & "-1008" })
			.account("expiredpw", { "subject": variables.tag & "-1010", "rightPasswordCode": "532" })
			.account("mustchange", { "subject": variables.tag & "-1011", "rightPasswordCode": "773" })
			.account("addisabled", { "subject": variables.tag & "-1012", "rightPasswordCode": "533" })
			.account("adexpired", { "subject": variables.tag & "-1013", "rightPasswordCode": "701" })
			.account("adlocked", { "subject": variables.tag & "-1014", "rightPasswordCode": "775" });
	}

	private struct function harness(struct configOverrides = {}) {
		var cfg = ldapConfig(arguments.configOverrides);
		var clock = createObject("component", "icfwalktests.support.ManualClock").init();
		var throttle = new icfwalk.identity.SignInThrottle(cfg.signInMaxFailures, cfg.signInWindowMinutes * 60, clock);
		var directory = fakeDirectory();
		var provider = new icfwalk.identity.LdapIdentityProvider(cfg, variables.c.logger, directory, throttle);
		return { "config": cfg, "clock": clock, "throttle": throttle, "directory": directory, "provider": provider };
	}

	private any function serviceFor(required struct h) {
		return new icfwalk.identity.AuthenticationService(arguments.h.config, variables.c.logger, arguments.h.provider, variables.c.userRepository,
			variables.c.sessionService, variables.c.authorizationService, variables.c.auditRepository, variables.c.errors);
	}

	private struct function req() {
		return { "headers": {}, "remoteAddress": "127.0.0.1", "method": "POST", "path": "/api/auth/sign-in", "body": {}, "params": [], "query": {} };
	}

	private any function loader(required struct settings) {
		return createObject("component", "icfwalktests.support.StubConfigLoader").initWithValues(variables.c.repoRoot, arguments.settings);
	}

	private struct function ldapSettings(struct overrides = {}) {
		var values = {
			"ICFWALK_ENVIRONMENT": "production",
			"ICFWALK_SSO_MODE": "ldap",
			"ICFWALK_LDAP_HOST": "dc01.example.org",
			"ICFWALK_LDAP_BASE_DN": "OU=Staff,OU=People,DC=example,DC=org",
			"ICFWALK_LDAP_BIND_DN": "CN=ICFWalk Reader,OU=Service,DC=example,DC=org",
			"ICFWALK_LDAP_BIND_PASSWORD": "reader-password-value"
		};
		for (var k in structKeyArray(arguments.overrides)) values[k] = arguments.overrides[k];
		return values;
	}

	// ---- configuration ---------------------------------------------------------------------------

	public void function testLdapModeLoadsWithTheDocumentedDefaults() {
		var cfg = loader(ldapSettings()).load();
		assertExactTextEquals("ldap", cfg.ssoMode);
		assertEquals(1, arrayLen(cfg.ldapHosts));
		assertExactTextEquals("dc01.example.org", cfg.ldapHosts[1]);
		assertEquals(636, cfg.ldapPort);
		assertExactTextEquals("sAMAccountName", cfg.ldapLoginAttribute);
		assertExactTextEquals("employeeID", cfg.ldapSubjectAttribute);
		assertExactTextEquals("displayName", cfg.ldapNameAttribute);
		assertExactTextEquals("mail", cfg.ldapEmailAttribute);
		assertExactTextEquals("(&(objectCategory=person)(objectClass=user))", cfg.ldapUserFilter);
		assertEquals(10, cfg.ldapTimeoutSeconds);
		assertEquals(4, cfg.signInMaxFailures);
		assertEquals(15, cfg.signInWindowMinutes);
		var two = loader(ldapSettings({ "ICFWALK_LDAP_HOST": "dc01.example.org, dc02.example.org", "ICFWALK_LDAP_PORT": "3269" })).load();
		assertEquals(2, arrayLen(two.ldapHosts), "a failover server is listed after the first");
		assertEquals(3269, two.ldapPort);
	}

	public void function testLdapModeRefusesMissingOrUnsafeSettings() {
		for (var missing in ["ICFWALK_LDAP_HOST", "ICFWALK_LDAP_BASE_DN", "ICFWALK_LDAP_BIND_DN", "ICFWALK_LDAP_BIND_PASSWORD"]) {
			var e = assertThrows(function() { loader(ldapSettings({ "#missing#": "" })).load(); }, "ICFWalk.Configuration", "CONFIGURATION_INVALID");
			assertContains(missing, e.message);
		}
		for (var bad in [
			{ "ICFWALK_LDAP_HOST": "ldaps://dc01.example.org" },
			{ "ICFWALK_LDAP_HOST": "dc01.example.org:636" },
			{ "ICFWALK_LDAP_HOST": "a,b,c,d,e,f" },
			{ "ICFWALK_LDAP_PORT": "0" },
			{ "ICFWALK_LDAP_PORT": "70000" },
			{ "ICFWALK_LDAP_PORT": "636x" },
			{ "ICFWALK_LDAP_TIMEOUT_SECONDS": "0" },
			{ "ICFWALK_LDAP_TIMEOUT_SECONDS": "61" },
			{ "ICFWALK_SIGN_IN_MAX_FAILURES": "0" },
			{ "ICFWALK_SIGN_IN_WINDOW_MINUTES": "1441" },
			{ "ICFWALK_LDAP_SUBJECT_ATTRIBUTE": "employee ID" },
			{ "ICFWALK_LDAP_LOGIN_ATTRIBUTE": "(sAMAccountName)" },
			{ "ICFWALK_LDAP_USER_FILTER": "objectClass=user" },
			{ "ICFWALK_LDAP_USER_FILTER": "(objectClass=user))(" },
			{ "ICFWALK_LDAP_USER_FILTER": "(a=1)(b=2)" },
			{ "ICFWALK_LDAP_BASE_DN": "OU=Staff" & chr(10) & ",DC=example" }
		]) {
			assertThrows(function() { loader(ldapSettings(bad)).load(); }, "ICFWalk.Configuration", "CONFIGURATION_INVALID");
		}
	}

	public void function testLdapSettingsAreIgnoredOutsideLdapMode() {
		var cfg = loader({ "ICFWALK_ENVIRONMENT": "production", "ICFWALK_SSO_TRUSTED_PROXIES": "10.0.0.1", "ICFWALK_LDAP_PORT": "not-a-port" }).load();
		assertExactTextEquals("header", cfg.ssoMode);
		assertEquals(636, cfg.ldapPort, "an unused setting is not validated, and keeps its default");
	}

	public void function testProductionLdapModeNeedsNoProxyListAndDescribeOmitsTheBindPassword() {
		var l = loader(ldapSettings());
		var cfg = l.load();
		assertExactTextEquals("", cfg.ssoTrustedProxies, "the header allowlist is a header-mode rule");
		var described = serializeJSON(l.describe(cfg));
		assertFalse(find("reader-password-value", described) > 0, "the bind password leaked into describe()");
		assertContains("ldapBindPasswordConfigured", described);
	}

	public void function testTheFactoryBuildsTheLdapAdapterWithoutContactingTheDirectory() {
		var provider = new icfwalk.identity.IdentityProviderFactory(ldapConfig(), variables.c.logger).build();
		assertExactTextEquals("ldap", provider.name());
		assertTrue(provider.passwordSignIn());
		assertFalse(provider.perRequest(), "the session carries the identity between requests");
		assertFalse(provider.resolve(req()).authenticated, "no request authenticates on its own");
		var header = new icfwalk.identity.HeaderIdentityProvider(ldapConfig({ "ssoTrustedProxies": "10.0.0.1" }), variables.c.logger);
		assertFalse(header.passwordSignIn());
		assertExactTextEquals("unsupported", header.authenticatePassword("someone", "anything").outcome);
	}

	// ---- filter escaping and names -----------------------------------------------------------------

	public void function testFilterValuesAreEscapedPerRfc4515() {
		var dir = new icfwalk.identity.LdapDirectory(ldapConfig(), variables.c.logger);
		assertExactTextEquals("patwalker", dir.escapeFilterValue("patwalker"));
		assertExactTextEquals("\2a", dir.escapeFilterValue("*"));
		assertExactTextEquals("a\5c\2ab\28c\29d", dir.escapeFilterValue("a\*b(c)d"));
		assertExactTextEquals("\5c2a", dir.escapeFilterValue("\2a"), "an escape typed by hand is escaped again, not honored");
		assertExactTextEquals(
			"(&(&(objectCategory=person)(objectClass=user))(sAMAccountName=x\29\28employeeID=\2a))",
			dir.personFilter("sAMAccountName", "x)(employeeID=*")
		);
		assertThrows(function() { dir.escapeFilterValue("pat" & chr(1)); }, "ICFWalk.Validation", "LDAP_FILTER_VALUE_INVALID");
		assertThrows(function() { dir.escapeFilterValue("pat" & chr(10)); }, "ICFWalk.Validation", "LDAP_FILTER_VALUE_INVALID");
	}

	public void function testTypedNamesAreReducedToTheLoginName() {
		var provider = harness().provider;
		assertExactTextEquals("PatWalker", provider.normalizeUsername("  PatWalker  "));
		assertExactTextEquals("patwalker", provider.normalizeUsername("ADMIN\patwalker"));
		assertExactTextEquals("patwalker", provider.normalizeUsername("patwalker@district.example"));
		assertExactTextEquals("patwalker", provider.normalizeUsername("ADMIN\patwalker@district.example"));
		for (var bad in ["", "   ", "ADMIN\", "@district.example", repeatString("a", 65), "pat" & chr(9) & "walker"]) {
			assertExactTextEquals("", provider.normalizeUsername(bad), "[" & bad & "] is not a login name");
		}
	}

	// ---- the adapter over a recording directory ------------------------------------------------------

	public void function testABlankPasswordIsRefusedWithoutContactingTheDirectory() {
		var h = harness();
		var outcome = h.provider.authenticatePassword("patwalker", "");
		assertExactTextEquals("invalid", outcome.outcome);
		assertExactTextEquals("password_blank", outcome.reason);
		assertEquals(0, arrayLen(h.directory.calls().lookups), "no lookup was made");
		assertEquals(0, arrayLen(h.directory.calls().verifies), "no bind was attempted");
		// The client refuses it too, without connecting: this configuration points at a port nothing
		// listens on, so a connection attempt would have raised ICFWalk.Directory instead.
		var real = new icfwalk.identity.LdapDirectory(ldapConfig(), variables.c.logger);
		var check = real.verifyPassword("CN=Pat Walker,OU=Staff,DC=fake,DC=test", "");
		assertFalse(check.valid);
		assertExactTextEquals("password_blank", check.reason);
	}

	public void function testTheRightPasswordSignsInWithThePermanentId() {
		var h = harness();
		var outcome = h.provider.authenticatePassword("ADMIN\PatWalker", variables.right);
		assertExactTextEquals("ok", outcome.outcome);
		assertTrue(outcome.authenticated);
		assertExactTextEquals(variables.tag & "-1001", outcome.subject);
		assertExactTextEquals("Pat Walker", outcome.displayName);
		assertExactTextEquals("pat@fake.test", outcome.email);
		assertEquals(1, arrayLen(h.directory.calls().verifies));
		assertExactTextEquals("PatWalker", h.directory.calls().lookups[1], "the directory is asked for the name without its domain");
		var cn = h.provider.authenticatePassword("cnonly", variables.right);
		assertExactTextEquals("Common Name Only", cn.displayName, "cn stands in for an empty display name");
		assertExactTextEquals("", cn.email, "an invalid email is not kept");
		assertExactTextEquals("bare", h.provider.authenticatePassword("bare", variables.right).displayName, "then the login name");
	}

	public void function testAWrongPasswordAndAnUnknownNameGetTheSameAnswer() {
		var h = harness();
		var wrong = h.provider.authenticatePassword("patwalker", "wrong password");
		var unknown = h.provider.authenticatePassword("nobodyhere", "wrong password");
		assertExactTextEquals("invalid", wrong.outcome);
		assertExactTextEquals("invalid", unknown.outcome);
		assertExactTextEquals("invalid_credentials", wrong.reason);
		assertExactTextEquals("account_not_found", unknown.reason);
		assertExactTextEquals("52e", wrong.directoryCode);
		assertFalse(wrong.authenticated || unknown.authenticated);
		assertEquals(16, len(wrong.nameHash), "the log gets a hash of the name, not the name");
		assertFalse(findNoCase("patwalker", serializeJSON(wrong)) > 0, "the outcome never carries the typed name");
	}

	public void function testIneligibleAccountsAreRefusedOnlyAfterTheRightPassword() {
		var h = harness();
		var cases = { "leenoid": "subject_missing", "daleduplicate": "subject_not_unique", "danadisabled": "account_disabled", "controlid": "subject_invalid" };
		for (var name in structKeyArray(cases)) {
			var wrong = h.provider.authenticatePassword(name, "wrong password");
			assertExactTextEquals("invalid", wrong.outcome, name & ": a wrong password says nothing about the account");
			var right = h.provider.authenticatePassword(name, variables.right);
			assertExactTextEquals("ineligible", right.outcome, name);
			assertExactTextEquals(cases[name], right.reason, name);
			assertFalse(right.authenticated);
			assertExactTextEquals("", right.subject);
		}
	}

	public void function testActiveDirectoryCodesForTheRightPasswordAreNamedAndALockIsNot() {
		var h = harness();
		var expired = h.provider.authenticatePassword("expiredpw", variables.right);
		assertExactTextEquals("password_expired", expired.outcome);
		assertExactTextEquals("532", expired.directoryCode);
		assertExactTextEquals("password_expired", h.provider.authenticatePassword("mustchange", variables.right).outcome);
		assertExactTextEquals("account_disabled", h.provider.authenticatePassword("addisabled", variables.right).reason);
		assertExactTextEquals("account_expired", h.provider.authenticatePassword("adexpired", variables.right).reason);
		// AD says 775 whether or not the password was right, so telling it would let a guesser learn
		// that an account exists and is locked: it is the generic refusal, and it counts.
		var locked = h.provider.authenticatePassword("adlocked", variables.right);
		assertExactTextEquals("invalid", locked.outcome);
		assertEquals(1, locked.failures);
		// A right-but-unusable password clears the count rather than adding to it.
		h.provider.authenticatePassword("expiredpw", "wrong");
		h.provider.authenticatePassword("expiredpw", variables.right);
		assertEquals(1, h.provider.authenticatePassword("expiredpw", "wrong").failures);
		if (!schemaPresent()) return;
		var svc = serviceFor(harness());
		var signInRequest = req();
		var e = assertThrows(function() { svc.signInWithPassword(signInRequest, "expiredpw", variables.right); }, "ICFWalk.Forbidden", "PASSWORD_EXPIRED");
		assertContains("expired or must be changed", e.message);
	}

	public void function testADirectoryFailureIsUnavailableAndNotCounted() {
		var h = harness();
		h.directory.failWith("lookup", "service_bind_failed");
		for (var i = 1; i <= 5; i++) {
			var outcome = h.provider.authenticatePassword("patwalker", "anything");
			assertExactTextEquals("unavailable", outcome.outcome);
			assertExactTextEquals("service_bind_failed", outcome.reason);
		}
		assertEquals(0, h.throttle.size(), "an outage never counts against a person");
		var verify = harness();
		verify.directory.failWith("verify", "user_bind_failed");
		assertExactTextEquals("unavailable", verify.provider.authenticatePassword("patwalker", variables.right).outcome);
	}

	// ---- the throttle --------------------------------------------------------------------------------

	public void function testANameIsHeldAfterTheMaximumFailuresWithoutContactingTheDirectory() {
		var h = harness();
		for (var i = 1; i <= 3; i++) {
			var failed = h.provider.authenticatePassword("patwalker", "wrong " & i);
			assertExactTextEquals("invalid", failed.outcome);
			assertEquals(i, failed.failures);
		}
		var verifiesBefore = arrayLen(h.directory.calls().verifies);
		var lookupsBefore = arrayLen(h.directory.calls().lookups);
		var held = h.provider.authenticatePassword("patwalker", variables.right);
		assertExactTextEquals("throttled", held.outcome, "even the right password waits");
		assertEquals(900, held.retryAfterSeconds);
		for (var variant in ["PATWALKER", "ADMIN\patwalker", "patwalker@district.example", " patwalker "]) {
			assertExactTextEquals("throttled", h.provider.authenticatePassword(variant, variables.right).outcome, variant & " is the same name");
		}
		assertEquals(verifiesBefore, arrayLen(h.directory.calls().verifies), "no password was sent while held");
		assertEquals(lookupsBefore, arrayLen(h.directory.calls().lookups), "the directory was not asked at all while held");
		assertExactTextEquals("ok", h.provider.authenticatePassword("bare", variables.right).outcome, "other names are not held");
		h.clock.advance(600 * 1000);
		assertEquals(300, h.provider.authenticatePassword("patwalker", variables.right).retryAfterSeconds);
		h.clock.advance(300 * 1000);
		assertExactTextEquals("ok", h.provider.authenticatePassword("patwalker", variables.right).outcome, "the window has closed");
	}

	public void function testTheRightPasswordClearsTheCount() {
		var h = harness();
		h.provider.authenticatePassword("patwalker", "wrong 1");
		h.provider.authenticatePassword("patwalker", "wrong 2");
		assertExactTextEquals("ok", h.provider.authenticatePassword("patwalker", variables.right).outcome);
		assertEquals(1, h.provider.authenticatePassword("patwalker", "wrong 3").failures, "counting starts again");
		// An ineligible account's password was right, so it clears the count as well.
		h.provider.authenticatePassword("leenoid", "wrong 1");
		h.provider.authenticatePassword("leenoid", variables.right);
		assertEquals(1, h.provider.authenticatePassword("leenoid", "wrong 2").failures);
	}

	public void function testUnknownNamesAreCountedLikeKnownOnes() {
		var h = harness();
		for (var i = 1; i <= 3; i++) h.provider.authenticatePassword("nobodyhere", "x");
		assertExactTextEquals("throttled", h.provider.authenticatePassword("nobodyhere", "x").outcome, "a held name looks the same whether or not it exists");
	}

	public void function testTheThrottleKeepsABoundedNumberOfNames() {
		var clock = createObject("component", "icfwalktests.support.ManualClock").init();
		var throttle = createObject("component", "icfwalktests.support.SmallSignInThrottle").init(2, 600, clock);
		throttle.recordFailure("a");
		clock.advance(1000);
		throttle.recordFailure("b");
		clock.advance(1000);
		throttle.recordFailure("c");
		assertEquals(3, throttle.size());
		clock.advance(1000);
		throttle.recordFailure("d");
		assertEquals(3, throttle.size(), "the oldest name made room");
		throttle.recordFailure("d");
		assertFalse(throttle.check("d").allowed);
		assertTrue(throttle.check("a").allowed, "the dropped name starts over");
		clock.advance(600 * 1000);
		throttle.recordFailure("e");
		assertTrue(throttle.size() <= 3);
		assertTrue(throttle.check("d").allowed, "expired names are dropped first");
	}

	// ---- AuthenticationService.signInWithPassword ------------------------------------------------------

	public void function testSignInProvisionsTheUserAndStartsASession() {
		if (!schemaPresent()) return;
		var h = harness();
		var svc = serviceFor(h);
		var preSignInToken = variables.c.sessionService.signInToken();
		assertTrue(variables.c.sessionService.signInTokenValid(preSignInToken));
		var principal = svc.signInWithPassword(req(), "patwalker", variables.right);
		var user = variables.c.userRepository.findBySubject(variables.tag & "-1001");
		assertFalse(structIsEmpty(user), "the account was provisioned under the permanent ID");
		assertExactTextEquals(user.userId, principal.userId);
		assertExactTextEquals("Pat Walker", user.displayName);
		assertEquals(0, arrayLen(principal.assignments), "a new account has no roles");
		var current = variables.c.sessionService.current();
		assertExactTextEquals(user.userId, current.userId);
		assertEquals(64, len(variables.c.sessionService.csrfToken()));
		assertFalse(variables.c.sessionService.signInTokenValid(preSignInToken), "the sign-in token is gone with the anonymous session");
		assertEquals(1, variables.c.db.scalar("SELECT COUNT(*) AS n FROM [icf].[audit_event] WHERE entity_id = :id AND event_type = N'USER_PROVISIONED'", { "id": variables.c.db.guid(user.userId) }));
		var firstToken = variables.c.sessionService.csrfToken();
		var again = svc.signInWithPassword(req(), "PATWALKER", variables.right);
		assertExactTextEquals(user.userId, again.userId, "the same person signs in to the same account");
		assertExactTextNotEquals(firstToken, variables.c.sessionService.csrfToken(), "every sign-in starts a new session");
		assertEquals(2, variables.c.db.scalar("SELECT COUNT(*) AS n FROM [icf].[audit_event] WHERE entity_id = :id AND event_type = N'USER_SIGNED_IN'", { "id": variables.c.db.guid(user.userId) }));
	}

	public void function testEveryRefusalHasItsOwnStatusAndCode() {
		if (!schemaPresent()) return;
		var h = harness();
		var svc = serviceFor(h);
		var signInRequest = req();
		assertThrows(function() { svc.signInWithPassword(signInRequest, "patwalker", "wrong"); }, "ICFWalk.Unauthenticated", "SIGN_IN_FAILED");
		assertThrows(function() { svc.signInWithPassword(signInRequest, "nobodyhere", "wrong"); }, "ICFWalk.Unauthenticated", "SIGN_IN_FAILED");
		assertThrows(function() { svc.signInWithPassword(signInRequest, "leenoid", variables.right); }, "ICFWalk.Forbidden", "ACCOUNT_NOT_ELIGIBLE");
		assertThrows(function() { svc.signInWithPassword(signInRequest, "patwalker", "wrong"); }, "ICFWalk.Unauthenticated", "SIGN_IN_FAILED");
		assertThrows(function() { svc.signInWithPassword(signInRequest, "patwalker", "wrong"); }, "ICFWalk.Unauthenticated", "SIGN_IN_FAILED");
		var held = assertThrows(function() { svc.signInWithPassword(signInRequest, "patwalker", variables.right); }, "ICFWalk.TooManyRequests", "SIGN_IN_THROTTLED");
		assertEquals(429, variables.c.errors.statusFor(held.type));
		assertEquals(900, variables.c.errors.detailsOf(held).retryAfterSeconds);
		assertContains("15 minutes", held.message);
		var down = harness();
		down.directory.failWith("lookup", "service_bind_failed");
		var downSvc = serviceFor(down);
		var e = assertThrows(function() { downSvc.signInWithPassword(signInRequest, "patwalker", variables.right); }, "ICFWalk.Unavailable", "SIGN_IN_UNAVAILABLE");
		assertEquals(503, variables.c.errors.statusFor(e.type));
	}

	public void function testAnInactiveAccountAndAClosedProvisioningAreRefused() {
		if (!schemaPresent()) return;
		var h = harness();
		var u = variables.c.userRepository.provision(variables.tag & "-1008", "Bare Fixture", "");
		variables.c.userRepository.setActive(u.userId, false);
		var svc = serviceFor(h);
		var signInRequest = req();
		assertThrows(function() { svc.signInWithPassword(signInRequest, "bare", variables.right); }, "ICFWalk.Unauthenticated", "USER_INACTIVE");
		var closed = harness({ "autoProvisionUsers": false });
		var closedSvc = serviceFor(closed);
		assertThrows(function() { closedSvc.signInWithPassword(signInRequest, "cnonly", variables.right); }, "ICFWalk.Unauthenticated", "USER_NOT_PROVISIONED");
	}

	public void function testPasswordSignInIsNotFoundInOtherModes() {
		var cfg = duplicate(variables.c.config);
		cfg["devIdentityEnabled"] = true;
		cfg["isProduction"] = false;
		var dev = new icfwalk.identity.DevelopmentIdentityProvider(cfg, variables.c.logger);
		var svc = new icfwalk.identity.AuthenticationService(cfg, variables.c.logger, dev, variables.c.userRepository, variables.c.sessionService, variables.c.authorizationService, variables.c.auditRepository, variables.c.errors);
		var signInRequest = req();
		assertThrows(function() { svc.signInWithPassword(signInRequest, "patwalker", "anything"); }, "ICFWalk.NotFound");
	}

	// ---- routes ----------------------------------------------------------------------------------------

	public void function testLdapModeServesThePageAndTheSignInRoutesAndNothingElseChanges() {
		var ldapRoutes = routeTable(harness().provider);
		var headerRoutes = routeTable(new icfwalk.identity.HeaderIdentityProvider(ldapConfig({ "ssoTrustedProxies": "10.0.0.1" }), variables.c.logger));
		assertExactTextEquals("public", ldapRoutes["GET ^/$"], "the page loads before sign-in");
		assertExactTextEquals("public", ldapRoutes["GET ^/api/auth/sign-in$"]);
		assertExactTextEquals("sign-in", ldapRoutes["POST ^/api/auth/sign-in$"]);
		assertFalse(isSimpleValue(headerRoutes["GET ^/$"]), "header mode keeps the shell behind a capability");
		assertFalse(structKeyExists(headerRoutes, "GET ^/api/auth/sign-in$"), "no sign-in route outside ldap mode");
		assertFalse(structKeyExists(headerRoutes, "POST ^/api/auth/sign-in$"));
		for (var key in structKeyArray(headerRoutes)) {
			if (key == "GET ^/$") continue;
			assertExactTextEquals(serializeJSON(headerRoutes[key]), serializeJSON(ldapRoutes[key]), key & " keeps its policy in ldap mode");
		}
		assertEquals(structCount(headerRoutes) + 2, structCount(ldapRoutes));
	}

	public void function testTheSignInPostIsRefusedBeforeItsBodyWithoutTheSignInToken() {
		var doubles = createObject("component", "icfwalktests.support.RouterTestDoubles").init(variables.c.errors, true, repeatString("t", 64), false);
		var parser = createObject("component", "icfwalktests.support.SpyJsonBodyParser").init(variables.c.jsonBodyParser);
		var container = structCopy(variables.c);
		container["identityProvider"] = harness().provider;
		container["sessionService"] = doubles;
		container["authenticationService"] = doubles;
		container["authController"] = doubles;
		container["jsonBodyParser"] = parser;
		var router = createObject("component", "icfwalk.http.Router").init(container);
		for (var token in ["", repeatString("f", 64)]) {
			var headers = { "content-length": "50000000", "content-type": "application/json" };
			if (len(token)) headers["x-icfwalk-csrf-token"] = token;
			var src = createObject("component", "icfwalktests.support.FakeRequestSource").init("POST", "/api/auth/sign-in", headers, "{""username"": ""patwalker"", " & repeatString("x", 5000));
			assertThrows(function() { router.handle(src); }, "ICFWalk.Forbidden", "CSRF_TOKEN_INVALID");
			assertEquals(0, src.readCount(), "the body was never read");
			assertEquals(0, parser.calls(), "the body was never deserialized");
		}
		var tooLarge = createObject("component", "icfwalktests.support.FakeRequestSource").init("POST", "/api/auth/sign-in", { "x-icfwalk-csrf-token": repeatString("t", 64), "content-type": "application/json" }, "{""password"": """ & repeatString("x", 5000) & """}");
		assertThrows(function() { router.handle(tooLarge); }, "ICFWalk.PayloadTooLarge", "SIGN_IN_TOO_LARGE");
		var ok = createObject("component", "icfwalktests.support.FakeRequestSource").init("POST", "/api/auth/sign-in", { "x-icfwalk-csrf-token": repeatString("t", 64), "content-type": "application/json" }, "{""username"": ""patwalker"", ""password"": ""x""}");
		var answered = router.handle(ok);
		assertExactTextEquals("signIn", answered.body.reached);
		assertEquals(0, doubles.calls().authenticate, "the sign-in route never asks for a signed-in user");
	}

	private struct function routeTable(required any provider) {
		var container = structCopy(variables.c);
		container["identityProvider"] = arguments.provider;
		var table = {};
		for (var r in createObject("component", "icfwalk.http.Router").init(container).routes()) table[r.method & " " & r.pattern] = r.policy;
		return table;
	}
}
