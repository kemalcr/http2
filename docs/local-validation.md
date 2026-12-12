# Local HTTP/2 validation

These results describe a development build for
[Kemal issue 783](https://github.com/kemalcr/kemal/issues/783). The checks
on this page used loopback with temporary certificates. The separate
[small server tests](small-server.md) used a host-only VM network.
All checks ran locally. Run the checks in the
[README](../README.md#check-locally) after changing the transport,
compiler or native packages.

## Compatibility

| Host | Crystal | libnghttp2 | Tested configurations |
| --- | --- | --- | --- |
| macOS arm64 | 1.12.0, 1.18.2, 1.19.0 | 1.71.0 | Default |
| macOS arm64 | 1.22.3 | 1.71.0 | Default, four workers, release with four workers, without MT, without zlib |
| Ubuntu 26.04.1 arm64 | 1.22.3 | 1.68.0 | Default, four workers, release with four workers, without MT |
| Ubuntu 24.04.4 amd64 under Rosetta | 1.21.0 | 1.59.0 | Default, four workers, release with four workers, without MT |

Each entry ran the listener, frame input, stream and end-to-end specs. The macOS
linker warned that the Homebrew libnghttp2 build targeted macOS 27.2
while the application targeted 27.0. The tested binaries ran successfully
on the host. The Ubuntu 24.04 container used the distribution's Node 18.19.1
as an additional client. Use Node 22+ for the normal development checks.

- A standalone Kemal app required the shard without calling `enable`.
  Curl offered HTTP/2 and received HTTP/1.1.
- The Go 1.27.5 standard client negotiated TLS 1.2 and 1.3 in separate
  runs. Each reused one HTTP/2 connection for three binary uploads.

## Kemal compatibility with the adapter loaded

`script/check-kemal` runs the complete Kemal 1.15.0 suite from a copy
of the installed shard. It loads `spec` first, like Kemal's spec helper.
The adapter stays disabled throughout. These numbers cover ordinary Kemal
behavior. The separate Node and Go clients exercise HTTP/2 over TLS.

| macOS arm64 compiler | Workers | Examples | Passed | Pending | Failed |
| --- | --- | ---: | ---: | ---: | ---: |
| Crystal 1.22.3 | 1 and 4, each | 607 | 594 | 13 | 0 |
| Crystal 1.12.0 | 1 | 599 | 598 | 0 | 1 |

On 1.22.3, the standard library declined to construct requests needed
for 13 Kemal examples. On 1.12.0, the route target example at
`spec/route_handler_spec.cr:1177` returned 200 where Kemal expected 404.
A separate run of the same Kemal suite without the adapter reproduced
the single failure. The runner preserves the failing exit status.

Loading Kemal before `spec` also caused four hook examples to fail in
isolation on 1.22.3, with or without the adapter. Loading `spec` first
passed all five examples in `spec/spec_hooks_spec.cr`.

## Listener limits and TLS

The build with `max_handlers` and `fallback_timeout` passed 18 adapter
specs and 147 strict h2spec cases on each of the six compiler and host
pairs above. The Node test held 15 handlers on one HTTP/2 connection,
one handler from a disconnected session and a live HTTP/1.1 upload.
With all 17 slots occupied, HTTP/2 refused an additional stream before
100 Continue and HTTP/1.1 sent an empty 503 and closed. After the upload
finished, the original HTTP/2 connection served another request.
Listener specs also checked upgrade lifetime, idle HTTP/1.1 cleanup and
preservation of the option disabling TLS 1.2. Go negotiated TLS 1.2
with P-256 and ECDHE-RSA-AES128-GCM-SHA256, then TLS 1.3 separately.

The four-worker macOS release build completed 138,984 requests, including
2,735 binary uploads, over 1,109 connections in a 120-second soak. The
listener was the only TCP socket before and after. Non-semaphore descriptors
returned to seven. Running RSS samples ranged from 16,736 to 18,672 KiB.

## Protocol conformance

Every compiler and host pair above passed all 147 strict TLS cases from
[h2spec v2.6.0](https://github.com/summerwind/h2spec/tree/70ac2294010887f48b18e2d64f5cccd48421fad1).
The results include 44 generic, 95 HTTP/2 and 8 HPACK cases, with no skips.
The conformance server consumes both GET and POST bodies before responding.
Its response is large enough for the window size checks. The app specs
separately exercise early responses without waiting for an upload to finish.

The first full run passed 139 cases. Frame handling now checks stream
ordering and legacy priority signaling, and isolates a stream window error
before the native library can terminate the whole connection. Fragmentation
tests preserve every byte across split headers, control frames and DATA.

A shutdown timing difference on Crystal 1.12 initially caused two GOAWAY
cases to fail. After bounding the wait for in-flight TLS data, five consecutive
full runs passed on 1.12 and five more passed on 1.22.3 with four workers.
The suite targets RFCs 7540 and 7541. For current semantics, see
[RFC 9113 stream states](https://www.rfc-editor.org/rfc/rfc9113.html#section-5.1),
[priority signaling](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.3)
and [flow control](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.1).

### HTTP message semantics

The application tests supplement h2spec with checks for
[RFC 9113 §8.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.1)
and [§8.6](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.6).
Run `GO_INTEROP=1 script/check` to exercise both Node and Go clients.

- Both clients received two [103 Early Hints](https://www.rfc-editor.org/rfc/rfc8297.html#section-2)
  followed by a 201 and the expected body. Each hint had its own Link
  field. Neither hint affected the final headers.
- Routes that attempted to finish with 101 or 103 returned an empty 500
  without a stream error. This fallback is an adapter policy. Node also
  checked an invalid final 100 and reused the connection.
- Both clients received field values without leading or trailing spaces
  or tabs. Internal spaces survived unchanged, as tested against
  [§8.2.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.2.1).
- Node sent both Host and :authority. Equivalent hosts with different case
  and an explicit default port reached the handler. A different host
  caused a stream error and the next request on the connection succeeded.
  Crystal specs also cover IPv6 spelling and port differences under
  [§8.3.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.3.1).

## Repeated headers

Run `script/local-server bench/server.cr node bench/headers.mjs`.
This compares encrypted bytes per request and response combined, after
five warmup exchanges. Both protocols use one connection. Each result
covers 250 identical requests and checks every response body.

| Environment | HTTP/1.1 | HTTP/2 |
| --- | ---: | ---: |
| macOS arm64 | 461 B | 131.1 B |
| Ubuntu amd64 under Rosetta | 461 B | 132.2 B |

The route returns a short body and reuses the same application headers.
This favors HPACK. The relay includes TLS and framing overhead. Use
`bench/client.mjs` for timing without the relay. Small wire size alone
does not establish lower latency or higher throughput.

## Request timing

On macOS, the release benchmark used four workers and a 2 ms route delay.
Each protocol completed 75,000 requests at concurrency 32. The following
single runs compared commit `8f845d5` with the frame boundary change,
before the peer shutdown adjustment.

| HTTP/2 measurement | Before | With frame checks |
| --- | ---: | ---: |
| Requests per second | 9,115 | 9,239 |
| p50 | 3.44 ms | 3.33 ms |
| p95 | 4.65 ms | 4.83 ms |
| p99 | 5.81 ms | 5.55 ms |

The corresponding HTTP/1.1 runs used 32 sockets and reached 12,833 and
12,953 requests per second. HTTP/2 used one socket. These measurements
show a tradeoff on this workload and do not establish a speedup.

## Sustained connections

### Initial macOS run at `8f845d5`

The macOS release build ran for 300 seconds with four workers, two
persistent HTTP/2 sessions and a third client repeatedly reconnecting.
The workload completed 333,032 requests, including 6,563 binary uploads, on
2,668 connections. All statuses and response bodies matched.

| Server measurement | After warmup | After clients disconnected |
| --- | ---: | ---: |
| TCP sockets, including listener | 1 | 1 |
| Descriptors reported by lsof | 10 | 10 |
| POSIX semaphores included in that total | 3 | 3 |
| Resident memory (KiB) | 14,288 | 19,680 |

During load, ten-second RSS samples ranged from 18,752 to 19,776 KiB.
This describes a five-minute run. Longer deployment-specific workloads
are needed to assess memory growth over time.

An earlier run counted one additional descriptor after a single-client
warmup. The same difference reproduced with a POSIX semaphore and no
additional TCP socket. The test now warms up with concurrent connections
and reports semaphores separately. The table includes all descriptors.

### Longer baseline and final transport check

Both runs used release builds with four workers. The Linux baseline
started before the changes to frame processing. The macOS run used the
final code including the peer-initiated GOAWAY handling. These are
independent workloads on different hosts.

| Build | Duration | Requests | Uploads | Connections | TCP before / after | All descriptors before / after | Sampled RSS during load (KiB) |
| --- | ---: | ---: | ---: | ---: | --- | --- | --- |
| Ubuntu arm64 at `8f845d5` | 900 s | 280,200 | 7,597 | 4,550 | 1 / 1 | 9 / 9 | 18,804–20,544 |
| macOS arm64 with frame checks | 150 s | 167,768 | 3,313 | 1,352 | 1 / 1 | 9 / 10 | 18,400–19,616 |

All status and body assertions passed. The listener was the only TCP
socket left after each run. On macOS, POSIX semaphores increased from
two to three. The remaining descriptor count stayed at seven. Linux
reported nine descriptors before and after. No GitHub Actions job is
scheduled for these benchmarks.

### Sustained runs with on-demand buffers

Both tests used the transport in `992a354`, Crystal 1.22.3 and four
workers in release mode. Two long-lived sessions each issued batches of
eight streams. A third client repeatedly connected, completed one batch
and disconnected. The client checked every status and response byte,
including 131,073-byte binary echoes. The workload ran for the requested
duration before the final sample and cleanup.

| Host | Duration | Requests | Binary uploads | Connections | TCP before / after | All descriptors before / after | Sampled RSS during load (KiB) |
| --- | ---: | ---: | ---: | ---: | --- | --- | --- |
| macOS arm64 | 3,600 s | 4,014,632 | 79,579 | 32,664 | 1 / 1 | 9 / 10 | 17,056–23,216 |
| Ubuntu arm64 | 1,800 s | 555,736 | 15,071 | 9,028 | 1 / 1 | 9 / 9 | 19,008–20,604 |

Both clients exited successfully. The sole remaining TCP socket was
the listener. On macOS, two POSIX semaphores became three while the other
seven descriptors stayed constant after drain. Final RSS was 17,776 KiB
on macOS and 19,932 KiB on Ubuntu. Other local checks ran concurrently
for part of the macOS run. Use these results for correctness and resource
observations only. The 1,000-connection workload below ran separately
from the three-client workload in its own server process.

## Concurrent connections and mixed traffic

The mixed benchmark opens 1,000 real TLS connections in batches of 20.
Each holds an SSE response and an incomplete upload. Half of the uploads
have sent a short prefix. The rest have sent only headers. Each session
also completes an independent GET. At 100, 500 and 1,000 sessions the
client pauses an 8 MiB file response, checks another GET on that session,
triggers GC over HTTP/1.1, then resumes the file and checks its SHA-256.
At the last pause there are 2,001 in-flight Kemal handlers, excluding
the control request. The client verifies both events and the echoed
upload for every session before closing it.

### Upload buffer comparison

The following are medians of five consecutive rounds per release build
on macOS arm64, Crystal 1.22.3, four workers. Each build used one server
process for all five rounds. Both runs preceded the inter-round pause.

| Server at 1,000 connections | Fixed rings at `8db7c34` | On-demand rings |
| --- | ---: | ---: |
| GC heap in use after collection (KiB) | 297,572 | 240,224 |
| Resident memory (KiB) | 550,320 | 482,128 |

The heap estimate is `GC.stats.heap_size - GC.stats.free_bytes`. It fell
by 56 MiB (19.3%) for this mix of waiting and small uploads. An upload
can still fill the entire window. Heap growth can temporarily retain old
buffers. RSS includes native allocations and memory retained for reuse.

### Repeated connection cycles

Each row represents one release process with six seconds between rounds.
All snapshots after disconnect showed zero active connections, handshakes,
HTTP/2 sessions and in-flight handlers, and one listening socket. All file
digests, status codes, events and upload contents matched.

| Platform | Crystal | Workers | Rounds | Descriptors before / after | Final RSS (KiB) |
| --- | --- | ---: | ---: | --- | ---: |
| macOS arm64 | 1.22.3 | 4 | 30 | 10 / 11 | 494,496 |
| macOS arm64 | 1.12.0 | 1 | 3 | 9 / 9 | 420,000 |
| Ubuntu arm64 | 1.22.3 | 4 | 10 | 10 / 10 | 416,572 |
| Ubuntu amd64 under Rosetta | 1.21.0 | 4 | 3 | 18 / 18 | 452,284 |

On macOS with four workers, one more POSIX semaphore was allocated.
The other eight descriptors returned to baseline on every round.
Post-disconnect RSS remained high. Its median was 479,872 KiB for
the first five rounds and 495,936 KiB for the last five. Returning the
connection counters to zero does not prove that all native or runtime
memory has been reclaimed. Size deployments for the measured working
set and verify on the intended platform. Native Linux amd64 is untested.

An earlier unpaced macOS run exhausted client ports during round 16
and interrupted a simultaneous soak of the older build. Neither partial
run is counted. The benchmark now waits between rounds without changing
system settings.
