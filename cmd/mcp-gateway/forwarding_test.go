package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"math/big"
	"net"
	"testing"
	"time"
)

type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	pool *x509.CertPool
}

func newTestCA(t *testing.T) *testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "a CA"}, IsCA: true,
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return &testCA{cert, key, pool}
}

func (ca *testCA) issue(t *testing.T, name string, serial int64) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(serial), Subject: pkix.Name{CommonName: name}, DNSNames: []string{name},
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
		NotBefore:   time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

// The peer listener takes the replicas' certificate only: another
// certificate of the same CA (a cluster-wide issuer's) is refused.
func TestPeerServerTLS(t *testing.T) {
	ca := newTestCA(t)
	peer := ca.issue(t, "mcp-gateway-peer", 2)
	other := ca.issue(t, "some-workload", 3)
	srv := peerServerTLS(peer, ca.pool, "mcp-gateway-peer")
	handshake := func(client tls.Certificate) error {
		a, b := net.Pipe()
		defer func() { _ = a.Close(); _ = b.Close() }()
		errc := make(chan error, 1)
		go func() {
			s := tls.Server(a, srv)
			err := s.Handshake()
			// Closed, so that the client's side ends either way.
			_ = a.Close()
			errc <- err
		}()
		c := tls.Client(b, &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{client}, RootCAs: ca.pool,
			ServerName: "mcp-gateway-peer"})
		_ = c.SetDeadline(time.Now().Add(5 * time.Second))
		go func() { _ = c.Handshake(); _, _ = c.Read(make([]byte, 1)) }()
		// TLS 1.3: the client learns of a refused certificate only on its
		// first read; the server's handshake says it.
		select {
		case err := <-errc:
			return err
		case <-time.After(10 * time.Second):
			t.Fatal("the handshake did not end")
			return nil
		}
	}
	if err := handshake(peer); err != nil {
		t.Errorf("the replicas' certificate: %v", err)
	}
	if err := handshake(other); err == nil {
		t.Error("another certificate of the same CA was taken")
	}
}
