# Local HTTP/2 validation

These results describe a development build for
[Kemal issue 783](https://github.com/kemalcr/kemal/issues/783). All clients
connected to loopback with temporary certificates. GitHub Actions was not
used. Run the checks in the [README](../README.md#check-locally) after
changing the transport, compiler or native packages.

## Compatibility

| Host | Crystal | libnghttp2 | Tested configurations |
| --- | --- | --- | --- |
| macOS arm64 | 1.12.0, 1.18.2, 1.19.0 | 1.71.0 | Default |
| macOS arm64 | 1.22.3 | 1.71.0 | Default, four workers, release with four workers, without MT, without zlib |
| Ubuntu 26.04.1 arm64 | 1.22.3 | 1.68.0 | Default, four workers, release with four workers |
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
