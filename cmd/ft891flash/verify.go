package main

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"os"
	"strings"
	"time"

	"go.bug.st/serial"
)

// Return the exact bytes checked here. Never reopen the file after preflight.
func prepareImage(path, target, expected string) ([]byte, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if target == "dsp" {
		err = validateDSP(data)
	} else {
		err = validateImage(data, target)
	}
	if err != nil {
		return nil, err
	}
	actual := fmt.Sprintf("%s:%x", target, sha256.Sum256(data))
	if expected != "" && strings.ToLower(expected) != actual {
		return nil, fmt.Errorf("target or SHA-256 mismatch: got %s; expected BOARD:SHA256 for the final image", actual)
	}
	if expected == "" {
		fmt.Printf("Prepared image %s (no trusted digest supplied)\n", actual)
	} else {
		fmt.Printf("Prepared image matches trusted SHA-256: %s\n", actual)
	}
	return data, nil
}

// Only called after the final programming ACK, on the same open port.
func (r *mcuReport) verifyProgrammed(port serial.Port, image []byte) error {
	r.Phase = "completion"
	if (r.Target != "main" && r.Target != "panel") || !r.Readback {
		return fmt.Errorf("unsupported verification mode; each MCU requires --readback")
	}
	// A malformed completion is terminal. A different but well-framed
	// total still permits the requested same-session byte comparison.
	reported, err := stepCompletion(port)
	if err != nil {
		return err
	}
	r.ReportedSum = &reported
	delta := int64(reported) - int64(r.RawSum)
	r.SumDelta = &delta
	sums := fmt.Sprintf("User MAT 0x%08X, raw image 0x%08X, expected 0x%08X (%s)", reported, r.RawSum, r.ExpectedSum, r.SumRule)
	fmt.Println("  " + sums)
	if err := r.verifyReadback(port, image); err != nil {
		return fmt.Errorf("%s; %w", sums, err)
	}
	const result = "Readback matched all 384 KiB byte for byte."
	r.Phase = "verification"
	if reported != r.ExpectedSum {
		return fmt.Errorf("%s User MAT sum mismatch: %s. Verification unresolved; stop. Do not retry or advance boards.", result, sums)
	}
	fmt.Println(result)
	return nil
}

func (r *mcuReport) verifyReadback(port serial.Port, image []byte) error {
	r.Phase = "readback"
	start := time.Now()
	defer func() { r.ReadbackMS = time.Since(start).Milliseconds() }()
	fmt.Println("Experimental User MAT readback; keep power on until complete.")
	for addr := 0; addr < firmwareSize; addr += readSize {
		if err := r.compareBlock(port, addr, image[addr:addr+readSize]); err != nil {
			return fmt.Errorf("readback failed at 0x%05X: %w", addr, err)
		}
		r.MatchedBytes = addr + readSize
		if r.MatchedBytes%(32*readSize) == 0 {
			fmt.Printf("  Read back %d / %d bytes\n", addr+readSize, firmwareSize)
		}
	}
	return nil
}

// REJ09B0413-0200 p. 1095. Unlike an inquiry, the reply has a four-byte
// count. Never allocate or read based on an untrusted count from the device.
const readSize = 1024

func (r *mcuReport) compareBlock(port serial.Port, addr int, want []byte) error {
	req := []byte{0x52, 9, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0} // User MAT, address, count, checksum
	binary.BigEndian.PutUint32(req[3:7], uint32(addr))
	binary.BigEndian.PutUint32(req[7:11], readSize)
	req[11] = checksum(req[:11])
	if err := send(port, req...); err != nil {
		return err
	}
	// A 1 KiB reply at PANEL's 19200 baud takes about 0.6 s. Share a
	// single deadline across all parts of this reply, including partial reads.
	deadline := time.Now().Add(3 * time.Second)
	read := func(n int) ([]byte, error) {
		b, err := recv(port, n, time.Until(deadline))
		if err == nil && len(b) != n {
			return nil, fmt.Errorf("timeout or truncated read reply")
		}
		return b, err
	}
	marker, err := read(1)
	if err != nil {
		return err
	}
	if marker[0] != 0x52 {
		return fmt.Errorf("memory read rejected or unsupported (reply 0x%02X)", marker[0])
	}
	count, err := read(4)
	if err != nil {
		return err
	}
	if binary.BigEndian.Uint32(count) != readSize {
		return fmt.Errorf("invalid read count %d", binary.BigEndian.Uint32(count))
	}
	body, err := read(readSize + 1)
	if err != nil {
		return err
	}
	if checksum(marker)+checksum(count)+checksum(body) != 0 {
		return fmt.Errorf("bad read reply checksum")
	}
	for i, b := range want {
		if body[i] != b {
			offset := addr + i
			r.MatchedBytes, r.MismatchOffset = offset, &offset
			return fmt.Errorf("flash data mismatch at 0x%05X", offset)
		}
	}
	return nil
}
