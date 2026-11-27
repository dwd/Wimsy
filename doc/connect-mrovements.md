# Connection acquisition and stability improvements

## Scope and conclusion

This report is based on `wimsy.log` (2026-08-29 21:55 UTC through 2026-08-30 02:30 UTC). The log shows a recurring failure pattern rather than a single isolated drop.

The immediate disconnect at 02:15:36 was triggered by an XMPP ping that received no reply within the client's fixed 10-second timeout. The underlying session had already become unhealthy: an SM acknowledgement request also went unanswered, and the client continued emitting substantial MUC recovery traffic while liveness was uncertain.

Reconnection then failed at the XMPP layer even after a QUIC handshake eventually succeeded. Timers and work belonging to the old authenticated session continued writing SM requests and IQ pings to the replacement connection while it was still authenticating. The server did not return its opening stream and features for about 33 seconds, then rejected those pre-authentication stanzas with `not-authorized` and closed the stream.

There is also strong evidence of server/network trouble, but this log alone cannot distinguish packet-path loss from a blocked or overloaded server event loop. QUIC handshakes repeatedly time out on both addresses, IPv6 never wins, server responses are sometimes delayed by tens of seconds or minutes, and established sessions repeatedly stop answering application keepalives. Correlated server-side qlog, Netty event-loop, GC, and host/network metrics are needed for final attribution.

## Relevant timeline

- 21:55:33: initial acquisition resolves IPv4 `88.98.37.180` and IPv6 `2a02:8010:300a:babe::3`; IPv4 establishes QUIC in about 1.3 seconds and XMPP reaches `Ready` at 21:55:36.
- Throughout the session: numerous XMPP keepalive pings expire after roughly 10 seconds and force reconnects. This makes the final failure representative of the session.
- 02:07:14: a manual reconnect begins. The first QUIC round launches three attempts per address and all six time out; an IPv4 attempt in round two succeeds at 02:07:43.
- 02:07:43: the client sends its stream open and SASL2/FAST authentication immediately, but no server XMPP response is logged. Despite remaining in `Authenticating`, old timers later send CSI, room pings, SM requests, and room recovery traffic.
- 02:13:08: one lingering QUIC connection receives a peer `PROTOCOL_VIOLATION` after about six minutes without useful receive activity. The connection-generation attribution in the log is insufficient to identify which raced connection this belongs to.
- 02:15:16: an SM `<r/>` receives no answer. At 02:15:26 the client sends an XMPP ping; it expires at 02:15:36 and forces the reported drop.
- 02:15:36: reconnect round one again launches six attempts and all time out. IPv4 succeeds in round two at 02:15:54; IPv6 attempts continue to time out.
- 02:15:54: the client sends stream open plus SASL2/FAST authentication.
- 02:16:01, 02:16:16, and 02:16:26: stale room-ping and SM keepalive timers write ordinary stanzas to the new connection even though it is still `Authenticating`.
- 02:16:27: after a roughly 32.9-second application-layer delay, the server returns stream features, a FAST `not-authorized`, and a stream error: `Do not send invalid stanza prior to authentication/resource binding.` It then ends the control stream without a QUIC close frame.
- 02:19:24: another delayed response with the same error arrives from what appears to be a lingering raced connection. This is further evidence that losing/obsolete attempts are not fully cancelled or isolated.
- 02:30:46: reconnection is suspended because connectivity is reported offline.

## What caused the drop

The client's direct reason was a liveness timeout, not QUIC's negotiated idle timeout. The negotiated QUIC idle timeout was 1,800 seconds, while the client declared failure after an unanswered XMPP ping at 10 seconds. The preceding unanswered SM request supports the conclusion that the application path was already stalled.

The log cannot prove the stall originated on the server. Plausible causes are severe packet loss or a path/NAT disruption, a blocked Netty/Quiche processing loop, server backpressure, or starvation caused by the unusually large number of simultaneous QUIC attempts and streams. The frequent recurrence and delayed server application responses make server scheduling/backpressure a particularly important line of investigation.

## What caused reconnection to fail

There are three interacting causes:

1. **Old-session work escaped into the new connection.** Keepalive, SM, CSI, MUC ping, and room-rejoin tasks were not cancelled or generation-scoped when the connection left `Ready`. They sent stanzas before authentication/resource binding and caused the server's standards-compliant `not-authorized` close.
2. **The server was extremely slow above the QUIC handshake.** QUIC connected at 02:15:54, but stream features did not arrive until 02:16:27. That delay greatly widened the window in which the client lifecycle bug could fire. Another response arrived minutes later from a stale attempt.
3. **Acquisition creates an attempt storm.** A round described as racing two candidates actually starts three IPv4 and three IPv6 connections, staggered at about 250 ms. With three rounds this can create up to 18 QUIC handshakes for one logical acquisition. Losing attempts are still logging activity long after a winner, which consumes client/server resources and makes callback ownership ambiguous.

The cached FAST credential being rejected is not, by itself, the fatal error: at initial startup the same rejection was followed successfully by SCRAM-SHA-1. The fatal difference during the failed reconnect is that unrelated stanzas arrived before fallback authentication could run.

## Client improvements

### Highest priority

- Give every connection attempt a monotonically increasing generation ID. Capture it in every timer, receive callback, send queue item, migration callback, and connection-completion future; discard callbacks that do not match the active generation.
- Cancel and await all connection-scoped timers/tasks on any transition out of `Ready`, including XMPP/SM keepalives, room occupant pings, CSI timers, MUC rejoin/MAM work, and the QUIC PING timer. Restart them only after the replacement connection reaches `Ready`.
- Enforce protocol phase at the single lowest-level stanza write gate. Before binding, permit only stream/SASL/negotiation traffic. Queue or reject ordinary IQ, presence, message, CSI, and SM traffic; do not rely on each producer to check state correctly.
- Use a distinct transport/send sink per generation instead of letting persistent modules resolve a mutable “current connection” at timer-fire time.
- On a winning Happy Eyeballs attempt, actively close and await every loser, cancel its timers and receive loops, and ignore all late completions. Add the generation and attempt ID to every transport log line.

Implementation progress (2026-08-30):

- **Implemented — connection generations (`a222c81`).** QUIC connect completion, queued writes, receive and server-stream accept loops, migration probes, PING, and stream-credit watchers now capture a monotonically increasing generation and ignore work after it is superseded or closed.
- **Implemented — connection-scoped work suspension (`eb873be`).** Every non-`Ready`/non-`Resumed` transition cancels XMPP keepalive/SM timers and the application QUIC PING/statistics, CSI idle, MUC self-ping/rejoin, and MAM continuation timers. Facilities are recreated by the existing ready-state setup paths.
- **Implemented — pre-bind write gate (`bb9dfeb`).** The lowest-level xmpp_stone socket write path rejects ordinary IQ, message, presence, CSI, and SM traffic in active pre-bind/reconnecting phases while permitting stream, TLS, SASL, compression, resume, and legacy bind/session negotiation.
- **Implemented — generation-bound send sinks (`f22f2cb`).** Each attached xmpp_stone socket creates an immutable write sink. Buffered batches retain that sink and are discarded if replacement occurs before their asynchronous flush, preventing an old batch from resolving the new socket.
- **Implemented with an FFI limitation — Happy Eyeballs cleanup and correlation (`b115536`).** Scheduled candidates are cancelled after a winner; every late successful connection has its control stream finished and awaited before its Quinn handles are released; stale completions cannot become active. Generation/attempt IDs are present on acquisition, qlog, active transport, stream, PING, statistics, and close diagnostics. The current Flutter/Rust bridge cannot cancel a Quinn handshake future already inside FFI, so an in-progress loser continues until it succeeds or reaches its timeout, then follows the cleanup path. Adding an explicit cancellable connect/connection-close bridge remains worthwhile.
- **Validation:** before each of the five commits, `flutter analyze`, `flutter test`, and the vendored `xmpp_stone` Dart tests passed. Regression coverage was added for generation invalidation, pending keepalive cancellation, the pre-bind protocol gate, replacement-sink isolation, and attempt log correlation.

### Acquisition

- Fix the fan-out bug: each candidate should normally be attempted once per round. Prefer one IPv6 attempt followed by IPv4 after a short Happy Eyeballs delay (or use historical family health to order them), not three copies of each address.
- Maintain short-lived per-address health history. IPv6 failed consistently in this log, so temporarily deprioritize it after repeated timeouts while still probing it later; do not permanently disable IPv6.
- Keep QUIC as the preferred transport, including on networks where UDP appears disadvantaged. Start TCP only as a deliberately delayed safety net within the same overall acquisition deadline instead of waiting for up to three 15-second QUIC rounds. A reasonable initial policy is to give QUIC an exclusive 10–15 second head start, continue the QUIC attempt, and then race one TCP attempt; select QUIC if it completes before TCP has reached an authenticated XMPP session. Record which transport wins so the delay can be tuned from real data.
- Remember transport health per network identity (without retaining sensitive SSID/location data). On a guest network that repeatedly establishes TCP while QUIC suffers extreme loss, lengthen the QUIC head start rather than creating more UDP flows, and offer TCP only after the preferred QUIC path has received a meaningful opportunity.
- Separate handshake timeout, XMPP stream-open timeout, SASL timeout, and total acquisition deadline. A QUIC handshake success must not allow `Authenticating` to wait indefinitely.
- Apply exponential backoff with jitter between logical acquisitions. Do not reset backoff merely because QUIC handshook; reset it only after XMPP reaches `Ready` and remains stable for a minimum interval.
- Re-resolve SRV/A/AAAA after material failures or TTL expiry, and rotate equal-priority SRV targets. Cache negative family health separately from DNS answers.
  - Do allow stale DNS answers to be used - similar to Happy Eyeballs, don't wait for more than a second for fresh answers; start trying with the stale data and let the DNS cache update in its own time. Be prepared to add the fresh answers to the connection attempts if they differ. 
- Feed OS connectivity changes into acquisition cancellation. Abort current generations cleanly before migration/retry, debounce flapping notifications, and begin a fresh generation once the new path is usable.

Acquisition implementation progress (2026-08-30) — **completed**:

- **Completed — bounded fan-out and address health (`c1313be`).** Each resolved address is attempted once per round by default; Quinn owns retransmission within an attempt. Ten-minute per-address failure history temporarily puts IPv4 first after repeated IPv6 failures, while IPv6 stays in every candidate plan and success restores its normal priority.
- **Completed — stale-while-revalidate DNS (`e9fd57d`).** A/AAAA and SRV answers remain usable for up to one hour after expiry. Acquisition waits at most one second for fresh data, then proceeds from stale answers while refresh continues. Successful records are proactively refreshed after four minutes, before the normal five-minute cache lifetime, and fresh A/AAAA results are deduplicated into later rounds of the active acquisition.
- **Completed — QUIC-first transport race and coarse network health (`b56a380`).** QUIC has a 12-second exclusive head start before a single TCP safety-net acquisition begins; an early failure of all QUIC endpoints starts TCP immediately, and late transport winners are closed. Repeated TCP wins on the same coarse connectivity type (`wifi`, `mobile`, etc.) lengthen the QUIC opportunity to 15 seconds. This history is process-local and stores no SSID, address, or location.
- **Completed — phase deadlines, stable backoff, and network cancellation (`b090b28`, follow-up `e9cde5b`).** Transport opening, stream opening, SASL, and post-authentication work have separate deadlines beneath a 120-second total acquisition deadline. Exponential backoff survives transport handshakes and short-lived Ready states and resets only after 30 seconds of stable Ready/Resumed operation; leaving Ready cancels the pending reset. Connectivity events are debounced for 750 ms; offline/path changes supersede and close in-flight acquisition sockets before migration or retry.
- **Completed — reconnect-time service discovery (`63a8bc0`).** Every logical socket acquisition refreshes QUIC and TCP SRV endpoint plans, so TTL expiry, material connection failure, and equal-priority SRV rotation affect internal xmpp_stone reconnects rather than only a new login. If refresh fails, the prior endpoint plan remains available.
- **Validation:** before each commit, `flutter analyze`, `flutter test`, and the vendored `xmpp_stone` Dart tests passed. Coverage was added for adaptive family ordering, stale DNS with later fresh replacement, delayed TCP fallback, coarse transport health, phase deadlines, stable-session backoff, acquisition cancellation, and endpoint-plan refresh.

### Stability and traffic control

- **Completed — adaptive unified liveness (`bec8433`).** A single healthy/degraded/dead controller now coordinates QUIC transport progress, SM acknowledgements, XMPP ping, and definitive transport closes. Its normal deadline has a 45-second floor, rises to at least 90 seconds under 30% or greater measured loss, scales to twelve RTTs, and caps at 180 seconds. It requires two bounded probe failures before declaring the connection dead unless the transport reports a definitive close. Received QUIC datagrams count as forward progress; local writes and retransmission activity do not.
- **Completed — degraded state and coordinated probing (`bec8433`).** Degraded connections remain usable, display an amber state in the UI, suspend bulk recovery work, and permit only one coordinated probe per failure window instead of allowing independent failure detectors to race into teardown.
- **Completed — bounded recovery traffic (`e78268e`).** MUC rejoins, MAM recovery/pagination, and vCard recovery now pass through a paced two-slot priority queue. Degraded state pauses pending work and cancels MAM continuation and MUC self-ping timers; verified progress resumes them, while leaving `Ready` resets and pauses the queue.
- **Completed — explicit close attribution (`abad5a1`).** Control-stream FIN, RESET_STREAM, connection loss, local cancellation, and application teardown are recorded independently from the Quinn connection close reason. The latter continues to distinguish CONNECTION_CLOSE/application close, locally observed idle timeout, stateless reset, transport error, version mismatch, and local close.
- **Accepted risk — sensitive stanza logging remains enabled.** SASL initial responses, FAST tokens, and other authentication material may remain in logs by explicit decision. Logs containing these values must therefore be handled as secrets; this implementation does not redact them.
- **Validation:** before each Stability commit, `flutter analyze`, `flutter test`, and the vendored `xmpp_stone` Dart tests passed. Coverage was added for adaptive deadlines and failure thresholds, recovery queue ordering/pause/reset behavior, keepalive coordination, and close attribution for stream FIN/reset and local termination.

### Client tests and observability

- Add a deterministic test where an old keepalive timer fires after a new connection enters `Authenticating`; assert that nothing is written to the new transport.
- Test late success/failure callbacks and inbound bytes from losing Happy Eyeballs attempts; assert that only the winning generation can mutate connection state.
- Test that leaving `Ready` cancels all SM, ping, CSI, MUC, and recovery timers and that they restart only once on the next `Ready` transition.
- Test delayed stream features, FAST rejection followed by SCRAM fallback, TCP fallback, offline/online flapping, migration, packet loss, and server silence.
- Add structured fields to every line: logical acquisition ID, connection generation, candidate attempt ID, local/remote connection IDs, address family, state, and server correlation ID.
- Emit acquisition stage histograms and counters: DNS, QUIC handshake, stream features, SASL, bind, ready; attempted/cancelled/late candidates; reconnect reason; packet loss/RTT; and time stable before the next drop.

## Server improvements (Java/Netty/Quiche)

### Diagnose the apparent stalls

- Correlate client attempt IDs with QUIC DCIDs/SCIDs and a server connection ID in both qlog and application logs. Log accept, handshake complete, control-stream open, first byte parsed, features queued, features flushed, writability changes, close initiator, QUIC/application error code, and cleanup completion.
- Record Netty event-loop task latency, pending task count, channel writability, outbound buffered bytes, allocator pressure, direct-memory usage, Quiche `send()`/`recv()` loop duration, UDP socket drops, and executor queue depth. Alert on multi-second event-loop delays.
- Capture JVM safepoint and GC pause telemetry, thread dumps/JFR during an incident, host CPU steal/saturation, NIC/UDP errors, firewall/conntrack pressure, and per-family packet loss. A 33-second delay between handshake and stream features is operationally unacceptable even though the client must tolerate and isolate it.
- Preserve server qlogs for failed and slow connections and compare them with the client qlog filenames/timestamps in this report. Determine whether the delay is QUIC packet recovery, stream delivery, Netty scheduling, XMPP parsing/authentication, or write flushing.

### Netty/Quiche correctness and robustness

- Keep every Quiche connection confined to one event loop and never run blocking authentication, DNS, database, plugin, or Openfire work on that loop. Offload it to bounded executors and marshal results back with connection-generation checks.
- Drain Quiche receive and send work fairly with bounded batches, then reschedule, so one connection or handshake flood cannot monopolize the UDP event loop. Ensure the channel's write/flush strategy does not wait for unrelated inbound activity.
- Schedule Quiche timeouts from `conn.timeoutAsNanos()`/equivalent and call `onTimeout()` promptly. Re-arm after every receive/send, and continue draining generated packets until `Done`; instrument late timeout callbacks.
- Apply admission and per-source handshake limits, stateless retry where appropriate, connection-ID routing validation, and bounded queues. The client bug can generate 6–18 handshakes per acquisition, but it should not starve established sessions.
- Verify that losing or client-abandoned attempts are detected and completely removed: cancel application tasks, release `ByteBuf`s/native Quiche objects exactly once, close streams, and remove routing-table entries.
- Define and log application close codes/reasons. When rejecting pre-auth stanzas, send the XMPP stream error, flush it, then perform a graceful QUIC application close with a useful reason instead of merely ending the control stream.
- Investigate the server-originated `PROTOCOL_VIOLATION` at 02:13:08 and log its precise Quiche error, packet/frame context, connection IDs, and triggering state. An empty reason and absent frame type are not actionable.
- Validate IPv6 reachability end to end: listener binding, routing, firewall, MTU/PMTU, UDP checksum/offload behavior, and return path. The advertised AAAA endpoint consistently times out; remove/deprioritize the QUIC AAAA/SRV advertisement until it works reliably.

### XMPP behavior

- Generate and flush initial stream features immediately after the control stream and opening XML are available. Instrument every handoff between the QUIC adapter and Openfire to locate the 33-second and multi-minute delays.
- Make FAST failure cheap and deterministic, and allow the client to fall back to another SASL mechanism on the same stream where the protocol permits. Distinguish expired, replayed, unknown, and channel-binding mismatch in internal metrics without leaking sensitive detail to clients.
- Respond to XMPP ping and SM acknowledgement requests on a priority path that cannot sit behind bulk stanza/plugin work. Add a watchdog for authenticated sessions whose inbound stanza is parsed but whose reply is not flushed promptly.
- Bound per-session stanza and room-rejoin work and propagate backpressure rather than allowing a reconnect burst to flood Openfire/plugin executors.

## Suggested rollout order

1. Client generation isolation, send-phase gate, and timer cancellation, with regression tests.
2. Fix candidate fan-out and loser cleanup; add TCP fallback under one total deadline.
3. Add cross-end structured IDs/qlogs and server event-loop/UDP/JVM telemetry.
4. Repair or withdraw the broken IPv6 advertisement and investigate the delayed feature flush/server `PROTOCOL_VIOLATION`.
5. Tune adaptive liveness, traffic prioritization, and admission control using collected latency/loss data.

These changes separate correctness from resilience: the client must never place old authenticated-session traffic onto a new pre-auth stream, while the server must remain responsive and diagnosable under packet loss, reconnect storms, and slow downstream XMPP work.
