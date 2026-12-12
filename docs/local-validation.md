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
| Ubuntu 24.04.4 amd64 under Rosetta | 1.21.0 | 1.59.0 | Default, four workers, release with four workers, without MT |

Each entry ran the listener, stream and end-to-end specs. The macOS
linker warned that the Homebrew libnghttp2 build targeted macOS 27.2
while the application targeted 27.0. The tested binaries ran successfully
on the host. The Linux container used the distribution's Node 18.19.1
as an additional client. Use Node 22+ for the normal development checks.

- A standalone Kemal app required the shard without calling `enable`.
  Curl offered HTTP/2 and received HTTP/1.1.
- The Go 1.27.5 standard client negotiated TLS 1.2 and 1.3 in separate
  runs. Each reused one HTTP/2 connection for three binary uploads.
- The strict TLS `generic` suite passed 44 of 44 tests using a local build
  of [h2spec v2.6.0](https://github.com/summerwind/h2spec/tree/70ac2294010887f48b18e2d64f5cccd48421fad1).
  This covers a subset of protocol behavior.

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

## Sustained connections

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
