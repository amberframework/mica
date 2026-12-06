// Command quic_go_client opens one QUIC connection with quic-go to the
// interop server, measures how long the handshake takes, and prints one JSON
// line describing the result. It is an interop peer for Mica's QUIC server
// (card H3-2), not a library.
//
// Usage:
//
//	QLOGDIR=qlog quic_go_client -addr 127.0.0.1:4433 -server-name localhost -ca server_certificate.pem -timeout 10s -linger 3s
//
// The exit status is 0 when the handshake completed and 1 otherwise.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/qlog"
)

// handshakeResult is the JSON line the run script records for each handshake.
type handshakeResult struct {
	HandshakeComplete  bool    `json:"handshake_complete"`
	HandshakeMs        float64 `json:"handshake_ms"`
	TLSVersion         string  `json:"tls_version,omitempty"`
	CipherSuite        string  `json:"cipher_suite,omitempty"`
	ALPNProtocol       string  `json:"alpn_protocol,omitempty"`
	StartedAtUnixNano  int64   `json:"started_at_unix_nano"`
	ClosedDuringLinger bool    `json:"closed_during_linger"`
	Error              string  `json:"error,omitempty"`
}

func main() {
	address := flag.String("addr", "127.0.0.1:4433", "server UDP address")
	serverName := flag.String("server-name", "localhost", "TLS server name the certificate must match")
	caPath := flag.String("ca", "", "PEM file holding the certificate to trust")
	timeout := flag.Duration("timeout", 10*time.Second, "give up on the handshake after this long")
	linger := flag.Duration("linger", 3*time.Second, "keep the connection open this long after the handshake before closing it")
	flag.Parse()

	result := dialOnce(*address, *serverName, *caPath, *timeout, *linger)
	encoded, _ := json.Marshal(result)
	fmt.Println(string(encoded))
	if !result.HandshakeComplete {
		os.Exit(1)
	}
}

func dialOnce(address, serverName, caPath string, timeout, linger time.Duration) handshakeResult {
	rootCertificates, err := loadRootCertificates(caPath)
	if err != nil {
		return handshakeResult{Error: err.Error()}
	}
	tlsConfig := &tls.Config{
		RootCAs:    rootCertificates,
		ServerName: serverName,
		NextProtos: []string{"h3"},
		MinVersion: tls.VersionTLS13,
	}
	quicConfig := &quic.Config{
		HandshakeIdleTimeout: timeout,
		Tracer:               qlog.DefaultConnectionTracer,
	}
	dialContext, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	startedAt := time.Now()
	connection, err := quic.DialAddr(dialContext, address, tlsConfig, quicConfig)
	elapsed := time.Since(startedAt)
	result := handshakeResult{StartedAtUnixNano: startedAt.UnixNano(), HandshakeMs: float64(elapsed.Microseconds()) / 1000.0}
	if err != nil {
		result.Error = err.Error()
		// Give the qlog writer goroutine time to flush the closed connection's trace.
		time.Sleep(300 * time.Millisecond)
		return result
	}
	state := connection.ConnectionState().TLS
	result.HandshakeComplete = state.HandshakeComplete
	result.TLSVersion = tls.VersionName(state.Version)
	result.CipherSuite = tls.CipherSuiteName(state.CipherSuite)
	result.ALPNProtocol = state.NegotiatedProtocol
	// The client completes its handshake before the server has the client's
	// Finished. Closing at once can beat the retransmission of a lost
	// Finished, and then the server never completes, so linger first.
	select {
	case <-connection.Context().Done():
		result.ClosedDuringLinger = true
	case <-time.After(linger):
	}
	connection.CloseWithError(0, "handshake measured")
	time.Sleep(300 * time.Millisecond)
	return result
}

func loadRootCertificates(caPath string) (*x509.CertPool, error) {
	pem, err := os.ReadFile(caPath)
	if err != nil {
		return nil, fmt.Errorf("reading the CA file: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("no certificate found in %s", caPath)
	}
	return pool, nil
}
