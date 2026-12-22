package figmabridge

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

	opContinuation = 0x0
	opText         = 0x1
	opBinary       = 0x2
	opClose        = 0x8
	opPing         = 0x9
	opPong         = 0xA

	// MaxInboundFrameBytes allows high-resolution 1.5x/2x Figma slide exports over WebSocket.
	MaxInboundFrameBytes = 32 * 1024 * 1024
	wsWriteTimeout       = 30 * time.Second
	wsCloseWriteTimeout  = 1 * time.Second
	defaultWSReadTimeout = 90 * time.Second
)

// ServerConn is a lean, zero-dependency RFC 6455 server-side WebSocket connection.
type ServerConn struct {
	conn        net.Conn
	br          *bufio.Reader
	writeMu     sync.Mutex
	closed      atomic.Bool
	readTimeout atomic.Int64
}

// AcceptWS upgrades an incoming HTTP request to a server-side RFC 6455 WebSocket connection.
func AcceptWS(w http.ResponseWriter, r *http.Request) (*ServerConn, error) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return nil, errors.New("websocket upgrade requires GET")
	}
	if !headerContainsToken(r.Header.Get("Connection"), "upgrade") ||
		!strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") {
		http.Error(w, "upgrade required", http.StatusUpgradeRequired)
		return nil, errors.New("missing websocket upgrade headers")
	}
	if strings.TrimSpace(r.Header.Get("Sec-WebSocket-Version")) != "13" {
		w.Header().Set("Sec-WebSocket-Version", "13")
		http.Error(w, "unsupported websocket version", http.StatusUpgradeRequired)
		return nil, errors.New("unsupported Sec-WebSocket-Version")
	}
	key := strings.TrimSpace(r.Header.Get("Sec-WebSocket-Key"))
	if key == "" {
		http.Error(w, "missing Sec-WebSocket-Key", http.StatusBadRequest)
		return nil, errors.New("missing Sec-WebSocket-Key")
	}

	rc := http.NewResponseController(w)
	conn, rw, err := rc.Hijack()
	if err != nil {
		return nil, fmt.Errorf("hijack websocket: %w", err)
	}

	accept := computeAcceptKey(key)
	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
	_ = conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
	if _, err := io.WriteString(conn, resp); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("write upgrade response: %w", err)
	}
	_ = conn.SetWriteDeadline(time.Time{})

	var br *bufio.Reader
	if rw != nil && rw.Reader != nil {
		br = rw.Reader
	} else {
		br = bufio.NewReaderSize(conn, 64*1024)
	}
	return &ServerConn{
		conn: conn,
		br:   br,
	}, nil
}

func computeAcceptKey(key string) string {
	h := sha1.New()
	_, _ = io.WriteString(h, key)
	_, _ = io.WriteString(h, wsGUID)
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

func headerContainsToken(headerVal, token string) bool {
	for _, part := range strings.Split(headerVal, ",") {
		if strings.EqualFold(strings.TrimSpace(part), token) {
			return true
		}
	}
	return false
}

// SetReadTimeout overrides the per-frame read deadline applied inside ReadMessage.
func (c *ServerConn) SetReadTimeout(d time.Duration) {
	c.readTimeout.Store(int64(d))
}

func (c *ServerConn) effectiveReadTimeout() time.Duration {
	if d := time.Duration(c.readTimeout.Load()); d > 0 {
		return d
	}
	return defaultWSReadTimeout
}

// ReadMessage reads the next complete text or binary WebSocket message, handling control frames automatically.
func (c *ServerConn) ReadMessage() (byte, []byte, error) {
	var msgOp byte
	var buf []byte
	for {
		fin, op, payload, err := c.readFrame()
		if err != nil {
			return 0, nil, err
		}
		switch op {
		case opPing:
			_ = c.writeFrame(opPong, payload)
			continue
		case opPong:
			continue
		case opClose:
			_ = c.writeClose(1000, "")
			return 0, nil, io.EOF
		case opText, opBinary:
			if msgOp != 0 {
				return 0, nil, errors.New("unexpected data frame inside fragmented message")
			}
			msgOp = op
			if fin {
				return msgOp, payload, nil
			}
			buf = append(buf, payload...)
		case opContinuation:
			if msgOp == 0 {
				return 0, nil, errors.New("unexpected continuation frame")
			}
			if len(buf)+len(payload) > MaxInboundFrameBytes {
				return 0, nil, fmt.Errorf("websocket message exceeds %d bytes", MaxInboundFrameBytes)
			}
			buf = append(buf, payload...)
			if fin {
				return msgOp, buf, nil
			}
		default:
			return 0, nil, fmt.Errorf("unsupported websocket opcode 0x%x", op)
		}
	}
}

func (c *ServerConn) readFrame() (bool, byte, []byte, error) {
	if err := c.conn.SetReadDeadline(time.Now().Add(c.effectiveReadTimeout())); err != nil {
		return false, 0, nil, err
	}
	var hdr [2]byte
	if _, err := io.ReadFull(c.br, hdr[:]); err != nil {
		return false, 0, nil, err
	}
	fin := (hdr[0] & 0x80) != 0
	op := hdr[0] & 0x0F
	masked := (hdr[1] & 0x80) != 0
	if !masked {
		// RFC 6455 §5.1 requires all client-to-server frames to be masked.
		_ = c.writeClose(1002, "client frames must be masked")
		return false, 0, nil, errors.New("unmasked client websocket frame")
	}

	payloadLen := uint64(hdr[1] & 0x7F)
	switch payloadLen {
	case 126:
		var ext [2]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return false, 0, nil, err
		}
		payloadLen = uint64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return false, 0, nil, err
		}
		payloadLen = binary.BigEndian.Uint64(ext[:])
	}
	if payloadLen > MaxInboundFrameBytes {
		_ = c.writeClose(1009, "message too large")
		return false, 0, nil, fmt.Errorf("websocket frame too large (%d bytes)", payloadLen)
	}

	var maskKey [4]byte
	if _, err := io.ReadFull(c.br, maskKey[:]); err != nil {
		return false, 0, nil, err
	}

	payload := make([]byte, payloadLen)
	if payloadLen > 0 {
		if _, err := io.ReadFull(c.br, payload); err != nil {
			return false, 0, nil, err
		}
		for i := range payload {
			payload[i] ^= maskKey[i%4]
		}
	}
	return fin, op, payload, nil
}

// WriteText sends an unmasked server-to-client text frame.
func (c *ServerConn) WriteText(payload []byte) error {
	return c.writeFrame(opText, payload)
}

// WritePing sends a server-to-client ping frame.
func (c *ServerConn) WritePing(payload []byte) error {
	return c.writeFrame(opPing, payload)
}

func (c *ServerConn) writeFrame(op byte, payload []byte) error {
	if c.closed.Load() {
		return net.ErrClosed
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed.Load() {
		return net.ErrClosed
	}
	timeout := wsWriteTimeout
	if op == opClose {
		timeout = wsCloseWriteTimeout
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(timeout))

	n := len(payload)
	var hdr [10]byte
	hdr[0] = 0x80 | (op & 0x0F)
	hdrLen := 2
	switch {
	case n < 126:
		hdr[1] = byte(n)
	case n <= 65535:
		hdr[1] = 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		hdrLen = 4
	default:
		hdr[1] = 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		hdrLen = 10
	}
	if _, err := c.conn.Write(hdr[:hdrLen]); err != nil {
		return err
	}
	if n > 0 {
		if _, err := c.conn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (c *ServerConn) writeClose(code uint16, reason string) error {
	if len(reason) > 123 {
		reason = reason[:123]
	}
	payload := make([]byte, 2+len(reason))
	binary.BigEndian.PutUint16(payload[:2], code)
	copy(payload[2:], reason)
	return c.writeFrame(opClose, payload)
}

// Close sends a best-effort close frame and closes the underlying network connection.
func (c *ServerConn) Close(code uint16, reason string) error {
	if !c.closed.CompareAndSwap(false, true) {
		return nil
	}
	// Send close frame directly under writeMu while bypassing closed check.
	c.writeMu.Lock()
	_ = c.conn.SetWriteDeadline(time.Now().Add(wsCloseWriteTimeout))
	if len(reason) > 123 {
		reason = reason[:123]
	}
	payload := make([]byte, 2+len(reason))
	binary.BigEndian.PutUint16(payload[:2], code)
	copy(payload[2:], reason)
	hdr := [2]byte{0x80 | opClose, byte(len(payload))}
	_, _ = c.conn.Write(hdr[:])
	_, _ = c.conn.Write(payload)
	c.writeMu.Unlock()
	return c.conn.Close()
}
