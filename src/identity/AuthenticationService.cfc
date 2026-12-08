/**
 * Per-request authentication: asks the configured identity adapter for the asserted identity,
 * provisions or loads the icf.app_user row, establishes/refreshes the server session, and returns
 * the authorization principal. Every failure is fail-closed (ICFWalk.Unauthenticated) and carries no
 * protected data. Audit events: USER_PROVISIONED, USER_SIGNED_IN, USER_SIGNED_OUT.
 *
 * LDAP sign-in (signInWithPassword) is the one path where a person proves who they are to ICFWalk
 * itself. The adapter checks the password and the account; this service turns its answer into the
 * response -- 401 SIGN_IN_FAILED for every wrong name or password alike, 429 SIGN_IN_THROTTLED while
 * a username is held, 403 PASSWORD_EXPIRED or ACCOUNT_NOT_ELIGIBLE when the password was right but
 * cannot be used, 503 SIGN_IN_UNAVAILABLE when the directory cannot answer -- and, on success, provisions
 * the user exactly as a header sign-in does and always starts a new session (rotated id, new CSRF
 * token). The log carries the adapter's reason code and a hash of the username, never the
 * username as typed (it is sometimes a password typed in the wrong box) and never the password.
 */
component output="false" {

	public AuthenticationService function init(required struct config, required any logger, required any identityProvider, required any userRepository, required any sessionService, required any authorizationService, required any auditRepository, required any errors) {
		variables.config = arguments.config;
		variables.logger = arguments.logger;
		variables.provider = arguments.identityProvider;
		variables.users = arguments.userRepository;
		variables.sessions = arguments.sessionService;
		variables.authz = arguments.authorizationService;
		variables.audit = arguments.auditRepository;
		variables.errors = arguments.errors;
		return this;
	}

	public string function providerName() { return variables.provider.name(); }

	/**
	 * Returns the principal for the request or throws ICFWalk.Unauthenticated.
	 */
	public struct function authenticate(required struct req) {
		var identity = variables.provider.resolve(arguments.req);
		var current = variables.sessions.current();
		var user = {};

		if (identity.authenticated) {
			user = accountFor(identity);
			if (structIsEmpty(current) || !structKeyExists(current, "userId") || current.userId != user.userId) {
				variables.sessions.establish(user);
				variables.users.recordSignIn(user.userId, identity.displayName, identity.email);
				variables.audit.record("USER", user.userId, "USER_SIGNED_IN", user.userId, { "provider": variables.provider.name() });
				variables.logger.info("auth.signed_in", { "userId": user.userId, "provider": variables.provider.name() });
			}
		} else if (!variables.provider.perRequest() && !structIsEmpty(current) && structKeyExists(current, "userId")) {
			// Session-establishing adapters (LDAP sign-in; a future OIDC/SAML) keep the identity in the session.
			user = variables.users.findById(current.userId);
			if (structIsEmpty(user) || !user.active) {
				variables.sessions.clear();
				variables.errors.unauthenticated();
			}
		} else {
			if (!structIsEmpty(current)) variables.sessions.clear();
			variables.logger.debug("auth.anonymous", { "reason": identity.reason, "provider": variables.provider.name() });
			variables.errors.unauthenticated();
		}

		var principal = variables.authz.principalFor(user);
		request.icf["actorUserId"] = user.userId;
		request.icf["principal"] = principal;
		return principal;
	}

	/**
	 * Password sign-in (passwordSignIn() adapters only; 404 otherwise). Returns the principal of the
	 * new session, or throws one of the refusals described above.
	 */
	public struct function signInWithPassword(required struct req, required string username, required string password) {
		if (!variables.provider.passwordSignIn()) variables.errors.notFound();
		var identity = variables.provider.authenticatePassword(arguments.username, arguments.password);
		var fields = {
			"provider": variables.provider.name(),
			"reason": identity.reason,
			"nameHash": structKeyExists(identity, "nameHash") ? identity.nameHash : "",
			"remoteAddress": arguments.req.remoteAddress
		};
		if (identity.outcome == "throttled") {
			fields["retryAfterSeconds"] = identity.retryAfterSeconds;
			variables.logger.warn("auth.sign_in_throttled", fields);
			var minutes = ceiling(identity.retryAfterSeconds / 60);
			variables.errors.tooManyRequests(
				"Too many failed sign-ins for this username. Wait " & minutes & (minutes == 1 ? " minute" : " minutes") & " and try again.",
				"SIGN_IN_THROTTLED",
				{ "retryAfterSeconds": identity.retryAfterSeconds }
			);
		}
		if (identity.outcome == "invalid") {
			fields["directoryCode"] = identity.directoryCode;
			fields["failures"] = structKeyExists(identity, "failures") ? identity.failures : 0;
			variables.logger.warn("auth.sign_in_failed", fields);
			variables.errors.unauthenticated("The username or password is incorrect.", "SIGN_IN_FAILED");
		}
		if (identity.outcome == "password_expired") {
			fields["directoryCode"] = identity.directoryCode;
			variables.logger.warn("auth.sign_in_password_expired", fields);
			variables.errors.forbidden("Your district password has expired or must be changed. Change it, then sign in to ICFWalk again.", "PASSWORD_EXPIRED");
		}
		if (identity.outcome == "ineligible") {
			variables.logger.warn("auth.sign_in_ineligible", fields);
			variables.errors.forbidden("This account can't be used to sign in to ICFWalk. Contact the help desk.", "ACCOUNT_NOT_ELIGIBLE");
		}
		if (identity.outcome != "ok" || !identity.authenticated) {
			variables.logger.error("auth.sign_in_unavailable", fields);
			variables.errors.unavailable("Sign-in is unavailable right now. Try again in a few minutes.", "SIGN_IN_UNAVAILABLE");
		}

		var user = accountFor(identity);
		// An explicit sign-in always starts a new session, even over one for the same person.
		variables.sessions.establish(user);
		variables.users.recordSignIn(user.userId, identity.displayName, identity.email);
		variables.audit.record("USER", user.userId, "USER_SIGNED_IN", user.userId, { "provider": variables.provider.name() });
		variables.logger.info("auth.signed_in", { "userId": user.userId, "provider": variables.provider.name() });
		var principal = variables.authz.principalFor(user);
		request.icf["actorUserId"] = user.userId;
		request.icf["principal"] = principal;
		return principal;
	}

	public void function signOut() {
		var current = variables.sessions.current();
		if (!structIsEmpty(current) && structKeyExists(current, "userId")) {
			variables.audit.record("USER", current.userId, "USER_SIGNED_OUT", current.userId, {});
		}
		variables.sessions.clear();
	}

	/**
	 * The active app_user for an authenticated identity: found by subject, provisioned on first
	 * sign-in when ICFWALK_AUTO_PROVISION_USERS allows it (with no roles), refused when inactive.
	 */
	private struct function accountFor(required struct identity) {
		var user = variables.users.findBySubject(arguments.identity.subject);
		if (structIsEmpty(user)) {
			if (!variables.config.autoProvisionUsers) {
				variables.logger.warn("auth.unknown_subject", { "provider": variables.provider.name() });
				variables.errors.unauthenticated("No application account exists for this identity.", "USER_NOT_PROVISIONED");
			}
			user = variables.users.provision(arguments.identity.subject, arguments.identity.displayName, arguments.identity.email);
			variables.audit.record("USER", user.userId, "USER_PROVISIONED", user.userId, { "provider": variables.provider.name() });
		}
		if (!user.active) {
			variables.logger.warn("auth.user_inactive", { "userId": user.userId });
			variables.errors.unauthenticated("This account is inactive.", "USER_INACTIVE");
		}
		return user;
	}
}
