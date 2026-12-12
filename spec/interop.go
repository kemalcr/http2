// Optional local interoperability check using Go's net/http implementation.
// Run with script/local-server spec/support/interop_server.cr go run spec/interop.go.
package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptrace"
	"net/textproto"
	"os"
	"time"
)

func checkResponses(client *http.Client, url string) error {
	for _, path := range []string{"/hints", "/invalid-final/101", "/invalid-final/103"} {
		req, err := http.NewRequest(http.MethodGet, url+path, nil)
		if err != nil {
			return err
		}
		hints := 0
		trace := &httptrace.ClientTrace{Got1xxResponse: func(code int, h textproto.MIMEHeader) error {
			if path != "/hints" || code != 103 || hints >= 2 {
				return fmt.Errorf("%s: unexpected informational status %d", path, code)
			}
			want := []string{"</one.css>; rel=preload", "</two.css>; rel=preload"}[hints]
			if h.Get("Link") != want || h.Get("Content-Length") != "" || h.Get("X-Final") != "" {
				return fmt.Errorf("%s: unexpected hints %v", path, h)
			}
			hints++
			return nil
		}}
		res, err := client.Do(req.WithContext(httptrace.WithClientTrace(req.Context(), trace)))
		if err != nil {
			return err
		}
		body, err := io.ReadAll(res.Body)
		res.Body.Close()
		if err != nil {
			return err
		}
		if res.ProtoMajor != 2 {
			return fmt.Errorf("%s: expected HTTP/2", path)
		}
		if path == "/hints" {
			if hints != 2 || res.StatusCode != 201 || res.Header.Get("X-Final") != "blue  sky" || res.Header.Get("Link") != "" || string(body) != "ready" {
				return fmt.Errorf("unexpected final response after %d hints: %s %v", hints, res.Status, res.Header)
			}
		} else if res.StatusCode != 500 || len(body) != 0 || res.Header.Get("X-Discard") != "" {
			return fmt.Errorf("%s: unexpected fallback %s", path, res.Status)
		}
	}
	return nil
}

func exercise(url string, roots *x509.CertPool, version uint16) error {
	transport := &http.Transport{
		ForceAttemptHTTP2:     true,
		TLSClientConfig:       &tls.Config{RootCAs: roots, MinVersion: version, MaxVersion: version},
		ExpectContinueTimeout: 3 * time.Second,
	}
	defer transport.CloseIdleConnections()
	if version == tls.VersionTLS12 {
		// Exercise the mandatory HTTP/2 combination from RFC 9113 §9.2.2.
		transport.TLSClientConfig.CipherSuites = []uint16{tls.TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256}
		transport.TLSClientConfig.CurvePreferences = []tls.CurveID{tls.CurveP256}
	}
	client := &http.Client{Transport: transport, Timeout: 10 * time.Second}
	for i := 0; i < 3; i++ {
		data := bytes.Repeat([]byte{0x00, byte(i), 0xff, 0x41}, 65537)
		req, err := http.NewRequest(http.MethodPost, url+"/copy", bytes.NewReader(data))
		if err != nil {
			return err
		}
		if i == 1 {
			req.Header.Set("Expect", "100-continue")
		}
		if i == 2 {
			// Unknown-length body ending with a trailing HEADERS block.
			req.ContentLength = -1
			req.Trailer = http.Header{"X-Complete": {"yes"}}
		}
		var conn httptrace.GotConnInfo
		trace := &httptrace.ClientTrace{GotConn: func(info httptrace.GotConnInfo) { conn = info }}
		res, err := client.Do(req.WithContext(httptrace.WithClientTrace(req.Context(), trace)))
		if err != nil {
			return err
		}
		got, err := io.ReadAll(res.Body)
		res.Body.Close()
		if err != nil {
			return err
		}
		if res.ProtoMajor != 2 || res.TLS.NegotiatedProtocol != "h2" || res.TLS.Version != version {
			return fmt.Errorf("unexpected negotiation: %s, TLS %x", res.Proto, res.TLS.Version)
		}
		if res.StatusCode != 200 || !bytes.Equal(data, got) {
			return fmt.Errorf("exchange %d: %s, received %d of %d expected bytes", i, res.Status, len(got), len(data))
		}
		if i > 0 && !conn.Reused {
			return fmt.Errorf("connection was not reused for exchange %d", i)
		}
	}
	if err := checkResponses(client, url); err != nil {
		return err
	}
	fmt.Printf("Go net/http %s passed uploads, 100 Continue, trailers, 103 Early Hints and final status checks\n", tls.VersionName(version))
	return nil
}

func main() {
	port := flag.Int("p", 0, "loopback port")
	flag.Parse()
	cert, err := os.ReadFile(os.Getenv("TLS_CERT"))
	if err != nil {
		log.Fatal(err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(cert) {
		log.Fatal("cannot load test certificate")
	}
	for _, version := range []uint16{tls.VersionTLS12, tls.VersionTLS13} {
		if err := exercise(fmt.Sprintf("https://127.0.0.1:%d", *port), roots, version); err != nil {
			log.Fatal(err)
		}
	}
}
