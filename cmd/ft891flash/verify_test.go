package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestPreparedDigest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "final.bin")
	data := make([]byte, firmwareSize)
	binary.BigEndian.PutUint32(data, 0x7c8)
	digest := fmt.Sprintf("%x", sha256.Sum256(data))
	write := func() {
		t.Helper()
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write()
	for _, pin := range []string{"panel:" + digest, digest, "main:0", "main:" + digest + "0"} {
		if _, err := prepareImage(path, "main", pin); err == nil {
			t.Errorf("accepted %q", pin)
		}
	}
	if _, err := prepareImage(path, "panel", "panel:"+digest); err == nil {
		t.Fatal("accepted swapped board")
	}
	checked, err := prepareImage(path, "main", "main:"+strings.ToUpper(digest))
	if err != nil {
		t.Fatal(err)
	}
	data[len(data)-1]++
	write()
	if bytes.Equal(checked, data) {
		t.Fatal("prepared bytes changed")
	}
	if _, err := prepareImage(path, "main", "main:"+digest); err == nil {
		t.Fatal("accepted altered image with same vector")
	}

	// DSP prepareImage enforces the 192 KiB ceiling by default and respects allowOversizeDSP.
	dspPath := filepath.Join(t.TempDir(), "oversize.dat")
	oversize := makeTestDSP(0x11802000, []struct {
		addr uint32
		size int
	}{{0x11802000, dspSafeMaxBytes - 20}})
	if err := os.WriteFile(dspPath, oversize, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := prepareImage(dspPath, "dsp", ""); err == nil || !strings.Contains(err.Error(), "192 KiB") {
		t.Fatalf("prepareImage accepted oversize DSP by default: %v", err)
	}
	if got, err := prepareImageWithOptions(dspPath, "dsp", "", true); err != nil || !bytes.Equal(got, oversize) {
		t.Fatalf("prepareImageWithOptions(allowOversize=true) failed: %v", err)
	}
}

// The simulated device deliberately fragments reads. Validate every command,
// including the area, count, checksum and uninterrupted address sequence.
type readbackPort struct {
	*testPort
	t          *testing.T
	data       []byte
	fault      string
	sumChecked bool
	next       int
}

func (p *readbackPort) SetReadTimeout(d time.Duration) error {
	if d <= 0 || d > 3*time.Second {
		p.t.Fatalf("unbounded timeout %s", d)
	}
	return nil
}
func (p *readbackPort) Read(b []byte) (int, error) {
	if len(b) > 127 {
		b = b[:127]
	}
	return p.testPort.Read(b)
}
func (p *readbackPort) Write(req []byte) (int, error) {
	if p.in.Len() != 0 {
		p.t.Fatal("next command before consuming reply")
	}
	if !p.sumChecked {
		if !bytes.Equal(req, []byte{0x4b}) {
			p.t.Fatal("expected sum before readback")
		}
		p.sumChecked = true
		b := []byte{0x5b, 4, 0, 0, 0, 0}
		// High half = end address >> 8, low half = User-MAT checksum.
			binary.BigEndian.PutUint16(b[2:], uint16(len(p.data)>>8))
			binary.BigEndian.PutUint16(b[4:], uint16(byteSum(p.data)))
		if p.fault == "sum" {
			b[5]++
		}
		p.in.Reset(reply(b...))
		return len(req), nil
	}
	if len(req) != 12 || !bytes.Equal(req[:3], []byte{0x52, 9, 1}) || checksum(req) != 0 || int(binary.BigEndian.Uint32(req[3:])) != p.next || binary.BigEndian.Uint32(req[7:]) != 1024 {
		p.t.Fatalf("bad request: %x", req)
	}
	b := append([]byte{0x52, 0, 0, 4, 0}, p.data[p.next:p.next+1024]...)
	p.next += 1024
	b = reply(b...)
	switch p.fault {
	case "unsupported":
		b = []byte{0xd2, 0x2b}
	case "timeout":
		b = nil
	case "short count":
		b = b[:3]
	case "oversize":
		b[1] = 0xff
	case "short data":
		b = b[:100]
	case "missing checksum":
		b = b[:len(b)-1]
	case "checksum":
		b[len(b)-1]++
	case "corruption":
		if p.next == len(p.data) {
			b[1027]++
			b[1028]--
		} // sum unchanged, including reply checksum
	}
	p.in.Reset(b)
	return len(req), nil
}
func TestReadback(t *testing.T) {
	image := bytes.Repeat([]byte{0x35}, firmwareSize)
	for _, tc := range []struct {
		fault, want string
		read        int
	}{
		{"valid", "", firmwareSize}, {"disabled", "", 0}, {"sum", "sum mismatch", 0},
		{"unsupported", "unsupported", 1024}, {"timeout", "timeout", 1024}, {"short count", "truncated", 1024},
		{"oversize", "invalid read count", 1024}, {"short data", "truncated", 1024},
		{"missing checksum", "truncated", 1024}, {"checksum", "reply checksum", 1024},
		{"corruption", "flash data mismatch", firmwareSize},
	} {
		t.Run(tc.fault, func(t *testing.T) {
			p := &readbackPort{testPort: portWith(nil), t: t, data: image, fault: tc.fault}
			err := verifyProgrammed(p, image, tc.fault != "disabled")
			if (err == nil) != (tc.want == "") || err != nil && !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %q", err, tc.want)
			}
			if !p.sumChecked || p.next != tc.read {
				t.Fatalf("sum checked %t; requested %d bytes, want %d", p.sumChecked, p.next, tc.read)
			}
		})
	}
}
