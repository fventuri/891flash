package main

import (
	"bytes"
	"encoding/binary"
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
	device         string
	area           []byte
	blockReply     *bytes.Reader
	disconnect     bool
	modeErr        error
}

func (p *erasePort) Write(data []byte) (int, error) {
	p.writes = append(p.writes, data[0])
	return len(data), nil
}
func (p *erasePort) SetReadTimeout(d time.Duration) error { p.timeout = d; return nil }
func (p *erasePort) SetMode(m *serial.Mode) error {
	if m.BaudRate != 57600 || m.StopBits != serial.TwoStopBits {
		return errors.New("wrong line mode")
	}
	return p.modeErr
}
func (*erasePort) Drain() error { return nil }
func (*erasePort) Close() error { return nil }
func (p *erasePort) Read(b []byte) (int, error) {
	switch p.writes[len(p.writes)-1] {
	case 0x20:
		copy(b, []byte{0x30, 15, 1, 13})
		copy(b[4:], "4C03R5F61653R")
		if p.device != "" {
			copy(b[4:], p.device)
		}
	case 0x25:
		if p.area != nil {
			return copy(b, p.area), nil
		}
		copy(b, []byte{0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255})
	case 0x26:
		if p.blockReply == nil {
			p.blockReply = bytes.NewReader(eraseBlocks())
		}
		return p.blockReply.Read(b)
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

func eraseBlocks() []byte {
	data := []byte{0x36, 0, 113, 14}
	for first, size := 0, 0x1000; first < firmwareSize; first += size {
		if first == 0x8000 {
			size = 0x8000
		}
		if first == 0x10000 {
			size = 0x10000
		}
		data = binary.BigEndian.AppendUint32(data, uint32(first))
		data = binary.BigEndian.AppendUint32(data, uint32(first+size-1))
	}
	return reply(data...)
}

func TestUnsupportedGeometryStopsBeforeSelection(t *testing.T) {
	badSum := reply(0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255)
	badSum[11]++
	for _, tc := range []struct {
		name, device string
		area         []byte
	}{
		{"different product", "4C03R5F61654R", nil},
		{"512 KiB", "", reply(0x35, 9, 1, 0, 0, 0, 0, 0, 7, 255, 255)},
		{"nonzero start", "", reply(0x35, 9, 1, 0, 0, 0, 1, 0, 5, 255, 255)},
		{"wrong end", "", reply(0x35, 9, 1, 0, 0, 0, 0, 0, 6, 0, 0)},
		{"multiple", "", reply(0x35, 9, 2, 0, 0, 0, 0, 0, 5, 255, 255)},
		{"marker", "", reply(0x34, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255)},
		{"length", "", reply(0x35, 8, 1, 0, 0, 0, 0, 0, 5, 255, 255)},
		{"checksum", "", badSum}, {"timeout", "", []byte{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := &erasePort{device: tc.device, area: tc.area}
			r := newReport("main", nil, false, true, false)
			err := r.handshakeAndErase(p)
			if r.EraseAttempted {
				t.Fatal("unexpected erase")
			}
			want := []byte{0x20, 0x27, 0x25}
			if tc.device != "" {
				want = want[:1]
			}
			if tc.name == "512 KiB" {
				want = append(want, 0x26)
			}
			if err == nil || !bytes.Equal(p.writes, want) {
				t.Fatalf("unexpected commands %x, err %v", p.writes, err)
			}
		})
	}
}

func TestBaudSwitchMustKeepCheckedPort(t *testing.T) {
	p := &erasePort{modeErr: errors.New("port lost")}
	r := newReport("main", nil, false, true, false)
	if !errors.Is(r.handshakeAndErase(p), p.modeErr) || r.EraseAttempted || p.writes[len(p.writes)-1] != 0x3f {
		t.Fatalf("continued after lost port: %x", p.writes)
	}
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
			r := newReport("main", nil, dry, !dry, false)
			err := r.handshakeAndErase(p)
			if r.EraseAttempted == dry || r.EraseACK != (!dry && tc.want == "") {
				t.Fatalf("unexpected erase status %+v", r)
			}
			if dry {
				if err != nil || !bytes.Equal(p.writes, []byte{0x20, 0x27, 0x25, 0x26}) {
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
			want := []byte{0x20, 0x27, 0x25, 0x26, 0x10, 0x11, 0x3f, 0x06, 0x40}
			if !bytes.Equal(p.writes, want) {
				t.Fatalf("commands %x, want %x", p.writes, want)
			}
		})
	}
}
