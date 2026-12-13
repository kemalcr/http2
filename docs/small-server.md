# HTTP/2 on a small server

## Choosing a starting point

For a small app that serves short responses, start by testing 128 active
handlers on one CPU and 256 on two CPUs. The adapter defaults to
128 handlers and 256 connections. To test 256 handlers, pass
`max_handlers: 256` to `Kemal::HTTP2.enable`. Include HTTP/1.1 in that budget.
Size connection limits separately for idle keep-alive, SSE and upgrades.
Allow room for database connections, caches and any other processes.
An SSE request holds a handler for its lifetime, so these starting points
would be too low for the 1,000-session streaming workload below.

The one-CPU test spent nearly its entire CPU budget at 256 requests in
flight. Doubling concurrency again increased throughput by 14% and p95
latency from 7.11 to 27.23 ms. The second CPU helped at high concurrency.
With just 32 requests in flight the two configurations were close.
Check tail latency and overload responses on real routes before increasing
the limit. A fixed request rate from external clients can queue more work
than this benchmark, where each client waits for its previous response.

## Short responses

The server ran Ubuntu arm64 under Apple container with a CPU quota of
one or two cores and cgroup memory limits of 1 or 2 GiB respectively.
Crystal 1.22.3 used a release build with one worker per CPU, OpenSSL 3.5.5,
libnghttp2 1.68.0 and Kemal 1.15.0. Node 26.15 ran outside the server VM
on the same Mac. It verified the ephemeral certificate and negotiated h2.
The client connected directly over a host-only virtual network. A preliminary
run via port forwarding had high variance and is excluded.

Eight persistent TLS sessions shared the total concurrency. Each GET
waited 2 ms in a fiber, then returned a short string containing the request
ID. Logging and static files were off. No database or external service was
involved. The client checked every status and body. Each cell reports the
median of three trials for that metric, after a warmup request per worker.
Per trial, request count was the smaller of 400 times concurrency and
102,400. These short runs measure this machine and workload. Host scheduling,
virtual networking and client throughput all affect the measurements.

| In flight | 1 CPU req/s | 1 CPU p95 ms | 1 CPU p99 ms | 2 CPUs req/s | 2 CPUs p95 ms | 2 CPUs p99 ms |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 8 | 2,416 | 4.88 | 6.83 | 2,615 | 3.85 | 4.90 |
| 32 | 8,965 | 4.98 | 6.78 | 9,256 | 5.03 | 6.28 |
| 64 | 15,391 | 5.95 | 7.65 | 15,509 | 6.15 | 7.67 |
| 128 | 43,458 | 3.84 | 4.56 | 43,552 | 3.92 | 4.59 |
| 256 | 49,012 | 7.11 | 13.24 | 60,842 | 5.61 | 6.42 |
| 512 | 55,631 | 27.23 | 32.86 | 75,816 | 9.08 | 10.34 |

The one-CPU cgroup recorded no CPU throttling at 128 in flight, then
57 throttled periods at 256 and 51 at 512. The two-CPU runs recorded
none. The server at 512 in flight used approximately 1.35 CPUs on the
two-CPU VM. These runs used the default per-session stream cap of 100
and no server-wide cap to observe saturation.

## Binary transfers

The same client posted a binary body to `/copy` and checked every echoed
byte. This route has no simulated delay. Each trial made 36,000 requests
at 16 KiB or 7,200 requests at 128 KiB, with 32 requests in flight across
eight sessions. Results are medians of three trials. Network bandwidth
will often limit real transfers well before this local virtual link does.

| Bytes each way | 1 CPU req/s | 1 CPU p95 ms | 2 CPUs req/s | 2 CPUs p95 ms |
| ---: | ---: | ---: | ---: | ---: |
| 16 KiB | 25,546 | 1.90 | 23,228 | 2.23 |
| 128 KiB | 4,050 | 13.24 | 4,310 | 8.92 |

## Long-lived requests and memory

The mixed fixture set `max_connections: 1024`, `max_handlers: 2048`
and `fallback_timeout: 10.seconds`. At each checkpoint it held an SSE
request and an unfinished upload per session plus one paused 8 MiB file.
The control request was excluded from the handler counts. The adapter
and Kemal counters matched at 201, 1,001 and 2,001. File checksums, SSE
events and upload contents all matched. Both VMs completed three rounds.

| Server RSS (MiB) | 1 CPU, 1 GiB | 2 CPUs, 2 GiB |
| --- | ---: | ---: |
| Before the first round | 13 | 13 |
| 100 sessions, first round | 34 | 35 |
| 500 sessions, first round | 120 | 121 |
| 1,000 sessions, first round | 223 | 223 |
| After the third drain | 352 | 391 |
| Process high-water mark | 353 | 392 |

A separate ten-round run on the 1 GiB server reached a process high-water
mark of 390 MiB. RSS after each drain was 268, 337, 355, 338, 367, 373,
372, 386, 388 and 382 MiB. Each round returned to zero active connections,
sessions, handshakes and handlers, ten descriptors and one listening socket.
No cgroup OOM events were recorded. The process retained substantial memory.
Ten rounds cannot establish a long-term ceiling. Budget for peak process
memory plus kernel buffers, file cache, application state and other services.

## Change cost and tuning

To compare the listener changes with `0e4d04e`, both builds used the same
benchmark and client, eight sessions and 256 requests in flight. The final
comparison ran the previous build, the new build twice and the previous
build again. Each launch ran three trials of 96,000 requests. The table
shows medians of the six trials per build and server size.

| CPU quota | Previous req/s | New req/s | Previous p95 ms | New p95 ms |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 57,431 | 54,034 | 6.02 | 6.33 |
| 2 | 55,723 | 54,329 | 6.17 | 6.57 |

The new medians were 5.9% and 2.5% lower. Trial ranges overlapped.
An earlier comparison with 128,000 requests per trial showed a larger
one-CPU difference (61,391 vs 49,119 req/s). Treat this as a potential
cost to profile on the deployment CPU. These results do not establish
a fixed regression or identify the cause.

An experimental atomic counter replaced the listener lock for admission.
At the same concurrency, using 64,000 requests per trial, median throughput
changed by less than 2% on each server and p99 rose on both. The experiment
was discarded. On two CPUs, running one worker and two workers at 512 in
flight yielded 78,089 and 76,372 req/s respectively in a separate set of
three trials each. Adding workers did not reliably improve this workload.

## Repeating the checks

Use the [local benchmark commands](../README.md#local-benchmarks) for a
loopback comparison. To match the resource separation here, run the release
servers alone in the constrained VM and the client on the host. Use an
isolated host-only network, point the test client at its guest address
and retain certificate verification for localhost. Read RSS, high-water
mark and descriptors inside the VM from the server's procfs entries.
Network and CPU measurements from a shared client/server VM will differ.
