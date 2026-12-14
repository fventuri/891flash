package main

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"
	"time"

	"go.bug.st/serial"
)

// Only implement operations used by the protocol steps. Exhaustion simulates
// a serial timeout, including short replies.
type testPort struct {
	serial.Port
	in  *bytes.Reader
	out bytes.Buffer
}

func portWith(reply []byte) *testPort           { return &testPort{in: bytes.NewReader(reply)} }
func (p *testPort) Write(b []byte) (int, error) { return p.out.Write(b) }
func (p *testPort) Read(b []byte) (int, error) {
	if p.in.Len() == 0 {
		return 0, nil
	}
	return p.in.Read(b)
}
func (*testPort) SetReadTimeout(time.Duration) error { return nil }
func (*testPort) Drain() error                       { return nil }

func reply(body ...byte) []byte { return append(body, checksum(body)) }

func TestCompletion(t *testing.T) {
	const want = 0x01234567 // only the low 16 bits (0x4567) are the checksum
	good := reply(0x5b, 4, 1, 0x23, 0x45, 0x67)
	bad := bytes.Clone(good)
	bad[6]++
	for _, tc := range []struct {
		name   string
		packet []byte
		ok     bool
	}{
		{"valid", good, true}, {"short", good[:6], false}, {"timeout", nil, false},
		{"marker", reply(0x5a, 4, 1, 0x23, 0x45, 0x67), false},
		{"length", reply(0x5b, 3, 1, 0x23, 0x45, 0x67), false},
		{"checksum", bad, false}, {"sum", reply(0x5b, 4, 1, 0x23, 0x45, 0x68), false},
		// High half is the end-address (>>8), not part of the checksum: a
		// good MAIN flash reports 0x0600 there. Low half must still match.
		{"addr-high", reply(0x5b, 4, 0x06, 0x00, 0x45, 0x67), true},
		{"addr-high wrong sum", reply(0x5b, 4, 0x06, 0x00, 0x45, 0x66), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := portWith(tc.packet)
			if err := stepCompletion(p, want); (err == nil) != tc.ok {
				t.Fatalf("completion: %v", err)
			}
			if !bytes.Equal(p.out.Bytes(), []byte{0x4b}) {
				t.Fatal("wrong completion command")
			}
		})
	}
}

func TestEndMarkerNeedsAck(t *testing.T) {
	for _, response := range [][]byte{{6, 6}, {6, 0x15}, {6}} {
		p := portWith(response)
		err := stepTransfer(p, make([]byte, blockSize))
		if (err == nil) != bytes.Equal(response, []byte{6, 6}) {
			t.Errorf("%x: %v", response, err)
		}
	}
}

func TestReplyChecksums(t *testing.T) {
	for _, tc := range []struct {
		packet []byte
		step   func(serial.Port) error
	}{
		{reply(0x30, 15, 1, 13, '4', 'C', '0', '3', 0, 0, 0, 0, 0, 0, 0, 0, 0), step1ModelID},
		{reply(0x37, 2, 0, 0x80), step2Readiness},
		{reply(0x5f, 2, 0, 0), func(p serial.Port) error { return stepPollStatus(p, "test") }},
	} {
		if err := tc.step(portWith(tc.packet)); err != nil {
			t.Fatal(err)
		}
		tc.packet[len(tc.packet)-1]++
		if err := tc.step(portWith(tc.packet)); err == nil || !strings.Contains(err.Error(), "checksum") {
			t.Errorf("bad checksum: %v", err)
		}
	}
}

func TestResetVector(t *testing.T) {
	image := make([]byte, firmwareSize)
	image[len(image)-1] = 255
	for vector, board := range map[uint32]string{0x7c8: "main", 0x10f6: "panel", 0: "", 0xffffffff: "", 0x1234: ""} {
		binary.BigEndian.PutUint32(image, vector)
		for _, target := range []string{"main", "panel"} {
			if (validateImage(image, target) == nil) != (target == board) {
				t.Errorf("%s vector %x", target, vector)
			}
		}
	}
	if validateImage(image[:3], "main") == nil || validateImage(bytes.Repeat([]byte{255}, firmwareSize), "panel") == nil {
		t.Fatal("short or erased image accepted")
	}
	if got := byteSum(bytes.Repeat([]byte{255}, firmwareSize)); got != 255*firmwareSize {
		t.Fatal(got)
	}
}

func TestDSPBootTable(t *testing.T) {
	data := make([]byte, 28)
	put := binary.LittleEndian.PutUint32
	put(data, 28)
	put(data[8:], 0x1000)
	put(data[12:], 4)
	put(data[16:], 0x1000)
	put(data[20:], 1)
	put(data[4:], byteSum(data[8:]))
	if err := validateDSP(data); err != nil {
		t.Fatal(err)
	}
	for n := 0; n < len(data); n++ {
		if validateDSP(data[:n]) == nil {
			t.Errorf("accepted length %d", n)
		}
	}
	for _, tc := range []struct {
		offset int
		value  uint32
	}{{0, 27}, {4, 0}, {8, 0}, {8, 0x1004}, {12, 0}, {12, 0xffffffff}, {24, 4}} {
		bad := bytes.Clone(data)
		put(bad[tc.offset:], tc.value)
		if tc.offset >= 8 {
			put(bad[4:], byteSum(bad[8:]))
		}
		if validateDSP(bad) == nil {
			t.Errorf("accepted field %d = %x", tc.offset, tc.value)
		}
	}
}
