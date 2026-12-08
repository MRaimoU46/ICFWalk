/**
 * Environment-driven configuration. Values come from real environment variables first, then
 * from an optional .env file (ICFWALK_ENV_FILE or <repo>/.env). No value is hard coded that
 * differs per deployment, and no secret is ever logged or echoed.
 *
 * Safety rules enforced here:
 *   - ICFWALK_ENVIRONMENT defaults to "production" so an unconfigured deployment fails closed.
 *   - The development identity stub (Phase 2) cannot be enabled in production; the application
 *     refuses to start with a configuration error (acceptance test AUTH-02).
 *   - Maintenance endpoints require an explicit enable flag and a token of at least 32
 *     characters, and are loopback-only unless explicitly allowed remotely.
 *   - The CFML test runner is never enabled in production.
 */
component output="false" {

	variables.VALID_ENVIRONMENTS = ["development", "test", "staging", "production"];
	variables.VALID_LOG_LEVELS = ["DEBUG", "INFO", "WARN", "ERROR"];
	// The owner-approved aggregate privacy minimum (docs/OPEN_DECISIONS.md). A floor, not a default.
	variables.APPROVED_REPORT_MINIMUM = 3;

	public ConfigLoader function init(required string repoRoot) {
		variables.repoRoot = arguments.repoRoot;
		variables.system = createObject("java", "java.lang.System");
		variables.envFileValues = {};
		variables.envFileLoaded = false;
		return this;
	}

	public struct function load() {
		var cfg = {};
		var errors = [];

		cfg["repoRoot"] = variables.repoRoot;
		cfg["environment"] = lCase(value("ICFWALK_ENVIRONMENT", "production"));
		if (!arrayContains(variables.VALID_ENVIRONMENTS, cfg.environment)) {
			arrayAppend(errors, "ICFWALK_ENVIRONMENT must be one of " & arrayToList(variables.VALID_ENVIRONMENTS, ", ") & ".");
		}
		cfg["isProduction"] = cfg.environment == "production";
		cfg["datasource"] = value("ICFWALK_DATASOURCE", "icfwalk");
		cfg["logLevel"] = uCase(value("ICFWALK_LOG_LEVEL", "INFO"));
		if (!arrayContains(variables.VALID_LOG_LEVELS, cfg.logLevel)) {
			arrayAppend(errors, "ICFWALK_LOG_LEVEL must be one of " & arrayToList(variables.VALID_LOG_LEVELS, ", ") & ".");
		}
		cfg["logName"] = value("ICFWALK_LOG_NAME", "icfwalk");

		cfg["instrumentConfigPath"] = value("ICFWALK_INSTRUMENT_CONFIG_PATH", variables.repoRoot & "config/instrument-config.json");
		cfg["instrumentConfigDirectory"] = getDirectoryFromPath(cfg.instrumentConfigPath);

		cfg["maintenanceEnabled"] = boolValue("ICFWALK_MAINTENANCE_ENABLED", false);
		cfg["maintenanceAllowRemote"] = boolValue("ICFWALK_MAINTENANCE_ALLOW_REMOTE", false);
		cfg["maintenanceToken"] = value("ICFWALK_MAINTENANCE_TOKEN", "");
		if (cfg.maintenanceEnabled && len(cfg.maintenanceToken) < 32) {
			arrayAppend(errors, "ICFWALK_MAINTENANCE_TOKEN must be at least 32 characters when maintenance endpoints are enabled.");
		}

		cfg["testsEnabled"] = boolValue("ICFWALK_TESTS_ENABLED", false) && !cfg.isProduction;

		// Phase 2 seam: the development identity stub. Validated now so that production can
		// never start with it enabled, even before the stub exists.
		cfg["devIdentityEnabled"] = boolValue("ICFWALK_DEV_IDENTITY_ENABLED", false);
		if (cfg.devIdentityEnabled && cfg.isProduction) {
			arrayAppend(errors, "ICFWALK_DEV_IDENTITY_ENABLED cannot be true in the production environment.");
		}
		if (cfg.devIdentityEnabled && cfg.environment != "development" && cfg.environment != "test") {
			arrayAppend(errors, "ICFWALK_DEV_IDENTITY_ENABLED is only permitted in the development or test environment.");
		}

		// Identity / SSO seam (Phase 2). The provider itself is not specified; the adapter contract is.
		cfg["ssoMode"] = lCase(value("ICFWALK_SSO_MODE", "header"));
		cfg["ssoSubjectHeader"] = value("ICFWALK_SSO_SUBJECT_HEADER", "X-Auth-Subject");
		cfg["ssoNameHeader"] = value("ICFWALK_SSO_NAME_HEADER", "X-Auth-Name");
		cfg["ssoEmailHeader"] = value("ICFWALK_SSO_EMAIL_HEADER", "X-Auth-Email");
		cfg["ssoSecretHeader"] = value("ICFWALK_SSO_SECRET_HEADER", "X-Auth-Proxy-Secret");
		cfg["ssoSharedSecret"] = value("ICFWALK_SSO_SHARED_SECRET", "");
		cfg["ssoTrustedProxies"] = value("ICFWALK_SSO_TRUSTED_PROXIES", "");
		cfg["autoProvisionUsers"] = boolValue("ICFWALK_AUTO_PROVISION_USERS", true);
		if (cfg.ssoMode != "header" && cfg.ssoMode != "ldap" && cfg.ssoMode != "development") {
			arrayAppend(errors, "ICFWALK_SSO_MODE must be 'header', 'ldap' or 'development'.");
		}
		loadLdap(cfg, errors);
		if (cfg.ssoMode == "development" && !cfg.devIdentityEnabled) {
			arrayAppend(errors, "ICFWALK_SSO_MODE=development requires ICFWALK_DEV_IDENTITY_ENABLED=true (never permitted in production).");
		}
		if (cfg.ssoMode == "header" && cfg.isProduction && !len(trim(cfg.ssoTrustedProxies))) {
			arrayAppend(errors, "ICFWALK_SSO_TRUSTED_PROXIES must list the SSO gateway/proxy addresses in production.");
		}
		if (len(cfg.ssoSharedSecret) && len(cfg.ssoSharedSecret) < 32) {
			arrayAppend(errors, "ICFWALK_SSO_SHARED_SECRET must be at least 32 characters when set.");
		}

		// Sessions and cookies.
		var timeoutMinutes = value("ICFWALK_SESSION_TIMEOUT_MINUTES", "60");
		cfg["sessionTimeoutMinutes"] = isNumeric(timeoutMinutes) && timeoutMinutes >= 5 && timeoutMinutes <= 720 ? int(timeoutMinutes) : 0;
		if (cfg.sessionTimeoutMinutes == 0) arrayAppend(errors, "ICFWALK_SESSION_TIMEOUT_MINUTES must be between 5 and 720.");
		cfg["cookieSecure"] = boolValue("ICFWALK_COOKIE_SECURE", true);
		if (!cfg.cookieSecure && cfg.isProduction) arrayAppend(errors, "ICFWALK_COOKIE_SECURE cannot be false in production.");

		// Open-decision seams (docs/OPEN_DECISIONS.md). Defaults are the documented safe defaults.
		cfg["placeholderWarningsBlockPublish"] = boolValue("ICFWALK_PLACEHOLDER_WARNINGS_BLOCK_PUBLISH", false);
		cfg["hiddenPeriodPolicy"] = value("ICFWALK_HIDDEN_PERIOD_POLICY", "RETAIN_HIDDEN");
		if (cfg.hiddenPeriodPolicy != "RETAIN_HIDDEN" && cfg.hiddenPeriodPolicy != "CLEAR") {
			arrayAppend(errors, "ICFWALK_HIDDEN_PERIOD_POLICY must be RETAIN_HIDDEN or CLEAR.");
		}
		// The instrument every walk is conducted against. Version selection, draft import, and draft
		// discard are all scoped to it so a second instrument sharing a version label can never be
		// selected or deleted in its place.
		cfg["instrumentCode"] = value("ICFWALK_INSTRUMENT_CODE", "ICFWALK");
		if (!len(trim(cfg.instrumentCode))) arrayAppend(errors, "ICFWALK_INSTRUMENT_CODE must not be blank.");

		// The dimension code whose value identifies the school a walk was conducted at. The current
		// instrument names it "school" (config/instrument-config.json); the seam lets a deployment
		// that renames it keep the org-unit consistency rule working.
		cfg["schoolDimensionCode"] = value("ICFWALK_SCHOOL_DIMENSION_CODE", "school");
		// Aggregate privacy minimum (docs/OPEN_DECISIONS.md: owner-approved k = 3). The fewest walks
		// a released block may hold, and the smallest count a released cell may show. Empty means
		// the approved 3. A deployment may raise it, never lower it: anything below 3 -- 0 included,
		// which used to mean "no suppression" -- and anything that is not a whole number refuses
		// startup rather than running with a weaker rule than the one approved.
		var suppression = trim(value("ICFWALK_REPORT_SUPPRESSION_THRESHOLD", ""));
		cfg["reportSuppressionThreshold"] = variables.APPROVED_REPORT_MINIMUM;
		if (reFind("^[0-9]{1,6}$", suppression) && int(suppression) >= variables.APPROVED_REPORT_MINIMUM) {
			cfg.reportSuppressionThreshold = int(suppression);
		} else if (len(suppression)) {
			arrayAppend(errors, "ICFWALK_REPORT_SUPPRESSION_THRESHOLD must be empty (the approved minimum of " & variables.APPROVED_REPORT_MINIMUM & " walks) or a whole number of walks of at least " & variables.APPROVED_REPORT_MINIMUM & ".");
		}
		cfg["outboundEmailEnabled"] = false; // Not configurable: no automatic outbound mail without separate authorization.

		// Phase 3 rendering seam: until Phase 6 publishes a version, non-production deployments may
		// render the newest DRAFT snapshot. Production always requires a PUBLISHED version.
		cfg["allowUnpublishedInstrument"] = boolValue("ICFWALK_ALLOW_UNPUBLISHED_INSTRUMENT", !cfg.isProduction);
		if (cfg.allowUnpublishedInstrument && cfg.isProduction) {
			arrayAppend(errors, "ICFWALK_ALLOW_UNPUBLISHED_INSTRUMENT cannot be true in the production environment.");
		}

		if (arrayLen(errors)) {
			throw(
				type = "ICFWalk.Configuration",
				message = "Invalid ICFWalk configuration: " & arrayToList(errors, " "),
				errorcode = "CONFIGURATION_INVALID"
			);
		}
		return cfg;
	}

	/**
	 * LDAP sign-in (ICFWALK_SSO_MODE=ldap). ICFWalk shows its own sign-in form and checks the
	 * username and password against the directory over LDAPS: a read-only service account finds the
	 * person under the search base, then a bind as that person checks the password. Every value is
	 * read in every mode, so the defaults are visible, but only ldap mode requires or validates them.
	 *
	 *   ICFWALK_LDAP_HOST            directory host name(s), comma separated (tried in order); no
	 *                                scheme or port. Always reached over LDAPS: there is no plain
	 *                                LDAP setting to turn on.
	 *   ICFWALK_LDAP_PORT            LDAPS port (636)
	 *   ICFWALK_LDAP_BASE_DN         where people are searched for (subtree); only accounts under it
	 *                                can sign in
	 *   ICFWALK_LDAP_BIND_DN         the read-only service account (DN, or user@domain in AD)
	 *   ICFWALK_LDAP_BIND_PASSWORD   its password (a secret: never logged or described)
	 *   ICFWALK_LDAP_LOGIN_ATTRIBUTE what people type to sign in (sAMAccountName)
	 *   ICFWALK_LDAP_SUBJECT_ATTRIBUTE  the permanent ID stored as app_user.identity_subject
	 *                                (employeeID); an account without one, or sharing one, cannot
	 *                                sign in
	 *   ICFWALK_LDAP_NAME_ATTRIBUTE  display name (displayName; cn when empty)
	 *   ICFWALK_LDAP_EMAIL_ATTRIBUTE email (mail)
	 *   ICFWALK_LDAP_USER_FILTER     which entries are people: (&(objectCategory=person)(objectClass=user))
	 *   ICFWALK_LDAP_TIMEOUT_SECONDS connect and read timeout for each directory request (10)
	 *   ICFWALK_SIGN_IN_MAX_FAILURES failed sign-ins for one username before ICFWalk stops sending
	 *                                that username's passwords to the directory (4). Keep it below
	 *                                the domain's account lockout threshold, so ICFWalk can never be
	 *                                the reason an account locks.
	 *   ICFWALK_SIGN_IN_WINDOW_MINUTES  how long those failures count, from the first (15)
	 */
	private void function loadLdap(required struct cfg, required array errors) {
		var ldap = arguments.cfg.ssoMode == "ldap";
		var hosts = [];
		for (var raw in listToArray(value("ICFWALK_LDAP_HOST", ""), ",")) {
			if (len(trim(raw))) arrayAppend(hosts, trim(raw));
		}
		arguments.cfg["ldapHosts"] = hosts;
		arguments.cfg["ldapPort"] = wholeNumber("ICFWALK_LDAP_PORT", 636, 1, 65535, ldap, arguments.errors);
		arguments.cfg["ldapBaseDn"] = trim(value("ICFWALK_LDAP_BASE_DN", ""));
		arguments.cfg["ldapBindDn"] = trim(value("ICFWALK_LDAP_BIND_DN", ""));
		arguments.cfg["ldapBindPassword"] = value("ICFWALK_LDAP_BIND_PASSWORD", "");
		arguments.cfg["ldapLoginAttribute"] = trim(value("ICFWALK_LDAP_LOGIN_ATTRIBUTE", "sAMAccountName"));
		arguments.cfg["ldapSubjectAttribute"] = trim(value("ICFWALK_LDAP_SUBJECT_ATTRIBUTE", "employeeID"));
		arguments.cfg["ldapNameAttribute"] = trim(value("ICFWALK_LDAP_NAME_ATTRIBUTE", "displayName"));
		arguments.cfg["ldapEmailAttribute"] = trim(value("ICFWALK_LDAP_EMAIL_ATTRIBUTE", "mail"));
		arguments.cfg["ldapUserFilter"] = trim(value("ICFWALK_LDAP_USER_FILTER", "(&(objectCategory=person)(objectClass=user))"));
		arguments.cfg["ldapTimeoutSeconds"] = wholeNumber("ICFWALK_LDAP_TIMEOUT_SECONDS", 10, 1, 60, ldap, arguments.errors);
		arguments.cfg["signInMaxFailures"] = wholeNumber("ICFWALK_SIGN_IN_MAX_FAILURES", 4, 1, 50, ldap, arguments.errors);
		arguments.cfg["signInWindowMinutes"] = wholeNumber("ICFWALK_SIGN_IN_WINDOW_MINUTES", 15, 1, 1440, ldap, arguments.errors);
		if (!ldap) return;

		if (!arrayLen(hosts)) arrayAppend(arguments.errors, "ICFWALK_LDAP_HOST must name the directory server in ldap mode.");
		if (arrayLen(hosts) > 5) arrayAppend(arguments.errors, "ICFWALK_LDAP_HOST may list at most 5 servers.");
		for (var host in hosts) {
			if (!reFind("^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$", host)) {
				arrayAppend(arguments.errors, "ICFWALK_LDAP_HOST must be host names only (no ldap:// and no port; the port is ICFWALK_LDAP_PORT).");
				break;
			}
		}
		for (var dnSetting in [["ICFWALK_LDAP_BASE_DN", arguments.cfg.ldapBaseDn], ["ICFWALK_LDAP_BIND_DN", arguments.cfg.ldapBindDn]]) {
			if (!len(dnSetting[2])) arrayAppend(arguments.errors, dnSetting[1] & " is required in ldap mode.");
			else if (len(dnSetting[2]) > 1024 || hasControlCharacter(dnSetting[2])) arrayAppend(arguments.errors, dnSetting[1] & " is not a valid name.");
		}
		if (!len(arguments.cfg.ldapBindPassword)) arrayAppend(arguments.errors, "ICFWALK_LDAP_BIND_PASSWORD is required in ldap mode.");
		for (var attributeSetting in [
			["ICFWALK_LDAP_LOGIN_ATTRIBUTE", arguments.cfg.ldapLoginAttribute],
			["ICFWALK_LDAP_SUBJECT_ATTRIBUTE", arguments.cfg.ldapSubjectAttribute],
			["ICFWALK_LDAP_NAME_ATTRIBUTE", arguments.cfg.ldapNameAttribute],
			["ICFWALK_LDAP_EMAIL_ATTRIBUTE", arguments.cfg.ldapEmailAttribute]
		]) {
			if (!reFind("^[A-Za-z][A-Za-z0-9-]{0,63}$", attributeSetting[2])) arrayAppend(arguments.errors, attributeSetting[1] & " must be an attribute name.");
		}
		var filter = arguments.cfg.ldapUserFilter;
		var depth = 0;
		var balanced = len(filter) > 1 && len(filter) <= 1024 && left(filter, 1) == "(" && right(filter, 1) == ")" && !hasControlCharacter(filter);
		for (var i = 1; balanced && i <= len(filter); i++) {
			var ch = mid(filter, i, 1);
			if (ch == "(") depth++;
			else if (ch == ")") depth--;
			if (depth < 0 || (depth == 0 && i < len(filter))) balanced = false;
		}
		if (!balanced || depth != 0) arrayAppend(arguments.errors, "ICFWALK_LDAP_USER_FILTER must be one parenthesized LDAP filter.");
	}

	private boolean function hasControlCharacter(required string text) {
		return javaCast("string", arguments.text).matches("(?s).*\p{Cntrl}.*");
	}

	/** A whole-number setting within [minimum, maximum], or its default when unset. */
	private numeric function wholeNumber(required string name, required numeric defaultValue, required numeric minimum, required numeric maximum, required boolean enforce, required array errors) {
		var raw = trim(value(arguments.name, ""));
		if (!len(raw)) return arguments.defaultValue;
		if (reFind("^[0-9]{1,6}$", raw) && int(raw) >= arguments.minimum && int(raw) <= arguments.maximum) return int(raw);
		if (arguments.enforce) arrayAppend(arguments.errors, arguments.name & " must be a whole number from " & arguments.minimum & " to " & arguments.maximum & ".");
		return arguments.defaultValue;
	}

	/**
	 * Returns a redacted copy suitable for diagnostics. Secrets are never included.
	 */
	public struct function describe(required struct cfg) {
		return {
			"environment": arguments.cfg.environment,
			"datasource": arguments.cfg.datasource,
			"logLevel": arguments.cfg.logLevel,
			"maintenanceEnabled": arguments.cfg.maintenanceEnabled,
			"maintenanceAllowRemote": arguments.cfg.maintenanceAllowRemote,
			"testsEnabled": arguments.cfg.testsEnabled,
			"devIdentityEnabled": arguments.cfg.devIdentityEnabled,
			"ssoMode": arguments.cfg.ssoMode,
			"ssoTrustedProxiesConfigured": len(trim(arguments.cfg.ssoTrustedProxies)) > 0,
			"ssoSharedSecretConfigured": len(arguments.cfg.ssoSharedSecret) > 0,
			"autoProvisionUsers": arguments.cfg.autoProvisionUsers,
			"ldapHostCount": arrayLen(arguments.cfg.ldapHosts),
			"ldapPort": arguments.cfg.ldapPort,
			"ldapBaseDnConfigured": len(arguments.cfg.ldapBaseDn) > 0,
			"ldapBindDnConfigured": len(arguments.cfg.ldapBindDn) > 0,
			"ldapBindPasswordConfigured": len(arguments.cfg.ldapBindPassword) > 0,
			"ldapLoginAttribute": arguments.cfg.ldapLoginAttribute,
			"ldapSubjectAttribute": arguments.cfg.ldapSubjectAttribute,
			"ldapTimeoutSeconds": arguments.cfg.ldapTimeoutSeconds,
			"signInMaxFailures": arguments.cfg.signInMaxFailures,
			"signInWindowMinutes": arguments.cfg.signInWindowMinutes,
			"sessionTimeoutMinutes": arguments.cfg.sessionTimeoutMinutes,
			"cookieSecure": arguments.cfg.cookieSecure,
			"placeholderWarningsBlockPublish": arguments.cfg.placeholderWarningsBlockPublish,
			"hiddenPeriodPolicy": arguments.cfg.hiddenPeriodPolicy,
			"instrumentCode": arguments.cfg.instrumentCode,
			"schoolDimensionCode": arguments.cfg.schoolDimensionCode,
			"reportSuppressionThreshold": arguments.cfg.reportSuppressionThreshold,
			"allowUnpublishedInstrument": arguments.cfg.allowUnpublishedInstrument
		};
	}

	// ---------------------------------------------------------------------------------------
	// Lookup helpers
	// ---------------------------------------------------------------------------------------

	public string function value(required string name, string defaultValue = "") {
		var v = variables.system.getenv(arguments.name);
		if (structKeyExists(local, "v") && len(v)) return v;
		loadEnvFile();
		if (structKeyExists(variables.envFileValues, arguments.name) && len(variables.envFileValues[arguments.name])) {
			return variables.envFileValues[arguments.name];
		}
		return arguments.defaultValue;
	}

	public boolean function boolValue(required string name, boolean defaultValue = false) {
		var v = lCase(trim(value(arguments.name, "")));
		if (!len(v)) return arguments.defaultValue;
		return v == "true" || v == "1" || v == "yes" || v == "on";
	}

	private void function loadEnvFile() {
		if (variables.envFileLoaded) return;
		variables.envFileLoaded = true;
		var path = variables.system.getenv("ICFWALK_ENV_FILE");
		if (!structKeyExists(local, "path") || !len(path)) path = variables.repoRoot & ".env";
		if (!fileExists(path)) return;
		variables.envFileValues = parseEnvText(fileRead(path, "utf-8"));
	}

	/**
	 * Parses KEY=VALUE lines. Supports comments (#), optional "export " prefix, and single or
	 * double quoted values. Later duplicates win.
	 */
	public struct function parseEnvText(required string text) {
		var out = {};
		var lines = listToArray(replace(arguments.text, chr(13), "", "all"), chr(10));
		for (var line in lines) {
			line = trim(line);
			if (!len(line) || left(line, 1) == "##") continue;
			if (left(line, 7) == "export ") line = trim(mid(line, 8, len(line)));
			var eqAt = find("=", line);
			if (eqAt <= 1) continue;
			var key = trim(left(line, eqAt - 1));
			var raw = trim(mid(line, eqAt + 1, len(line)));
			if (len(raw) >= 2 && ((left(raw, 1) == '"' && right(raw, 1) == '"') || (left(raw, 1) == "'" && right(raw, 1) == "'"))) {
				raw = mid(raw, 2, len(raw) - 2);
			}
			out[key] = raw;
		}
		return out;
	}
}
