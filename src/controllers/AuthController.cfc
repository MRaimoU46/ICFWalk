/**
 * Identity endpoints: who am I (identity, permissions, scope, CSRF token) and sign-out; and, in LDAP
 * mode only (the routes exist nowhere else), the sign-in form's options and the sign-in itself.
 */
component output="false" {

	public AuthController function init(required struct container) {
		variables.c = arguments.container;
		return this;
	}

	public struct function me(required struct req) {
		var p = arguments.req.principal;
		var assignments = [];
		for (var a in p.assignments) {
			arrayAppend(assignments, {
				"roleCode": a.roleCode, "scopeType": a.scopeType, "orgUnitId": a.orgUnitId, "orgUnitCode": a.orgUnitCode,
				"orgUnitName": a.orgUnitName, "includeDescendants": a.includeDescendants,
				"effectiveStart": variables.c.canonicalJson.formatDate(a.effectiveStart),
				"effectiveEnd": isDate(a.effectiveEnd) ? variables.c.canonicalJson.formatDate(a.effectiveEnd) : javaCast("null", ""),
				"coveredOrgUnitCount": arrayLen(a.coveredOrgUnitIds)
			});
		}
		return { "status": 200, "body": {
			"user": { "userId": p.userId, "displayName": p.displayName, "email": p.email },
			"identityProvider": variables.c.authenticationService.providerName(),
			"permissions": p.permissions,
			"orgUnits": p.orgUnitNames,
			"assignments": assignments,
			"csrfToken": variables.c.sessionService.csrfToken(),
			"correlationId": variables.c.requestContext.correlationId()
		} };
	}

	public struct function csrfToken(required struct req) {
		return { "status": 200, "body": { "csrfToken": variables.c.sessionService.csrfToken() } };
	}

	/**
	 * GET /api/auth/sign-in (LDAP mode, public): how this deployment signs people in, and the
	 * anonymous session's sign-in token, which the POST must carry in X-ICFWalk-CSRF-Token.
	 */
	public struct function signInOptions(required struct req) {
		return { "status": 200, "body": {
			"method": "password",
			"csrfToken": variables.c.sessionService.signInToken(),
			"signedIn": !structIsEmpty(variables.c.sessionService.current())
		} };
	}

	/**
	 * POST /api/auth/sign-in (LDAP mode) with { "username": "...", "password": "..." }. The router has
	 * already checked the sign-in token and the body's size. A missing or blank value is 400; every
	 * other refusal comes from AuthenticationService.signInWithPassword. Success starts a new
	 * session and answers with the person and the session's CSRF token.
	 */
	public struct function signIn(required struct req) {
		var b = arguments.req.body;
		var username = structKeyExists(b, "username") && isSimpleValue(b.username) ? "" & b.username : "";
		var password = structKeyExists(b, "password") && isSimpleValue(b.password) ? "" & b.password : "";
		if (!len(trim(username)) || !len(password)) {
			variables.c.errors.validation("Enter your username and password.", "SIGN_IN_INCOMPLETE");
		}
		var p = variables.c.authenticationService.signInWithPassword(arguments.req, username, password);
		return { "status": 200, "body": {
			"signedIn": true,
			"user": { "userId": p.userId, "displayName": p.displayName, "email": p.email },
			"csrfToken": variables.c.sessionService.csrfToken()
		} };
	}

	public struct function signOut(required struct req) {
		variables.c.authenticationService.signOut();
		return { "status": 200, "body": { "signedOut": true } };
	}
}
