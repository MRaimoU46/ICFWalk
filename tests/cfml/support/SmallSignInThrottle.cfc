/**
 * SignInThrottle with room for three names, so a spec can fill it and watch what is dropped.
 * TEST-ONLY.
 */
component extends="icfwalk.identity.SignInThrottle" output="false" {

	variables.MAX_ENTRIES = 3;
}
