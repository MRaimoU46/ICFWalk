/**
 * The directory side of LDAP sign-in (ICFWALK_SSO_MODE=ldap): an LDAPS client on the JDK's own LDAP
 * provider (JNDI), so it needs no library on the server and behaves the same on Adobe ColdFusion
 * and Lucee.
 *
 * What it does, and nothing else:
 *   lookup(loginName)        binds the read-only service account, finds the one person entry whose
 *                            login attribute (sAMAccountName) equals the name under the search base,
 *                            reads the attributes sign-in needs, and counts how many person entries
 *                            under the base carry the same permanent ID (employeeID);
 *   verifyPassword(dn, pw)   binds as that entry with the password and reports whether the directory
 *                            accepted it.
 *
 * Transport rules, none of them configurable:
 *   - Every connection is LDAPS (TLS from the first byte), to ICFWALK_LDAP_HOST in order on
 *     ICFWALK_LDAP_PORT. There is no plain-LDAP or StartTLS setting.
 *   - The server certificate must chain to a CA the ColdFusion JVM trusts, and must name the host
 *     the connection was made to: the JDK checks the name (endpoint identification) on LDAPS by
 *     default, and nothing here turns that off.
 *   - Connect and read are both bounded by ICFWALK_LDAP_TIMEOUT_SECONDS, so a directory that stops
 *     answering costs a sign-in that long, never a request thread for good.
 *   - A password is never sent in an empty bind: an LDAP simple bind with a name and an EMPTY
 *     password is an "unauthenticated bind", which Active Directory answers with success by default
 *     (RFC 4513 5.1.2). verifyPassword refuses an empty password without contacting the directory.
 *   - Every value placed in a search filter is escaped (RFC 4515), so a typed name cannot widen a
 *     search ("*", parentheses) or end the filter early.
 *   - Every connection is closed in a finally block, on success and on failure.
 *
 * The objects the JDK's LDAP provider hands back (the search's enumeration, each attribute) are
 * instances of classes in com.sun.jndi.ldap, a package the java.naming module does not open. Adobe
 * ColdFusion's Java bridge, asked to call a method on one directly, first tries to make every method
 * of the runtime class accessible, and Java 17 refuses (InaccessibleObjectException), so on
 * ColdFusion the search failed although the bind had worked. So every call on such an object goes
 * through the PUBLIC interface's java.lang.reflect.Method (NamingEnumeration, SearchResult,
 * Attributes, Attribute), which needs nothing opened, on either engine, and no JVM flag.
 *
 * Failures the directory reports for a credential (LDAP result 49) are answers, returned as
 * { valid: false }. Every other failure -- unreachable, TLS refused, timeout, the service account
 * refused, a bad search base -- means sign-in cannot be decided: it is logged with the exception
 * class and the LDAP and Active Directory codes only (never a message, which can carry a DN, and
 * never a password) and raised as ICFWalk.Directory with a reason code as its errorcode.
 */
component output="false" {

	public LdapDirectory function init(required struct config, required any logger) {
		variables.logger = arguments.logger;
		var urls = [];
		for (var host in arguments.config.ldapHosts) arrayAppend(urls, "ldaps://" & host & ":" & arguments.config.ldapPort);
		// JNDI tries a space-separated list of URLs in order until one connects.
		variables.providerUrl = arrayToList(urls, " ");
		variables.timeoutMs = arguments.config.ldapTimeoutSeconds * 1000;
		variables.baseDn = arguments.config.ldapBaseDn;
		variables.bindDn = arguments.config.ldapBindDn;
		variables.bindPassword = arguments.config.ldapBindPassword;
		variables.loginAttribute = arguments.config.ldapLoginAttribute;
		variables.subjectAttribute = arguments.config.ldapSubjectAttribute;
		variables.nameAttribute = arguments.config.ldapNameAttribute;
		variables.emailAttribute = arguments.config.ldapEmailAttribute;
		variables.userFilter = arguments.config.ldapUserFilter;
		var Klass = createObject("java", "java.lang.Class");
		variables.ReflectArray = createObject("java", "java.lang.reflect.Array");
		variables.ObjectClass = Klass.forName("java.lang.Object");
		var noTypes = variables.ReflectArray.newInstance(Klass.forName("java.lang.Class"), javaCast("int", 0));
		var oneString = variables.ReflectArray.newInstance(Klass.forName("java.lang.Class"), javaCast("int", 1));
		variables.ReflectArray.set(oneString, javaCast("int", 0), Klass.forName("java.lang.String"));
		variables.noArgs = variables.ReflectArray.newInstance(variables.ObjectClass, javaCast("int", 0));
		variables.hasMoreMethod = Klass.forName("javax.naming.NamingEnumeration").getMethod("hasMore", noTypes);
		variables.nextMethod = Klass.forName("javax.naming.NamingEnumeration").getMethod("next", noTypes);
		variables.closeEnumerationMethod = Klass.forName("javax.naming.NamingEnumeration").getMethod("close", noTypes);
		variables.nameMethod = Klass.forName("javax.naming.NameClassPair").getMethod("getNameInNamespace", noTypes);
		variables.attributesMethod = Klass.forName("javax.naming.directory.SearchResult").getMethod("getAttributes", noTypes);
		variables.attributeMethod = Klass.forName("javax.naming.directory.Attributes").getMethod("get", oneString);
		variables.valueMethod = Klass.forName("javax.naming.directory.Attribute").getMethod("get", noTypes);
		return this;
	}

	/**
	 * The person entry for a sign-in name, found with the service account.
	 *
	 * @return { found: false, ambiguous } when no entry, or more than one, matches; otherwise
	 *         { found: true, dn, subject, displayName, commonName, email, disabled, subjectMatches }
	 *         where subjectMatches is how many person entries under the base carry the same
	 *         permanent ID (0 when the entry has none; 2 means "two or more").
	 */
	public struct function lookup(required string loginName) {
		var ctx = open(variables.bindDn, variables.bindPassword, "service_bind_failed");
		try {
			var hits = search(ctx, personFilter(variables.loginAttribute, arguments.loginName),
				[variables.subjectAttribute, variables.nameAttribute, "cn", variables.emailAttribute, "userAccountControl"]);
			if (arrayLen(hits) != 1) return { "found": false, "ambiguous": arrayLen(hits) > 1 };
			var hit = hits[1];
			var subject = trim(hit.values[lCase(variables.subjectAttribute)]);
			var matches = 0;
			// The permanent ID must belong to exactly one person: two accounts sharing an employee ID
			// would otherwise sign in to the same ICFWalk account.
			if (len(subject) && !hasControlCharacter(subject)) matches = arrayLen(search(ctx, personFilter(variables.subjectAttribute, subject), ["1.1"]));
			var control = trim(hit.values["useraccountcontrol"]);
			return {
				"found": true,
				"ambiguous": false,
				"dn": hit.dn,
				"subject": subject,
				"displayName": trim(hit.values[lCase(variables.nameAttribute)]),
				"commonName": trim(hit.values["cn"]),
				"email": trim(hit.values[lCase(variables.emailAttribute)]),
				// Active Directory's ACCOUNTDISABLE flag (0x2). AD also refuses the bind of a disabled
				// account; this keeps a directory that does not from letting one in.
				"disabled": reFind("^[0-9]{1,10}$", control) && bitAnd(val(control), 2) != 0,
				"subjectMatches": matches
			};
		} finally {
			closeQuietly(ctx);
		}
	}

	/**
	 * Binds as `dn` with `password`.
	 *
	 * @return { valid: true } when the directory accepted the password; { valid: false, reason,
	 *         directoryCode } when it refused the credential (LDAP 49; directoryCode is Active
	 *         Directory's sub-code, such as 52e for a wrong password or 775 for a locked account, or
	 *         "" from another directory). An empty password is refused here and never sent.
	 */
	public struct function verifyPassword(required string dn, required string password) {
		if (!len(arguments.password)) return { "valid": false, "reason": "password_blank", "directoryCode": "" };
		if (!len(arguments.dn)) return { "valid": false, "reason": "account_not_found", "directoryCode": "" };
		var ctx = "";
		try {
			ctx = connect(arguments.dn, arguments.password);
			return { "valid": true, "reason": "", "directoryCode": "" };
		} catch (any e) {
			var failed = failureOf(e);
			if (failed.resultCode == 49) return { "valid": false, "reason": "invalid_credentials", "directoryCode": failed.directoryCode };
			unavailable("user_bind_failed", failed);
		} finally {
			closeQuietly(ctx);
		}
		return { "valid": false, "reason": "invalid_credentials", "directoryCode": "" };
	}

	/**
	 * RFC 4515 escaping of a value placed in a search filter: backslash first, then the asterisk and
	 * both parentheses. A value with a control character (NUL included) is refused outright; the
	 * callers never let one through, and the filter grammar has no business with them.
	 */
	public string function escapeFilterValue(required string text) {
		if (hasControlCharacter(arguments.text)) {
			throw(type = "ICFWalk.Validation", message = "A directory search value may not contain control characters.", errorcode = "LDAP_FILTER_VALUE_INVALID");
		}
		var escaped = replace(arguments.text, "\", "\5c", "all");
		escaped = replace(escaped, "*", "\2a", "all");
		escaped = replace(escaped, "(", "\28", "all");
		return replace(escaped, ")", "\29", "all");
	}

	/** (&<ICFWALK_LDAP_USER_FILTER>(<attribute>=<escaped value>)) */
	public string function personFilter(required string attribute, required string text) {
		return "(&" & variables.userFilter & "(" & arguments.attribute & "=" & escapeFilterValue(arguments.text) & "))";
	}

	// ---- internals -------------------------------------------------------------------------------

	/** A bound context, or ICFWalk.Directory with `reason` when the bind cannot be made. */
	private any function open(required string principal, required string credentials, required string reason) {
		if (!len(arguments.credentials)) unavailable(arguments.reason, { "failureType": "missing_credentials", "resultCode": 0, "directoryCode": "" });
		try {
			return connect(arguments.principal, arguments.credentials);
		} catch (any e) {
			unavailable(arguments.reason, failureOf(e));
		}
	}

	private any function connect(required string principal, required string credentials) {
		var env = createObject("java", "java.util.Hashtable").init();
		env.put("java.naming.factory.initial", "com.sun.jndi.ldap.LdapCtxFactory");
		env.put("java.naming.provider.url", javaCast("string", variables.providerUrl));
		env.put("java.naming.security.authentication", "simple");
		env.put("java.naming.security.principal", javaCast("string", arguments.principal));
		env.put("java.naming.security.credentials", javaCast("string", arguments.credentials));
		env.put("java.naming.ldap.version", "3");
		// Referrals to other domains are not followed: only the configured servers are ever asked.
		env.put("java.naming.referral", "ignore");
		env.put("com.sun.jndi.ldap.connect.timeout", javaCast("string", variables.timeoutMs));
		env.put("com.sun.jndi.ldap.read.timeout", javaCast("string", variables.timeoutMs));
		return createObject("java", "javax.naming.directory.InitialDirContext").init(env);
	}

	/**
	 * A subtree search under the base for at most two entries (one is the answer; two means the
	 * answer is ambiguous). Returns [{ dn, values: { lower-cased attribute: first value or "" } }].
	 */
	private array function search(required any ctx, required string filter, required array attributes) {
		var controls = createObject("java", "javax.naming.directory.SearchControls").init();
		controls.setSearchScope(javaCast("int", 2)); // SearchControls.SUBTREE_SCOPE
		controls.setCountLimit(javaCast("long", 2));
		controls.setTimeLimit(javaCast("int", variables.timeoutMs));
		controls.setReturningAttributes(javaCast("string[]", arguments.attributes));
		var results = "";
		try {
			results = arguments.ctx.search(javaCast("string", variables.baseDn), javaCast("string", arguments.filter), controls);
		} catch (any e) {
			unavailable("search_failed", failureOf(e));
		}
		var hits = [];
		try {
			while (arrayLen(hits) < 2 && invokePublic(variables.hasMoreMethod, results)) {
				var item = invokePublic(variables.nextMethod, results);
				var found = invokePublic(variables.attributesMethod, item);
				var values = {};
				for (var name in arguments.attributes) {
					if (name != "1.1") values[lCase(name)] = firstValue(found, name);
				}
				arrayAppend(hits, { "dn": invokePublic(variables.nameMethod, item), "values": values });
			}
		} catch (any e) {
			var failed = failureOf(e);
			// Referrals (continuation references) are not followed. Anything else is a failed search;
			// the size limit is never reached, because no more than two entries are ever read.
			if (!findNoCase("PartialResult", failed.failureType)) unavailable("search_failed", failed);
		} finally {
			try { invokePublic(variables.closeEnumerationMethod, results); } catch (any ignored) {}
		}
		return hits;
	}

	/** method.invoke(target) with no arguments, through a public interface's Method (see the header). */
	private any function invokePublic(required any method, required any target) {
		return arguments.method.invoke(arguments.target, variables.noArgs);
	}

	/** The first value of an attribute of a search result as text, or "" (absent, empty or binary). */
	private string function firstValue(required any attributes, required string attributeName) {
		var args = variables.ReflectArray.newInstance(variables.ObjectClass, javaCast("int", 1));
		variables.ReflectArray.set(args, javaCast("int", 0), javaCast("string", arguments.attributeName));
		var attribute = variables.attributeMethod.invoke(arguments.attributes, args);
		if (!structKeyExists(local, "attribute")) return "";
		var first = variables.valueMethod.invoke(attribute, variables.noArgs);
		if (!structKeyExists(local, "first") || !isSimpleValue(first)) return "";
		return first;
	}

	/**
	 * What a JNDI exception says, in the terms this component logs: the exception class, the LDAP
	 * result code ("[LDAP: error code 49 - ...]") and Active Directory's sub-code ("data 52e").
	 * Read from type, message and detail together because the engines put a Java exception's text
	 * in different keys; nothing read here is kept except those three facts.
	 */
	private struct function failureOf(required any exception) {
		var text = "";
		var type = "";
		try { type = arguments.exception.type; } catch (any ignored) {}
		try { text &= " " & arguments.exception.message; } catch (any ignored) {}
		try { text &= " " & arguments.exception.detail; } catch (any ignored) {}
		// A call through Method.invoke wraps the JNDI exception (InvocationTargetException), and Adobe
		// ColdFusion wraps an exception from a constructor: read the causes too, where the engine
		// exposes them (on Adobe ColdFusion the caught value is the Java exception itself).
		try {
			var cause = arguments.exception.getCause();
			for (var depth = 1; depth <= 4 && structKeyExists(local, "cause") && isObject(cause); depth++) {
				type &= " " & cause.getClass().getName();
				var said = cause.getMessage();
				if (structKeyExists(local, "said")) text &= " " & said;
				cause = cause.getCause();
			}
		} catch (any ignored) {}
		var code = reFind("error code ([0-9]{1,3})", text, 1, true);
		var resultCode = code.len[1] ? val(mid(text, code.pos[2], code.len[2])) : 0;
		var named = reFind("(javax\.naming\.[A-Za-z]+Exception|javax\.net\.ssl\.[A-Za-z]+Exception|java\.net\.[A-Za-z]+Exception)", type & " " & text, 1, true);
		var failureType = named.len[1] ? mid(type & " " & text, named.pos[2], named.len[2]) : (isSimpleValue(type) ? left(type, 80) : "");
		if (resultCode == 0 && findNoCase("AuthenticationException", failureType)) resultCode = 49;
		var ad = reFind("data ([0-9a-fA-F]{1,4})[,\s]", text & " ", 1, true);
		return {
			"failureType": failureType,
			"resultCode": resultCode,
			"directoryCode": ad.len[1] ? lCase(mid(text & " ", ad.pos[2], ad.len[2])) : ""
		};
	}

	private void function unavailable(required string reason, required struct failed) {
		variables.logger.error("ldap.unavailable", {
			"reason": arguments.reason,
			"failureType": arguments.failed.failureType,
			"resultCode": arguments.failed.resultCode,
			"directoryCode": arguments.failed.directoryCode
		});
		throw(type = "ICFWalk.Directory", message = "The directory could not be reached or refused the request.", errorcode = arguments.reason);
	}

	private void function closeQuietly(any ctx) {
		if (!structKeyExists(arguments, "ctx") || !isObject(arguments.ctx)) return;
		try { arguments.ctx.close(); } catch (any ignored) {}
	}

	private boolean function hasControlCharacter(required string text) {
		return javaCast("string", arguments.text).matches("(?s).*\p{Cntrl}.*");
	}
}
