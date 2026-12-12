package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestLocalReport(t *testing.T) {
	path := filepath.Join(t.TempDir(), "private-port.json")
	image := make([]byte, firmwareSize)
	binary.BigEndian.PutUint32(image, 0x7c8)
	copy(image[128:], "private-firmware")
	r := newReport("main", image, false, true, true)
	failure := errors.New("private-port: disconnected")
	err := r.run(path, func() error {
		r.Phase = "erase"
		r.EraseAttempted = true
		return failure
	})
	if err != failure {
		t.Fatal(err)
	}
	b, err := os.ReadFile(path)
	if err != nil || bytes.Contains(b, []byte("private")) {
		t.Fatal("bad or non-private report")
	}
	var saved mcuReport
	if err := json.Unmarshal(b, &saved); err != nil {
		t.Fatal(err)
	}
	if saved.Outcome != "stopped" || saved.Phase != "erase" || !saved.EraseAttempted || saved.EraseACK || saved.ReportedSum != nil || saved.ExpectedSum != byteSum(image)+0x01fe0000 || saved.Vector != 0x7c8 || !saved.DigestPinned || len(saved.ImageSHA256) != 64 {
		t.Fatalf("unexpected report: %+v", saved)
	}
	if r.run(path, func() error { t.Fatal("started with existing file"); return nil }) == nil {
		t.Fatal("overwrote report")
	}
}

func TestDryRunReport(t *testing.T) {
	r := newReport("main", nil, true, false, false)
	if err := r.run("", func() error { return r.handshakeAndErase(&erasePort{}) }); err != nil {
		t.Fatal(err)
	}
	if r.Outcome != "inquiries-complete" || r.EraseAttempted || r.ImageBytes != 0 || r.ReportedSum != nil || len(r.EraseBlocks) != 14 {
		t.Fatalf("unexpected report: %+v", r)
	}
}
