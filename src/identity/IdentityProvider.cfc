/**
 * Contract for identity adapters. An adapter turns the incoming request into an asserted identity
 * or reports that no identity is present. It never touches the database or the session; the
 * AuthenticationService provisions users, establishes sessions, and audits.
 *
 * resolve(req) returns a struct:
 *   { "authenticated": boolean, "subject": string, "displayName": string, "email": string,
 *     "claims": struct, "reason": string }
 * where subject is the stable identity-provider identifier stored in icf.app_user.identity_subject
 * (never an email alone), and reason explains an unauthenticated result for logging (no secrets).
 *
 * Implementations:
 *   HeaderIdentityProvider       production SSO seam: identity asserted by a trusted reverse proxy /
 *                                SSO gateway in request headers (environment-driven header names,
 *                                proxy allowlist, optional shared secret).
 *   LdapIdentityProvider         production LDAP sign-in: ICFWalk's own sign-in form, the username
 *                                and password checked against the directory over LDAPS
 *                                (passwordSignIn() = true, perRequest() = false).
 *   DevelopmentIdentityProvider  development/test only; enabled solely through configuration that
 *                                cannot be turned on in production.
 * A future OIDC or SAML adapter implements this same interface (redirect flow, token validation)
 * and declares perRequest() = false so the session keeps the identity between requests.
 *
 * authenticatePassword(username, password) is for adapters whose passwordSignIn() is true; it
 * returns the same struct as resolve() plus `outcome` (ok, invalid, ineligible, unavailable) and
 * `directoryCode`. The other adapters answer it with outcome "unsupported" and never authenticate.
 */
interface {

	public string function name();

	/** True when the identity must be re-asserted on every request (header and stub adapters). */
	public boolean function perRequest();

	public struct function resolve(required struct req);

	/** True when people sign in to ICFWalk itself with a username and password (the ldap adapter). */
	public boolean function passwordSignIn();

	public struct function authenticatePassword(required string username, required string password);
}
