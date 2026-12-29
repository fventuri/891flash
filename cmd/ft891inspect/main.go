// ft891inspect is a stand-alone inquiry tool. Do not import the writer,
// consume firmware, discover ports, or offer a fallback into programming.
package main

import (
	"fmt"
	"os"
	"strings"

	"github.com/fventuri/891flash/internal/bootinfo"
	"go.bug.st/serial"
)

func run(args []string) error {
	if len(args) != 1 || args[0] == "" || strings.HasPrefix(args[0], "-") {
		return fmt.Errorf("usage: ft891inspect PORT (fresh MCU boot session only)")
	}
	p, err := serial.Open(args[0], &serial.Mode{
		BaudRate: bootinfo.Baud, DataBits: 8, Parity: serial.NoParity,
		StopBits: serial.TwoStopBits, InitialStatusBits: &serial.ModemOutputBits{},
	})
	if err != nil {
		return fmt.Errorf("cannot open selected port: %w", err)
	}
	defer p.Close()
	if err := bootinfo.Sync(p); err != nil {
		return fmt.Errorf("sync: %w", err)
	}
	info, err := bootinfo.Inspect(p)
	info.Print(os.Stdout)
	return err
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "Inspection stopped:", err)
		os.Exit(1)
	}
	fmt.Println("Inquiries complete. No flash contents read or verified.")
}
