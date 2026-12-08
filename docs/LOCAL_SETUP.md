# Local setup and deployment

ICFWalk targets Adobe ColdFusion 2023 and Microsoft SQL Server 2016 or later. This document covers
a clean local install, the verification runtime used when Adobe ColdFusion is not available, and
the production deployment shape. No credentials are stored in the repository; everything
deployment-specific comes from environment variables (see `.env.example`).

## Repository layout

| Path | Purpose |
| --- | --- |
| `app/` | ColdFusion web root. `Application.cfc`, the single entry point `index.cfm`, and static browser assets in `app/assets/` (CSS and ES modules; no build step). |
| `src/views/` | HTML shell template served by `ShellController` (no instrument content inside). |
| `src/` | Application source outside the web root (mapped as `/icfwalk`). Controllers, HTTP, core services, instrument import, audit. |
| `tests/cfml/` | CFML test runner and specs (mapped as `/icfwalktests`). |
| `tests/node/` | Node test harness: package checks, reference snapshot, SQL script tests, and a driver for the CFML suite. |
| `scripts/` | Handoff validator, manifest refresh, reference snapshot compiler, schema apply, seed. |
| `database/` | Supplied SQL Server scripts (unchanged). |
| `config/` | Supplied instrument configuration (unchanged). |
| `tools/runtime/` | Local Docker SQL Server and Lucee/Jetty helpers. |

## Prerequisites

- Node.js 20+ (validator, tests, tooling). `npm install` fetches the single dev dependency (`mssql`).
- SQL Server 2016+ (any edition). For local work, Docker and `tools/runtime/mssql-up.sh`.
- Adobe ColdFusion 2023 for the real application server. For verification in environments without
  ColdFusion, `tools/runtime/lucee-up.sh` runs the same code on Lucee 6 (Java 11+ required).

## Clean install (local)

```bash
npm install
node scripts/validate-handoff.mjs             # package integrity (PKG-01)

tools/runtime/mssql-up.sh                     # SQL Server 2022 container, generates .runtime/mssql.env
cp .env.example .env                          # then set ICFWALK_DB_* from .runtime/mssql.env, a
                                              # 32+ char ICFWALK_MAINTENANCE_TOKEN,
                                              # ICFWALK_MAINTENANCE_ENABLED=true / ICFWALK_TESTS_ENABLED=true,
                                              # and for local sign-in: ICFWALK_SSO_MODE=development,
                                              # ICFWALK_DEV_IDENTITY_ENABLED=true, ICFWALK_COOKIE_SECURE=false
node scripts/db/apply-schema.mjs              # applies database/001_schema.sql, 002_alignment_patch.sql,
                                              # 003_walk_mutation.sql, 004_mutation_fingerprint.sql,
                                              # 005_org_unit_dimension_map.sql,
                                              # 006_version_scoped_dimensions.sql, 007_report_release.sql,
                                              # 008_multiple_dimension_values.sql

tools/runtime/lucee-up.sh                     # or deploy app/ to ColdFusion 2023 (below)
node scripts/seed-instrument.mjs              # imports config/instrument-config.json as a DRAFT version
npm test                                      # all Node tests + the CFML suite through the running app
```

`.env`, `.runtime/`, and `app/WEB-INF/` are git-ignored.

## Adobe ColdFusion 2023 deployment

1. Point the web server site (IIS or Apache with the ColdFusion connector) at `app/`. Only
   `index.cfm` is ever served through CFML; `Application.cfc` rejects any other template. Configure
   the connector so `/index.cfm/api/...` requests reach ColdFusion with `PATH_INFO` (ColdFusion's
   IIS connector does this by default). Optional URL rewriting from `/api/*` to `/index.cfm/api/*`
   is a web-server concern.
2. Either create a datasource named by `ICFWALK_DATASOURCE` in the ColdFusion Administrator
   (MS SQL Server driver, least-privilege login), or set `ICFWALK_DB_HOST/PORT/NAME/USER/PASSWORD`
   and `Application.cfc` defines the datasource itself.
3. Set `ICFWALK_ENVIRONMENT` explicitly (`production` is the default and fails closed).
4. Provide environment variables to the ColdFusion service (system environment, or
   `ICFWALK_ENV_FILE` pointing at a file readable only by the service account).
5. Apply `database/001_schema.sql`, then `database/002_alignment_patch.sql`, then
   `database/003_walk_mutation.sql`, `database/004_mutation_fingerprint.sql`,
   `database/005_org_unit_dimension_map.sql`, `database/006_version_scoped_dimensions.sql`,
   `database/007_report_release.sql` and `database/008_multiple_dimension_values.sql` (all
   idempotent) with SQL Server tooling (`sqlcmd`, SSMS) or `node scripts/db/apply-schema.mjs`. An
   existing installation at `007` needs only `008`, applied before this release starts
   (`docs/OPERATIONS.md`, section 6).
6. Enable maintenance for the bootstrap (`ICFWALK_MAINTENANCE_ENABLED=true`, a 32+ character
   `ICFWALK_MAINTENANCE_TOKEN`) and keep it on until step 11. Seed the instrument from the server
   itself (`node scripts/seed-instrument.mjs` or `curl` against
   `http://127.0.0.1/index.cfm/api/maintenance/instrument/import`). Later, an instrument
   administrator can import from the browser instead: **Instrument admin** (the view an admin-only
   user lands on) imports an uploaded document, previews, compares, edits DRAFT wording, publishes
   and retires, with no maintenance access at all.
   The order of steps 6 to 11 matters in production: a SCHOOL unit's School mapping is validated
   against the version in service, and production serves no DRAFT, so a mapping made before the
   first publication is refused with 400 `INSTRUMENT_NOT_AVAILABLE` (P8-12; `docs/OPERATIONS.md` 4.6).
7. Configure identity, one of two ways.
   * `ICFWALK_SSO_MODE=header`: the district SSO gateway or reverse proxy authenticates users and
     asserts the subject/name/email in the headers named by `ICFWALK_SSO_SUBJECT_HEADER`,
     `ICFWALK_SSO_NAME_HEADER`, `ICFWALK_SSO_EMAIL_HEADER`. List the gateway addresses in
     `ICFWALK_SSO_TRUSTED_PROXIES` (required in production; nobody is trusted when empty) and
     optionally require `ICFWALK_SSO_SHARED_SECRET` in `ICFWALK_SSO_SECRET_HEADER`. The web server
     must strip those headers from client requests so only the gateway can set them.
   * `ICFWALK_SSO_MODE=ldap` (the district's choice, `docs/evidence/phase8/OWNER_DECISIONS.md` D1):
     ICFWalk shows its own sign-in form and checks the username and password against the directory
     over LDAPS. Set `ICFWALK_LDAP_HOST`, `ICFWALK_LDAP_BASE_DN` (the staff OU), `ICFWALK_LDAP_BIND_DN`
     and `ICFWALK_LDAP_BIND_PASSWORD` (the read-only service account), import the directory's CA
     certificate into ColdFusion's JRE trust store, and keep `ICFWALK_SIGN_IN_MAX_FAILURES` below the
     domain's lockout threshold: `docs/OPERATIONS.md` 3.1 and 4.5.1.
8. Bootstrap the organization and the first administrator. Import the org units **without**
   `schoolValueCode` for now (every SCHOOL unit is reported unmapped until step 10):

   ```bash
   H="X-ICFWalk-Maintenance-Token: $ICFWALK_MAINTENANCE_TOKEN"
   curl -sS -X POST -H "$H" -H 'Content-Type: application/json' -d '{"file":"org-units.example.json"}' \
     http://127.0.0.1/index.cfm/api/maintenance/org-units/import
   curl -sS -X POST -H "$H" -H 'Content-Type: application/json' -d '{"file":"org-units.networks.json"}' \
     http://127.0.0.1/index.cfm/api/maintenance/org-units/import
   curl -sS -X POST -H "$H" -H 'Content-Type: application/json' -d '{"subject":"<sso subject>","displayName":"<name>"}' \
     http://127.0.0.1/index.cfm/api/maintenance/identity/provision-user
   curl -sS -X POST -H "$H" -H 'Content-Type: application/json' \
     -d '{"subject":"<sso subject>","roleCode":"MASTER_INSTRUMENT_ADMIN","orgUnitCode":"district"}' \
     http://127.0.0.1/index.cfm/api/maintenance/identity/assign-role
   ```

   Walk and report roles (`DISTRICT_WALK_REPORT`, `DISTRICT_REPORT_ONLY`, `SCHOOL_WALK_REPORT`,
   `SCHOOL_REPORT_ONLY`) are assigned the same way with `orgUnitCode` of the district (with
   `"includeDescendants": true`) or of a school. Adjust `config/org-units.example.json` (codes are
   stable identifiers) before the first import; re-importing updates names and parents by code. The
   second import gives the district its networks, its schools the example does not have, and its closed
   schools (`config/org-units.networks.json`, `docs/OPERATIONS.md` 9.2).
9. The seeded version is a DRAFT. The administrator signs in and publishes it from the
   administration view (Publish on its row, then confirm); publishing freezes the snapshot it was
   imported with. Until a version is published, a production deployment has no version in service
   and walks cannot start.
   **The yearly update.** Download the current version as an Excel workbook (Download on its row),
   edit it in Excel following its Start Here sheet, and upload it with Import under a new draft
   label. Problems are listed by sheet, row and column and nothing is saved until the file is clean.
   Preview and compare the draft, then publish it. The same workbook can go to content owners for
   review first.
10. Map each SCHOOL org unit to the instrument School dimension value that names it, now that a
    version is in service. The School-scope invariant depends on it (`docs/DATA_CONTRACT.md`,
    "School and organizational scope").
    Either declare it in the import (`"schoolValueCode": "<instrument School value code>"` on each
    SCHOOL unit) or, when the org-unit codes already are the instrument's School value codes, ask for
    the candidates and confirm the ones that are right:

    ```bash
    curl -sS -X POST -H "$H" -H 'Content-Type: application/json' -d '{}' \
      http://127.0.0.1/index.cfm/api/maintenance/org-units/align-school-dimension   # candidates[] only
    curl -sS -X POST -H "$H" -H 'Content-Type: application/json' \
      -d '{"confirm":[{"orgUnitCode":"<code>","valueCode":"<instrument School value code>"}]}' \
      http://127.0.0.1/index.cfm/api/maintenance/org-units/align-school-dimension
    ```

    Code equality is a coincidence, not a decision, so the first call writes nothing however it is
    phrased: only the pairs in `confirm[]` are stored, and each is re-derived and re-validated first
    (`refused[]` says why any was not). The response's `unmapped[]` names every SCHOOL unit still
    without a mapping and why, including `NON_IDENTIFYING_VALUE_CODE` for a unit coded `other`, which
    is the School dimension's free-text option and never an identity. Walks at an unmapped unit carry
    no School value and refuse a submitted one, so resolve them before going live.
11. Disable maintenance again (`ICFWALK_MAINTENANCE_ENABLED=false`, token removed) and restart.

### Database login permissions

The application login needs SELECT/INSERT/UPDATE/DELETE on the `icf` schema. Schema creation and
migrations run under a separate administrative login. `walk_revision` and `audit_event` are
append-only for the application (no DELETE grants needed).

### Request size limits

The application bounds every request body itself (P6A-01; `docs/ENDPOINTS.md`, "Request bodies"):
after the caller is authenticated and the CSRF token checked, and before anything is parsed, an
instrument import may be at most 5,000,000 bytes and any other request at most 20,000,000 bytes. A
declared `Content-Length` over the limit is refused without reading the body; a body without one
(chunked) is read from the servlet container's input stream in requests of at most
`min(65,536, limit - bytes read + 1)` bytes, so the application takes at most one byte past the limit
from it, counted in bytes (P6A-R01). That bounds what the application consumes, not what the
container has already received from the network into its own buffers -- which is one reason the
connector limit below matters.

Set the same ceiling at the server, so a body the application would refuse is never buffered by
anything in front of it either:

- **Adobe ColdFusion 2023 (production).** ColdFusion Administrator, Server Settings > Settings >
  Request Size Limits: **Maximum size of post data = 20 MB** (the default). Keep it at least 20 MB, or
  import documents near the 5 MB limit and large walk saves are refused by ColdFusion before the
  application can answer.
- **IIS in front of ColdFusion.** Request Filtering: `<requestLimits maxAllowedContentLength="20000000" />`
  under `system.webServer/security/requestFiltering` in the site's `web.config` (IIS's default is
  30,000,000 bytes). Apache: `LimitRequestBody 20000000`.
- **If ColdFusion reads the body before the application does.** The application reads the
  container's stream through ColdFusion's request wrapper (`ServletRequestWrapper.getRequest()`);
  if that stream is already consumed, it falls back to `getHttpRequestData(true)` and measures the
  body in UTF-8 bytes before parsing it. That copy is measured, not bounded: the settings above are
  then what bounds the engine's own buffering of a chunked body, which is why they must be set.
- **Lucee (the verification runtime below).** Lucee's request wrapper copies the whole body into
  memory the first time its input stream is read, so the application reads the container's stream
  underneath it (`getOriginalRequest()`), which is how the bounded read is enforced there. The
  runtime configures no connector limit of its own: `jetty-runner` 9.4 has none for non-form
  bodies (`maxFormContentSize` applies to form posts only), so on Lucee the application's limits are
  the limits, and they are what `RouterBodyOrderTest`, `RequestBodyReadBoundTest` (the production
  reader's exact bound) and `tests/node/admin-instrument.test.mjs` verify.

None of the ColdFusion, IIS or Apache settings above has been exercised in this repository's
verification: they are the documented equivalents, to be confirmed on the target platform.

## Verification runtime (Lucee 6 under Jetty)

`tools/runtime/lucee-up.sh` downloads `lucee-<version>-light.jar`, `jetty-runner`, and the
Microsoft JDBC driver from Maven Central into `.runtime/jars`, generates `app/WEB-INF/`, and starts
Jetty on `ICFWALK_PORT` (default 8888). The application detects the engine at startup and builds the
datasource with the Microsoft JDBC driver on Lucee or the bundled MSSQLServer driver on Adobe
ColdFusion. Stop it with `tools/runtime/lucee-down.sh`. Logs: `.runtime/lucee.log` (Jetty) and
`.runtime/lucee-server/lucee-server/context/logs/icfwalk.log` (application log lines).

This runtime exists to execute the CFML test suite where Adobe ColdFusion cannot be installed. It is
not a supported production platform for ICFWalk. Lucee compiles components once and does not watch
the source files: after editing a `.cfc`, restart it (`lucee-down.sh` then `lucee-up.sh`); `?reinit=1`
on any request only rebuilds the container from the already compiled classes.

`lucee-up.sh` exports `LUCEE_REQUESTTIMEOUT` (default 600 seconds, override by exporting it first).
The CFML suite runs inside `/api/maintenance/tests/run`, and the walk and publish concurrency specs
deliberately hold a writer blocked for seconds, so on a modest machine that request runs past
Lucee's 50 second default. When it does, Lucee stops the request mid-suite and interrupts the
thread, and the spec that runs *next* fails with `java.nio.channels.ClosedByInterruptException` from
the first file write it attempts, which reads like an unrelated logging fault rather than a timeout.
The ceiling belongs to the verification runtime only: no application or production setting is
involved, and no individual test is given longer to pass.

**The suite is requested in parts.** `?part=<n>&of=<m>` runs one deterministic slice: spec files are
discovered in a stable name order and dealt out round-robin, so every spec runs in exactly one part
and the union of the parts is the whole suite. `tests/node/cfml-suite.test.mjs` asks for six
parts (`ICFWALK_CFML_SUITE_PARTS` overrides the number; use 12 on Adobe ColdFusion, below), sums the
reports, and asserts that the set of specs that ran equals the set of spec files on disk -- so a
partition that dropped a spec fails rather than looking healthy.

This exists because the *client* has a ceiling too, and it is lower than Lucee's: Node's `fetch`
abandons a request after five minutes without response headers, and none are sent until the suite
finishes. A suite that grew past five minutes therefore failed as `fetch failed`, and the abort also
skipped every spec's `afterAll`, leaving fixtures behind that then failed later, unrelated-looking
tests. Parts keep each request well inside that limit without changing what runs. Omitting `part`
and `of` still runs everything in one request, which is fine for a filtered run.

## Verification runtime (Adobe ColdFusion 2023 container)

`tools/runtime/acf-up.sh` runs the same repository, read-only, on Adobe ColdFusion 2023 in Adobe's
official container image (`ICFWALK_ACF_IMAGE`; pin it by digest for a recorded run, as Phase 8 did
with Update 25), and waits for `/api/health` to answer 200, which needs a migrated database
(`ICFWALK_ACF_EXPECT_HEALTH` names another status: a database without the schema answers 503).
`tools/runtime/acf-down.sh` removes the container. It is the target engine, but not the production
stack: the site is ColdFusion's built-in web server on port 8500 (not IIS or Apache through the
connector), the edition is Developer, and the datasource is administrator-defined through
Microsoft's JDBC driver registered as an "Other" driver, because the `sqlserver` (DataDirect)
package that `cfpm` downloads from adobe.com is not reachable everywhere. The script turns on
"Enable long text retrieval (CLOB)" for that datasource (P8-04) and raises the Administrator's
request timeout (`ICFWALK_ACF_REQUEST_TIMEOUT`, default 600 seconds) for the same reason
`lucee-up.sh` raises Lucee's.

Run the suites against it with the harness pointed at port 8500:

```bash
tools/runtime/acf-up.sh
ICFWALK_BASE_URL=http://127.0.0.1:8500 ICFWALK_REQUIRE_APP=1 ICFWALK_CFML_SUITE_PARTS=12 npm test
```

Twelve parts, because ColdFusion runs the CFML specs two to three times slower than Lucee (instrument
import and publication especially), and one part of six came within half a minute of the client's
ceiling. ColdFusion keeps the application's singletons in the application scope: after changing a
component, request any page with `?reinit=1` (development only) before running a suite, or the
running container keeps the old instances.

The engine differences Phase 8 found are guarded by `tests/node/cfml-portability.test.mjs`, which
reads the source and needs neither engine; ColdFusion itself remains the authority (`cfcompile`, and
the suites above).

The seeded DRAFT can be re-imported (idempotently) only while no walk references it: the fixtures of
every test remove their walks, but walks created by hand through the browser keep the DRAFT "in
use" (`INSTRUMENT_VERSION_IN_USE`) until they are removed or the version is published.

## LDAP sign-in (local verification)

LDAP sign-in is verified against a throwaway LDAPS directory that behaves like Active Directory
where sign-in depends on it: AD's attribute names, a staff OU with a students OU beside it, anonymous
searches refused, and two certificates (one the JVM is given to trust, one it is not). Its accounts
are in `tests/fixtures/ldap/directory.ldif`; its passwords are generated per machine.

```bash
tools/runtime/ldap-up.sh          # Java 11+: downloads the UnboundID LDAP SDK, starts the directory
tools/runtime/lucee-ldap-up.sh    # Lucee in ldap mode, trusting the test certificate
npm run test:ldap                 # HTTP and browser sign-in tests (tests/node/*sign-in.test.mjs)
tools/runtime/lucee-down.sh && ICFWALK_JAVA_OPTS="$(cat .runtime/ldap/java-opts)" tools/runtime/lucee-up.sh
npm run test:cfml                 # back in development mode: LdapSignInTest and LdapDirectoryTest run with the rest
tools/runtime/ldap-down.sh
```

`LdapSignInTest` needs no directory. `LdapDirectoryTest` skips, naming the reason, unless the test
directory is running and the engine trusts its certificate (`ICFWALK_JAVA_OPTS` above), and the two
`tests/node` files skip unless the application is in ldap mode; `ICFWALK_REQUIRE_LDAP=1` makes those
skips failures. On Adobe ColdFusion, `tools/runtime/acf-up.sh` imports a certificate into the
container's JRE trust store when `ICFWALK_ACF_TRUST_CERT` names it
(`ICFWALK_ACF_TRUST_CERT=.runtime/ldap/directory.crt`), and `ICFWALK_ACF_APP_ENV_FILE` can name an
environment file with the `ICFWALK_LDAP_*` settings for an ldap-mode run.

## Tests

| Command | What it runs |
| --- | --- |
| `npm run validate:handoff` | Supplied handoff validator (PKG-01). |
| `npm run test:package` | PKG-02..05, canonical JSON vectors, reference snapshot golden, schema/DAO contract. No database needed. |
| `npm run test:db` | DB-01..03 against a disposable SQL Server database (needs `ICFWALK_DB_*` admin credentials). |
| `npm run test:cfml` | Health/guard checks, the CFML suite via `/api/maintenance/tests/run` (unit specs, DB-04..09, identity, authorization, and walk persistence specs, including the deterministic concurrency specs `WalkReplayCoherenceTest`, `WalkMutationResponseTest` and `WalkSummaryCoherenceTest`), and the idempotent seed. Needs the running app, `ICFWALK_TESTS_ENABLED=true`, and the maintenance token. A single spec can be run with `?filter=<SpecName>` on that endpoint, and one slice of the suite with `?part=<n>&of=<m>`. |
| `npm run test:auth` | HTTP identity/authorization checks (AUTH-01, CSRF, cookies, admin route separation). Needs the app in development mode with `ICFWALK_SSO_MODE=development` and `ICFWALK_DEV_IDENTITY_ENABLED=true`. |
| `npm run test:ldap` | LDAP sign-in over HTTP and in the browser: the public page and the sign-in token, one answer for a wrong password, an unknown name and a student, filter characters, the session rotated at sign-in, accounts refused only after the right password, the throttle and Retry-After, the dialog and its accessibility, a session that ends mid-walk (the waiting edit is sent once after signing in again; Cancel keeps it), someone else signing in on that dialog, sign out, and an account with no role. Needs the app in ldap mode against the test directory (section "LDAP sign-in", above). |
| `npm run test:shell` | Phase 3: authorization and headers of the HTML shell and `/api/instrument/current`; browser rules engine against the shared visibility vectors and COND-01..15 (same prerequisites as `test:auth`). |
| `npm run test:walks` | Phase 4: HTTP checks of `/api/walks` (authentication, CSRF, role separation, cross-scope 404s, tampered keys/codes/identifiers, stale writes, idempotent retries, completion, void, delete refusal, pinned instrument). Same prerequisites as `test:auth`. |
| `npm run test:summary` | Phase 5: the browser summary formatter against the shared golden vectors (`tests/fixtures/summary-vectors.json`), the SUM-02..06 behaviors, file-name sanitization, the composer's canonical serialization, and the no-automatic-send gate (no `cfmail`/SMTP/mail library anywhere, no route that accepts a recipient, `mailto:` values percent-encoded). Same prerequisites as `test:auth`. The CFML twin runs inside `npm run test:cfml` (`?filter=WalkSummaryFormatter`). |
| `npm run test:browser` | Phase 3 + 4 + 5 (+ the Phase 7 reports view, `browser-reports.test.mjs`, and the Phase 6 administration view, `browser-admin.test.mjs`): Playwright (Chromium) runs of the real page against the persistent store: dynamic rendering from the served model, conditional behavior, My Walks flow (create, reload, open, void), 700 ms autosave coalescing, network-failure retry, two-session conflict resolution, completion errors and completion, the summary export download (compared byte for byte with the route and the vectors), the Part 4 composer (draft, edit, reload, copy, `mailto:`, clear), keyboard operation, axe-core WCAG checks, screenshots at 375/768/1280 px into `docs/evidence/screenshots/`. Needs `npm install` (Playwright and axe-core are dev dependencies) and a Chromium that Playwright can find (`npx playwright install chromium` where it is not pre-installed). |
| `npm run test:admin` | Phase 6: `tests/node/admin-publish.test.mjs` (the publish route), `tests/node/admin-instrument.test.mjs` (HTTP checks of every administration route: 401/403/CSRF on each, import with its validation summary, the body contracts and the 413 cap, preview equal to the runtime model, clone + edit + compare, stale-edit refusal, retire with a historical walk that still opens and saves, the only-version confirmation, the placeholder queue, discard) and `tests/node/browser-admin.test.mjs` (Playwright: an admin-only user lands on administration, file upload and the summary, preview with conditional behavior and no writes, new draft + prompt edit + compare with markup kept as text, publish and retire confirmations, the placeholder queue, keyboard, axe-core and 375/768 px; screenshots `admin-*.png`). Fixtures use their own instrument codes and never publish or retire `ICFWALK`. Since the audit corrections, also: the request-body order and limits (401/403 before any body is read, 413 before parsing, UTF-8 bytes for chunked bodies -- proved with bodies that never finish), the create-only/replace import contract, and in the browser a stale page that cannot overwrite a newer draft, a late-created label that is never silently replaced, oversized files refused before a full read, and rejected workbooks that send nothing. The CFML twins run inside `npm run test:cfml` (`InstrumentAdministrationTest`, `DraftEditorTest`, `InstrumentVersionComparerTest`, `RetireConcurrencyBarrierTest`, and the audit corrections' `RouterBodyOrderTest`, `RequestBodyReadBoundTest`, `DraftReplacementConcurrencyTest`, `DiscardIdentityBarrierTest`). |
| `npm run test:workbook` | The Excel round-trip's converter (`tests/node/workbook.test.mjs`): the aligned workbook in `config/`, LibreOffice-saved fixtures in `tests/fixtures/workbooks`, round trips, value handling, problems by cell, hostile files (including out-of-range, surrogate and forbidden character references and malformed cell references, each a structured problem rather than an exception), and locating server problems. Needs nothing running. |
| `npm run test:reports` | Phase 7: `tests/node/reports.test.mjs` (static checks that the report repository names no narrative, identifying or teacher column and that the report code carries no instrument content; HTTP checks of `/api/reports/*` -- authentication, role separation, organizational scope, exclusions in the payload and the CSV, the read-only contract, the CSV download contract, injection payloads) and `tests/node/browser-reports.test.mjs` (Playwright: report-only landing without any walk request, filters, answered-only averages, the CSV download against the route, error announcement, My walks / Reports navigation, stored markup rendered as text, keyboard, axe-core and 375/768 px; screenshots `reports-desktop.png` and `reports-phone.png`). Same prerequisites as `test:auth`, plus Playwright for the browser file. The CFML twins run inside `npm run test:cfml` (`?filter=Report`: `ReportServiceTest` and the deterministic `ReportCoherenceTest`). |
| `npm test` | Everything above, plus `tests/node/browser-export.test.mjs`. |
| `node --test tests/node/browser-export.test.mjs` | Phase 5 correction: the export's flush-and-path-selection rules (a save in flight with an edit queued behind it, a definitive 4xx, a conflict, an HTTP 5xx, a genuine transport failure, a 200 that is not JSON, a 200 that is not a walk, a body that fails after its headers, a clean export, a read-only viewer). Runs against `tests/node/export-harness.mjs`, which serves the shipped browser modules and the real shell against a scripted API, so it needs **only Playwright**: no application, no database, no maintenance token. |

### Requiring the application: `ICFWALK_REQUIRE_APP`

Most of the suite needs the running application, and a test that needs it and cannot reach it has
three possible outcomes, not two. Leave `ICFWALK_REQUIRE_APP` unset for an optional local run and
those tests report as explicit skips naming the reason. Set `ICFWALK_REQUIRE_APP=1` for the full
integration or release-verification profile, where an application that was expected and is not
reachable **fails the run** instead of being quietly absent:

```bash
tools/runtime/mssql-up.sh
tools/runtime/lucee-up.sh
ICFWALK_REQUIRE_APP=1 npm test
```

`tests/node/no-mail.test.mjs` is the gate that enforces this today: its four static scans always
run, and its live route probe is a skip or a failure but never a vacuous pass.

The browser suites write their screenshots into `docs/evidence/screenshots/` by default, and
Playwright's PNG bytes differ from run to run on the same machine. A release gate that has to prove
it ran against an exact, clean commit points them outside the repository, so running the gate does
not change the tree it is proving:

```bash
ICFWALK_REQUIRE_APP=1 ICFWALK_SCREENSHOT_DIR=/some/dir/outside/the/repo npm test
```

### Regenerating and reviewing the summary vectors (Phase 5 tooling, not part of `npm test`)

`tests/fixtures/summary-vectors.json` is the parity contract between `src/walks/WalkSummaryFormatter.cfc`
and `app/assets/js/summary.js`. Change either formatter's output on purpose and the vectors have to
be regenerated and re-reviewed; change it by accident and both suites fail, which is the point.

```bash
npm run vectors:summary:check    # fails if the fixture is stale (needs the running app)
npm run vectors:summary          # regenerate from the SERVED render model with the JS formatter
npm run oracle:summary           # replay every vector through source/current-prototype.html
npm run oracle:summary -- --verbose
```

`oracle:summary` launches Chromium on the prototype, rebuilds each vector's state in the
prototype's own shape, and diffs its `buildSummaryText()` / `generateEmailDraftFor()` output against
the fixture. Every difference must be one of the deviations recorded in `BUILD_STATUS.md` (hidden
values excluded, the content-area heading, the doubled trailing colon, yes/no capitalization);
anything else is reported as UNEXPLAINED and exits non-zero. Never bless a vector the oracle cannot
account for.

The CFML suite can also be triggered directly:

```bash
curl -sS -X POST -H "X-ICFWalk-Maintenance-Token: $ICFWALK_MAINTENANCE_TOKEN" \
  http://127.0.0.1:8888/index.cfm/api/maintenance/tests/run
```

## Opening the application in a browser (development)

The page lives at `http://127.0.0.1:8888/index.cfm/`. With `ICFWALK_SSO_MODE=development` the
identity comes from the `X-ICFWalk-Dev-Subject` request header, which a normal browser does not
send; use a header-injecting browser extension, a local reverse proxy that adds the header, or the
Playwright harness (`npm run test:browser`, which also writes screenshots). In production the SSO
gateway asserts the identity headers instead. The signed-in subject needs a walk, report, or
instrument role (see the bootstrap commands above) or the shell answers 403.

## Backups and migrations

Back up before every migration. `001_schema.sql` refuses to run against a database that already
has `icf` tables; changes to an existing installation ship as new, reviewed, transactional scripts
(`database/00N_*.sql`), never by editing the supplied scripts. `002_alignment_patch.sql` is
idempotent and safe to re-run.
