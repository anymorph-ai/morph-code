package agent

import (
	"bytes"
	"net/http"
	"sync"
	"time"
)

const (
	defaultSSEBufSize  = 32 * 1024
	maxPooledSSEBuf    = 128 * 1024
	defaultFileBufSize = 64 * 1024
	maxPooledFileBuf   = 256 * 1024
)

var (
	sseBufPool = sync.Pool{
		New: func() any {
			b := make([]byte, defaultSSEBufSize)
			return &b
		},
	}

	fileBufPool = sync.Pool{
		New: func() any {
			return bytes.NewBuffer(make([]byte, 0, defaultFileBufSize))
		},
	}

	sharedHTTPTransport = &http.Transport{
		MaxIdleConns:          64,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second,
		ForceAttemptHTTP2:     true,
	}

	// sharedMCPCallTransport mirrors sharedHTTPTransport pooling/HTTP2 settings without the 30s
	// ResponseHeaderTimeout so slow MCP tool calls are governed by sharedMCPCallClient.Timeout (120s).
	sharedMCPCallTransport = &http.Transport{
		MaxIdleConns:          64,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: 0,
		ForceAttemptHTTP2:     true,
	}

	sharedMCPDiscoverClient = &http.Client{
		Timeout:   15 * time.Second,
		Transport: sharedHTTPTransport,
	}

	sharedMCPCallClient = &http.Client{
		Timeout:   120 * time.Second,
		Transport: sharedMCPCallTransport,
	}

	sharedWebFetchClient = &http.Client{
		Timeout:   20 * time.Second,
		Transport: sharedHTTPTransport,
	}
)

// getSSEBuf borrows a reusable 32KB scanner buffer from sseBufPool.
func getSSEBuf() *[]byte {
	return sseBufPool.Get().(*[]byte)
}

// putSSEBuf returns a scanner buffer to sseBufPool unless it grew past maxPooledSSEBuf.
func putSSEBuf(bp *[]byte) {
	if bp == nil || cap(*bp) > maxPooledSSEBuf {
		return
	}
	*bp = (*bp)[:cap(*bp)]
	sseBufPool.Put(bp)
}

// getFileBuf borrows a reusable bytes.Buffer for file reading/scanning.
func getFileBuf() *bytes.Buffer {
	buf := fileBufPool.Get().(*bytes.Buffer)
	buf.Reset()
	return buf
}

// putFileBuf returns a buffer to fileBufPool unless it grew past maxPooledFileBuf.
func putFileBuf(buf *bytes.Buffer) {
	if buf == nil || buf.Cap() > maxPooledFileBuf {
		return
	}
	buf.Reset()
	fileBufPool.Put(buf)
}

var (
	ssePrefixData  = []byte("data:")
	ssePrefixEvent = []byte("event:")
	sseDoneToken   = []byte("[DONE]")
)

// extractSSEDataBytes extracts the trimmed JSON payload from a `data:` SSE line without string allocations.
func extractSSEDataBytes(line []byte) ([]byte, bool) {
	line = bytes.TrimSpace(line)
	if !bytes.HasPrefix(line, ssePrefixData) {
		return nil, false
	}
	data := bytes.TrimSpace(line[len(ssePrefixData):])
	if len(data) == 0 || bytes.Equal(data, sseDoneToken) {
		return nil, false
	}
	return data, true
}

// isSSEDoneLine reports whether line is an OpenAI-style `data: [DONE]` terminal marker.
func isSSEDoneLine(line []byte) bool {
	line = bytes.TrimSpace(line)
	if !bytes.HasPrefix(line, ssePrefixData) {
		return false
	}
	return bytes.Equal(bytes.TrimSpace(line[len(ssePrefixData):]), sseDoneToken)
}

// extractSSEEventBytes extracts the trimmed event name from an `event:` SSE line without string allocations.
func extractSSEEventBytes(line []byte) ([]byte, bool) {
	line = bytes.TrimSpace(line)
	if !bytes.HasPrefix(line, ssePrefixEvent) {
		return nil, false
	}
	return bytes.TrimSpace(line[len(ssePrefixEvent):]), true
}
