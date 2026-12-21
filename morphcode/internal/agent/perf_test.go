package agent

import (
	"net/http"
	"testing"
	"time"
)

func TestSharedMCPCallClientTransportConfig(t *testing.T) {
	callTr, ok := sharedMCPCallClient.Transport.(*http.Transport)
	if !ok || callTr == nil {
		t.Fatalf("sharedMCPCallClient.Transport = %T, want *http.Transport", sharedMCPCallClient.Transport)
	}
	if callTr != sharedMCPCallTransport {
		t.Fatal("sharedMCPCallClient.Transport must use sharedMCPCallTransport")
	}
	if callTr == sharedHTTPTransport {
		t.Fatal("sharedMCPCallClient must not share sharedHTTPTransport (30s ResponseHeaderTimeout)")
	}
	if callTr.ResponseHeaderTimeout != 0 {
		t.Fatalf("sharedMCPCallTransport.ResponseHeaderTimeout = %v, want 0", callTr.ResponseHeaderTimeout)
	}
	if sharedMCPCallClient.Timeout != 120*time.Second {
		t.Fatalf("sharedMCPCallClient.Timeout = %v, want 120s", sharedMCPCallClient.Timeout)
	}

	// Verify pooling and HTTP/2 settings match sharedHTTPTransport.
	if callTr.MaxIdleConns != sharedHTTPTransport.MaxIdleConns ||
		callTr.MaxIdleConnsPerHost != sharedHTTPTransport.MaxIdleConnsPerHost ||
		callTr.IdleConnTimeout != sharedHTTPTransport.IdleConnTimeout ||
		callTr.TLSHandshakeTimeout != sharedHTTPTransport.TLSHandshakeTimeout ||
		callTr.ForceAttemptHTTP2 != sharedHTTPTransport.ForceAttemptHTTP2 {
		t.Fatalf("sharedMCPCallTransport pooling/HTTP2 settings diverged from sharedHTTPTransport: got=%+v want=%+v", callTr, sharedHTTPTransport)
	}

	// Discovery and web fetch clients must keep sharedHTTPTransport with its 30s header timeout.
	if sharedMCPDiscoverClient.Transport != sharedHTTPTransport {
		t.Fatal("sharedMCPDiscoverClient must keep sharedHTTPTransport")
	}
	if sharedWebFetchClient.Transport != sharedHTTPTransport {
		t.Fatal("sharedWebFetchClient must keep sharedHTTPTransport")
	}
	if sharedHTTPTransport.ResponseHeaderTimeout != 30*time.Second {
		t.Fatalf("sharedHTTPTransport.ResponseHeaderTimeout = %v, want 30s", sharedHTTPTransport.ResponseHeaderTimeout)
	}
}
