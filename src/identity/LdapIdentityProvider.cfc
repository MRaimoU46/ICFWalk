/**
 * LDAP sign-in (ICFWALK_SSO_MODE=ldap). ICFWalk shows its own sign-in form, and this adapter decides
 * whether a username and password belong to someone who may use ICFWalk:
 *
 *   1. the typed name is reduced to the directory login name ("DOMAIN\name" and "name@domain" both
 *      become "name"), and a blank, over-long or control-character name is refused;
 *   2. a blank password is refused here, before anything is sent (see LdapDirectory);
 *   3. a name with ICFWALK_SIGN_IN_MAX_FAILURES failures in its window is held (SignInThrottle):
 *      nothing is sent to the directory until the window ends. The count is keyed by the login name
 *      in lower case, the same name the directory compares, so writing it another way ("NAME",
 *      "DOMAIN\name") does not start a fresh count;
 *   4. the service account finds the one person entry with that login name under the search base;
 *      no entry, or more than one, is a failed sign-in (counted);
 *   5. a bind as that entry checks the password; a refusal is a failed sign-in (counted), and a
 *      right password clears the count;
 *   6. only after the password is right, the account must be eligible: not disabled, carrying a
 *      permanent ID (ICFWALK_LDAP_SUBJECT_ATTRIBUTE, employeeID) of at most 255 characters without
 *      control characters, and that ID must belong to no other person under the base.
 *
 * The result says which of six things happened (`outcome`):
 *   ok           authenticated: subject (the permanent ID), displayName, email
 *   invalid      the name or password is wrong, or no such person: one answer for all of them, so the
 *                response never tells a caller which usernames exist (`failures` counted so far)
 *   throttled    the name is held (`retryAfterSeconds`); the directory was not contacted
 *   password_expired  the password was right but has expired or must be changed (AD 532, 773)
 *   ineligible   the password was right but the account cannot be used (reason says why; AD 533
 *                disabled and 701 expired are reported here too)
 *   unavailable  the directory could not decide (unreachable, TLS, timeout, service account)
 * `reason` is a code for the log, never shown to the person signing in, and `nameHash` the first 16
 * hex digits of the login name's SHA-256, so the log can tie attempts on one name together without
 * holding the name (or a password typed into the username box).
 *
 * Sessions keep the identity between requests (perRequest() = false): resolve() never authenticates
 * a request by itself, and the session the AuthenticationService established at sign-in is what
 * carries the person until it ends or they sign out.
 */
component implements="icfwalk.identity.IdentityProvider" output="false" {

	/**
	 * @directory  LdapDirectory, or a stand-in with lookup() and verifyPassword() (tests)
	 * @throttle   SignInThrottle (tests pass one with their own clock)
	 */
	public LdapIdentityProvider function init(required struct config, required any logger, any directory, any throttle) {
		variables.logger = arguments.logger;
		variables.directory = structKeyExists(arguments, "directory") && isObject(arguments.directory)
			? arguments.directory
			: new icfwalk.identity.LdapDirectory(arguments.config, arguments.logger);
		variables.throttle = structKeyExists(arguments, "throttle") && isObject(arguments.throttle)
			? arguments.throttle
			: new icfwalk.identity.SignInThrottle(arguments.config.signInMaxFailures, arguments.config.signInWindowMinutes * 60);
		return this;
	}

	public string function name() { return "ldap"; }
	public boolean function perRequest() { return false; }
	public boolean function passwordSignIn() { return true; }

	public struct function resolve(required struct req) {
		return result("invalid", "password_sign_in_required");
	}

	/**
	 * The directory login name for what was typed, or "" when it cannot be one. Surrounding spaces
	 * are dropped, and so is a domain written either way people are used to ("DOMAIN\name",
	 * "name@domain"); the rest is kept as typed (the directory compares names without case).
	 */
	public string function normalizeUsername(required string username) {
		var typed = trim(arguments.username);
		typed = trim(reReplace(typed, "^.*\\", ""));
		typed = trim(reReplace(typed, "@.*$", ""));
		if (!len(typed) || len(typed) > 64 || hasControlCharacter(typed)) return "";
		return typed;
	}

	public struct function authenticatePassword(required string username, required string password) {
		var loginName = normalizeUsername(arguments.username);
		if (!len(loginName)) return result("invalid", "username_invalid");
		if (!len(arguments.password)) return result("invalid", "password_blank");
		if (len(arguments.password) > 1024) return result("invalid", "password_too_long");
		var key = lCase(loginName);
		var gate = variables.throttle.check(key);
		if (!gate.allowed) {
			var held = result("throttled", "throttled", "", key);
			held["retryAfterSeconds"] = gate.retryAfterSeconds;
			return held;
		}
		var account = {};
		try {
			account = variables.directory.lookup(loginName);
			if (!account.found) return refused(key, account.ambiguous ? "account_ambiguous" : "account_not_found", "");
			var check = variables.directory.verifyPassword(account.dn, arguments.password);
			if (!check.valid) {
				// Active Directory names these only when the password itself was right (a wrong one is
				// 52e, "invalid credentials"), so saying which one tells a guesser nothing. A locked
				// account (775) is named whatever the password, so it stays the generic refusal.
				if (listFindNoCase("532,773", check.directoryCode)) return rightPassword(key, "password_expired", "password_expired", check.directoryCode);
				if (check.directoryCode == "533") return rightPassword(key, "ineligible", "account_disabled", check.directoryCode);
				if (check.directoryCode == "701") return rightPassword(key, "ineligible", "account_expired", check.directoryCode);
				return refused(key, check.reason, check.directoryCode);
			}
		} catch (ICFWalk.Directory e) {
			return result("unavailable", e.errorcode, "", key);
		}
		variables.throttle.recordSuccess(key);
		if (account.disabled) return result("ineligible", "account_disabled", "", key);
		var permanentId = account.subject;
		if (!len(permanentId)) return result("ineligible", "subject_missing", "", key);
		if (len(permanentId) > 255 || hasControlCharacter(permanentId)) return result("ineligible", "subject_invalid", "", key);
		if (account.subjectMatches != 1) return result("ineligible", "subject_not_unique", "", key);
		var shown = len(account.displayName) ? account.displayName : (len(account.commonName) ? account.commonName : loginName);
		var signedIn = result("ok", "", "", key);
		signedIn["authenticated"] = true;
		signedIn["subject"] = permanentId;
		signedIn["displayName"] = left(shown, 200);
		signedIn["email"] = len(account.email) && isValid("email", account.email) ? left(account.email, 320) : "";
		return signedIn;
	}

	/** The password was right but the account cannot sign in: the count is cleared, not added to. */
	private struct function rightPassword(required string key, required string outcome, required string reason, required string directoryCode) {
		variables.throttle.recordSuccess(arguments.key);
		return result(arguments.outcome, arguments.reason, arguments.directoryCode, arguments.key);
	}

	/** A refused credential: counted against the name, then answered as "invalid". */
	private struct function refused(required string key, required string reason, required string directoryCode) {
		var failed = result("invalid", arguments.reason, arguments.directoryCode, arguments.key);
		failed["failures"] = variables.throttle.recordFailure(arguments.key);
		return failed;
	}

	private struct function result(required string outcome, required string reason, string directoryCode = "", string key = "") {
		return {
			"authenticated": false,
			"outcome": arguments.outcome,
			"subject": "",
			"displayName": "",
			"email": "",
			"claims": {},
			"reason": arguments.reason,
			"directoryCode": arguments.directoryCode,
			"nameHash": len(arguments.key) ? lCase(left(hash(arguments.key, "SHA-256", "UTF-8"), 16)) : ""
		};
	}

	private boolean function hasControlCharacter(required string text) {
		return javaCast("string", arguments.text).matches("(?s).*\p{Cntrl}.*");
	}
}
