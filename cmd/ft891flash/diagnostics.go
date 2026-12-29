package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"time"

	"github.com/fventuri/891flash/internal/bootinfo"
)

// This is an allowlist, not a capture of stdout. Never serialize port names,
// paths, errors, firmware, memory contents or arbitrary serial responses.
type mcuReport struct {
	bootinfo.Info
	Schema         int          `json:"schema"`
	Target         string       `json:"target"`
	DryRun         bool         `json:"dryRun"`
	Readback       bool         `json:"readback"`
	Phase          string       `json:"phase"`
	Outcome        string       `json:"outcome"`
	Baud           int          `json:"baud,omitempty"`
	ImageBytes     int          `json:"imageBytes,omitempty"`
	ImageSHA256    string       `json:"imageSha256,omitempty"`
	DigestPinned   bool         `json:"digestPinned"`
	Vector         uint32       `json:"vector,omitempty"`
	RawSum         uint32       `json:"rawSum,omitempty"`
	ExpectedSum    uint32       `json:"expectedSum,omitempty"`
	SumRule        string       `json:"sumRule,omitempty"`
	ReportedSum    *uint32      `json:"reportedSum,omitempty"`
	SumDelta       *int64       `json:"sumDelta,omitempty"`
	EraseAttempted bool         `json:"eraseAttempted"`
	EraseACK       bool         `json:"eraseAck"`
	EraseWaitMS    int64        `json:"eraseWaitMs,omitempty"`
	Status         []statusPoll `json:"status"`
	BlockACKs      int          `json:"blockAcks"`
	EndACK         bool         `json:"endAck"`
	TransferMS     int64        `json:"transferMs,omitempty"`
	MatchedBytes   int          `json:"matchedBytes"`
	MismatchOffset *int         `json:"mismatchOffset,omitempty"`
	ReadbackMS     int64        `json:"readbackMs,omitempty"`
	ElapsedMS      int64        `json:"elapsedMs"`
}

type statusPoll struct {
	State byte `json:"state"`
	Error byte `json:"error"`
}

func newReport(target string, image []byte, dryRun, readback, pinned bool) *mcuReport {
	r := &mcuReport{Schema: 1, Target: target, DryRun: dryRun, Readback: readback, DigestPinned: pinned,
		Phase: "preflight", Outcome: "stopped", Status: []statusPoll{}}
	if len(image) == firmwareSize {
		r.ImageBytes = len(image)
		r.ImageSHA256 = fmt.Sprintf("%x", sha256.Sum256(image))
		r.Vector = binary.BigEndian.Uint32(image)
		r.RawSum = byteSum(image)
		// Both MAIN and PANEL pass through 0x48F303 in December 2022
		// YFSW023.exe. This PC-side addition does not extend the image.
		r.ExpectedSum, r.SumRule = r.RawSum+0x01fe0000, "YFSW023 MCU"
	}
	return r
}

// Reserve a new file before connecting. Never overwrite a backup or redirect
// the report to a device. A report I/O failure must not mask a writer error
// or turn an already verified write into an invitation to retry.
func (r *mcuReport) run(path string, operation func() error) error {
	var file *os.File
	if path != "" {
		var err error
		file, err = os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return fmt.Errorf("cannot create diagnostics before connecting: %w", err)
		}
	}
	start := time.Now()
	err := operation()
	r.ElapsedMS = time.Since(start).Milliseconds()
	if err == nil {
		r.Outcome = "complete"
		if r.DryRun {
			r.Outcome = "inquiries-complete"
		}
	}
	if file != nil {
		enc := json.NewEncoder(file)
		enc.SetIndent("", "  ")
		saveErr := enc.Encode(r)
		closeErr := file.Close()
		if saveErr != nil || closeErr != nil {
			fmt.Fprintln(os.Stderr, "WARNING: diagnostics not saved completely. Do not repeat the operation for this reason.")
		}
	}
	return err
}
