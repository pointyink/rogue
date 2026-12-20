package serde

import "testing"

func TestOpaqueEnvelopeV0Disc(t *testing.T) {
	if OpaqueEnvelopeV0Disc != 7 {
		t.Fatalf("OpaqueEnvelopeV0Disc = %d, want 7", OpaqueEnvelopeV0Disc)
	}
}
