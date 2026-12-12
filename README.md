# kemal-http2

An experimental TLS server adapter for [Kemal](https://github.com/kemalcr/kemal/issues/783).
It runs HTTP/2 streams through Kemal's middleware and routes. Clients that
do not negotiate `h2` use Crystal's HTTP/1.1 processor on the same listener.

**Prototype for local evaluation.** The adapter requires Crystal 1.19+
with OpenSSL and Kemal 1.15.x. Apps that only use Kemal keep their existing
compiler requirements and dependencies.

## Try it locally

Install the dependencies and generate a one-day certificate for localhost.

```sh
shards install
mkdir -p .crystal
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
  -keyout .crystal/local.key -out .crystal/local.crt
TLS_CERT=.crystal/local.crt TLS_KEY=.crystal/local.key \
  crystal run examples/server.cr -- --bind 127.0.0.1 --port 3443
```

In a second terminal, use curl with HTTP/2 support. The route prints the
actual request version so an HTTP/1.1 fallback is visible.

```sh
curl --cacert .crystal/local.crt --http2 https://127.0.0.1:3443/
curl --cacert .crystal/local.crt --http1.1 https://127.0.0.1:3443/
```

## Use in a Kemal app

Add the shard to the app's dependencies. Access to this private repository
is required. Commit the app's shard.lock to reproduce the tested versions.

```yaml
dependencies:
  kemal-http2:
    github: kemalcr/kemal-http2
    branch: main
```

Run `shards install`. Register routes and middleware before enabling the
adapter. Pass a dedicated TLS context, since the adapter sets its ALPN
protocol to `h2`. Avoid passing additional SSL options on the command line
that replace that context.

```crystal
require "kemal-http2"

get "/" do |env|
  "Hello from Kemal over #{env.request.version}"
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls)
Kemal.run
```

Requiring the shard alone leaves server selection unchanged. The call to
`enable` installs a server through `Kemal.config.server` and refuses to
replace an existing instance.

## How it works

- The protocol implementation is pinned to [ysbaddaden/http2 at a22c9f2](https://github.com/ysbaddaden/http2/tree/a22c9f20c8606de51b4a5945a6f40ed76aa06786).
  We load `http2` for frames, HPACK and flow control. The upstream core
  extends `HTTP::Headers` to allow pseudo-headers. The adapter avoids the
  global server and response replacements in `http2/server`.
- The server creates a Kemal context per stream. Incoming DATA is exposed
  as a request body IO. Each request runs in its own fiber, allowing the
  receive loop to process other streams and window updates.
- The response output uses Crystal's buffering so Kemal can discard unsent
  bodies on error. It writes HTTP/2 HEADERS and DATA frames directly, omits
  connection-specific fields and serializes access to the HPACK encoder.

## Tests

Run `crystal spec` with the OpenSSL CLI and Node.js 22+ installed.
The integration test generates a temporary certificate, binds a loopback
port and uses Node's built-in HTTPS and HTTP/2 clients. It exercises routing,
POST bodies, repeated cookies, 404/405/500, HEAD, 204, a response larger
than the initial flow-control window, SSE, multiplexing and server shutdown.
On Crystal 1.21+, run `SPEC_PARALLEL=1 crystal spec` to use four workers.

## Limits and next steps

- TLS only for HTTP/2. No h2c, CONNECT tunnels, WebSockets over HTTP/2,
  server push or application access to trailers.
- The adapter uses Crystal server and response internals. Recheck HTTP/1.1
  fallback, response buffering and both compiler configurations on upgrades.
- Basic shutdown is covered. Draining active streams with GOAWAY, cancellation
  during flow-control waits, large uploads and sustained concurrency need
  further work before production use.
- Run protocol conformance and cross-platform tests before a release.
