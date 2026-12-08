/**
 * A clock a spec moves by hand (SignInThrottle's `clock`), so a sign-in window can open and close
 * without waiting for it. TEST-ONLY.
 */
component output="false" {

	public ManualClock function init(numeric startMs = 1800000000000) {
		variables.at = arguments.startMs;
		return this;
	}

	public numeric function nowMs() { return variables.at; }

	public void function advance(required numeric ms) { variables.at = variables.at + arguments.ms; }
}
