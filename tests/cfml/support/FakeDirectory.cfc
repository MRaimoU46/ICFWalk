/**
 * Stand-in for LdapDirectory (LDAP sign-in specs): the same lookup() and verifyPassword() answers,
 * from accounts the spec declares, and a record of every call, so a spec can prove what was or was
 * not sent to the directory rather than infer it from an outcome.
 *
 *   account(loginName, values)   declares an entry; values may set dn, subject, displayName,
 *                                commonName, email, disabled, subjectMatches (default 1 when a
 *                                subject is set, else 0), password, and rightPasswordCode: an Active
 *                                Directory sub-code the bind answers with for the RIGHT password
 *                                (532 expired, 773 must change, 533 disabled, 701 account expired)
 *   failWith(stage, reason)      the next and every later lookup (stage "lookup") or verifyPassword
 *                                (stage "verify") raises ICFWalk.Directory with that reason
 *
 * TEST-ONLY. Lives under tests/cfml; nothing in src/ references it.
 */
component output="false" {

	public FakeDirectory function init() {
		variables.accounts = {};
		variables.failures = {};
		variables.log = { "lookups": [], "verifies": [] };
		return this;
	}

	public FakeDirectory function account(required string loginName, struct values = {}) {
		var subject = structKeyExists(arguments.values, "subject") ? arguments.values.subject : "";
		variables.accounts[lCase(arguments.loginName)] = {
			"found": true,
			"ambiguous": false,
			"dn": structKeyExists(arguments.values, "dn") ? arguments.values.dn : "CN=" & arguments.loginName & ",OU=Staff,DC=fake,DC=test",
			"subject": subject,
			"displayName": structKeyExists(arguments.values, "displayName") ? arguments.values.displayName : "",
			"commonName": structKeyExists(arguments.values, "commonName") ? arguments.values.commonName : "",
			"email": structKeyExists(arguments.values, "email") ? arguments.values.email : "",
			"disabled": structKeyExists(arguments.values, "disabled") && arguments.values.disabled,
			"subjectMatches": structKeyExists(arguments.values, "subjectMatches") ? arguments.values.subjectMatches : (len(subject) ? 1 : 0),
			"password": structKeyExists(arguments.values, "password") ? arguments.values.password : "right password",
			"rightPasswordCode": structKeyExists(arguments.values, "rightPasswordCode") ? arguments.values.rightPasswordCode : ""
		};
		return this;
	}

	public FakeDirectory function failWith(required string stage, required string reason) {
		variables.failures[arguments.stage] = arguments.reason;
		return this;
	}

	public struct function lookup(required string loginName) {
		arrayAppend(variables.log.lookups, arguments.loginName);
		if (structKeyExists(variables.failures, "lookup")) {
			throw(type = "ICFWalk.Directory", message = "fake directory failure", errorcode = variables.failures.lookup);
		}
		var key = lCase(arguments.loginName);
		if (!structKeyExists(variables.accounts, key)) return { "found": false, "ambiguous": false };
		var found = duplicate(variables.accounts[key]);
		structDelete(found, "password");
		structDelete(found, "rightPasswordCode");
		return found;
	}

	public struct function verifyPassword(required string dn, required string password) {
		arrayAppend(variables.log.verifies, { "dn": arguments.dn, "passwordLength": len(arguments.password) });
		if (structKeyExists(variables.failures, "verify")) {
			throw(type = "ICFWalk.Directory", message = "fake directory failure", errorcode = variables.failures.verify);
		}
		for (var key in structKeyArray(variables.accounts)) {
			var entry = variables.accounts[key];
			if (entry.dn == arguments.dn) {
				if (len(arguments.password) && compare(arguments.password, entry.password) == 0) {
					if (len(entry.rightPasswordCode)) return { "valid": false, "reason": "invalid_credentials", "directoryCode": entry.rightPasswordCode };
					return { "valid": true, "reason": "", "directoryCode": "" };
				}
				return { "valid": false, "reason": "invalid_credentials", "directoryCode": "52e" };
			}
		}
		return { "valid": false, "reason": "invalid_credentials", "directoryCode": "" };
	}

	public struct function calls() { return duplicate(variables.log); }
}
