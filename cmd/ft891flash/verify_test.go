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
}

// The simulated device deliberately fragments reads. Validate every command,
// including the area, count, checksum and uninterrupted address sequence.
type readbackPort struct {
	*testPort
	t          *testing.T
	data       []byte
	fault      string
	sumChecked bool
	sumReply   []byte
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
		if p.sumReply != nil {
			p.in.Reset(p.sumReply)
			return len(req), nil
		}
		b := []byte{0x5b, 4, 0, 0, 0, 0}
		// Independent fixed totals for the synthetic stock PANEL case.
		binary.BigEndian.PutUint32(b[2:], 0x076605cc)
		if p.fault == "raw" {
			binary.BigEndian.PutUint32(b[2:], 0x056805cc)
		}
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
	case "wrong byte":
		b[5]++
		b[len(b)-1]-- // valid packet, wrong data
	case "corruption":
		if p.next == len(p.data) {
			b[1027]++
			b[1028]--
		} // sum unchanged, including reply checksum
	}
	p.in.Reset(b)
	return len(req), nil
}

// Synthetic MAIN with the exact aggregate in ft-891-firmware-study#190.
// Neither the incident image nor any bytes above it are needed.
func TestMainCompletion(t *testing.T) {
	image := make([]byte, firmwareSize)
	binary.BigEndian.PutUint32(image, 0x7c8)
	image[firmwareSize-1] = 255 // allow compensating changes in the last two bytes
	for i, left := 4, 0x03f60950-7-200-255; left > 0; i++ {
		image[i] = byte(min(left, 255))
		left -= int(image[i])
	}
	valid := reply(0x5b, 4, 5, 0xf4, 9, 0x50)
	bad := bytes.Clone(valid)
	bad[6]++
	for _, tc := range []struct {
		fault string
		sum   []byte
		want  string
		read  int
	}{
		{"exact", valid, "", firmwareSize},
		{"raw only", reply(0x5b, 4, 3, 0xf6, 9, 0x50), "sum mismatch", firmwareSize},
		{"off by one", reply(0x5b, 4, 5, 0xf4, 9, 0x51), "sum mismatch", firmwareSize},
		{"disabled", valid, "requires --readback", 0},
		{"wrong byte", valid, "flash data mismatch", 1024},
		{"corruption", valid, "flash data mismatch", firmwareSize},
		{"unsupported", valid, "unsupported", 1024},
		{"short data", valid, "truncated", 1024},
		{"malformed", bad, "checksum", 0},
		{"short", valid[:6], "truncated", 0},
		{"no reply", []byte{}, "timeout", 0},
	} {
		t.Run(tc.fault, func(t *testing.T) {
			p := &readbackPort{testPort: portWith(nil), t: t, data: image, fault: tc.fault, sumReply: tc.sum}
			r := newReport("main", image, false, tc.fault != "disabled", false)
			err := r.verifyProgrammed(p, image)
			if tc.fault == "exact" && (r.MatchedBytes != firmwareSize || r.SumDelta == nil || *r.SumDelta != 0x01fe0000) {
				t.Fatalf("lost readback: %+v", r)
			}
			if tc.fault == "corruption" && (r.MismatchOffset == nil || *r.MismatchOffset != firmwareSize-2) {
				t.Fatalf("lost mismatch: %+v", r)
			}
			if (err == nil) != (tc.want == "") || err != nil && !strings.Contains(err.Error(), tc.want) || p.next != tc.read {
				t.Fatalf("got %v after %d bytes", err, p.next)
			}
			if err != nil && p.sumChecked && bytes.Equal(tc.sum, valid) && !strings.Contains(err.Error(), "User MAT 0x05F40950, raw image 0x03F60950") {
				t.Fatalf("lost sum evidence: %v", err)
			}
		})
	}
}

func TestReadbackRequiredBeforeConnecting(t *testing.T) {
	for target, vector := range map[string]uint32{"main": 0x7c8, "panel": 0x10f6} {
		image := make([]byte, firmwareSize)
		binary.BigEndian.PutUint32(image, vector)
		r := newReport(target, image, false, false, false)
		if err := r.writeFirmware("", image); err == nil || !strings.Contains(err.Error(), "requires --readback") || r.Phase != "preflight" {
			t.Fatalf("%s: %v", target, err)
		}
	}
}

func TestPanelReadback(t *testing.T) {
	// Match stock PANEL's aggregate only. No hardware sum has been observed.
	image := make([]byte, firmwareSize)
	binary.BigEndian.PutUint32(image, 0x10f6)
	image[firmwareSize-1] = 255
	for i, left := 4, 0x056805cc-16-246-255; left > 0; i++ {
		image[i] = byte(min(left, 255))
		left -= int(image[i])
	}
	for _, tc := range []struct {
		fault, want string
		read        int
	}{
		{"valid", "", firmwareSize}, {"raw", "sum mismatch", firmwareSize}, {"sum", "sum mismatch", firmwareSize},
		{"unsupported", "unsupported", 1024}, {"timeout", "timeout", 1024}, {"short count", "truncated", 1024},
		{"oversize", "invalid read count", 1024}, {"short data", "truncated", 1024},
		{"missing checksum", "truncated", 1024}, {"checksum", "reply checksum", 1024},
		{"corruption", "flash data mismatch", firmwareSize},
	} {
		t.Run(tc.fault, func(t *testing.T) {
			p := &readbackPort{testPort: portWith(nil), t: t, data: image, fault: tc.fault}
			r := newReport("panel", image, false, true, false)
			err := r.verifyProgrammed(p, image)
			if r.ExpectedSum != 0x076605cc || r.RawSum != 0x056805cc || (err == nil && r.MatchedBytes != firmwareSize) {
				t.Fatalf("unexpected report %+v", r)
			}
			if (err == nil) != (tc.want == "") || err != nil && !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %q", err, tc.want)
			}
			if !p.sumChecked || p.next != tc.read {
				t.Fatalf("sum checked %t; requested %d bytes, want %d", p.sumChecked, p.next, tc.read)
			}
		})
	}
}
