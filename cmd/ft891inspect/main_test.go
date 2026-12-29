package main

import "testing"

func TestNoWriteOrFirmwareArguments(t *testing.T) {
	for _, args := range [][]string{nil, {"--main"}, {"--list"}, {"PORT", "file"}, {"--write", "PORT"}} {
		if run(args) == nil {
			t.Fatalf("unexpected arguments: %v", args)
		}
	}
}
