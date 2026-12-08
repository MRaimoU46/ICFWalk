// LDAP sign-in in the browser (ICFWALK_SSO_MODE=ldap): the dialog on first visit, its errors and its
// accessibility; a session that ends in the middle of a walk, where signing in again sends the edit
// that found the session gone, once, and Cancel keeps it on the page; someone else signing in on that
// dialog, who never receives this page's work; signing out; and an account with no role.
//
// Runs only against an application started in ldap mode with the local test directory
// (tools/runtime/ldap-up.sh; docs/LOCAL_SETUP.md, "LDAP sign-in"); anywhere else it skips, and
// ICFWALK_REQUIRE_LDAP=1 makes that a failure. The HTTP twin is tests/node/ldap-sign-in.test.mjs.
//
// A session "ends" here the way the browser experiences an idle timeout or a server restart: its
// cookies stop naming a live session (the context's cookies are cleared).
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { api, baseUrl, ldapModeUp, loadRuntimeEnv, requireLdap, screenshotDir } from "./helpers.mjs";

const require = createRequire(import.meta.url);
const env = loadRuntimeEnv();
const token = env.ICFWALK_MAINTENANCE_TOKEN || "";
const password = env.ICFWALK_TEST_LDAP_USER_PASSWORD || "";
const FIXTURE_TAG = "ldapfx";

let chromium = null;
try { ({ chromium } = require("playwright")); } catch { chromium = null; }

const up = await ldapModeUp(env);
if (requireLdap(env) && (!up || !token || !password || !chromium)) {
  throw new Error(`ICFWALK_REQUIRE_LDAP is set but the application is not in ldap mode at ${baseUrl(env)}, or the maintenance token, the test directory's password or Playwright is missing`);
}
const skip = !chromium ? "playwright is not installed" : !up ? `application not in ldap mode at ${baseUrl(env)}` : !token ? "no maintenance token" : !password ? "the test directory has not run (tools/runtime/ldap-up.sh)" : false;

const home = `${baseUrl(env)}/index.cfm/`;
let browser;
const pageErrors = [];

const dialogOpen = (p) => p.waitForSelector("#sign-in-dialog[open]", { timeout: 20000 });
const dialogClosed = (p) => p.waitForFunction(() => !document.getElementById("sign-in-dialog").open, null, { timeout: 20000 });
const waitStatus = (p, re) => p.waitForFunction((src) => new RegExp(src).test(document.getElementById("save-status").textContent), re.source, { timeout: 20000 });
const expand = (p, key) => p.click(`[data-section-key="${key}"] > h2 > .acc-head, [data-section-key="${key}"] > h3 > .acc-head`);
const NOTES = '[data-item-key="comp_s1_notes"] textarea';

async function newPage(viewport = { width: 1280, height: 900 }) {
  const context = await browser.newContext({ viewport });
  const page = await context.newPage();
  page.on("pageerror", (e) => pageErrors.push(`pageerror: ${e.message}`));
  return { context, page };
}

async function signInThroughDialog(page, username, secret = password) {
  await dialogOpen(page);
  await page.fill("#sign-in-username", username);
  await page.fill("#sign-in-password", secret);
  await page.click("#sign-in-submit");
}

/** The server's copy of a walk, read in a session of its own (not the page's). */
async function serverWalk(id, username = "patwalker") {
  const cookies = new Map();
  const absorb = (r) => { for (const line of r.headers.getSetCookie()) { const [pair] = line.split(";"); const eq = pair.indexOf("="); cookies.set(pair.slice(0, eq), pair.slice(eq + 1)); } };
  const cookie = () => [...cookies.entries()].map(([k, v]) => `${k}=${v}`).join("; ");
  const options = await fetch(`${baseUrl(env)}/index.cfm/api/auth/sign-in`, { headers: { Accept: "application/json" } });
  absorb(options);
  const { csrfToken } = await options.json();
  const signedIn = await fetch(`${baseUrl(env)}/index.cfm/api/auth/sign-in`, {
    method: "POST",
    headers: { Accept: "application/json", "Content-Type": "application/json", "X-ICFWalk-CSRF-Token": csrfToken, Cookie: cookie() },
    body: JSON.stringify({ username, password }),
  });
  absorb(signedIn);
  assert.equal(signedIn.status, 200);
  const r = await fetch(`${baseUrl(env)}/index.cfm/api/walks/${id}`, { headers: { Accept: "application/json", Cookie: cookie() } });
  assert.equal(r.status, 200);
  return (await r.json()).walk;
}

/** Every walk save the page sends from now on, with its answer. */
function recordSaves(page) {
  const seen = [];
  page.on("response", async (res) => {
    const req = res.request();
    if (req.method() !== "PUT" || !/\/api\/walks\//.test(req.url())) return;
    let code = null;
    try { code = (await res.json())?.error?.code ?? null; } catch { code = null; }
    seen.push({ status: res.status(), code, body: req.postDataJSON() });
  });
  return seen;
}

const notesIn = (walk) => JSON.stringify(walk.state);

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
  const u = await api(env, "POST", "/api/maintenance/identity/provision-user", { token, body: { subject: "ldapfx-910001", displayName: "Pat Walker" } });
  assert.ok(u.status === 201 || u.status === 200, u.text);
  const a = await api(env, "POST", "/api/maintenance/identity/assign-role", { token, body: { subject: "ldapfx-910001", roleCode: "SCHOOL_WALK_REPORT", orgUnitCode: `${FIXTURE_TAG}-school` } });
  assert.equal(a.status, 201, a.text);
  browser = await chromium.launch();
});

after(async () => {
  if (browser) await browser.close();
  if (!skip) await cleanup();
});

test("first visit: the dialog cannot be dismissed, explains each refusal, then opens My walks", { skip }, async () => {
  const { context, page } = await newPage();
  await page.goto(home);
  await dialogOpen(page);
  assert.equal(await page.isVisible("#sign-in-cancel"), false, "nothing to cancel back to");
  assert.equal(await page.evaluate(() => document.activeElement.id), "sign-in-username");
  assert.match(await page.textContent("#sign-in-intro"), /district username and password/);
  await page.keyboard.press("Escape");
  assert.equal(await page.evaluate(() => document.getElementById("sign-in-dialog").open), true, "Escape does not close it");

  await page.click("#sign-in-submit");
  assert.equal(await page.textContent("#sign-in-error"), "Enter your username and password.");
  assert.equal(await page.evaluate(() => document.activeElement.id), "sign-in-username");

  await page.fill("#sign-in-username", "patwalker");
  await page.fill("#sign-in-password", "not the password");
  await page.click("#sign-in-submit");
  await page.waitForFunction(() => document.getElementById("sign-in-error").textContent === "The username or password is incorrect.");
  assert.equal(await page.inputValue("#sign-in-password"), "", "the password field is emptied after every attempt");
  assert.equal(await page.evaluate(() => document.activeElement.id), "sign-in-password");
  assert.equal(await page.getAttribute("#sign-in-error", "role"), "alert", "the refusal is announced");

  // Keyboard only: type the password and press Enter.
  await page.focus("#sign-in-password");
  await page.keyboard.type(password);
  await page.keyboard.press("Enter");
  await dialogClosed(page);
  await page.waitForSelector("body[data-ready=true]", { timeout: 20000 });
  assert.equal(await page.textContent("#user-name"), "Pat Walker");
  assert.equal(await page.isVisible("#sign-out-btn"), true);
  assert.equal(await page.isVisible("#view-list"), true);
  assert.deepEqual(pageErrors, []);
  await context.close();
});

test("the sign-in dialog meets WCAG 2.1 AA (axe-core) and fits a phone", { skip }, async () => {
  const axeSource = fs.readFileSync(require.resolve("axe-core/axe.min.js"), "utf8");
  const dir = screenshotDir(env);
  fs.mkdirSync(dir, { recursive: true });
  for (const [label, viewport] of [["desktop", { width: 1280, height: 900 }], ["phone", { width: 375, height: 740 }]]) {
    const { context, page } = await newPage(viewport);
    await page.route("**/assets/js/axe.min.js", (route) => route.fulfill({ status: 200, contentType: "application/javascript", body: axeSource }));
    await page.goto(home);
    await dialogOpen(page);
    await page.fill("#sign-in-username", "patwalker");
    await page.fill("#sign-in-password", "not the password");
    await page.click("#sign-in-submit");
    await page.waitForFunction(() => !document.getElementById("sign-in-error").hidden);
    await page.addScriptTag({ url: `${baseUrl(env)}/assets/js/axe.min.js` });
    const violations = await page.evaluate(async () => {
      const r = await window.axe.run(document, { runOnly: { type: "tag", values: ["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"] } });
      return r.violations.map((v) => ({ id: v.id, impact: v.impact, nodes: v.nodes.length, help: v.help }));
    });
    assert.deepEqual(violations.filter((v) => v.impact === "serious" || v.impact === "critical"), [], `${label}: ${JSON.stringify(violations)}`);
    const box = await page.locator("#sign-in-dialog").boundingBox();
    assert.ok(box.x >= 0 && box.x + box.width <= viewport.width, `${label}: the dialog fits the width`);
    await page.screenshot({ path: path.join(dir, `sign-in-${label}.png`) });
    await context.close();
  }
});

test("a session that ends mid-walk: signing in again sends the waiting edit once; Cancel keeps it on the page", { skip }, async () => {
  const { context, page } = await newPage();
  await page.goto(home);
  await signInThroughDialog(page, "patwalker");
  await page.waitForSelector("body[data-ready=true]", { timeout: 20000 });
  await page.click("#new-walk-btn");
  await page.waitForSelector("#view-walk:not([hidden])");
  await expand(page, "part2");
  await expand(page, "s1");
  await page.fill(NOTES, "saved before the session ended");
  await waitStatus(page, /^All changes saved$/);
  const walkId = await page.evaluate(async () => {
    const r = await fetch(`${document.body.dataset.apiBase}/walks`, { headers: { Accept: "application/json" } });
    return (await r.json()).walks[0].id;
  });
  const saves = recordSaves(page);

  // The session ends. The next edit's autosave is refused 401, and the dialog asks for the password,
  // with the username already filled in and the page untouched behind it.
  await context.clearCookies();
  await page.fill(NOTES, "typed after the session ended");
  await dialogOpen(page);
  assert.match(await page.textContent("#sign-in-intro"), /session ended/);
  assert.equal(await page.inputValue("#sign-in-username"), "patwalker");
  assert.equal(await page.evaluate(() => document.activeElement.id), "sign-in-password");
  assert.equal(await page.isVisible("#sign-in-cancel"), true);
  await page.fill("#sign-in-password", password);
  await page.click("#sign-in-submit");
  await dialogClosed(page);
  await waitStatus(page, /^All changes saved$/);
  const accepted = saves.filter((s) => s.status === 200);
  assert.equal(accepted.length, 1, `exactly one save went through: ${JSON.stringify(saves.map((s) => s.status))}`);
  assert.ok(saves.some((s) => s.status === 401), "the save that found the session gone was refused unread");
  assert.match(notesIn(await serverWalk(walkId)), /typed after the session ended/);

  // Again, and this time Cancel: nothing is sent, the text stays on the page, and Retry asks again.
  await context.clearCookies();
  await page.fill(NOTES, "kept on the page through a cancel");
  await dialogOpen(page);
  await page.click("#sign-in-cancel");
  await dialogClosed(page);
  await waitStatus(page, /UNAUTHENTICATED/);
  assert.equal(await page.inputValue(NOTES), "kept on the page through a cancel");
  assert.equal(await page.isVisible("#save-retry"), true);
  assert.doesNotMatch(notesIn(await serverWalk(walkId)), /kept on the page through a cancel/);
  await page.click("#save-retry");
  await signInThroughDialog(page, "patwalker");
  await dialogClosed(page);
  await waitStatus(page, /^All changes saved$/);
  assert.match(notesIn(await serverWalk(walkId)), /kept on the page through a cancel/);
  assert.deepEqual(pageErrors, []);
  await context.close();
});

test("someone else signing in on that dialog never receives this page's work", { skip }, async () => {
  const { context, page } = await newPage();
  await page.goto(home);
  await signInThroughDialog(page, "patwalker");
  await page.waitForSelector("body[data-ready=true]", { timeout: 20000 });
  await page.click("#new-walk-btn");
  await page.waitForSelector("#view-walk:not([hidden])");
  await expand(page, "part2");
  await expand(page, "s1");
  await page.fill(NOTES, "Pat's first note");
  await waitStatus(page, /^All changes saved$/);
  const walkId = await page.evaluate(async () => {
    const r = await fetch(`${document.body.dataset.apiBase}/walks`, { headers: { Accept: "application/json" } });
    return (await r.json()).walks[0].id;
  });
  const saves = recordSaves(page);
  await context.clearCookies();
  await page.fill(NOTES, "Pat's note that must not reach Casey");
  await dialogOpen(page);
  await page.fill("#sign-in-username", "caseynorole");
  await page.fill("#sign-in-password", password);
  await page.click("#sign-in-submit");
  await dialogClosed(page);
  await waitStatus(page, /SESSION_USER_CHANGED/);
  assert.equal(saves.filter((s) => s.status === 200).length, 0, "nothing was saved under the other person's session");
  assert.equal(await page.inputValue(NOTES), "Pat's note that must not reach Casey", "the work stays on the page");
  assert.doesNotMatch(notesIn(await serverWalk(walkId)), /must not reach Casey/);
  await context.close();
});

test("signing out ends the session and shows the sign-in dialog again; an account without a role is told so", { skip }, async () => {
  const { context, page } = await newPage();
  await page.goto(home);
  await signInThroughDialog(page, "patwalker");
  await page.waitForSelector("body[data-ready=true]", { timeout: 20000 });
  await Promise.all([page.waitForNavigation(), page.click("#sign-out-btn")]);
  await dialogOpen(page);
  assert.equal(await page.isVisible("#sign-in-cancel"), false);
  const me = await page.evaluate(async () => (await fetch(`${document.body.dataset.apiBase}/me`)).status);
  assert.equal(me, 401, "the session is gone");

  await page.fill("#sign-in-username", "caseynorole");
  await page.fill("#sign-in-password", password);
  await page.click("#sign-in-submit");
  await dialogClosed(page);
  await page.waitForSelector("body[data-ready=true]", { timeout: 20000 });
  assert.match(await page.textContent("#app-message"), /does not have access to ICFWalk yet/);
  assert.equal(await page.isVisible("#view-list"), false);
  assert.equal(await page.isVisible("#sign-out-btn"), true, "they can still sign out");
  assert.deepEqual(pageErrors, []);
  await context.close();
});
