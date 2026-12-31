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

## Parallel scheduler compatibility

An earlier four-worker run with Crystal 1.21.0 on Ubuntu amd64 under
Rosetta stopped in the polling scheduler with `Event#wake_at cannot be nil`.
The session loop and the SSE benchmark both use timed channel selects.
Crystal [1.22.1](https://github.com/crystal-lang/crystal/blob/master/doc/changelogs/v1.22.md)
fixed a [race when reusing select timers](https://github.com/crystal-lang/crystal/pull/17640).
The crash log alone cannot establish that this was the same race.

To compare runtimes, we compiled the same adapter at `889a524` with
Crystal 1.21.0 and 1.22.3 in release mode. Both binaries ran in turn
in the same Ubuntu 26.04 amd64 VM under Rosetta, with four workers,
Node 22.22.1, OpenSSL 3.5.5 and libnghttp2 1.68.0. Each completed five
rounds of the mixed workload, closed 15,035 streams and returned to
one listener and 20 descriptors. Neither reproduced the crash.

For a parallel deployment, repeat the [mixed workload](../README.md#local-benchmarks)
on the target CPU with the intended runtime. The checks here do not
cover native Linux amd64. A passing rerun cannot exclude a rare race.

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

## Listener statistics and compatibility

At `35a6f06` all six compiler and host pairs above passed 19 adapter
specs and 147 strict h2spec cases without skips. The macOS 1.22.3 run
also covered release with four workers, builds without MT and without
zlib, both Go TLS versions, and all 13 Node scenarios in separate runs.
Ubuntu ran the default and four-worker suites. The Kemal 1.15.0 suite
on macOS 1.22.3 again had 594 passes and 13 pending with one and four
workers each.

The listener tests check that a failed option validation leaves middleware
registration open, that admission and timeout counters reflect actual
traffic and that changing a snapshot cannot affect the server's counts.
The HTTP/2 client checks stream refusal, cancellation and protocol errors
while the listener tracks those closures separately from handler exits.

## Listener limits and TLS

An HTTP/1.1 keep-alive regression test sets the handler limit to one.
The first request completes its response and raises a simulated
`HTTP::Server::ClientError`. The second request on that connection
previously received 503. It now succeeds, and the server counts two
completed handlers, no rejections and no remaining reservations.

A separate macOS arm64 loopback check at `4030cb6` used Crystal 1.22.3
and `Kemal::HTTP2.enable(tls)` without overrides. It established 256 TLS
connections, verified that the next connection was refused, closed one
and received a 200 response on a new connection. After releasing those
connections, the client held 128 uploads across two HTTP/2 sessions.
An additional stream received `REFUSED_STREAM` and an HTTP/1.1 request
received 503. Both protocols returned 200 after the uploads finished.
An idle HTTP/1.1 socket closed after 60 seconds.

The adapter specs cover default values, independent `nil` overrides
and handler slot reuse. The integration suite uses smaller explicit
limits so it can check admission and timeouts without opening hundreds
of connections or waiting a full minute.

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

### Reusing socket buffers and sending buffered responses

Large uploads benefited most from socket buffer reuse. Previously every
socket read allocated a fresh buffer. Short exchanges now reuse a single
4 KiB buffer. A full read enables two 16 KiB buffers so another read
can overlap frame processing. The session returns each buffer after
TLS, frame parsing and all callbacks finish. A single buffer also reduced
allocations, but the 16 KiB pilot had higher p99 latency with one buffer
(4.47 ms versus 2.99 ms with two).

A response that fits in the output buffer can now send its final headers
and body to the session together. This avoids a second event and TLS
flush. The handler still waits for the copy. Explicit flushes publish
headers immediately. A separate experiment batching unrelated events
slowed the 128 KiB echo in a pilot and was dropped. For short bodies a
129-byte initial buffer saves space. A response that grows beyond that
stage may need one extra copy.

#### Loopback comparison

The baseline was `da7e7fe` (library at `3c0a282` plus the benchmark
counters). The updated build was `ce1d716`. Both used Crystal 1.22.3
release builds, Kemal 1.15.0, libnghttp2 1.72.0 and OpenSSL 4.1.1 on
macOS arm64, Apple M4 Max. Node 26.15.1 ran on the same host and
checked every response. For each workload the launch order was baseline,
updated, updated, baseline. Each launch ran three trials with a warmup
request per client worker. Entries show the **median of six trials**
per build, baseline → updated.

GET returned a short request-specific string. Only the row marked 2 ms
included a route delay. Echo sizes are bytes in each direction. CPU is
process user plus system time, including GC workers. Allocation is the
change in `GC.stats.total_bytes` per request. The two process snapshots
use a separate HTTP/1.1 connection outside the client timer.

| Workload, in flight | Requests/s | p95 ms | p99 ms | CPU µs/request | Allocated KiB/request |
| --- | ---: | ---: | ---: | ---: | ---: |
| GET, serial | 17,994 → 21,973 | 0.06 → 0.05 | 0.13 → 0.06 | 34.28 → 23.50 | 11.72 → 6.08 |
| GET, 64 | 101,522 → 104,238 | 0.88 → 0.86 | 1.19 → 1.21 | 10.54 → 8.38 | 7.20 → 5.22 |
| GET, 128 | 81,423 → 85,638 | 2.09 → 2.04 | 2.79 → 2.42 | 12.27 → 10.80 | 7.92 → 5.34 |
| GET, 128, 2 ms | 44,085 → 48,018 | 3.58 → 3.25 | 4.11 → 3.84 | 18.23 → 12.20 | 7.88 → 5.52 |
| 16 KiB, 32 | 19,625 → 23,530 | 2.38 → 2.33 | 2.65 → 2.97 | 166.78 → 119.58 | 76.85 → 53.24 |
| 128 KiB, 16 | 3,874 → 5,064 | 4.92 → 3.95 | 5.36 → 4.50 | 656.34 → 343.51 | 284.19 → 109.19 |
| 128 KiB, 32 | 3,906 → 5,106 | 9.91 → 8.21 | 10.74 → 9.16 | 656.55 → 353.17 | 287.93 → 116.83 |

The 128 KiB echo used 46–48% less CPU time per request and 59–62%
fewer allocated bytes. The four-worker throughput ranges were
3,828–3,950 and 5,048–5,140 requests/s. For undelayed concurrent GETs,
the throughput ranges overlapped. The 16 KiB echo improved throughput
by 20% but p99 increased by 0.32 ms. All six updated p99 observations
were higher than any of the baseline observations for that workload.

The 128 KiB, 16 in-flight row uses a repeat with no concurrent builds.
An earlier run overlapped the end of the interoperability checks. Its
throughput rose from 3,896 to 5,006 requests/s while p99 rose from 5.44
to 5.76 ms. These short runs measure both the server and the local client.
Recheck tail latency under the intended load before tuning concurrency.

To repeat one launch for the 128 KiB, 16 in-flight row, run

```sh
WORKERS=1 H2_SESSIONS=4 CONCURRENCY=16 REQUESTS=4000 ECHO_BYTES=131072 \
  DELAY_MS=0 TRIALS=3 H2_ONLY=1 RESOURCES=1 RELEASE=1 \
  script/local-server bench/server.cr node bench/client.mjs
```

For the other rows keep the same flags and adjust the workload as follows.

| Workload, in flight | Workers | Sessions | Requests per trial |
| --- | ---: | ---: | ---: |
| GET, serial | 1 | 1 | 16,000 |
| GET, 64 | 1 | 1 | 64,000 |
| GET, 128 | 4 | 8 | 64,000 |
| GET, 128, 2 ms | 4 | 8 | 38,400 |
| 16 KiB, 32 | 1 | 8 | 16,000 |
| 128 KiB, 32 | 4 | 8 | 4,000 |

Set `ECHO_BYTES=0` for GET and `16384` for the 16 KiB echo. Set
`DELAY_MS=2` only for the delayed GET.

#### Long-lived connections

The [mixed workload](../README.md#local-benchmarks) held 1,000 sessions
with an event stream and an unfinished upload on each, plus one paused
file transfer. Each build ran three rounds with four workers,
`TRACK_SESSIONS=1`, explicit GC at each snapshot and two seconds to
settle. Each closed 9,021 streams. Active handlers and connections
returned to zero after every round and the first batch of sessions had
no live targets in the weak-reference sample by the second drain.

| Measurement (KiB) | Baseline | Two buffers from the start | Second buffer after a full read |
| --- | ---: | ---: | ---: |
| Mean GC allocation per round | 68,712 | 45,007 | 41,534 |
| Median heap in use at 1,000 sessions | 44,408 | 50,368 | 41,608 |
| Median RSS at 1,000 sessions | 278,960 | 267,600 | 259,664 |
| Highest sampled RSS | 292,768 | 284,624 | 281,936 |

The initial two-buffer version (`ebe0c31`) increased live heap usage.
Delaying the second buffer reduced allocation per round by 40% and
median full-load RSS by 7% relative to the baseline. Connections that
fill the first buffer can still retain both larger buffers until they
close. These short runs with explicit GC do not establish a memory limit.

#### Headers held while DATA waits for credit

A follow-up check compared `19f5b0f` and `52dc7ff` with 64 buffered
responses on one HTTP/2 connection. The client advertised a zero stream
window. Each response had 50 custom fields with 1,000-byte values padded
with whitespace and a four-byte body. The server tracked weak references
to each temporary field array and one trimmed value per array. After all
headers arrived, the server forced GC while the writers still waited.

In two release runs per build, all 64 arrays and sampled values remained
live before the change and zero remained live after it. Opening the
window delivered every body. In a debug build the empty arrays could
remain on suspended stacks, so the session also clears their entries
after libnghttp2 copies the fields. The application keeps its original
response headers.

The same loopback settings as above gave these medians over six trials
per build. The baseline includes the benchmark counters. The final
column includes the change to release submitted fields.

| Workload, in flight | Metric | Baseline `da7e7fe` | Updated `52dc7ff` |
| --- | --- | ---: | ---: |
| GET, 64 | Requests/s | 97,109 | 104,621 |
| GET, 64 | Allocated bytes/request | 7,354 | 5,348 |
| 128 KiB, 16 | Requests/s | 3,842 | 5,054 |
| 128 KiB, 16 | Allocated bytes/request | 293,371 | 113,874 |

#### Response field storage

The session now prepares up to eight native fields on its stack for
synchronous submission to libnghttp2. Larger blocks use a slice sized
to the field count. The application starts the response field array with
room for six entries to avoid growing it repeatedly for common responses.

With the GET workload above (64 in flight, one session, one worker),
the six-trial release medians were as follows.

| Build | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| --- | ---: | ---: | ---: | ---: |
| `9e7cfc9` | 97,976 | 1.41 | 8.27 | 5,348 |
| `f5b801d` | 98,884 | 1.35 | 7.87 | 5,091 |

Allocated bytes fell by 4.8%. The throughput ranges overlapped.
Repeating the 64 stalled responses with 50 custom fields each left
zero sampled arrays or trimmed values live after GC.

#### Request field copies

`c38ed2f` compares pseudo-header names during the native callback. It
reuses the exact literals `GET` and `https` and copies the other stored
values. A unit test overwrites the borrowed bytes after each callback.

The following GET trials compare `d1e50fc` with `c38ed2f` in release
mode. Each build ran six trials per row except for the 256,000-request
row, which used four. The first three rows used one session and one
worker. The last used eight sessions and four workers.

| Requests per trial | In flight | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 64,000 | 64 | 104,505 → 99,607 | 1.21 → 1.43 | 7.55 → 7.99 | 5,090 → 4,900 |
| 128,000 | 64 | 100,221 → 98,139 | 1.35 → 1.43 | 7.73 → 8.08 | 5,092 → 4,900 |
| 256,000 | 64 | 102,522 → 101,961 | 1.33 → 1.33 | 7.65 → 7.89 | 5,090 → 4,900 |
| 64,000 | 128 | 84,377 → 83,804 | 2.94 → 2.63 | 11.13 → 10.60 | 5,209 → 5,017 |

The consistent gain was about 190 fewer allocated bytes per GET.
Single-worker throughput dropped 4.7% in the shortest comparison and
0.55% in the longest. An isolated test of stream creation, four
pseudo-headers and two ordinary headers took about 422 → 313 ns per
iteration across ten batches of 400,000. That test excludes scheduling,
TLS, routing and the client.

#### Combined changes

These six-trial medians compare the original server with counters
(`da7e7fe`) to `c38ed2f` on the same machine. The GET comparison
included `d1e50fc` between the two builds in each direction. The echo
comparisons used the two builds in alternating order as above.

| Workload, in flight | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| --- | ---: | ---: | ---: | ---: |
| GET, 64 | 94,863 → 99,607 | 1.40 → 1.43 | 12.13 → 7.99 | 7,358 → 4,900 |
| 16 KiB, 32 | 20,061 → 24,419 | 2.61 → 2.79 | 157.05 → 114.00 | 79,122 → 54,143 |
| 128 KiB, 16 | 3,824 → 5,026 | 5.54 → 4.52 | 612.38 → 345.12 | 292,934 → 111,086 |

The 16 KiB echo still had higher p99. In a separate experiment on
`d1e50fc`, adding 256 bytes to the large socket buffers reduced its
p99 from 2.81 to 2.50 ms. The 128 KiB echo then allocated 137,029
bytes per request instead of 112,034 and used 11% more CPU time.
The two large socket buffers remain at 16 KiB each.

#### Reusing large upload rings

Each listener can keep up to 256 KiB per ring size for the 16 KiB,
32 KiB and 65,535-byte classes. The pool clears the bytes before reuse.
A miss allocates normally. The listener drops the cache on shutdown.

The table compares `a7636e9` and `820584b` using the release echo setup
above on macOS. Each build ran two launches of three trials. A third
build testing small upload prefixes was included in the rotation.
The three builds ran in forward and reverse order with no concurrent
compilation. The last row used four workers and eight sessions.

| Echo, in flight | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| --- | ---: | ---: | ---: | ---: |
| 16 KiB, 32 | 24,971 → 28,343 | 2.67 → 2.22 | 111.56 → 83.15 | 54,148 → 37,919 |
| 128 KiB, 16 | 5,058 → 5,410 | 4.51 → 4.33 | 345.12 → 243.23 | 112,912 → 52,009 |
| 128 KiB, 32 | 5,171 → 5,505 | 8.68 → 8.31 | 346.86 → 253.50 | 116,463 → 53,598 |

The 16 KiB echo used 30% fewer allocated bytes and its median p99
fell by 0.45 ms. Reuse reduced allocation on the larger transfers by
about 54%. The retained idle capacity is a fixed cost per warmed listener.
Measure RSS separately from allocation rate.

#### Small upload prefixes

`5f61fdb` uses a 256-byte ring for short initial chunks. A larger first
chunk skips this stage. A growing body that starts small may require one
extra copy of up to 256 bytes. The comparison below uses `820584b` as the
baseline. The 128-byte echo ran 32,000 requests per trial, 32 in flight,
eight sessions and one worker, with six trials per build. Larger rows
use the same trials as the large ring comparison above.

| Echo, in flight | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| --- | ---: | ---: | ---: | ---: |
| 128 bytes, 32 | 59,850 → 60,393 | 1.35 → 1.30 | 19.99 → 15.63 | 8,947 → 5,130 |
| 16 KiB, 32 | 28,343 → 28,090 | 2.22 → 2.22 | 83.15 → 81.03 | 37,919 → 37,958 |
| 128 KiB, 16 | 5,410 → 5,482 | 4.33 → 4.24 | 243.23 → 236.63 | 52,009 → 51,683 |
| 128 KiB, 32 | 5,505 → 5,587 | 8.31 → 8.03 | 253.50 → 253.04 | 53,598 → 53,357 |

The small echo allocated 43% fewer bytes per request. Throughput on
the 16 KiB echo fell 0.9% from the pool-only build while p99 stayed
flat. These short, local runs include the client.

The mixed workload held 1,000 sessions with a short prefix on half
the uploads. Both builds ran three rounds on four workers with
`TRACK_SESSIONS=1`, explicit GC and `SETTLE_SECONDS=2`. Mean GC
allocation per round fell from 40,151 to 36,269 KiB. Median heap in use
at 1,000 sessions fell from 42,160 to 41,128 KiB. Both builds closed
9,021 streams and released all tracked sessions by the second drain.
RSS remained elevated after drain. The mixed runs overlapped other
local checks and are intended to measure allocation and recovery.

A separate six-round run of `5f61fdb` used automatic GC during the
workload and a final explicit collection after ten idle seconds
(`FORCE_GC=0 FINAL_GC=1 SETTLE_SECONDS=10`). It closed 18,042 streams.
Handlers, sessions and connections returned to zero after each round.
The first batch of sessions had no live targets by the fourth drain.
Median RSS at drain rose from 264,736 KiB in the first three rounds
to 304,800 KiB in the last three. After the quiet period, heap in use
fell from 21,164 to 11,132 KiB on collection while RSS stayed near
207,000 KiB. This run does not establish a steady-state RSS limit.

#### Sharing the 32 KiB cache with responses

The new `RESPONSE_BYTES` mode serves one prebuilt binary payload and
checks each received chunk. The 16 KiB response exercises a buffered
close. A single 32 KiB write bypasses the buffer. Echo requests also
exercise upload rings, which compete for the same eight 32 KiB slots.

The table shows release medians over six trials per build on macOS
arm64, Crystal 1.22.3, libnghttp2 1.72.0. Both builds used the same
benchmark code. `2a2e24c` uses the previous library and `cc9455e` adds
buffer reuse. For each workload the server ran three trials per launch,
then both builds ran again in reverse order. No other benchmarks or
compilation ran during these trials.

| Workload, in flight | Requests/s | p99 ms | CPU µs/request | Allocated bytes/request |
| --- | ---: | ---: | ---: | ---: |
| 16 KiB response, 32 | 32,657 → 37,679 | 2.05 → 1.73 | 75.44 → 33.10 | 36,962 → 8,679 |
| 16 KiB echo, 32 | 27,727 → 29,098 | 2.29 → 2.18 | 83.95 → 37.59 | 37,932 → 8,124 |
| 128 KiB echo, 16 | 5,410 → 5,613 | 4.76 → 6.14 | 238.72 → 172.02 | 51,703 → 19,976 |
| 128 KiB echo, 32 | 5,341 → 5,610 | 11.30 → 10.11 | 253.35 → 188.47 | 53,290 → 23,110 |
| Small GET, 64 | 94,936 → 93,392 | 1.59 → 1.71 | 8.49 → 7.99 | 4,900 → 4,900 |
| 32 KiB response, 32 | 25,379 → 25,836 | 2.42 → 2.40 | 36.80 → 36.08 | 5,672 → 5,683 |

For the fixed response test run each launch with

```sh
WORKERS=1 H2_SESSIONS=8 CONCURRENCY=32 REQUESTS=24000 RESPONSE_BYTES=16384 \
  DELAY_MS=0 TRIALS=3 H2_ONLY=1 RESOURCES=1 RELEASE=1 \
  script/local-server bench/server.cr node bench/client.mjs
```

Use 12,000 requests for the 32 KiB response. The small GET used 192,000
requests, one session and 64 in flight. Echo rows use the same settings
as the earlier upload tests. Only the last 128 KiB echo configuration
used four workers.

The 16 KiB fixed response used 76.5% fewer allocated bytes and improved
throughput by 15.4%. The 32 KiB direct write and small GET had little
change in allocation. There was no consistent tail latency improvement
on the 128 KiB, one-worker echo. The first six trials per build showed
a 29% p99 increase. Reversing the launch order and increasing each trial
from 4,000 to 16,000 requests gave a median p99 of 4.17 → 4.04 ms and
throughput of 5,647 → 6,128 requests/s.

A second small GET comparison in reverse order measured 106,302 →
92,049 requests/s. On the last of four launches, the updated server
used 23–31 µs of CPU per request across all three trials. Its first
launch used 7.78–8.63 µs. To check run-to-run variation we also ran
one trial per process on ten fresh launches per build.
Medians were 103,302 → 103,363 requests/s, 1.25 ms p99 and 4,900
allocated bytes/request on both builds, and 8.02 → 8.01 µs of CPU
per request. Both builds had individual trials above 11 µs. The larger
CPU spike did not recur and its cause remains unknown.

#### Repeated connections with the shared buffer cache

The mixed fixture opens 1,000 sessions in each round, half with a short
upload prefix and half waiting for their first upload bytes. It exercises
response streaming and connection churn separately from the fixed
response benchmark. The release builds used the same command on macOS.

```sh
mkdir -p .crystal
WORKERS=4 TRACK_SESSIONS=1 ROUNDS=30 FORCE_GC=0 FINAL_GC=1 \
  SETTLE_SECONDS=60 RELEASE=1 script/local-server bench/mixed.cr \
  node bench/mixed.mjs > .crystal/mixed.jsonl &&
  node bench/memory.mjs < .crystal/mixed.jsonl
```

Each build ran once. Other local checks ran concurrently, including a
separate sustained workload during the updated run. These observations
check resource recovery. Variation in runtime and native allocations
limits the interpretation of differences in RSS between runs.

| Measurement in KiB | Before (`5386667`) | After (`cc9455e`) |
| --- | ---: | ---: |
| Mean allocation per round | 35,903 | 35,793 |
| Median RSS at drain, rounds 1–5 | 332,688 | 323,664 |
| Median RSS at drain, rounds 26–30 | 396,336 | 381,424 |
| RSS after 60 seconds idle | 273,616 | 258,240 |
| RSS after final GC | 273,648 | 258,256 |
| Estimated heap in use after final GC | 21,228 | 27,320 |

Both runs closed 90,210 streams. Sessions, connections and handlers
returned to zero on each drain. Weak references to the first 1,000
sessions cleared by round five on the baseline and round three on the
updated build. During the final idle minute RSS dropped by about
120 MiB in both runs. The explicit GC then reduced estimated heap in
use while RSS barely changed. The updated build had a higher final
heap estimate despite its lower sampled RSS. These runs do not
establish lower long-term resident memory or rule out slow growth.

A separate process running the updated release build with four
workers and eight persistent sessions completed a five-minute soak.
It verified 1,334,920 requests including 19,164 binary uploads on
2,757 connections. The first and last 14 running RSS samples had
medians of 42,288 and 42,224 KiB. After drain the listener was the
only socket and the descriptor count excluding worker semaphores
returned to seven.

## Sustained connections

### Handler scheduling under GET load

A session can receive new requests before the writers of the previous
responses have resumed. In a diagnostic build we observed 100 handlers
still occupying slots with 15 streams open. The admission limit covered
both. After one or more dispatched streams close, the updated session
checks for more active handlers than open streams before processing the
next socket input. It yields once in that case, outside the native
callbacks. Only handler exit releases a slot. A handler that continues
doing work after sending its response still counts.

We compared `411d56c` and `87524fb` on macOS arm64 with Crystal 1.22.3
in release mode, Node 26.15.1 and libnghttp2 1.72.0. A local diagnostic
client used one libnghttp2 thread per TLS connection with four connections.
Each thread refilled requests as streams closed and checked 60,000
responses to `GET /work/123456` with `DELAY_MS=0`. The client stopped
at the first failure. The table counts runs completing all 240,000
requests. Each incomplete run saw a `REFUSED_STREAM`. These are run
counts, not per-request refusal rates. The comparison overlapped local
compatibility checks.

| Server workers | In flight per connection | Completed before | Completed after |
| ---: | ---: | ---: | ---: |
| 1 | 64 | 0/4 | 4/4 |
| 1 | 96 | 1/4 | 4/4 |
| 1 | 100 | 0/4 | 4/4 |
| 4 | 64 | 2/4 | 4/4 |
| 4 | 96 | 0/4 | 4/4 |
| 4 | 100 | 0/4 | 3/4 |

For separate throughput and latency measurements, we ran the
[local benchmarks](../README.md#local-benchmarks) after the other local
checks finished. Parallel GET uses `bench/parallel.mjs` from the updated
checkout for both builds. GET and upload use `bench/client.mjs` with
`H2_ONLY=1`. All runs use `DELAY_MS=0 RESOURCES=1 RELEASE=1 TRIALS=3`.
Use `UPLOAD_BYTES=1048576` for the upload rows. Set `WORKERS`,
`H2_SESSIONS`, `CONCURRENCY` and `REQUESTS` per row.

Each comparison reports medians of six warmed trials per build. Each
server launch ran three trials. Parallel GET ran baseline, updated,
updated, baseline with one worker and the reverse with four. The other
client used the opposite orders. Throughput and latency include the
client and TLS. CPU and allocation are server process deltas.

| Workload | Workers | Sessions | Concurrency | Requests | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Parallel GET | 1 | 4 | 64 | 120,000 | 268,785.5 → 267,126 | 0.688 → 0.698 | 7.22 → 7.27 | 4,331 → 4,331.5 |
| Parallel GET | 1 | 4 | 128 | 120,000 | 286,227 → 290,075.5 | 0.978 → 0.968 | 6.805 → 6.84 | 4,296 → 4,293 |
| Parallel GET | 1 | 4 | 256 | 160,000 | 326,021.5 → 331,372.5 | 1.481 → 1.847 | 5.41 → 5.455 | 4,301 → 4,294.5 |
| Parallel GET | 1 | 8 | 256 | 160,000 | 316,300.5 → 304,706 | 1.705 → 1.373 | 5.755 → 6.4 | 4,294 → 4,281.5 |
| Parallel GET | 4 | 4 | 64 | 120,000 | 253,449.5 → 258,832.5 | 0.707 → 0.706 | 7.945 → 8.02 | 4,330.5 → 4,331 |
| Parallel GET | 4 | 4 | 128 | 120,000 | 280,848.5 → 277,481.5 | 0.988 → 1.003 | 6.46 → 7.4 | 4,296 → 4,293 |
| Parallel GET | 4 | 4 | 256 | 160,000 | 325,923 → 324,742 | 1.522 → 1.449 | 5.635 → 5.69 | 4,300.5 → 4,295.5 |
| Parallel GET | 4 | 8 | 256 | 160,000 | 231,160.5 → 274,935.5 | 9.786 → 2.066 | 17.655 → 9.855 | 4,298 → 4,285 |
| GET | 1 | 8 | 64 | 80,000 | 96,928 → 98,170.5 | 1.31 → 1.335 | 8.13 → 8.26 | 4,338 → 4,338 |
| GET | 1 | 1 | 64 | 80,000 | 120,125.5 → 114,065 | 1.135 → 1.44 | 6.55 → 6.93 | 4,298 → 4,298.5 |
| 1 MiB upload | 1 | 8 | 16 | 768 | 1,870.5 → 1,878.5 | 11.405 → 11.315 | 564.63 → 558.96 | 72,790.5 → 72,716 |
| GET | 4 | 8 | 64 | 80,000 | 97,588.5 → 97,679 | 1.625 → 1.41 | 8.85 → 8.905 | 4,338 → 4,338 |
| GET | 4 | 1 | 64 | 80,000 | 117,197 → 115,880.5 | 1.115 → 1.14 | 6.685 → 7.155 | 4,297.5 → 4,297 |
| 1 MiB upload | 4 | 8 | 16 | 768 | 1,898.5 → 1,887.5 | 11.37 → 11.27 | 548.35 → 550.75 | 72,897.5 → 72,781.5 |

At eight sessions and concurrency 256 the one-worker parallel GET p99
fell from 1.705 to 1.373 ms while throughput fell 3.7%. The four-worker
result was sensitive to the launch. Baseline p99 ranged from 15.804
to 49.079 ms on one server and 1.766 to 3.767 ms on the other. The
updated trials ranged from 1.402 to 2.177 ms. With four sessions and
the same concurrency, one-worker p99 went up from 1.481 to 1.847 ms.
With a single Node event loop and a single session, the one-worker
rate fell 5% and p99 went from 1.135 to 1.44 ms.

To check the two most variable parallel GET cases, we repeated each
with six fresh servers per build, one warmed trial per launch and the
same request counts. We reversed the launch order after each pair.
With one worker and four connections, p99 went from 2.140 to 1.826 ms
and throughput from 295,331 to 304,173.5 requests/s. With four workers
and eight connections, p99 went from 1.995 to 1.816 ms and throughput
from 297,958.5 to 300,616 requests/s. Both used concurrency 256.

We also measured the local libnghttp2 diagnostic client separately
from the stress comparison. Eight connections each kept 32 requests
in flight for 40,000 verified responses per connection. Six launches
per build alternated order within pairs. With one server worker,
median p99 fell from 1.925 to 1.005 ms and throughput fell from
377,060.5 to 345,280 requests/s. With four workers, p99 fell from
1.605 to 1.048 ms and throughput fell from 417,383.5 to 363,859.5
requests/s. The diagnostic reused a fixed path, unlike the Node
clients. The scheduling turn reduced refusals and some tail latencies
at a cost to peak throughput. It does not guarantee admission.

In a separate mixed check, three rounds of 1,000 TLS sessions closed
9,021 streams. Sessions and handlers returned to zero after each drain.
The first batch had 121 live weak references after the first drain and
zero at the next two drains. The [mixed benchmark](../README.md#local-benchmarks)
used `WORKERS=4 ROUNDS=3 SETTLE_SECONDS=5 TRACK_SESSIONS=1 RELEASE=1`
with its default forced collections.

### Stream size and GET response allocations

We compared `784d7d8` and `47854be` on macOS arm64 with Crystal
1.22.3 in release mode, Node 26.15.1 and libnghttp2 1.72.0.
`instance_sizeof(Kemal::HTTP2::Stream)` fell from 184 to 160 bytes
on this build. The session now keeps the upload count and the flag
for queued output separately and groups small fields together.

The response initializes its HTTP/2 output directly. While building
header blocks it iterates single values without allocating a one-element
array and reuses common lowercase names and the 200 status string.
Both optimizations depend on Crystal internals in
`src/http2/compat/response.cr`. Check initialization, reset and repeated
fields when upgrading Crystal.

In separate one-worker builds, an eight-session GET at concurrency 64
allocated 4,770 B/request on the baseline, 4,754 with just the stream
change, 4,626 with just response initialization and 4,498 with just the
field changes. These are six-trial medians at 60,000 requests per trial.
The object size and the allocation delta differ because allocation
counters include allocator rounding and the rest of the request.

The table below compares the baseline with all three changes together.
Each workload used two fresh servers per build, with three warmed trials
per launch. With one worker the order was baseline, updated, updated,
baseline. Four workers used the reverse order. Each cell shows the
median of six trials per build. The client checked each response.

```sh
H2_ONLY=1 RESOURCES=1 DELAY_MS=0 TRIALS=3 RELEASE=1 WORKERS=1 \
  H2_SESSIONS=8 CONCURRENCY=64 REQUESTS=80000 \
  script/local-server bench/server.cr node bench/client.mjs
```

Set `ECHO_BYTES` or `UPLOAD_BYTES` to the payload size for the POST rows.
Throughput and latency include the loopback client and TLS. CPU and
allocation are server process deltas. Allocation measures churn and
does not predict retained memory.

| Workload | Workers | Sessions | Concurrency | Requests | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 1 | 8 | 64 | 80,000 | 96,842 → 100,180 | 1.64 → 1.57 | 8.15 → 8.10 | 4,770 → 4,338 |
| GET | 1 | 1 | 64 | 80,000 | 109,542 → 112,483.50 | 1.31 → 1.31 | 7.02 → 6.62 | 4,731 → 4,299 |
| GET | 1 | 1 | 1 | 16,000 | 21,477 → 22,282.50 | 0.08 → 0.09 | 24.69 → 23.79 | 5,793 → 5,360 |
| 16 KiB echo | 1 | 8 | 32 | 8,000 | 27,964 → 28,555.50 | 2.34 → 2.30 | 37.93 → 39.98 | 8,810 → 8,296.50 |
| 128 KiB + 1 byte echo | 1 | 8 | 32 | 3,000 | 5,661.50 → 5,690 | 9.40 → 8.44 | 178.14 → 184.93 | 22,301 → 21,678 |
| 1 MiB upload | 1 | 8 | 16 | 768 | 1,843.50 → 1,775 | 11.91 → 12.26 | 572.91 → 591.71 | 73,499.50 → 74,699.50 |
| 128 KiB + 1 byte upload | 1 | 8 | 32 | 4,000 | 13,053 → 12,325.50 | 4.01 → 7.39 | 83.79 → 79.06 | 14,501 → 13,931 |
| GET | 4 | 8 | 64 | 80,000 | 98,665.50 → 95,438.50 | 1.55 → 1.78 | 9.40 → 8.44 | 4,770 → 4,338 |
| GET | 4 | 1 | 64 | 80,000 | 112,420.50 → 110,092.50 | 1.23 → 1.22 | 7.57 → 7.33 | 4,731.50 → 4,299.50 |
| GET | 4 | 1 | 1 | 16,000 | 21,853 → 21,854.50 | 0.09 → 0.09 | 25.17 → 24.82 | 5,793.50 → 5,360 |
| 16 KiB echo | 4 | 8 | 32 | 8,000 | 28,733 → 28,836 | 2.15 → 2.22 | 38.02 → 38.70 | 8,575.50 → 8,104.50 |
| 128 KiB + 1 byte echo | 4 | 8 | 32 | 3,000 | 6,022 → 5,837 | 8.97 → 7.84 | 180.23 → 185.16 | 22,524.50 → 22,343.50 |
| 1 MiB upload | 4 | 8 | 16 | 768 | 1,954 → 1,917 | 11.34 → 11.08 | 531.30 → 547.37 | 74,510.50 → 73,508.50 |
| 128 KiB + 1 byte upload | 4 | 8 | 32 | 4,000 | 14,170.50 → 13,532.50 | 3.83 → 3.96 | 75.33 → 80.40 | 14,533.50 → 14,017.50 |

Concurrent GET allocation fell by 432 bytes per request (about 9%) at
both worker counts. Short-run throughput varied. At eight sessions GET
throughput rose 3.4% with one worker and fell 3.3% with four. The
one-worker p99 for 128 KiB + 1 byte uploads rose from 4.01 to 7.39 ms.
Three of the six updated trials exceeded 10 ms.

We repeated the eight-session GET and upload measurements with longer
trials, reversing the build order at each worker count. This second
comparison used the same binaries and six trials per build.

| Workload | Workers | Concurrency | Requests | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 1 | 64 | 200,000 | 92,173 → 81,351.50 | 1.91 → 2.21 | 9.45 → 8.48 | 4,770 → 4,338 |
| 1 MiB upload | 1 | 16 | 2,048 | 1,602 → 1,642.50 | 14.54 → 14.80 | 626.34 → 612.57 | 77,923 → 76,617 |
| 128 KiB + 1 byte upload | 1 | 32 | 16,000 | 10,948.50 → 13,036.50 | 7.35 → 3.97 | 89.21 → 81.13 | 14,541 → 14,008.50 |
| GET | 4 | 64 | 200,000 | 91,707.50 → 101,485 | 1.93 → 1.44 | 9.56 → 9.15 | 4,770.50 → 4,338 |
| 1 MiB upload | 4 | 16 | 2,048 | 1,875 → 1,733.50 | 11.59 → 14.16 | 562.53 → 601.92 | 74,284 → 73,736 |
| 128 KiB + 1 byte upload | 4 | 32 | 16,000 | 13,847 → 13,363.50 | 3.82 → 3.96 | 76.36 → 76.09 | 14,397 → 13,924.50 |

The longer one-worker run showed wide variation even within each
build. Baseline 1 MiB uploads ranged from 454 to 1,811 requests/s
and the updated build ranged from 403 to 1,886. The higher one-worker
p99 on 128 KiB + 1 byte uploads did not repeat. The one-worker GET
rate fell from 92,173 to 81,351.50 requests/s despite lower server CPU
time per request. These runs support a reduction in GET allocation.
They do not establish a consistent end-to-end speedup.

As a final check we alternated fresh servers after every warmed trial,
reversing the starting build after each pair. Across six 100,000-request
GET trials per build at eight sessions and concurrency 64, allocation
fell from 4,772 to 4,340 bytes per request with both worker counts.
With one worker the median rate fell from 71,844.50 to 69,808.50
requests/s and CPU time fell from 9.94 to 9.61 µs/request. With four
workers the rate fell from 72,545 to 68,687.50 requests/s and CPU time
fell from 10.20 to 9.78 µs/request.

The four-worker 1 MiB upload lost 7.5% throughput in the longer trials
above. Alternating fresh servers at 2,048 uploads per trial with the
same worker count, sessions and concurrency gave 1,408.50 → 1,448.50
requests/s and 18.04 → 17.39 ms p99. The direction changed between
runs. Recheck upload latency on the deployment host.

A separate mixed check with four workers, three rounds of 1,000 TLS
sessions and session tracking closed 9,021 streams. Active handlers and
sessions returned to zero on each drain. After the first drain, 134
tracked sessions remained live. The second and third drains had none.
This used the [mixed benchmark](../README.md#local-benchmarks) with
`WORKERS=4 ROUNDS=3 SETTLE_SECONDS=5 TRACK_SESSIONS=1 RELEASE=1` and
its default forced collections.

### Upload flow control

We compared `a84f3c5` (the adapter from `5ad023a` with the new benchmark)
with `32ad75c` on macOS arm64, Crystal 1.22.3 in release mode, Node
26.15.1 and libnghttp2 1.72.0. The handler now batches stream credit
until it has read at least 32,767 bytes. The session continues
to report connection consumption as DATA arrives.

The session raises the shared receive window once, after a stream
reports at least 65,535 bytes of reads while other streams are open,
before it queues response data or finishes receiving the upload.
It uses [libnghttp2's local window setter](https://nghttp2.org/documentation/nghttp2_session_set_local_window_size.html)
with stream ID zero and a 256 KiB target. The larger allowance lasts
until disconnect. It can increase the bytes in flight across streams.
Each upload ring still holds at most 65,535 unread bytes.

An earlier build (`a5d4906`) grew the window on the first credit event
with overlapping streams. With eight sessions and concurrency 32, the
128 KiB + 1 byte echo allocated about 13% more per request than the
baseline with one worker. Waiting for sustained reads before response
data avoided that increase in the comparison below.

Each row gives the median of six warmed trials per build on loopback.
Each server launch ran three trials of one workload. With one worker
the order was baseline, updated, updated, baseline. Four workers used
the reverse order. The upload client checks the byte count, the echo
client checks every byte and the GET client checks the returned ID.
For example, the concurrent 1 MiB upload used this command.

```sh
H2_ONLY=1 RESOURCES=1 DELAY_MS=0 TRIALS=3 RELEASE=1 WORKERS=1 \
  H2_SESSIONS=8 CONCURRENCY=16 REQUESTS=768 UPLOAD_BYTES=1048576 \
  script/local-server bench/server.cr node bench/client.mjs
```

For echo use `ECHO_BYTES` in place of `UPLOAD_BYTES`. For GET omit both.
CPU and allocation are server process deltas per request. Allocation
measures cumulative GC bytes. These short runs include client and TLS
costs in throughput and latency and do not measure retained memory.

| Workload | Workers | Sessions | Concurrency | Requests | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 MiB upload | 1 | 1 | 1 | 384 | 574.50 → 961 | 2.38 → 1.54 | 995.69 → 855.27 | 91,711 → 89,045 |
| 1 MiB upload | 1 | 8 | 16 | 768 | 1,685 → 1,938 | 12.34 → 11.01 | 643.57 → 557.88 | 92,306 → 73,225 |
| 128 KiB + 1 byte upload | 1 | 8 | 32 | 4,000 | 11,293.50 → 13,817.50 | 4.30 → 3.84 | 107.55 → 77.86 | 15,808 → 14,480.50 |
| 1 MiB echo | 1 | 8 | 16 | 512 | 805 → 814.50 | 23.31 → 24.48 | 1,328.55 → 1,333.08 | 126,587.50 → 117,455 |
| 128 KiB + 1 byte echo | 1 | 8 | 32 | 3,000 | 5,762.50 → 6,105 | 7.90 → 7.43 | 189.73 → 177.68 | 24,128.50 → 22,275.50 |
| 16 KiB echo | 1 | 8 | 32 | 8,000 | 28,286 → 28,922 | 2.16 → 2.20 | 40.83 → 40.56 | 8,428 → 8,272.50 |
| GET | 1 | 8 | 64 | 40,000 | 99,919 → 97,525 | 1.44 → 1.63 | 8.50 → 8.84 | 4,753 → 4,769.50 |
| 1 MiB upload | 4 | 1 | 1 | 384 | 586.50 → 915.50 | 2.03 → 1.46 | 959.86 → 868.19 | 91,627 → 89,029.50 |
| 1 MiB upload | 4 | 8 | 16 | 768 | 1,650.50 → 1,915.50 | 12.36 → 11.21 | 659.35 → 550.73 | 92,363.50 → 72,903 |
| 128 KiB + 1 byte upload | 4 | 8 | 32 | 4,000 | 11,299 → 13,800 | 4.23 → 3.80 | 99.27 → 77.15 | 15,889 → 14,458 |
| 1 MiB echo | 4 | 8 | 16 | 512 | 805 → 821.50 | 23.59 → 23.06 | 1,292.46 → 1,252.87 | 127,869.50 → 118,082 |
| 128 KiB + 1 byte echo | 4 | 8 | 32 | 3,000 | 5,828.50 → 5,945 | 7.70 → 7.75 | 187.11 → 183.12 | 23,977 → 22,692 |
| 16 KiB echo | 4 | 8 | 32 | 8,000 | 28,895 → 28,685 | 2.08 → 2.14 | 40.02 → 39.69 | 8,634.50 → 8,636.50 |
| GET | 4 | 8 | 64 | 40,000 | 97,153 → 97,494 | 1.36 → 1.37 | 8.98 → 9.57 | 4,753.50 → 4,770 |

At eight sessions and concurrency 16, 1 MiB uploads gained 15–16% in
throughput, used 13–17% less CPU and allocated about 21% fewer bytes.
Serial uploads also improved even though they kept the initial
connection window. The one-worker 1 MiB echo had a higher p99 despite
lower allocation. GET allocated about 16 extra bytes per request and
its one-worker p99 rose from 1.44 to 1.63 ms in this sample.

A separate [mixed run](../README.md#local-benchmarks) with four workers,
`ROUNDS=3 SETTLE_SECONDS=5 TRACK_SESSIONS=1 RELEASE=1` and the default
forced collections closed 9,021 streams across three rounds of 1,000
sessions. Active sessions and handlers returned to zero after each round.
The first batch had 183 live weak references at the first drain and zero
at the second and third drains. This checks cleanup under mixed traffic.
It does not establish a long-term RSS trend.

### Small responses and connection shutdown

We compared `f8db915` and `42f072c` on macOS arm64 with Crystal 1.22.3
in release mode, Node 26.15.1 and libnghttp2 1.72.0. When several
streams are open, the session can share a TLS flush across up to eight
consecutive buffered closes of at most 128 body bytes. This size matches
the first output buffer stage. The session still serializes each response
and acknowledges copied bytes before moving to the next event. It never
waits for more work to fill the batch. A nonblocking poll stops at a
different event, shutdown or the session's next deadline.

#### Loopback traffic

Use the [local benchmark](../README.md#local-benchmarks) with
`H2_ONLY=1 RESOURCES=1 DELAY_MS=0 TRIALS=3 RELEASE=1` and set `WORKERS`,
`H2_SESSIONS`, `CONCURRENCY`, `REQUESTS` and `ECHO_BYTES` per row.
For example, the eight-session GET with one worker used this command.

```sh
H2_ONLY=1 RESOURCES=1 DELAY_MS=0 TRIALS=3 RELEASE=1 WORKERS=1 \
  H2_SESSIONS=8 CONCURRENCY=64 REQUESTS=80000 ECHO_BYTES=0 \
  script/local-server bench/server.cr node bench/client.mjs
```

Results are medians of six trials per build. We ran the updated build,
baseline twice and updated build again with one worker, reversing that
order for four workers. Each launch used a fresh server. The comparison
overlapped a separate quiet-connection test. The 128 KiB echo adds one
byte to cross the buffer boundary.

| Workload | Workers | Sessions | Concurrency | Requests | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 1 | 8 | 64 | 80,000 | 74,862 → 98,790.50 | 1.88 → 1.47 | 11.59 → 8.91 | 5,189 → 4,754 |
| GET | 1 | 1 | 64 | 80,000 | 101,326.50 → 108,384.50 | 1.33 → 1.24 | 7.40 → 8.92 | 4,899 → 4,716 |
| GET | 1 | 1 | 1 | 16,000 | 21,148 → 20,522 | 0.09 → 0.09 | 25.46 → 24.62 | 5,776.50 → 5,776 |
| 16 KiB echo | 1 | 8 | 32 | 24,000 | 29,297 → 29,062.50 | 2.09 → 2.20 | 36.70 → 36.72 | 8,535.50 → 8,367.50 |
| 128 KiB + 1 byte echo | 1 | 8 | 32 | 5,000 | 5,666 → 5,553 | 8.61 → 8.12 | 186.62 → 192.04 | 23,528.50 → 23,601.50 |
| GET | 4 | 8 | 64 | 80,000 | 74,802 → 98,529.50 | 1.74 → 1.60 | 12.12 → 8.85 | 5,180.50 → 4,754 |
| GET | 4 | 1 | 64 | 80,000 | 98,864.50 → 115,849.50 | 1.29 → 1.19 | 8.34 → 7.35 | 4,900 → 4,714.50 |

At eight sessions and concurrency 64 the GET rate rose about 32% with
both worker settings. To check the mechanism, separate diagnostic
builds counted nonempty calls to
`OpenSSL::SSL::Socket::Server#unbuffered_write` before calling `super`.
Across three one-worker trials of 30,000 GETs each, the count including
the metrics response fell from 30,001 to 3,753 for eight sessions and
to 3,751 for one session at concurrency 64. Serial GETs stayed at 30,001.
These counts measure calls into TLS. TCP packet counts may differ.

The change targets concurrent small replies. In an earlier comparison
during compilation and tests, 16 KiB echo throughput fell from 29,473
to 26,316 requests/s and p99 rose from 2.26 to 2.65 ms. The longer
repeat above after compilation showed a 0.8% throughput loss and a
0.11 ms increase in p99. The larger echo lost 2% throughput. Serial
GET throughput fell 3% in the table above. None of these workloads
benefits directly from coalescing.

Single-session CPU at concurrency 64 also varied. One updated launch
used 10.35–11.09 µs/request, raising the six-trial median above baseline.
We repeated that workload on one worker after the other checks finished.
Four launches per build with three trials each gave median CPU of
7.83 → 7.02 µs/request, throughput of 100,082 → 112,869 requests/s
and p99 of 1.30 → 1.20 ms. Serial GETs with 12,000 requests per trial
gave 20,131 → 20,268 requests/s. The cause of the earlier CPU spike
remains undetermined.

#### Cost of closing 1,000 sessions

On a clean TLS close the owner consumes any last plaintext and exits
without constructing an EOF exception. The reader also checks for
closed channels on its way out. Transport failures still propagate.
The original raising `Transport#receive` methods remain available.

We used `FORCE_GC=0 RELEASE=1` with `bench/mixed.cr` and `bench/quiet.mjs`.
Each session completed a GET, a 32 KiB upload and a final GET. We used
`QUIET_SECONDS=11` with one worker to allow the socket buffers to shrink,
then `QUIET_SECONDS=1` with four workers to close with both slots still
available. The allocation and process CPU deltas span `resumed` to
`drained`, including the control requests and collection. For the last
RSS sample we waited another three seconds after `drained` and called
`sampleProcess(false)` without sending another request. For example,
append these lines after the drain assertion inside the client's try block.

```js
await sleep(3000);
console.log(JSON.stringify({ phase: "idle", ...await sampleProcess(false) }));
```

The table reports medians. The one-worker launches used updated,
baseline, baseline, updated order. Four-worker launches used baseline,
updated, updated, baseline, baseline, updated order.

| Workers | Pause | Runs per build | Allocated at close (KiB) | CPU at close (ms) | RSS at drain (KiB) | RSS after 3 s (KiB) | Estimated heap at drain (KiB) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 11 s | 2 | 2,025 → 739.50 | 99.90 → 27.96 | 240,744 → 219,888 | 208,184 → 197,744 | 14,498 → 14,384 |
| 4 | 1 s | 3 | 1,261 → 813 | 58.77 → 33.17 | 238,896 → 229,696 | 210,384 → 205,088 | 14,428 → 14,508 |

Every launch closed 3,000 streams and returned to zero sessions and
handlers with only the listening socket open. The four-worker shutdown
used 36% fewer allocated bytes and 44% less process CPU. Estimated heap
use after collection was similar. RSS after three seconds varied across
launches, with overlapping ranges. These measurements do not establish
a sustained reduction in resident memory.

### Quiet HTTP/2 connections

The [quiet connection benchmark](../README.md#local-benchmarks) uses the
same 1,000 TLS connections before and after a burst. The baseline was
`a1e28e9` with the same benchmark files. The intermediate build changed
only the session timer. The last build also lets the reader go back to
one 4 KiB buffer on a short read after ten seconds without a read of at
least 4 KiB. Ten seconds keeps two slots available through brief pauses
without adding a separate timer. A blocked read retains its storage.

These are macOS arm64 loopback results with Crystal 1.22.3 in release
mode, libnghttp2 1.72.0 and Node 26.15.1. Each column averages two fresh
one-worker launches with GC diagnostics enabled. Each launch includes
two 40-second quiet periods, first after a GET on every connection and
then after a 32 KiB upload on each. The client requests a collection
before each interval. The deltas include the control requests and the
listener's own work. Some runs overlapped other local checks.

| Measurement at 1,000 sessions | Baseline | Timer only | Both changes |
| --- | ---: | ---: | ---: |
| Allocated during quiet after GET (KiB) | 25,296.5 | 916.5 | 917 |
| Allocated during quiet after upload (KiB) | 25,316.5 | 923.5 | 918.5 |
| Automatic collections in each interval | 1 | 0 | 0 |
| Process CPU during quiet after GET (ms) | 144.9 | 52.5 | 36.2 |
| Process CPU during quiet after upload (ms) | 134.0 | 52.1 | 41.8 |
| Allocated for the resumed GET burst and snapshot (KiB) | 5,552 | 5,363.5 | 9,386 |
| Estimated used heap after resumed GETs and GC (KiB) | 60,030 | 58,272 | 26,192 |
| RSS after resumed GETs and GC (KiB) | 218,096 | 206,680 | 208,624 |
| RSS after closing all connections and GC (KiB) | 241,448 | 229,088 | 248,336 |

The timer avoided about 96% of the allocations during quiet periods.
The slot change adds a new 4 KiB allocation on the return to small reads.
A later upload can allocate large buffers again. After resumption, the
heap estimate fell 56% relative to the baseline. After drain the process
still held about 7 MiB more RSS despite similar heap estimates (14,570
and 14,470 KiB). Heap estimates use GC heap size minus free bytes. RSS
also includes native allocations and pages retained by the runtime and OS.
All six runs closed 3,000 streams apiece and returned to the initial
descriptor count excluding worker semaphores.

For a throughput check we used `bench/client.mjs` with `H2_ONLY=1`,
`RESOURCES=1`, `DELAY_MS=0`, eight connections and one worker. The table
shows medians of three trials per launch in baseline, updated, updated,
baseline order. GET used 60,000 requests with concurrency 64. Echo used
16,000 requests with concurrency 32.

| Workload | Requests/s | p99 (ms) | CPU (µs/request) | Allocated (B/request) |
| --- | ---: | ---: | ---: | ---: |
| GET | 74,011 → 73,846 | 1.755 → 1.785 | 11.315 → 11.415 | 5,189 → 5,187.5 |
| 16 KiB echo | 27,806 → 28,106 | 2.315 → 2.230 | 36.775 → 35.920 | 8,850 → 8,895.5 |

These small differences do not establish a throughput improvement.

#### Five minutes of periodic traffic

One four-worker run per build used 20 GET bursts at 15-second intervals
on the same 1,000 connections after a 32 KiB upload per connection.
The two processes ran concurrently on the same machine alongside other
checks. Allocation, CPU and collection deltas span the end of the first
upload through the last GET, including 20,000 GETs and control requests.
The `resumed` snapshot then requested GC. Another 1,000 uploads verified
regrowth before drain. Both servers closed 22,000 streams and returned
to zero sessions and handlers.

| Measurement | Baseline | Both changes |
| --- | ---: | ---: |
| Allocated (KiB) | 298,391 | 119,338 |
| Process CPU (s) | 1.712 | 0.907 |
| Automatic collections | 48 | 26 |
| Total stop-the-world marking time (ms) | 301.90 | 151.62 |
| Median marking time per collection (ms) | 4.59 | 4.91 |
| Longest marking time (ms) | 18.38 | 14.66 |
| RSS at the last GET (KiB) | 212,992 | 179,312 |
| Estimated used heap at resumed snapshot (KiB) | 57,576 | 25,536 |
| RSS at drain (KiB) | 223,344 | 230,560 |

We matched the collection numbers at the two endpoints to Boehm's
`World-stopped marking` lines with `GC_PRINT_STATS=1` in the server log.
These times cover the marking phase only. They exclude the explicit
collections after the last GET. Total marking time fell by about half,
while the median per collection rose by 0.32 ms. The standard deviation
across marking times fell from 3.94 to 2.43 ms. One paired run cannot
establish a bound on individual pauses or request latency.

In a separate four-worker check, 96 sessions each paused an upload for
10.7 seconds three times, with short reads and sibling GETs before
resumption or cancellation. We verified 192 completed uploads and 576
sibling GETs across 96 cancellations. Kemal logged stream closures
during cancellation. The server stopped cleanly.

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

### Linux small write latency

On Ubuntu 26.04.1 arm64 we saw GETs with a 2 ms route delay repeatedly
take about 47 ms. A diagnostic release build toggled only `TCP_NODELAY`
on the server's HTTP/2 sockets. Four consecutive 12-second runs used the
same VM, two workers, eight persistent sessions and one rotating client.
GET p50 was 47.65, 4.68, 4.74 and 47.52 ms with the option off, on, on
and off. This is consistent with small writes waiting for delayed ACKs.

We also checked the traffic cost in isolated runs with 6,400 requests,
eight sessions and no rotating client. Each session completed 100 batches
of eight requests. In the mixed case, 80 requests echoed 131,073 bytes.
VM counters include both ends of loopback, warmup and connection setup.
Each value is the mean of two trials. These are kernel counters and do
not predict physical packet counts on a different network.

| Workload | TCP segments off / on | IP bytes off / on |
| --- | ---: | ---: |
| GET only | 4,207 / 14,892 | 974,609 / 1,530,057 |
| GET and binary echo | 5,780 / 17,581 | 22,906,904 / 23,521,524 |

Two 300-second release runs used the same request mix as the 12-second
test, with automatic GC and Crystal 1.22.3. Each Ubuntu VM had two CPUs
and 2 GiB of memory shared by the server and Node 22.22.1 client. Both
checked every status and body. Request times include reading the full
response. Connection setup was measured separately.

| Measurement | Default TCP | HTTP/2 with `TCP_NODELAY` |
| --- | ---: | ---: |
| Verified requests | 340,016 | 1,234,648 |
| Binary uploads | 5,641 | 17,867 |
| Connections opened | 1,550 | 2,708 |
| GET p50 / p95 / p99 (ms) | 47.14 / 52.16 / 55.62 | 4.48 / 8.03 / 11.25 |
| Binary echo p99 (ms) | 95.55 | 14.55 |
| Connection setup p99 (ms) | 14.17 | 13.20 |
| Sampled server RSS under load (KiB) | 21,384–23,184 | 22,164–24,160 |
| Server RSS after drain (KiB) | 22,468 | 24,268 |

Both returned to one listener and nine descriptors. The first and last
five RSS samples with `TCP_NODELAY` had medians of 23,448 and 22,956 KiB.
Clients wait for each batch to finish and pause before submitting more
requests. The higher count reflects shorter waits for this workload.
These runs overlapped other local checks and cannot establish peak
throughput or predict latency over a remote network.

The adapter keeps the existing TCP setting on macOS. A 300-second
macOS arm64 run with four workers and the default setting had GET p50
of 3.74 ms, p99 of 13.67 ms and RSS of 33,792 KiB after drain. An
experimental build enabling the option on macOS showed rising RSS
after about 70 seconds, reaching 637,088 KiB after drain with GET p99
of 49.73 ms. Both returned to one listener. A pair of 180-second
diagnostic reruns sampling heap and fiber counts did not reproduce the
growth. RSS after drain was 25,872 KiB with the default setting and
20,896 KiB with the option enabled. The cause remains unresolved.

After restricting the change to Linux, a final 30-second Ubuntu run
verified 119,848 responses with GET p50 of 4.82 ms and p99 of 12.15 ms.
The transport spec checks the TCP setting after HTTP/2 negotiation
and after fallback to HTTP/1.1 with and without ALPN.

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

In a separate buffer lifetime check, 128 input objects each held 65,535
bytes. We kept all objects alive while reading 64 completed uploads and
cancelling the rest. Before the cleanup change the inputs retained
8,388,480 bytes of ring capacity in total. Afterwards they retained zero.
The completed reads returned the original bytes and queued no further
stream credit after END_STREAM. This measures buffer references held by
the inputs. The timing of collection and changes in RSS depend on the
runtime and operating system.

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

### Memory after the last request

The following runs used the server at `35a6f06` in release mode with four
workers. The client and server shared a host. Each Ubuntu VM had three
CPUs and 4 GiB of RAM. Some local checks overlapped. These runs measure
resource use and correctness, not maximum throughput.

First, the [soak workload](../README.md#local-benchmarks) ran for 300 s
on Ubuntu arm64 without forced collection. It checked 92,192 responses
including 2,524 binary uploads over 1,525 connections. The 30 ten-second
RSS samples ranged from 19,328 to 20,844 KiB. At drain the process used
20,140 KiB and returned to nine descriptors including one listening socket.

The mixed workload instead held up to 2,001 handlers at once. Each
snapshot at 100, 500 and 1,000 connections and after drain requested a
collection. During the final quiet period only the OS was sampled. The
client then requested one more collection. Use the
[profile command](../README.md#local-benchmarks) to repeat the measurement.

An initial macOS attempt stopped during round 35 with Node 26.15.0
reporting `ERR_STREAM_PREMATURE_CLOSE`. It is excluded. A focused run
reproduced the error when the client started iterating an SSE response
after stream closure. With a 100 ms delay, direct reads found the expected
last event in all 1,800 closed streams, each with reset code zero. The
client now starts reading before releasing the SSE handlers. All 7,200
events matched in separate checks with delays of 0, 1, 25 and 100 ms.
The benchmark still verifies the complete event and upload on every stream.

One Ubuntu amd64 run under Rosetta stalled in round three. Crystal 1.21.0
logged a parallel scheduler crash in the polling event loop with
`Event#wake_at cannot be nil`. The client timed out and the server needed
a forced stop. This failed run is excluded. The local runner now reports
such diagnostics and bounds shutdown. The trace does not isolate the
cause. Repeat this workload on native amd64 before relying on that target.

The three completed runs below include the amd64 retry with the same
workload. All streams were accounted for at each drain. Connections,
handshakes, sessions and handlers returned to zero. The listener was
the only remaining socket. Descriptor counts excluding worker semaphores
returned to 8, 10 and 18 respectively. Memory figures are in KiB.

| Host | Rounds | Streams closed | Highest sampled RSS | Last drain RSS | Quiet period | Idle RSS before GC | RSS after GC | Estimated heap in use after GC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS arm64 | 40 | 120,280 | 509,264 | 493,104 | 60 s | 359,632 | 359,648 | 25,508 |
| Ubuntu arm64 | 15 | 45,105 | 435,224 | 410,360 | 60 s | 359,592 | 359,604 | 60,124 |
| Ubuntu amd64 under Rosetta | 3 | 9,021 | 429,588 | 429,588 | 30 s | 375,592 | 375,824 | 66,304 |

For the two longer runs, compare the median of the first five rounds
with the last five at the same point in each cycle.

| Host | Sessions | RSS first / last (KiB) | Estimated heap in use first / last (KiB) |
| --- | ---: | ---: | ---: |
| macOS arm64 | 1,000 | 479,728 / 479,184 | 229,164 / 232,916 |
| macOS arm64 | 0 | 485,776 / 501,984 | 66,140 / 62,424 |
| Ubuntu arm64 | 1,000 | 369,552 / 413,480 | 227,408 / 228,632 |
| Ubuntu arm64 | 0 | 366,440 / 411,980 | 74,568 / 68,984 |

On both arm64 hosts, post-drain median RSS rose while estimated heap
usage fell. The macOS process released about 130 MiB of RSS during the
quiet minute before the final collection. In separate `vmmap -summary`
samples, untagged resident pages fell from 387.8 to 257.5 MiB between
the last drain and 50 s of idle time. Malloc zones remained at 85.8 MiB
resident. These broad categories cannot identify the owner of each page.
At the final snapshot the GC still reported 233,196 KiB free within its
258,704 KiB heap. Budget for the full process working set. A few minutes
of sampling cannot rule out slow leaks or establish a memory ceiling.

The macOS profile completed all client assertions and snapshots. Updating
the runner during that run caused a shell parse warning at teardown.
The server and temporary files were gone after exit. A separate run with
the final runner completed three rounds, 9,021 streams, a ten-second idle
interval and normal teardown without the shell warning.

### Socket read allocation

At `7d37c9e`, each encrypted socket read starts with a fresh 4 KiB
buffer until a read fills it. Subsequent reads on that connection use
16 KiB. The previous version allocated 16 KiB even when the connection
only exchanged small messages. Each slice sent to the session fiber
retains its buffer until the fiber consumes it.

The adapter passed 19 specs and all 147 strict h2spec cases on the six
compiler and host pairs in the compatibility table and on Ubuntu 26.04
amd64 under Rosetta with Crystal 1.22.3. The client echoed binary requests
of 4,095–4,097 and 16,383–16,385 bytes followed by 37 bytes on the same
connection. The Go TLS checks passed on macOS. Running `script/check`
with `H2_SCENARIO=routing` ran all 13 scenarios, and calling the Crystal
spec directly with that filter ran just one.

Both amd64 environments under Rosetta completed five mixed rounds per
build with the new buffers. Each closed 15,035 streams. On Ubuntu 26.04
with Crystal 1.22.3, mean allocation per round fell from 331,809 KiB to
240,156 KiB compared with the [earlier run](#parallel-scheduler-compatibility).

For upload throughput, we compared `889a524` with `7d37c9e` on macOS
arm64 with Crystal 1.22.3 in release mode. Four workers served 32
concurrent binary echoes across four TLS connections. We ran the fixed
build, the new build twice, then the fixed build again. Each launch used
three trials. The client verified every byte. These are medians across
six trials per build. Other local checks ran concurrently and the
throughput ranges overlapped at all three sizes.

| Bytes per request | Requests per trial | Fixed req/s | New req/s | Fixed p95 ms | New p95 ms |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 128 | 16,384 | 48,114 | 49,090 | 0.955 | 1.015 |
| 16,384 | 8,192 | 21,794 | 21,269 | 2.040 | 2.125 |
| 131,073 | 2,048 | 3,838 | 3,888 | 9.980 | 9.555 |

The new macOS mixed run closed 120,280 streams in 40 rounds over 304 s,
then idled for 60 s. Each drain returned to zero sessions, connections,
handshakes and handlers, with one listening socket and eight descriptors
excluding worker semaphores. Compare the [earlier 40 rounds](#memory-after-the-last-request)
on the same host with the same workload. Values are in KiB. The means
exclude warmup and the final idle collection. Medians use all 40 rounds.

| Measurement | Fixed 16 KiB | Start at 4 KiB |
| --- | ---: | ---: |
| Mean GC allocation per round | 323,286 | 236,148 |
| Median heap in use at 1,000 sessions | 230,914 | 221,100 |
| Median RSS at 1,000 sessions | 483,224 | 481,496 |
| Median heap in use immediately after drain | 69,812 | 97,922 |
| Median RSS immediately after drain | 496,832 | 491,480 |
| Highest sampled RSS | 509,264 | 496,864 |
| Heap in use after 60 s idle and final GC | 25,508 | 59,048 |
| RSS after 60 s idle and final GC | 359,648 | 363,376 |

Mean allocation fell 27%. Median RSS at 1,000 sessions changed by less
than 1%. Estimated heap usage immediately after drain rose 40%, with
medians of 97,884 KiB in the first five rounds and 97,928 KiB in the last
five. The final heap estimate also remained higher. These runs cannot
identify which objects were retained or rule out a slow leak. Keep the
existing memory budget when deploying this change.

On Ubuntu arm64, a separate 300 s release run with four workers and no
forced GC verified 94,256 responses including 2,558 binary uploads over
1,534 connections. RSS samples ranged from 18,972 to 20,992 KiB. The
process finished at 19,804 KiB and returned to nine descriptors including
one listening socket.

### TLS buffering and session lifetime

A separate macOS diagnostic build counted blocks marked by the collector
after the first collection at each drain. Across three rounds, the median
count of 32,784-byte blocks fell from 2,431 to 1,203 when TCP read-ahead
was disabled before the TLS handshake. Capping the HTTP/2 TLS write buffer
at 4 KiB reduced the count to 26. Block sizes alone cannot identify the
owner of each allocation.

The release runs below used Crystal 1.22.3, four workers, adaptive socket
reads and the same mixed workload. Session tracking was off. All values
are in KiB. The macOS columns compare 40 rounds each on the same arm64
host. The Ubuntu arm64 run covered 15 rounds with the new buffers.

| Measurement | macOS `5aa42c0` | macOS `3a922ae` | Ubuntu `3a922ae` |
| --- | ---: | ---: | ---: |
| Mean GC allocation per round | 236,148 | 173,644 | 180,175 |
| Median heap in use at 1,000 sessions | 221,100 | 142,944 | 139,464 |
| Median RSS at 1,000 sessions | 481,496 | 398,720 | 340,552 |
| Median heap in use immediately after drain | 97,922 | 22,806 | 20,488 |
| Median RSS immediately after drain | 491,480 | 406,344 | 344,888 |
| Highest sampled RSS | 496,864 | 413,440 | 353,268 |
| Heap in use after 60 s idle and final GC | 59,048 | 14,616 | 15,024 |
| RSS after 60 s idle and final GC | 363,376 | 280,368 | 293,624 |

On macOS the median heap estimate after drain fell 77% and the highest
sampled RSS fell 17%. The new runs closed 120,280 streams on macOS and
45,105 on Ubuntu. Every drain left one listening socket and zero active
connections, sessions, handshakes and handlers.

In a separate four-round macOS run with `TRACK_SESSIONS=1`, 169 of the
first 1,000 sessions still had live weak references after the first drain.
That count reached zero by the second drain and stayed there. This shows
delayed collection in the sample. It cannot rule out a slower leak or
predict RSS without the benchmark's explicit collections.

### Mixed traffic with automatic GC

With `FORCE_GC=0`, the macOS arm64 release build ran 40 rounds with four
workers, 1,000 simultaneous TLS connections per round and 60 seconds of
idle time. The listener closed 120,280 streams. Every drain returned to
one listening socket, eight descriptors excluding worker semaphores and
zero active connections, sessions, handshakes and handlers.

| Measurement (KiB) | Explicit GC at snapshots | Automatic GC only |
| --- | ---: | ---: |
| Median RSS at 1,000 sessions | 398,720 | 443,376 |
| Median RSS immediately after drain | 406,344 | 459,624 |
| Highest sampled RSS | 413,440 | 488,688 |
| Median heap estimate after drain | 22,806 | 90,906 |

Without forced collection, median RSS after drain rose from 417,616 KiB
in the first five rounds to 482,816 KiB in the last five. RSS fell to
67,376 KiB by the final snapshot. The heap estimate includes garbage
awaiting collection, and macOS can reclaim resident pages independently
of the collector. Use the higher load samples when sizing a server.
The automatic run overlapped other local tests. These samples cannot
establish a memory ceiling or rule out long-term growth.

## Ubuntu arm64 soak and application checks

The release builds used Crystal 1.22.3, Kemal 1.15.0, OpenSSL 3.5.5,
libnghttp2 1.68.0 and Node 22.22.1 on Ubuntu 26.04.1 arm64. The soak,
mixed workload and example app ran on loopback in separate VMs on one
host. Each VM used four vCPUs, 4 GiB of RAM and four Crystal workers.
RSS covers the server process. Brief peaks can fall between samples.

### Persistent sessions

At `b7f483a`, the [soak](../README.md#local-benchmarks) used a 1,800 s load window
with four persistent HTTP/2 sessions and a rotating client. Across
15,827 connections it verified 3,607,624 responses, including
59,339 binary echoes of 131,073 bytes. The p99 latencies were
13.783 ms for GET and 17.567 ms for uploads. Median RSS was
20,328 KiB in the first 30 running samples and 21,086 KiB
in the last 30. The process returned to nine descriptors, including
one listening socket.

### Repeated connection bursts

The mixed runs enabled `TRACK_SESSIONS=1` and used a 60 s quiet period.
The two 40-round runs used `b7f483a`. The 80-round run used `6621264`.
Every round held up to 1,000 sessions and 2,001 handlers. Every drain
returned to zero connections, sessions, handshakes and handlers, with
ten descriptors including the listener. RSS values are in KiB.

| Measurement | Explicit GC, 40 rounds | Automatic only, 40 rounds | Automatic only, 80 rounds |
| --- | ---: | ---: | ---: |
| Closed streams | 120,280 | 120,280 | 240,560 |
| Live weak references at the first drain | 129 | 1,000 | 1,000 |
| First drain with no live references | 2 | 3 | 3 |
| Median RSS at the first five drains | 309,016 | 340,276 | 323,888 |
| Median RSS at the last five drains | 436,496 | 421,424 | 532,660 |
| Highest sampled RSS | 449,724 | 426,972 | 541,880 |
| RSS after 60 s idle and final snapshot | 375,260 | 361,292 | 485,744 |

The weak references cover only the first 1,000 sessions. RSS stayed
above the early samples after those references cleared. In the 80-round
run, median RSS at drains 36–40 was 447,412 KiB. These results do
not establish a memory ceiling or exclude slow growth.

### Memory after drain

Two processes using the same instrumented release build at `0030846` ran
80 rounds each on Ubuntu arm64 with glibc 2.43. Both used four workers
and 60 seconds of idle time. The first run used automatic GC during the
workload. The second requested GC at each snapshot. In each process,
80,000 successful libnghttp2 session creations matched 80,000 deletions.
All 240,560 streams closed, and each drain returned to ten descriptors
including the listening socket, with no active sessions or handlers.

| Measurement (KiB) | Automatic GC | GC at each snapshot |
| --- | ---: | ---: |
| Median RSS at the first five drains | 329,880 | 322,824 |
| Median RSS at the last five drains | 544,644 | 428,176 |
| Median heap estimate at the first five drains | 101,800 | 21,832 |
| Median heap estimate at the last five drains | 84,512 | 20,944 |
| RSS after 60 s idle | 493,492 | 377,228 |

In the automatic run the stack pool shrank from 4,006 stacks at the last
drain to one after idle. Three explicit collections then brought estimated
heap use to 21,608 KiB while RSS stayed at 493,492 KiB. Calling glibc's
`malloc_trim(0)` reduced RSS to 286,072 KiB. Boehm's
`GC_gcollect_and_unmap` brought it to 82,956 KiB. These calls were confined
to the diagnostic build. Much of the resident memory was reclaimable,
but the process still held it after a minute without traffic.

In addition to tracking the first 1,000 sessions, the diagnostic sampled
every tenth session at full load in each round using weak references.
The first group cleared by drain four in the automatic run and drain two
with explicit GC. At the end, 32 and 13 of the respective 8,000 samples
remained, all from rounds 79 and 80. The samples cannot rule out slower
growth or retention in other objects.

To compare a single collection with the preceding idle snapshot in the
[standard benchmark](../README.md#local-benchmarks), use
`FORCE_GC=0 FINAL_GC=1 SETTLE_SECONDS=60`. This option records a
`collected` sample and leaves page return to the runtime and allocator.

### Smaller HTTP/2 buffers

The [mixed workload](../README.md#local-benchmarks) compared `7e1aef6`
with `ef32d1c` on macOS and Ubuntu arm64. Both used Crystal 1.22.3
release builds with four workers, six rounds, `TRACK_SESSIONS=1`,
explicit GC at each snapshot and three seconds of idle time. Each run
closed 18,042 streams and returned to the initial descriptor count after
each round, excluding worker semaphores on macOS.

| Measurement (KiB) | macOS before | macOS after | Ubuntu before | Ubuntu after |
| --- | ---: | ---: | ---: | ---: |
| Mean allocation per round | 175,689 | 67,538 | 177,354 | 68,616 |
| Median heap estimate at 1,000 sessions | 140,920 | 44,540 | 141,126 | 43,550 |
| Median RSS at 1,000 sessions | 382,168 | 230,440 | 318,900 | 208,818 |
| Highest sampled RSS | 412,400 | 289,856 | 341,192 | 226,044 |

The medians cover all six rounds. Each full-load sample held 1,000
event streams, 1,000 partial uploads and one paused file transfer. The
short writes on the held streams benefit from the smaller initial output
buffer. Responses that outgrow it can incur an extra allocation and copy.
The sampled RSS depends on the host and GC timing. These runs do not
establish a memory ceiling.

In a second Ubuntu comparison, each build ran eight rounds with
`FORCE_GC=0 FINAL_GC=1`, session tracking off and eight seconds of idle
time. Mean allocation per round fell from 177,483 to 68,356 KiB. The
highest sampled RSS fell from 408,652 to 302,508 KiB. After the final
collection the updated server still held 274,024 KiB of RSS with an
estimated 18,552 KiB of heap in use.

### Response buffer growth

A loopback comparison of `055ca7e` and `6d099a2` used Crystal 1.22.3
release builds with four workers on arm64. A route wrote slices of a
shared byte array without flushing. The client checked every body,
inferred Content-Length and a header set after the last write.

Each build served 256 GETs per pattern, eight at a time on one HTTP/2
connection. The client alternated build order across three passes over
48 patterns. The table shows the median of the three changes in
`GC.stats.total_bytes` divided by 256, in KiB per request. This includes
server work between snapshots. The last write can be shorter.

| Body (bytes) | Write (bytes) | macOS before | macOS after | Ubuntu before | Ubuntu after |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,024 | 1,024 | 38.2 | 7.5 | 38.1 | 7.5 |
| 1,025 | 512 | 39.5 | 7.5 | 39.4 | 7.4 |
| 2,048 | 2,048 | 38.3 | 10.3 | 38.3 | 10.4 |
| 4,096 | 4,096 | 38.1 | 10.1 | 38.0 | 10.1 |
| 4,097 | 4,097 | 38.1 | 38.1 | 38.1 | 38.0 |
| 4,098 | 1,024 | 38.0 | 43.4 | 38.1 | 43.4 |
| 8,192 | 512 | 40.2 | 44.2 | 40.2 | 44.2 |
| 32,768 | 4,096 | 42.7 | 46.7 | 42.3 | 46.1 |

A single 4,097-byte write skips both small buffers. A response that
outgrows both stages through short writes can allocate and copy at each
step. The effect on an application depends on its mix of write sizes.
These allocation counts do not measure retained memory or throughput.

### Repeated stream cancellation

Four persistent connections on the same diagnostic build handled 16,000
partial upload cancellations, 16,000 interrupted file downloads and 800
successful GETs. Each batch of 16 cancellations paused for 140 ms.
All 32,800 streams closed. The 20 checkpoints showed four sessions,
no active handlers and 14 descriptors. Median RSS was 19,988 KiB for
the first five checkpoints and 20,280 KiB for the last five. After the
connections closed, the descriptor count returned to ten.

### Downstream Kemal app

A separate shard loaded the public entry point with a path dependency.
It shared one listener across Kemal's JSON API, file upload and SSE
examples, with the JSON filter limited to API routes. The client checked
stored file bytes across protocols, static ranges, cache validation,
compression and event delivery during concurrent reads. It used generated
data, the default listener limits and temporary files.

At `b7f483a`, the app served 364,057 requests in a 15-minute run.
A separate JSON check exposed a buffered HTTP/1.1 response advertising
keep-alive even though the parser left body bytes unread and Crystal
closed the connection. At `6621264`, twelve repetitions confirmed that
the fallback sent `Connection: close` in that case and preserved reuse
for fully consumed bodies. Headers already sent cannot be updated.

A five-minute repeat at `6621264` served 99,340 HTTP/2 and 14,200
HTTP/1.1 requests. In both runs the completion counters matched the
client totals, with no refusals or stream timeouts. Descriptor counts
returned to baseline before shutdown.
