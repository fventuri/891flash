package main

import (
	"encoding/binary"
	"fmt"
)

func byteSum(data []byte) uint32 {
	var sum uint32
	for _, b := range data {
		sum += uint32(b)
	}
	return sum
}

// Both boards report the same device ID. Accept only known reset vectors
// (MAIN 01-10 and PANEL 01-01), before opening the port.
func validateImage(data []byte, target string) error {
	if len(data) != firmwareSize {
		return fmt.Errorf("expected %d bytes, got %d", firmwareSize, len(data))
	}
	vector := binary.BigEndian.Uint32(data)
	want, ok := map[string]uint32{"main": 0x7c8, "panel": 0x10f6}[target]
	if !ok || vector != want {
		return fmt.Errorf("unsupported %s reset vector 0x%08X (expected 0x%08X)", target, vector, want)
	}
	return nil
}

func validateDSP(data []byte) error {
	word := binary.LittleEndian.Uint32
	if len(data) <= 12 || uint64(word(data)) != uint64(len(data)) {
		return fmt.Errorf("invalid DSP .dat length")
	}
	if word(data[4:]) != byteSum(data[8:]) {
		return fmt.Errorf("DSP .dat checksum mismatch")
	}
	// The entry point must land in a loaded section, not just in a plausible header.
	entry := word(data[8:])
	loaded := false
	for rest := data[12:]; len(rest) >= 4; {
		size := word(rest)
		if size == 0 {
			if len(rest) != 4 || entry == 0 || entry == 0xffffffff || !loaded {
				return fmt.Errorf("invalid DSP entry point or terminator")
			}
			return nil
		}
		if len(rest) < 8 || uint64(size) > uint64(len(rest)-8) {
			return fmt.Errorf("truncated DSP section")
		}
		addr := word(rest[4:])
		if entry >= addr && entry-addr < size {
			loaded = true
		}
		rest = rest[8+int(size):]
	}
	return fmt.Errorf("missing DSP terminator")
}
