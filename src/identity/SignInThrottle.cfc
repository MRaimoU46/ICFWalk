/**
 * Counts failed sign-ins per username so ICFWalk stops sending a username's passwords to the
 * directory after ICFWALK_SIGN_IN_MAX_FAILURES failures within ICFWALK_SIGN_IN_WINDOW_MINUTES
 * (counted from the first failure). The directory has its own account lockout; this keeps ICFWalk
 * below it, so a mistyped password here, or someone guessing at a name, never locks a person out
 * of their district account. While a username is held, a sign-in for it is answered 429 without
 * contacting the directory, right password or not.
 *
 * A failure is any refused credential, including a username that does not exist, so the answers
 * never differ between existing and unknown names. A successful sign-in clears the count. Accounts
 * that are refused for eligibility (no permanent ID, a shared one, disabled) are not counted: their
 * password was right.
 *
 * The count lives in memory on this server: a restart clears it, and with several ColdFusion
 * servers each keeps its own (docs/OPERATIONS.md). It holds at most MAX_ENTRIES names; past that,
 * expired entries go first and then the oldest. Every read and write is under one named lock.
 */
component output="false" {

	variables.MAX_ENTRIES = 10000;

	/**
	 * @clock an object with nowMs() (tests); omitted, the system clock.
	 */
	public SignInThrottle function init(required numeric maxFailures, required numeric windowSeconds, any clock) {
		variables.maxFailures = arguments.maxFailures;
		variables.windowMs = arguments.windowSeconds * 1000;
		variables.clock = structKeyExists(arguments, "clock") && isObject(arguments.clock) ? arguments.clock : "";
		variables.System = createObject("java", "java.lang.System");
		variables.entries = {};
		variables.lockName = "icfwalk-sign-in-throttle-" & createUUID();
		return this;
	}

	/** { allowed, retryAfterSeconds } for a username key. */
	public struct function check(required string key) {
		var at = nowMs();
		var answer = { "allowed": true, "retryAfterSeconds": 0 };
		lock name="#variables.lockName#" type="exclusive" timeout="10" {
			var entry = live(arguments.key, at);
			if (!structIsEmpty(entry) && entry.failures >= variables.maxFailures) {
				answer = { "allowed": false, "retryAfterSeconds": max(1, ceiling((entry.startedAt + variables.windowMs - at) / 1000)) };
			}
		}
		return answer;
	}

	/** Counts a failure; returns the failures now counted for the key in its window. */
	public numeric function recordFailure(required string key) {
		var at = nowMs();
		var counted = 0;
		lock name="#variables.lockName#" type="exclusive" timeout="10" {
			var entry = live(arguments.key, at);
			if (structIsEmpty(entry)) {
				if (structCount(variables.entries) >= variables.MAX_ENTRIES) prune(at);
				entry = { "failures": 0, "startedAt": at };
			}
			entry.failures = entry.failures + 1;
			variables.entries[arguments.key] = entry;
			counted = entry.failures;
		}
		return counted;
	}

	public void function recordSuccess(required string key) {
		lock name="#variables.lockName#" type="exclusive" timeout="10" {
			structDelete(variables.entries, arguments.key);
		}
	}

	public numeric function size() {
		var n = 0;
		lock name="#variables.lockName#" type="exclusive" timeout="10" {
			n = structCount(variables.entries);
		}
		return n;
	}

	// ---- internals (called with the lock held) -----------------------------------------------------

	/** The key's entry while its window is open, else {} (an expired entry is dropped). */
	private struct function live(required string key, required numeric at) {
		if (!structKeyExists(variables.entries, arguments.key)) return {};
		var entry = variables.entries[arguments.key];
		if (arguments.at - entry.startedAt >= variables.windowMs) {
			structDelete(variables.entries, arguments.key);
			return {};
		}
		return entry;
	}

	private void function prune(required numeric at) {
		for (var key in structKeyArray(variables.entries)) {
			if (arguments.at - variables.entries[key].startedAt >= variables.windowMs) structDelete(variables.entries, key);
		}
		if (structCount(variables.entries) < variables.MAX_ENTRIES) return;
		var held = variables.entries;
		var keys = structKeyArray(held);
		arraySort(keys, function(a, b) { return sgn(held[a].startedAt - held[b].startedAt); });
		var excess = arrayLen(keys) - variables.MAX_ENTRIES + 1;
		for (var i = 1; i <= excess; i++) structDelete(variables.entries, keys[i]);
	}

	private numeric function nowMs() {
		if (isObject(variables.clock)) return variables.clock.nowMs();
		return variables.System.currentTimeMillis();
	}
}
