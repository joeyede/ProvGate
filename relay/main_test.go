package main

import "testing"

func TestDryRunOnlyUnlessExplicitlyFalse(t *testing.T) {
	for _, tc := range []struct {
		value   string
		want    bool
		wantErr bool
	}{
		{"", true, false},
		{"true", true, false},
		{"false", false, false},
		{"flase", true, true},
		{" ", true, true},
	} {
		got, err := parseDryRunOnly(tc.value)
		if got != tc.want || (err != nil) != tc.wantErr {
			t.Errorf("DRY_RUN_ONLY=%q: got %v, err %v; want %v, error %v", tc.value, got, err, tc.want, tc.wantErr)
		}
	}
}
