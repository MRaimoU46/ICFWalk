// LDAP sign-in over HTTP (ICFWALK_SSO_MODE=ldap) against the running application and the local LDAPS
// test directory (tools/runtime/ldap-up.sh; accounts in tests/fixtures/ldap/directory.ldif).
//
// Runs only when the application was started in ldap mode, which is its own run (docs/LOCAL_SETUP.md,
// "LDAP sign-in"); anywhere else it skips, and ICFWALK_REQUIRE_LDAP=1 turns that skip into a failure.
// The CFML twins are tests/cfml/specs/LdapSignInTest.cfc (no directory) and LdapDirectoryTest.cfc.
//
// Fixture accounts sign in as their employeeID, "ldapfx-9100nn", so the verification-only cleanup
// with tag "ldapfx" removes every account, walk, assignment and org unit this file leaves behind.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { api, baseUrl, ldapModeUp, loadRuntimeEnv, requireLdap } from "./helpers.mjs";

const env = loadRuntimeEnv();
const token = env.ICFWALK_MAINTENANCE_TOKEN || "";
const password = env.ICFWALK_TEST_LDAP_USER_PASSWORD || "";
const FIXTURE_TAG = "ldapfx";
const run = Date.now().toString(36);

const up = await ldapModeUp(env);
if (requireLdap(env) && (!up || !token || !password)) {
  throw new Error(`ICFWALK_REQUIRE_LDAP is set but the application is not in ldap mode at ${baseUrl(env)}, or the maintenance token or the test directory's password is missing`);
}
const skip = !up ? `application not in ldap mode at ${baseUrl(env)}` : !token ? "no maintenance token" : !password ? "the test directory has not run (tools/runtime/ldap-up.sh)" : false;

/** A browser's cookies for one person: every Set-Cookie is kept and sent back. */
function jar() {
  const cookies = new Map();
  return {
    header() { return [...cookies.entries()].map(([k, v]) => `${k}=${v}`).join("; "); },
    absorb(response) {
      for (const line of response.headers.getSetCookie ? response.headers.getSetCookie() : []) {
        const [pair] = line.split(";");
        const eq = pair.indexOf("=");
        cookies.set(pair.slice(0, eq).trim(), pair.slice(eq + 1).trim());
      }
    },
    snapshot() { return new Map(cookies); },
  };
}

async function call(method, path, { cookieJar, body, csrf, rawBody, extraHeaders = {} } = {}) {
  const headers = { Accept: "application/json", ...extraHeaders };
  if (body !== undefined || rawBody !== undefined) headers["Content-Type"] = "application/json";
  if (csrf) headers["X-ICFWalk-CSRF-Token"] = csrf;
  if (cookieJar && cookieJar.header()) headers.Cookie = cookieJar.header();
  const response = await fetch(`${baseUrl(env)}/index.cfm${path}`, {
    method, headers, body: rawBody !== undefined ? rawBody : body === undefined ? undefined : JSON.stringify(body),
  });
  if (cookieJar) cookieJar.absorb(response);
  const text = await response.text();
  let json = null;
  try { json = JSON.parse(text); } catch { json = null; }
  return { status: response.status, json, text, response };
}

/** A fresh browser: the anonymous session and its sign-in token. */
async function freshSession() {
  const cookieJar = jar();
  const options = await call("GET", "/api/auth/sign-in", { cookieJar });
  assert.equal(options.status, 200, options.text);
  assert.equal(options.json.method, "password");
  assert.match(options.json.csrfToken, /^[0-9a-f]{64}$/);
  return { cookieJar, signInToken: options.json.csrfToken };
}

async function signIn(username, secret, session) {
  const s = session || await freshSession();
  const r = await call("POST", "/api/auth/sign-in", { cookieJar: s.cookieJar, csrf: s.signInToken, body: { username, password: secret } });
  return { ...r, session: s };
}

async function cleanup() {
  const r = await api(env, "POST", "/api/maintenance/identity/cleanup-fixtures", { token, body: { tag: FIXTURE_TAG } });
  assert.equal(r.status, 200, r.text);
}

before(async () => {
  if (skip) return;
  await cleanup();
  const units = await api(env, "POST", "/api/maintenance/org-units/import", { token, body: { orgUnits: [
    { code: `${FIXTURE_TAG}-district`, type: "DISTRICT", name: "LDAP fixture district", parentCode: null },
    { code: `${FIXTURE_TAG}-school`, type: "SCHOOL", name: "LDAP fixture school", parentCode: `${FIXTURE_TAG}-district` },
  ] } });
  assert.equal(units.status, 200, units.text);
  // Roles are given by permanent ID before the first sign-in, the way an administrator prepares an
  // account; the sign-in then finds the account rather than provisioning a new one.
  const u = await api(env, "POST", "/api/maintenance/identity/provision-user", { token, body: { subject: "ldapfx-910001", displayName: "Pat Walker" } });
  assert.ok(u.status === 201 || u.status === 200, u.text);
  const a = await api(env, "POST", "/api/maintenance/identity/assign-role", { token, body: { subject: "ldapfx-910001", roleCode: "SCHOOL_WALK_REPORT", orgUnitCode: `${FIXTURE_TAG}-school` } });
  assert.equal(a.status, 201, a.text);
});

after(async () => {
  if (!skip) await cleanup();
});

test("the page loads before sign-in and says how people sign in; the API does not", { skip }, async () => {
  const page = await fetch(`${baseUrl(env)}/index.cfm/`, { headers: { Accept: "text/html" } });
  assert.equal(page.status, 200);
  const html = await page.text();
  assert.match(html, /data-sign-in="password"/);
  assert.match(html, /id="sign-in-dialog"/);
  assert.doesNotMatch(html, /\{\{/, "every placeholder was filled");
  for (const path of ["/api/me", "/api/instrument/current", "/api/walks", "/api/reports/options"]) {
    const r = await call("GET", path);
    assert.equal(r.status, 401, `${path} ${r.text}`);
    assert.equal(r.json.error.code, "UNAUTHENTICATED");
  }
  const health = await call("GET", "/api/health");
  assert.equal(health.status, 200);
});

test("a sign-in without this session's sign-in token is refused before its body is read", { skip }, async () => {
  const none = await call("POST", "/api/auth/sign-in", { body: { username: "patwalker", password } });
  assert.equal(none.status, 403);
  assert.equal(none.json.error.code, "CSRF_TOKEN_INVALID");
  const other = await freshSession();
  const mine = await freshSession();
  const crossed = await call("POST", "/api/auth/sign-in", { cookieJar: mine.cookieJar, csrf: other.signInToken, body: { username: "patwalker", password } });
  assert.equal(crossed.status, 403, "another session's token is not this session's");
  // A declared body far over the route's limit, without the token: refused 403, never 413, because
  // the token is checked before the body is looked at.
  const big = await call("POST", "/api/auth/sign-in", { cookieJar: mine.cookieJar, rawBody: `{"username":"x","password":"${"p".repeat(10000)}"}` });
  assert.equal(big.status, 403);
  const tooLarge = await call("POST", "/api/auth/sign-in", { cookieJar: mine.cookieJar, csrf: mine.signInToken, rawBody: `{"username":"x","password":"${"p".repeat(10000)}"}` });
  assert.equal(tooLarge.status, 413);
  assert.equal(tooLarge.json.error.code, "SIGN_IN_TOO_LARGE");
});

test("a wrong password, an unknown name and a student all get the same answer", { skip }, async () => {
  const wrong = await signIn("patwalker", `${password}x`);
  const unknown = await signIn(`nobody${run}`, password);
  const student = await signIn("samstudent", password);
  const computer = await signIn("walkcart01", password);
  for (const r of [wrong, unknown, student, computer]) {
    assert.equal(r.status, 401, r.text);
    assert.equal(r.json.error.code, "SIGN_IN_FAILED");
    assert.equal(r.json.error.message, "The username or password is incorrect.");
    assert.deepEqual(Object.keys(r.json.error).sort(), ["code", "correlationId", "details", "message"]);
  }
  const me = await call("GET", "/api/me", { cookieJar: wrong.session.cookieJar });
  assert.equal(me.status, 401, "a refused sign-in starts no session");
  const blank = await signIn("patwalker", "");
  assert.equal(blank.status, 400);
  assert.equal(blank.json.error.code, "SIGN_IN_INCOMPLETE");
  const spaces = await signIn("   ", password);
  assert.equal(spaces.status, 400);
});

test("a typed name with filter characters matches nobody", { skip }, async () => {
  for (const name of ["*", "pat*", "*)(employeeID=*", "patwalker)(|(sAMAccountName=*"]) {
    const r = await signIn(name, password);
    assert.equal(r.status, 401, `${name}: ${r.text}`);
    assert.equal(r.json.error.code, "SIGN_IN_FAILED");
  }
});

test("the right password signs in: a new session, the employeeID account, its roles", { skip }, async () => {
  const session = await freshSession();
  const before = session.cookieJar.snapshot();
  const r = await signIn("patwalker", password, session);
  assert.equal(r.status, 200, r.text);
  assert.equal(r.json.signedIn, true);
  assert.equal(r.json.user.displayName, "Pat Walker");
  assert.match(r.json.csrfToken, /^[0-9a-f]{64}$/);
  assert.notEqual(r.json.csrfToken, session.signInToken, "the sign-in token is not the session's token");
  const after = session.cookieJar.snapshot();
  assert.ok([...after.entries()].some(([k, v]) => before.has(k) && before.get(k) !== v), "the session id was rotated at sign-in");
  const flags = r.response.headers.getSetCookie().join("\n");
  assert.match(flags, /HttpOnly/i);
  assert.match(flags, /SameSite=Lax/i);
  const me = await call("GET", "/api/me", { cookieJar: session.cookieJar });
  assert.equal(me.status, 200, me.text);
  assert.equal(me.json.identityProvider, "ldap");
  assert.equal(me.json.user.userId, r.json.user.userId);
  assert.ok(me.json.assignments.some((x) => x.roleCode === "SCHOOL_WALK_REPORT"), "the role given by employeeID before the first sign-in");
  const walks = await call("GET", "/api/walks", { cookieJar: session.cookieJar });
  assert.equal(walks.status, 200, walks.text);
  // The same person, written the other ways people type it, is the same account.
  for (const name of ["PATWALKER", "ADMIN\\patwalker", "patwalker@icfwalk.test"]) {
    const again = await signIn(name, password);
    assert.equal(again.status, 200, `${name}: ${again.text}`);
    assert.equal(again.json.user.userId, r.json.user.userId, name);
  }
  // A state-changing request needs the session's CSRF token, as always; signing out ends the session.
  const refused = await call("POST", "/api/auth/sign-out", { cookieJar: session.cookieJar });
  assert.equal(refused.status, 403);
  const out = await call("POST", "/api/auth/sign-out", { cookieJar: session.cookieJar, csrf: r.json.csrfToken });
  assert.equal(out.status, 200, out.text);
  const gone = await call("GET", "/api/me", { cookieJar: session.cookieJar });
  assert.equal(gone.status, 401);
});

test("a first sign-in provisions an account with no roles", { skip }, async () => {
  const r = await signIn("caseynorole", password);
  assert.equal(r.status, 200, r.text);
  const me = await call("GET", "/api/me", { cookieJar: r.session.cookieJar });
  assert.equal(me.status, 200);
  assert.equal(me.json.assignments.length, 0);
  const walks = await call("GET", "/api/walks", { cookieJar: r.session.cookieJar });
  assert.equal(walks.status, 403, "signed in is not the same as allowed in");
  const shell = await fetch(`${baseUrl(env)}/index.cfm/`, { headers: { Cookie: r.session.cookieJar.header(), Accept: "text/html" } });
  assert.equal(shell.status, 200, "the page explains the missing role itself");
});

test("accounts that cannot be used are refused only after the right password", { skip }, async () => {
  for (const name of ["leenoid", "daleduplicate", "drewduplicate", "danadisabled"]) {
    const wrong = await signIn(name, `${password}x`);
    assert.equal(wrong.status, 401, `${name} with a wrong password says nothing about the account`);
    const right = await signIn(name, password);
    assert.equal(right.status, 403, `${name}: ${right.text}`);
    assert.equal(right.json.error.code, "ACCOUNT_NOT_ELIGIBLE");
    const me = await call("GET", "/api/me", { cookieJar: right.session.cookieJar });
    assert.equal(me.status, 401, `${name} got no session`);
  }
});

test("after the maximum failures a name is held, however it is written, with Retry-After", { skip }, async () => {
  // A name that does not exist is held exactly like one that does, so this per-run name proves the
  // rule without locking a fixture account for the next run.
  const name = `throttle${run}`;
  for (let i = 1; i <= 4; i++) {
    const r = await signIn(name, `wrong ${i}`);
    assert.equal(r.status, 401, `attempt ${i}: ${r.text}`);
  }
  for (const variant of [name, name.toUpperCase(), `ADMIN\\${name}`, `${name}@icfwalk.test`]) {
    const held = await signIn(variant, "wrong again");
    assert.equal(held.status, 429, `${variant}: ${held.text}`);
    assert.equal(held.json.error.code, "SIGN_IN_THROTTLED");
    const retryAfter = Number(held.response.headers.get("retry-after"));
    assert.ok(retryAfter > 0 && retryAfter <= 15 * 60, `Retry-After ${retryAfter}`);
    assert.equal(held.json.error.details.retryAfterSeconds, retryAfter);
    assert.match(held.json.error.message, /Wait \d+ minutes? and try again/);
  }
  const other = await signIn(`other${run}`, "wrong");
  assert.equal(other.status, 401, "other names are not held");
});
