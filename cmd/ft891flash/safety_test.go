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

func makeTestDSP(entry uint32, sections []struct {
	addr uint32
	size int
}) []byte {
	total := 12 + 4
	for _, s := range sections {
		total += 8 + s.size
	}
	data := make([]byte, total)
	put := binary.LittleEndian.PutUint32
	put(data[0:4], uint32(total))
	put(data[8:12], entry)
	off := 12
	for _, s := range sections {
		put(data[off:off+4], uint32(s.size))
		put(data[off+4:off+8], s.addr)
		off += 8 + s.size
	}
	put(data[off:off+4], 0)
	put(data[4:8], byteSum(data[8:]))
	return data
}

func TestDSPBootTable(t *testing.T) {
	data := make([]byte, 28)
	put := binary.LittleEndian.PutUint32
	put(data, 28)
	put(data[8:], 0x11802000)
	put(data[12:], 4)
	put(data[16:], 0x11802000)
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
	}{{0, 27}, {4, 0}, {8, 0}, {8, 0x11802004}, {12, 0}, {12, 0xffffffff}, {24, 4}} {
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

func TestDSPValidationSafetyBoundsAndCeiling(t *testing.T) {
	type sec = struct {
		addr uint32
		size int
	}

	// Exact section layout of stock AH065_V0205.dat (124,260 B) and ft891_scope (127,988 B).
	stockSections := []sec{
		{0x11802000, 512},
		{0x11802200, 86528},
		{0x1181d090, 6856},
		{0x1181eb60, 132},
		{0x1181ebe4, 96},
		{0x11817400, 13836},
		{0x1181aa10, 9856},
		{0x11833448, 6364},
	}
	stock := makeTestDSP(0x11816f00, stockSections)
	if len(stock) != 124260 {
		t.Fatalf("stock layout len = %d, want 124260", len(stock))
	}
	if err := validateDSP(stock); err != nil {
		t.Fatalf("stock AH065_V0205.dat layout rejected: %v", err)
	}

	scopeSections := append(append([]sec(nil), stockSections...), sec{0x1183f000, 0x0e88})
	scope := makeTestDSP(0x11816f00, scopeSections)
	if len(scope) != 127988 {
		t.Fatalf("scope layout len = %d, want 127988", len(scope))
	}
	if err := validateDSP(scope); err != nil {
		t.Fatalf("ft891_scope layout rejected: %v", err)
	}

	// Sections targeting l2_unloaded_low [0x11800000, 0x11802000) must fail loudly.
	for _, tc := range []struct {
		name string
		secs []sec
	}{
		{"l2_unloaded_low start", []sec{{0x11800000, 4}, {0x11802000, 4}}},
		{"l2_unloaded_low reset stub", []sec{{0x11800020, 16}, {0x11802000, 4}}},
		{"l2_unloaded_low end word", []sec{{0x11801ffc, 4}, {0x11802000, 4}}},
		{"l2_unloaded_low straddling ISTP", []sec{{0x11801ff8, 16}}},
	} {
		bad := makeTestDSP(0x11802000, tc.secs)
		err := validateDSP(bad)
		if err == nil || !strings.Contains(err.Error(), "l2_unloaded_low") {
			t.Errorf("%s: got err=%v, want l2_unloaded_low error", tc.name, err)
		}
	}

	// Sections targeting outside C6746 L2 SRAM [0x11800000, 0x11840000) must fail loudly.
	for _, tc := range []struct {
		name string
		secs []sec
	}{
		{"EMIFA 0x60000000", []sec{{0x11802000, 4}, {0x60000000, 4}}},
		{"past L2 end 0x11840000", []sec{{0x11802000, 4}, {0x11840000, 4}}},
		{"overflowing L2 end", []sec{{0x11802000, 4}, {0x1183fffc, 8}}},
		{"below L2 start", []sec{{0x117ffffc, 8}, {0x11802000, 4}}},
	} {
		bad := makeTestDSP(0x11802000, tc.secs)
		err := validateDSP(bad)
		if err == nil || !strings.Contains(err.Error(), "outside C6746 L2 SRAM") {
			t.Errorf("%s: got err=%v, want outside C6746 L2 SRAM error", tc.name, err)
		}
	}

	// Unaligned address/size and overlapping sections must fail loudly.
	if err := validateDSP(makeTestDSP(0x11802002, []sec{{0x11802002, 4}})); err == nil || !strings.Contains(err.Error(), "unaligned") {
		t.Errorf("unaligned addr: got %v", err)
	}
	if err := validateDSP(makeTestDSP(0x11802000, []sec{{0x11802000, 6}})); err == nil || !strings.Contains(err.Error(), "unaligned") {
		t.Errorf("unaligned size: got %v", err)
	}
	if err := validateDSP(makeTestDSP(0x11802000, []sec{{0x11802000, 16}, {0x11802008, 16}})); err == nil || !strings.Contains(err.Error(), "overlapping") {
		t.Errorf("overlapping sections: got %v", err)
	}

	// 3-sector NOR ceiling: exact 196,608 B (0x30000) passes; 196,612 B fails by default, passes with override.
	exactCeiling := makeTestDSP(0x11802000, []sec{{0x11802000, dspSafeMaxBytes - 24}})
	if len(exactCeiling) != dspSafeMaxBytes {
		t.Fatalf("exactCeiling len = %d, want %d", len(exactCeiling), dspSafeMaxBytes)
	}
	if err := validateDSP(exactCeiling); err != nil {
		t.Fatalf("exact 192 KiB ceiling rejected: %v", err)
	}
	oversize := makeTestDSP(0x11802000, []sec{{0x11802000, dspSafeMaxBytes - 20}})
	if len(oversize) != dspSafeMaxBytes+4 {
		t.Fatalf("oversize len = %d, want %d", len(oversize), dspSafeMaxBytes+4)
	}
	if err := validateDSP(oversize); err == nil || !strings.Contains(err.Error(), "192 KiB") {
		t.Errorf("oversize default: got %v, want 192 KiB ceiling error", err)
	}
	if err := validateDSPImage(oversize, true); err != nil {
		t.Errorf("oversize with override failed: %v", err)
	}
}
