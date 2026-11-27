# QUIC write tracking plan

## Goals and semantics

Add transport-level write tracking for the parallel-stream QUIC transport so the client can:

- display outstanding/unacknowledged application data as a minigraph or sparkline; and
- show the existing single-tick delivery state when every byte belonging to a stanza has been acknowledged by the server's QUIC stack.

This deliberately does not use XEP-0198. Its single sequential handled-stanza counter cannot represent independently progressing parallel streams. QUIC acknowledgement also has narrower semantics than an application receipt: it proves that the peer transport received the bytes, not that XMPP parsed, persisted, routed, or otherwise handled the stanza.

Keep these states distinct:

- **locally queued:** accepted by the client send path;
- **transport delivered:** the complete QUIC stream byte range was acknowledged by the server transport; this generates the single tick;
- **application handled:** confirmed by an IQ result/error, message receipt, marker, or a future parallel-stream-aware server acknowledgement.

The single tick must therefore be labelled and implemented as transport delivery. Existing stronger receipt/marker UI states remain stronger and must supersede it.

## Current capability and required transport API

The client uses Quinn through `vendor/flutter_quic`. The current statistics bridge exposes RTT, congestion window, cumulative lost/sent packets and bytes, congestion events, frame counts, and UDP totals. These can estimate interval loss but cannot provide the current unacknowledged packet or byte count. `sent - lost` is invalid because it includes acknowledged packets and retransmissions use new packet numbers.

Quinn internally tracks sent packets, bytes in flight, acknowledged stream offsets, and stream ranges retained for retransmission. Extend the Rust bridge with a stable snapshot containing:

- connection-wide bytes in flight and outstanding ack-eliciting packet count, where Quinn exposes it safely;
- cumulative newly acknowledged and newly lost bytes/packets;
- timestamp of the last newly acknowledged ack-eliciting packet;
- PTO count/current PTO, smoothed RTT, RTT variance, congestion window, and pacing rate where available; and
- per-stream bytes accepted, acknowledged, outstanding, and lost/retransmitted.

Use snapshot deltas. Receiving an ACK frame is not sufficient progress: it may be duplicate or acknowledge only a probe.

## Tracked-write design

A completed `SendStream.write()` or `write_all()` only means bytes entered the local send buffer. Packet numbers are also the wrong identity because one logical write may span packets, multiple writes may share a packet, and retransmission moves stream bytes to new packet numbers.

Track each logical write by QUIC stream byte range:

1. Assign a stable client write ID and record connection generation, stream ID, and `[start_offset, end_offset)`.
2. Return a receipt/future or emit an event carrying that write ID.
3. Complete it exactly once only after every byte in the range is acknowledged.
4. Fail it on connection close, stream reset, `STOP_SENDING`, rejected 0-RTT, or generation replacement.
5. Ignore late events from obsolete connection generations.
6. Retain bounded terminal receipt state long enough for UI and recovery reconciliation, then evict it.

The preferred implementation is a narrow, upstreamable Quinn acknowledgement-watermark/range API surfaced through `flutter_quic`. Do not reconstruct per-write delivery by polling aggregate connection statistics.

For a short-lived stream containing exactly one stanza, writing, calling `finish()`, and awaiting Quinn's `SendStream.stopped()` may provide a simpler fast path: successful completion after FIN means all stream data was acknowledged. Verify the precise Quinn semantics and cancellation behavior first. This does not work for the long-lived control stream and may add ACK delay.

## Client integration

- Allocate the write ID before serialization enters the generation-bound send sink.
- Preserve the mapping from write ID to stanza/message model ID and stream byte range.
- Emit immutable lifecycle events: queued, range-assigned, partially-acknowledged/progress, transport-delivered, or failed.
- Mark a stanza with the single tick only on `transport-delivered`, never merely after `write()` completes.
- If a stronger XMPP receipt or marker arrives first, retain it and suppress any later downgrade from a transport event.
- Decide explicitly which stanza classes receive ticks. Messages are the primary case; transient presence, negotiation traffic, pings, and bulk recovery traffic should normally contribute to aggregate metrics without creating user-visible receipts.
- Bind all tracking state to the connection generation and clear/fail unresolved receipts during replacement.
- Use newly acknowledged bytes and decreasing outstanding ranges as forward-progress signals for the unified liveness controller.

## Outstanding-data sparkline

Add a compact minigraph beside the existing QUIC diagnostics. Sample the transport snapshot at the existing statistics cadence and retain a bounded rolling window.

Track at least:

- total connection bytes in flight;
- total application stream bytes outstanding;
- count of tracked stanza writes awaiting full acknowledgement; and
- newly acknowledged bytes per interval.

The primary line should be outstanding application bytes. Bytes in flight may be a secondary line or tooltip because it includes retransmission/control overhead and can legitimately differ. Use a fixed time window with a dynamic byte scale, show the current numeric value, distinguish zero from unavailable, and avoid treating retransmitted bytes as additional application backlog.

The graph model should aggregate per-stream snapshots without losing the underlying per-stream data needed for diagnostics. Consider a drill-down or tooltip listing the most backlogged streams, but do not expose JIDs or stanza contents in logs/telemetry.

## Server work: Java, Netty, and Quiche

- Do not interpret a successful Netty channel write promise as peer acknowledgement; it generally means acceptance into the local pipeline.
- Export Quiche connection bytes-in-flight and per-stream acknowledged-range/watermark events if its current Java binding does not expose them.
- Keep transport-delivery metrics separate from XMPP parse, persist, route, and application-acknowledgement metrics.
- Define a future parallel-stream recovery ledger using stable write/stanza IDs rather than a global counter. Return individual IDs or compact ID/range sets on a dedicated control stream and make replay idempotent.
- Define the exact application milestone represented by each server acknowledgement. Messages may require persisted or routed semantics; IQ results already provide application completion; presence may not warrant durable acknowledgement.

## Tests

- Split one tracked write across several packets, lose alternating transmissions, retransmit under new packet numbers, and complete the receipt exactly once only after the whole byte range is acknowledged.
- Coalesce multiple writes into one packet and multiplex streams; complete only covered write ranges.
- Exercise partial and out-of-order ACK ranges, duplicate ACKs, stream reset, `STOP_SENDING`, connection replacement, 0-RTT rejection, and FIN acknowledgement.
- Verify a late ACK from an old generation cannot tick a stanza on the replacement session.
- Verify the single tick is generated only by transport delivery and never overwrites a stronger receipt/marker state.
- Verify sparkline aggregation, rolling-window eviction, unavailable samples, zero outstanding bytes, and retransmission without double-counting application backlog.
- Simulate 50% independent and burst loss with delay/reordering. Forward ACK progress should keep the connection degraded-but-alive; a silent path must still cross the bounded dead-connection deadline.
- Test the server ledger with parallel, out-of-order streams and idempotent replay after disconnect.

## Suggested implementation sequence

1. Confirm or add Quinn and Quiche acknowledged-range APIs and document their exact semantics.
2. Extend both native bridges with aggregate snapshots and generation-tagged per-stream acknowledgement events.
3. Implement the client tracked-write registry and failure/cleanup lifecycle.
4. Connect transport-delivered message events to the single-tick UI without weakening stronger receipt states.
5. Add the outstanding-data time-series model and sparkline.
6. Add the optional server application-handled ledger for durable recovery semantics.
7. Tune sampling, retention, and liveness thresholds under controlled 50% packet loss.
