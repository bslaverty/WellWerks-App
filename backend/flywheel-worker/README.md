# Flywheel AI and App Attest

The Build 319 service completed authenticated AI extraction on an iPhone.
The Build 320 Worker is deployed as version
`44e795dc-220d-44e1-ad37-6762d5064b70`; its recognition accuracy has not
been verified on an iPhone. The Worker does not require operator accounts or
codes.

## Apple Developer setup

1. In Certificates, Identifiers & Profiles, select the App ID for
   `com.bslaverty.wellwerksapp`, enable the App Attest capability and save it.
   Confirm the App ID prefix on that identifier; it is usually the team ID but
   can differ. The Xcode project specifies team `B665R67GRF`.
2. Refresh the iOS distribution provisioning profile after enabling the
   capability. Ensure the signing identity and profile belong to the same team
   and cover the app ID. Install or synchronize the updated profile with the
   build service.
3. `ios/Runner/Runner.entitlements` configures the App Attest environment.
   Release and Profile use `production` for TestFlight; Debug uses
   `development`. The Worker accepts only production attestations, so Debug
   builds must use explicitly selected offline OCR. Confirm entitlement and signature in the
   signed IPA. App Attest requires a supported physical device.
4. On a Mac with current Xcode and Flutter, build and test a signed TestFlight
   IPA. Verify key registration, individual-photo
   processing, well/period confirmation, explicit OCR selection, reinstall,
   unsupported-device behavior, exhausted quota, and reading review. Build
   319 succeeded on TestFlight; Build 320 still needs signed-device testing.

## Codemagic setup

1. Connect the correct Apple Developer and App Store Connect integrations and
   configure iOS code signing for `com.bslaverty.wellwerksapp`. Synchronize or
   upload the refreshed distribution profile and certificate. Confirm the
   selected workflow uses them.
2. The existing `ios-testflight` workflow runs `flutter build ipa --release`
   and publishes to TestFlight. Confirm signing succeeds and inspect the
   archived app's entitlements, particularly
   `com.apple.developer.devicecheck.appattest-environment = production`.
3. Confirm build 320 is unused before publishing and that
   `APP_STORE_BUILD_NUMBER` does not override it in Codemagic. No OpenAI key or
   shared application authentication secret is needed in Codemagic or the
   Flutter app.

## Cloudflare setup

1. In Workers & Pages, inspect the existing `wellwerks-ai` Worker, account,
   routes, source, bindings, versions and rollback plan. Secure or disable any
   existing unauthenticated endpoint independently; these files do not change it.
2. From this directory use Node 24 or newer and `npm ci`; Wrangler 4.36 or
   newer is required for rate-limit bindings. Authenticate Wrangler to the
   correct account or configure appropriately scoped CI credentials. Do not
   share credentials in chat.
3. Edit `[vars]` in `wrangler.toml`: set `APP_ATTEST_TEAM_ID` to the actual
   App ID **prefix** verified in Apple Developer, and `APP_ATTEST_BUNDLE_ID`
   to `com.bslaverty.wellwerksapp`. These are public identifiers, not secrets.
   Empty values fail closed. Set `DAILY_REQUEST_LIMIT` to an approved positive
   integer; the initial global limit is 100 requests per UTC day.
4. Confirm the `OPENAI_API_KEY` **secret** already exists on this exact Worker
   and environment. Do not add a plaintext variable of that name: Cloudflare
   can replace a secret with a variable. Never put the key in the app, source,
   logs, or chat. `wrangler secret put` immediately creates and deploys a
   version, so do not run it without authorization.
5. Confirm the SQLite-backed Durable Object bindings and migration tags do not
   conflict with the deployed Worker. Confirm rate-limit namespace IDs
   `315001` and `315002` are unused. Workers Free supports SQLite Durable
   Objects within its published limits; verify plan limits and pricing.
   `IP_LIMITER` and `USER_LIMITER` each allow approximately 30 requests per
   minute per Cloudflare location. Each photo extraction also needs a challenge;
   shared carrier IPs can affect multiple testers.
6. `FLYWHEEL_QUOTA` serializes a global UTC-day reservation before each OpenAI
   request; unsuccessful upstream requests still consume a reservation. The
   limit is a request count, not a dollar cap. Model and image-token prices
   vary, so set provider spending controls and alerts. Cloudflare's rate limits
   are approximate per location, unlike the global quota.
7. For future updates, validate changes with a separate staging Worker and
   secret before deployment, then run signed TestFlight checks. Confirm the
   hostname is
   `wellwerks-ai.bslaverty.workers.dev`. Avoid logging image bodies, assertions,
   attestations, or credentials. AI inference is billable and requires network
   access. Review privacy, provider retention and operator/customer permission
   for uploading equipment photographs before enabling it.

## Security and limitations

The app silently generates an App Attest key, registers it using a random
single-use challenge, and signs each exact request body with another challenge.
The Worker verifies attestation, app ID, production environment and assertion
signature, and atomically consumes challenges and advances per-key counters.
It accepts a present validation category only when it is TestFlight (2); the
verifier permits attestation objects without that extension and does not
enforce bundle version or assertion extension policy. Receipt-based fraud
assessment and revocation checking are not implemented. App Attest establishes
app-instance integrity, not a tester's identity, and an attacker with access
to a valid instance may still consume quota. Consider an independent security
review before production use.

The configured model is `gpt-6-astra`, selected for its vision input,
structured output and documented `original` image detail support. Access and
actual accuracy must be checked with the deployed account and representative
photos; this is not a verified accuracy improvement. The actual model returned
by the service is shown in processing results, or `unknown` if not reported.
The model may still produce incorrect or fabricated values. All extracted
values require human review.
Cloud failures, quota limits, unsupported App Attest, and image processing
errors are reported without fallback; the operator can retry AI or select Apple
Vision OCR. Saved photos can be reprocessed and operator corrections remain.
Processing diagnostics show only stage outcomes, model and method, not photo
contents or credentials. Build 320 can additionally show whether gas evidence
was missing, uncertain, incomplete, accepted, or rejected by label validation;
it does not log the model's labels or values. This requires the Build 320 Worker.
AI processing requires deployment of the updated
Worker; an older Worker is rejected rather than silently used. Photos are sent
individually as orientation-normalized JPEG without original metadata. The
device limits the long edge to 3072 pixels and tries high-quality compression
and, if needed, further resizing down to 1600 pixels to fit the 8 MiB request
limit. Smaller originals are not enlarged. If the photo still cannot fit, the
app reports an error. Conversion and recognition accuracy require physical
iPhone validation. The operator must confirm
the well and reading period for every processed photo; the model cannot verify
the period from the screen. Conflicting readings remain flagged for manual
review. One photo uses one quota reservation; selecting OCR remains offline.
Manual entry remains available. Failed processing marks retained results stale;
review and acknowledge them before copying the report.

The Worker tests use generated signatures and mocked attestation rather than an
Apple-issued TestFlight attestation. TestFlight signing, the Apple trust chain,
Cloudflare deployed runtime, live OpenAI model behavior, and the actual
equipment photos require real-device staging verification. `store: false` is
not a blanket guarantee of zero provider retention.