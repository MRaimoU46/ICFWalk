/**
 * LDAP sign-in in the page (the shell's data-sign-in="password"). One dialog serves two moments:
 *
 *   start    the page has no signed-in person yet (first visit, or after signing out). The dialog
 *            cannot be dismissed: there is nothing behind it to go back to.
 *   expired  the person's session ended while the page was open (idle timeout, server restart,
 *            signed out in another tab). The page, and every unsaved change on it, stays exactly as
 *            it is behind the dialog; signing in again lets the request that found the session gone
 *            go through (api.js), and Cancel leaves the page as it was, still unsaved.
 *
 * Every request that finds the session gone while the dialog is open waits for the same sign-in:
 * request() hands them one shared promise.
 *
 * The form talks to the server itself, not through api.js, so a refused sign-in can never ask for a
 * sign-in: GET /api/auth/sign-in gives the anonymous session's sign-in token, and the POST carries it
 * in X-ICFWalk-CSRF-Token (login CSRF; src/identity/SessionService.cfc). The password is read from the
 * field when the form is sent and the field is emptied after every attempt; it is kept nowhere else.
 * The username of the last successful sign-in is remembered for this page only, to fill in the
 * dialog when the session ends.
 */

const MESSAGES = {
  start: "Use your district username and password.",
  expired: "Your session ended. Sign in again to keep working. Your changes are still on this page.",
  incomplete: "Enter your username and password.",
  unreachable: "The server could not be reached. Check your connection and try again.",
  reload: "This sign-in form has expired. Reload the page and sign in again.",
};

export class SignInCancelled extends Error {
  constructor() {
    super("Sign-in was cancelled.");
    this.code = "SIGN_IN_CANCELLED";
  }
}

export function createSignIn({ apiBase }) {
  const $ = (id) => document.getElementById(id);
  const dialog = $("sign-in-dialog");
  const form = $("sign-in-form");
  const intro = $("sign-in-intro");
  const error = $("sign-in-error");
  const username = $("sign-in-username");
  const password = $("sign-in-password");
  const submit = $("sign-in-submit");
  const cancel = $("sign-in-cancel");

  let pending = null;        // the sign-in every waiting request shares
  let settle = null;         // { resolve, reject } of `pending`
  let mode = "start";
  let token = "";
  let lastUsername = "";
  let busy = false;

  function showError(text) {
    error.textContent = text || "";
    error.hidden = !text;
  }

  async function readJson(response) {
    try { return await response.json(); } catch { return null; }
  }

  async function fetchToken() {
    const response = await fetch(`${apiBase}/auth/sign-in`, { headers: { Accept: "application/json" }, credentials: "same-origin" });
    const json = await readJson(response);
    if (!response.ok || !json || !json.csrfToken) throw new Error("sign-in options unavailable");
    token = json.csrfToken;
  }

  async function post(name, secret) {
    return fetch(`${apiBase}/auth/sign-in`, {
      method: "POST",
      credentials: "same-origin",
      headers: { Accept: "application/json", "Content-Type": "application/json", "X-ICFWalk-CSRF-Token": token },
      body: JSON.stringify({ username: name, password: secret }),
    });
  }

  function finish(outcome) {
    const done = settle;
    settle = null;
    pending = null;
    showError("");
    password.value = "";
    if (dialog.open) dialog.close();
    if (!done) return;
    if (outcome instanceof Error) done.reject(outcome);
    else done.resolve(outcome);
  }

  async function onSubmit(event) {
    event.preventDefault();
    if (busy) return;
    const name = username.value.trim();
    const secret = password.value;
    if (!name || !secret) {
      showError(MESSAGES.incomplete);
      (name ? password : username).focus();
      return;
    }
    busy = true;
    submit.disabled = true;
    form.setAttribute("aria-busy", "true");
    try {
      if (!token) await fetchToken();
      let response = await post(name, secret);
      let json = await readJson(response);
      if (response.status === 403 && json && json.error && json.error.code === "CSRF_TOKEN_INVALID") {
        // The anonymous session behind the token ended (a restart, a timeout): take a new token and
        // send the same sign-in once more.
        await fetchToken();
        response = await post(name, secret);
        json = await readJson(response);
      }
      if (response.ok && json && json.signedIn && json.user) {
        lastUsername = name;
        finish({ userId: json.user.userId, displayName: json.user.displayName || "", csrfToken: json.csrfToken });
        return;
      }
      const code = json && json.error ? json.error.code : "";
      const message = json && json.error && json.error.message ? json.error.message : `Sign-in failed (${response.status}).`;
      showError(code === "CSRF_TOKEN_INVALID" ? MESSAGES.reload : message);
      password.value = "";
      password.focus();
    } catch {
      showError(MESSAGES.unreachable);
      password.value = "";
      password.focus();
    } finally {
      busy = false;
      submit.disabled = false;
      form.removeAttribute("aria-busy");
    }
  }

  form.addEventListener("submit", onSubmit);
  cancel.addEventListener("click", () => finish(new SignInCancelled()));
  // Escape closes a modal dialog. At the start there is nothing behind it, so it stays; after a
  // session ends, Escape is the same as Cancel.
  dialog.addEventListener("cancel", (event) => {
    event.preventDefault();
    if (mode === "expired") finish(new SignInCancelled());
  });

  /**
   * Shows the dialog and resolves with { userId, displayName, csrfToken } of the new session, or
   * rejects with SignInCancelled when the person cancels (only possible when `expired`).
   */
  function request({ expired = false } = {}) {
    if (pending) return pending;
    mode = expired ? "expired" : "start";
    pending = new Promise((resolve, reject) => { settle = { resolve, reject }; });
    intro.textContent = MESSAGES[mode];
    cancel.hidden = mode !== "expired";
    showError("");
    password.value = "";
    if (lastUsername && !username.value) username.value = lastUsername;
    // At the start the page behind the dialog is still "Loading..."; it is waiting for this.
    if (mode === "start") {
      const status = document.getElementById("global-status");
      if (status) status.textContent = "";
    }
    token = "";
    fetchToken().catch(() => {}); // a failure here is retried when the form is sent
    if (!dialog.open) dialog.showModal();
    (username.value ? password : username).focus();
    return pending;
  }

  return { request };
}
