package main

import (
	"bytes"
	"errors"
	"strings"
	"testing"
	"time"

	"go.bug.st/serial"
)

// Simulate latency by checking the actual read deadline, not sleeping in tests.
type erasePort struct {
	serial.Port
	writes         []byte
	timeout, delay time.Duration
	response       byte
	disconnect     bool
}

func (p *erasePort) Write(data []byte) (int, error) {
	p.writes = append(p.writes, data[0])
	return len(data), nil
}
func (p *erasePort) SetReadTimeout(d time.Duration) error { p.timeout = d; return nil }
func (*erasePort) Drain() error                           { return nil }
func (*erasePort) Close() error                           { return nil }
func (p *erasePort) Read(b []byte) (int, error) {
	switch p.writes[len(p.writes)-1] {
	case 0x20:
		copy(b, []byte{0x30, 15, 1, 13, '4', 'C', '0', '3'})
	case 0x27:
		copy(b, []byte{0x37, 2, 0, 128})
	case 0x40:
		if p.disconnect {
			return 0, errors.New("disconnected")
		}
		if p.delay > p.timeout {
			return 0, nil
		}
		b[0] = p.response
		return 1, nil
	default:
		b[0] = 6
		return 1, nil
	}
	b[len(b)-1] = checksum(b[:len(b)-1])
	return len(b), nil
}

func TestEraseGate(t *testing.T) {
	for _, tc := range []struct {
		name  string
		ack   byte
		delay time.Duration
		want  string
	}{
		{"late ACK", 6, 6500 * time.Millisecond, ""},
		{"margin", 6, 10 * time.Second, ""},
		{"NAK", 0x15, 0, "rejected"}, {"error", 0xc0, 0, "erase error"},
		{"lost ACK", 6, time.Minute, "unknown"}, {"disconnect", 0, 0, "unknown"},
		{"garbage", 0xff, 0, "unknown"}, {"dry", 0, 0, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := &erasePort{delay: tc.delay, response: tc.ack, disconnect: tc.name == "disconnect"}
			dry := tc.name == "dry"
			_, err := handshakeAndErase(p, "main", dry, func(p serial.Port) (serial.Port, error) { return p, nil })
			if dry {
				if err != nil || !bytes.Equal(p.writes, []byte{0x20, 0x27}) {
					t.Fatalf("dry run: %v, %x", err, p.writes)
				}
				return
			}
			if (err == nil) != (tc.want == "") || err != nil && !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %s", err, tc.want)
			}
			if tc.want == "unknown" && !strings.Contains(err.Error(), "Keep power on") {
				t.Fatal(err)
			}
			want := []byte{0x20, 0x27, 0x10, 0x11, 0x3f, 0x40}
			if !bytes.Equal(p.writes, want) {
				t.Fatalf("commands %x, want %x", p.writes, want)
			}
		})
	}
}
