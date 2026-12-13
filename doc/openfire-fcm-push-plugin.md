# Openfire FCM Push Relay Plugin — Agent Brief

## Context
This brief is for an agent implementing a **new Openfire plugin** in the Openfire plugin ecosystem (a separate Java/Maven project, not part of this Flutter repository). It is intended to live **alongside the existing Openfire `mod_push`/"XEP-0357" plugin** (Openfire's built-in or community `urn:xmpp:push:0` support), not replace it.

Wimsy (this repository) is an XMPP client that wants zero-config push notifications for self-hosted Openfire admins: on connect, Wimsy will discover a push-capable component via Service Discovery (XEP-0030), register for push via XEP-0357 `<enable/>`, and rely on a relay that forwards the wake-up stanza to Firebase Cloud Messaging (FCM).

## Goal
Build an Openfire plugin ("the FCM relay plugin") that:
1. Advertises itself via Service Discovery with the `urn:xmpp:push:0` feature, so clients can find it without manual configuration.
2. Accepts the standard XEP-0357 `<enable/>`/`<disable/>` IQs forwarded by Openfire's existing push plugin (or implements the push-component side of XEP-0357 directly if the existing plugin only handles the client-facing IQ and needs a registered backend to forward to — see "Integration with the existing `357` plugin" below).
3. Receives the resulting push notification (summary stanza) for a registered device and forwards it to Google FCM using server-held Firebase credentials.
4. Optionally exposes its own Firebase **public** client config (Sender ID / Web API key, not the private service-account key) to clients that want to join the *same* Firebase project the plugin is configured with, via an XEP-0050 Ad-Hoc Command or a small custom IQ — see "Optional: serving Firebase client config" below.

## Non-goals
- Do not reimplement XEP-0357 client-facing IQ handling if the existing `357` plugin already does it — this plugin's job is the **App Server** role (the FCM bridge), not the XMPP-facing push registration, unless investigation shows the existing plugin has no pluggable backend and needs one added.
- No APNs/iOS support in this plugin (out of scope here; could be a parallel plugin or extension later).
- No UI/admin console work beyond minimal settings (see below) unless explicitly requested.

## Integration with the existing `357` plugin
Before writing new code, the agent must investigate how the existing XEP-0357 plugin already installed alongside this one is structured:
- Does it already separate "client-facing push registration" from "backend delivery," with a pluggable/extensible backend interface (e.g. an OSGi-style service, a Java interface other plugins can implement, or a well-known inter-plugin API)?
  - If **yes**: implement this plugin as a backend/provider that registers with that interface, and avoid duplicating any XEP-0357 IQ handling.
  - If **no**: this plugin may need to listen for the relevant packets itself (e.g. via Openfire's `PacketInterceptor`/`IQHandler` APIs) or, if the existing plugin is not extensible, propose adding an extension point to it rather than duplicating full push-session state tracking. Flag this clearly in the PR/handoff notes since it affects both plugins.
- Confirm the two plugins can coexist without JID/node or namespace collisions (e.g. each should use distinct plugin names, and if both register IQ handlers for `urn:xmpp:push:0`, only one should actually own the client-facing registration).
- Document the final integration approach at the top of the plugin's own `README.md`.

## Minimal configuration this plugin needs
- **Firebase service-account credentials** (JSON key file or equivalent), configured by the Openfire admin via the Openfire admin console or a plugin properties file (`openfire.xml`/`<pluginName>.properties` convention — follow whatever existing Openfire plugins in this ecosystem use for secrets).
- **(Optional) Firebase public client config** (Sender ID, Web API key/App ID) if the "serving Firebase client config" feature is implemented — this is public-safe data, distinct from the private service-account key.
- No per-user configuration should be required; all devices under the domain share the one configured Firebase project.

## Core behavior
1. **Discovery**: register a disco#info feature `urn:xmpp:push:0` on this plugin's component/service JID (or on the existing `357` plugin's JID if integrating as a backend) so clients can find it via `disco#items` + `disco#info` against the server.
2. **Registration intake**: when a client enables push (JID = this plugin's component JID, node = client-chosen opaque token), persist the mapping: `(push node) -> (FCM registration token, Firebase project identity)`. The FCM registration token is provided by the client as part of the `<enable/>` `node`/`field` data per XEP-0357 conventions used by the existing plugin — confirm the exact field name/convention from the existing `357` plugin's implementation.
3. **Delivery**: when Openfire's push plugin signals that an offline/backgrounded user has a new message (per XEP-0357's "App Server" trigger), this plugin looks up the FCM token for that push node and sends a notification via the Firebase Admin SDK or FCM HTTP v1 API, using the configured service-account credentials.
4. **Cleanup**: handle `<disable/>` by removing the stored token mapping; handle FCM "unregistered token" errors by removing stale mappings.
5. **Error handling**: FCM delivery failures should be logged (Openfire's standard logging, e.g. `Log4J`/`slf4j` as used elsewhere in the plugin ecosystem) and must never crash the main push IQ handling path.

## Optional: serving Firebase client config
If the admin wants clients (like Wimsy) to use the *plugin's own* Firebase project rather than a project bundled into the client app:
- Implement an XEP-0050 Ad-Hoc Command (or a minimal custom IQ under a plugin-specific namespace) that returns the Firebase Sender ID and Web API key for this deployment.
- This must only ever return the **public** client config — never the service-account private key.
- Document this as an optional, explicitly-enabled admin setting (default off), since it changes client registration behavior.

## Suggested plugin layout (to confirm against the existing `357` plugin's conventions)
- Follow the same Maven/Gradle project layout, `plugin.xml` manifest format, and packaging conventions as the existing `357` plugin so both install cleanly side by side in the Openfire plugins directory.
- Use a distinct plugin name/artifact id (e.g. `fcmpush` or similar) to avoid collisions with the existing plugin's name.
- Keep the FCM bridge logic in its own package, separate from any shared push-session-state code, to simplify future APNs/UnifiedPush backends.

## Testing expectations
- Unit tests for token-mapping storage (enable/disable/lookup/stale-token cleanup).
- An integration test or manual test plan verifying: disco#info advertises `urn:xmpp:push:0`, a test client can `<enable/>`, and a simulated "new message" trigger results in an FCM call (mock the Firebase SDK call in tests — do not call real FCM in automated tests).
- Document manual verification steps (e.g. using a real Firebase test project and a test device) in the plugin's `README.md`, since full end-to-end push delivery can't be fully automated.

## Deliverables
1. Openfire plugin source (new Maven/Gradle module) implementing the above.
2. `README.md` in the plugin project describing: configuration steps for the admin (where to put Firebase credentials), the integration approach chosen with the existing `357` plugin, and how clients (like Wimsy) are expected to discover and use it.
3. Tests as described above.
4. A short summary of any extension/change required in the existing `357` plugin, if the investigation in "Integration with the existing `357` plugin" determines one is needed.

## References for the implementing agent
- XEP-0357: Push Notifications — `https://xmpp.org/extensions/xep-0357.html`
- XEP-0030: Service Discovery — `https://xmpp.org/extensions/xep-0030.html`
- XEP-0050: Ad-Hoc Commands — `https://xmpp.org/extensions/xep-0050.html`
- Firebase Admin SDK (server-side send) — `https://firebase.google.com/docs/cloud-messaging/server`
- Existing open source XEP-0357 app servers for reference patterns (not for direct reuse in this Java/Openfire context, but useful for understanding the relay role): `p2` (`https://codeberg.org/iNPUTmice/p2`), `oshiya` (`https://github.com/royneary/oshiya`)
