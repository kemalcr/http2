# Working on http2

The shard entry point is `src/http2.cr`. The public namespace is
`Kemal::HTTP2`. The minimum compiler is Crystal 1.12.0.

## Splitting work

Use one worktree per independent change. Pick the implementation and its
matching tests together. Paths in the middle column are under `src/http2/`.

| Area | Implementation | Focused checks |
| --- | --- | --- |
| Listener limits, deadlines, statistics and shutdown | `server.cr`, `server/clients.cr`, `server/deadlines.cr`, `server/stats.cr` | `listener_spec.cr`, `deadline_spec.cr`, admission, shutdown |
| TLS and HTTP/1.1 | `server/connection.cr`, `server/fallback.cr`, `compat/` | `transport_spec.cr`, routing, timeouts |
| Stream admission and Kemal routing | `session/dispatch.cr`, `server/dispatch.cr`, `request.cr` | `request_spec.cr`, admission, headers, forms |
| Frame processing | `frame_input.cr`, `session/callbacks.cr`, `session/frame_handler.cr`, `session/faults.cr` | `frame_input_spec.cr`, faults, headers, hints |
| Upload buffering and stream lifetime | `input.cr`, `stream.cr`, `session/lifecycle.cr` | `input_spec.cr`, `stream_spec.cr`, uploads, multipart, cancellation |
| Response buffering and transmission | `response.cr`, `session/output.cr` | `response_spec.cr`, responses, assets, streaming |

Coordinate changes to the event types in `events.cr`, the owner loop in
`session.cr` and the libnghttp2 bindings in `native.cr` across affected areas.
Only the session fiber drives OpenSSL and libnghttp2 after negotiation.
An output slice belongs to its writer until the session acknowledges the copy.
Wire completion can precede handler exit. Keep handler accounting tied to exit.

## Local verification

Run `shards install` in a fresh worktree. Unit specs live under `spec/`.
For example, run `crystal spec spec/input_spec.cr spec/stream_spec.cr` and
`script/check-scenarios uploads cancellation`. Use a separate
`CRYSTAL_CACHE_DIR` for each concurrent `crystal spec` process.

Add a scenario in `spec/integration/<name>.mjs` with a default async export.
Put its routes in the matching `.cr` file. Both are discovered automatically.
Focused builds include only selected fixtures and `spec/support/common_routes.cr`.
For routes shared by a few scenarios, require a helper from each fixture.
For example, uploads and hints share `spec/support/interop_routes.cr` with Go.
Run the new scenario on its own to check for missing dependencies.
Choose unique paths because the full run registers all routes together.
Use `Integration.after_scenario("name")` for checks that need the stopped server.

After combining changes, run `script/check` locally to exercise the shared
listener. See [the compatibility checks](README.md#check-locally) for
compiler variants, Go interop and h2spec.
