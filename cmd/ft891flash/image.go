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

const (
	dspL2Start          uint64 = 0x11800000 // C6746 internal 256 KiB L2 SRAM start
	dspL2ReservedLowEnd uint64 = 0x11802000 // l2_unloaded_low [0x11800000, 0x11802000): SBL/reset-stub low 8 KiB
	dspL2End            uint64 = 0x11840000 // C6746 internal 256 KiB L2 SRAM end (exclusive)
	dspSafeMaxBytes            = 0x30000    // 196,608 B (192 KiB, 3 x 64 KiB SPI NOR sectors; ft891_eq HW-proven at 144,628 B)
)

type dspL2Range struct{ start, end uint64 }

func validateDSP(data []byte) error {
	return validateDSPImage(data, false)
}

func validateDSPImage(data []byte, allowOversize bool) error {
	word := binary.LittleEndian.Uint32
	if len(data) < 16 || uint64(word(data)) != uint64(len(data)) {
		return fmt.Errorf("invalid DSP .dat length")
	}
	if word(data[4:]) != byteSum(data[8:]) {
		return fmt.Errorf("DSP .dat checksum mismatch")
	}
	// The entry point must land in a loaded section, not just in a plausible header.
	entry := word(data[8:])
	if entry == 0 || entry == 0xffffffff {
		return fmt.Errorf("invalid DSP entry point 0x%08x", entry)
	}
	var occupied []dspL2Range
	loaded := false
	for off := 12; off+4 <= len(data); {
		size := word(data[off:])
		if size == 0 {
			if off+4 != len(data) {
				return fmt.Errorf("trailing data after DSP terminator at offset 0x%x", off)
			}
			if !loaded {
				return fmt.Errorf("DSP entry point 0x%08x is not inside any loaded section", entry)
			}
			if len(data) > dspSafeMaxBytes && !allowOversize {
				return fmt.Errorf(
					"DSP .dat image is %d bytes (0x%x), exceeding the 192 KiB (0x%x, 3-sector) hardware-proven NOR ceiling by %d bytes (pass --allow-oversize-dsp to override)",
					len(data), len(data), dspSafeMaxBytes, len(data)-dspSafeMaxBytes,
				)
			}
			return nil
		}
		if off+8 > len(data) || uint64(size) > uint64(len(data)-(off+8)) {
			return fmt.Errorf("truncated DSP section at offset 0x%x", off)
		}
		addr := word(data[off+4:])
		if addr%4 != 0 || size%4 != 0 {
			return fmt.Errorf("unaligned DSP section at 0x%08x (size 0x%x)", addr, size)
		}
		start := uint64(addr)
		end := start + uint64(size)
		if start < dspL2Start || end > dspL2End {
			return fmt.Errorf("DSP section [0x%08x, 0x%x) outside C6746 L2 SRAM [0x%08x, 0x%08x)", addr, end, dspL2Start, dspL2End)
		}
		if start < dspL2ReservedLowEnd {
			return fmt.Errorf("DSP section [0x%08x, 0x%x) overlaps reserved l2_unloaded_low [0x%08x, 0x%08x) (SBL/reset-stub low 8 KiB)", addr, end, dspL2Start, dspL2ReservedLowEnd)
		}
		for _, prev := range occupied {
			if start < prev.end && end > prev.start {
				return fmt.Errorf("overlapping DSP sections [0x%08x, 0x%x) and [0x%08x, 0x%x)", addr, end, prev.start, prev.end)
			}
		}
		occupied = append(occupied, dspL2Range{start, end})
		if uint64(entry) >= start && uint64(entry) < end {
			loaded = true
		}
		off += 8 + int(size)
	}
	return fmt.Errorf("missing DSP terminator")
}
