package main

import (
	"strings"
	"testing"
	"time"
)

func TestParseLsArgs(t *testing.T) {
	tests := []struct {
		name      string
		args      []string
		wantUsage bool
		wantErr   bool
	}{
		{
			name: "no args",
		},
		{
			name:      "usage",
			args:      []string{"--usage"},
			wantUsage: true,
		},
		{
			name:    "unknown arg",
			args:    []string{"--wat"},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			showUsage, err := parseLsArgs(tt.args)
			if tt.wantErr {
				if err == nil {
					t.Fatal("parseLsArgs returned nil error")
				}
				return
			}

			if err != nil {
				t.Fatalf("parseLsArgs returned error: %v", err)
			}
			if showUsage != tt.wantUsage {
				t.Fatalf("showUsage = %t, want %t", showUsage, tt.wantUsage)
			}
		})
	}
}

func TestFormatSavedAuthAccountRow(t *testing.T) {
	accounts := []SavedAuthAccount{
		{Email: "codingmase@gmail.com", IsActive: true},
		{Email: "jhone.doe@gmail.com"},
	}
	width := maxSavedAuthEmailWidth(accounts)

	got := formatSavedAuthAccountRow(1, accounts[0], width, 0, false, time.Time{})
	want := "[*] 1. codingmase@gmail.com"
	if got != want {
		t.Fatalf("row = %q, want %q", got, want)
	}

	got = formatSavedAuthAccountRow(2, accounts[1], width, 0, false, time.Time{})
	want = "[_] 2. jhone.doe@gmail.com"
	if got != want {
		t.Fatalf("row = %q, want %q", got, want)
	}
}

func TestFormatSavedAuthAccountRowWithUsageAlignsSeparator(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	activeUsage := &CodexUsageResponse{
		RateLimit: CodexRateLimitDetails{
			PrimaryWindow:   &CodexUsageWindow{UsedPercent: 12, ResetAt: now.Add(4*time.Hour + 14*time.Minute).Unix()},
			SecondaryWindow: &CodexUsageWindow{UsedPercent: 2, ResetAt: now.Add(6*24*time.Hour + 23*time.Hour).Unix()},
		},
	}
	inactiveUsage := &CodexUsageResponse{
		RateLimit: CodexRateLimitDetails{
			PrimaryWindow:   &CodexUsageWindow{UsedPercent: 100, ResetAt: now.Add(2*time.Hour + 38*time.Minute).Unix()},
			SecondaryWindow: &CodexUsageWindow{UsedPercent: 41, ResetAt: now.Add(4*24*time.Hour + 11*time.Hour).Unix()},
		},
	}
	firstExpiry := time.Date(2026, 7, 20, 0, 0, 0, 0, time.UTC)
	secondExpiry := time.Date(2026, 7, 27, 0, 0, 0, 0, time.UTC)
	accounts := []SavedAuthAccount{
		{
			Email: "codingmase@gmail.com", IsActive: true, Usage: activeUsage,
			ResetCredits: &CodexResetCreditsResponse{Credits: []CodexResetCredit{
				{ID: "first", Status: "available", ExpiresAt: &firstExpiry},
				{ID: "second", Status: "available", ExpiresAt: &secondExpiry},
			}},
		},
		{Email: "seakunsleep@gmail.com", Usage: inactiveUsage},
	}
	width := maxSavedAuthEmailWidth(accounts)
	sessionWidth := maxSavedAuthSessionUsageWidth(accounts, now)

	got := formatSavedAuthAccountRow(1, accounts[0], width, sessionWidth, true, now)
	want := "[*] 1. codingmase@gmail.com  | session: 88% left (4h 14m) | weekly: 98% left (6d 23h) | 2 reset credits (2026-07-20, 2026-07-27)"
	if got != want {
		t.Fatalf("row = %q, want %q", got, want)
	}

	got = formatSavedAuthAccountRow(2, accounts[1], width, sessionWidth, true, now)
	want = "[_] 2. seakunsleep@gmail.com | session: 0% left (2h 38m)  | weekly: 59% left (4d 11h)"
	if got != want {
		t.Fatalf("row = %q, want %q", got, want)
	}
}

func TestFormatSavedAuthAccountRowWithSingleWindowStillShowsResetCredits(t *testing.T) {
	now := time.Date(2026, 7, 18, 0, 0, 0, 0, time.UTC)
	resetAt := now.Add(5*24*time.Hour + 3*time.Hour)
	expiresAt := time.Date(2026, 7, 20, 0, 0, 0, 0, time.UTC)
	account := SavedAuthAccount{
		Email: "codingmase@gmail.com",
		Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{
			PrimaryWindow: &CodexUsageWindow{UsedPercent: 98, ResetAt: resetAt.Unix()},
		}},
		ResetCredits: &CodexResetCreditsResponse{Credits: []CodexResetCredit{
			{ID: "first", Status: "available", ExpiresAt: &expiresAt},
		}},
	}

	got := formatSavedAuthAccountRow(1, account, len(account.Email), 0, true, now)
	want := "[_] 1. codingmase@gmail.com | session: 2% left (5d 3h) | 1 reset credit (2026-07-20)"
	if got != want {
		t.Fatalf("row = %q, want %q", got, want)
	}
}

func TestSingleWindowRowsAlignResetCreditsColumn(t *testing.T) {
	now := time.Date(2026, 7, 18, 0, 0, 0, 0, time.UTC)
	expiresAt := time.Date(2026, 7, 27, 0, 0, 0, 0, time.UTC)
	resetCredits := &CodexResetCreditsResponse{Credits: []CodexResetCredit{
		{ID: "first", Status: "available", ExpiresAt: &expiresAt},
	}}
	accounts := []SavedAuthAccount{
		{
			Email: "first@gmail.com",
			Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{
				PrimaryWindow: &CodexUsageWindow{UsedPercent: 98, ResetAt: now.Add(5 * 24 * time.Hour).Unix()},
			}},
			ResetCredits: resetCredits,
		},
		{
			Email: "second@gmail.com",
			Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{
				PrimaryWindow: &CodexUsageWindow{UsedPercent: 6, ResetAt: now.Add(5 * 24 * time.Hour).Unix()},
			}},
			ResetCredits: resetCredits,
		},
	}

	emailWidth := maxSavedAuthEmailWidth(accounts)
	sessionWidth := maxSavedAuthSessionUsageWidth(accounts, now)
	first := formatSavedAuthAccountRow(1, accounts[0], emailWidth, sessionWidth, true, now)
	second := formatSavedAuthAccountRow(2, accounts[1], emailWidth, sessionWidth, true, now)
	wantFirst := "[_] 1. first@gmail.com  | session: 2% left (5d)  | 1 reset credit (2026-07-27)"
	wantSecond := "[_] 2. second@gmail.com | session: 94% left (5d) | 1 reset credit (2026-07-27)"
	if first != wantFirst {
		t.Fatalf("first row = %q, want %q", first, wantFirst)
	}
	if second != wantSecond {
		t.Fatalf("second row = %q, want %q", second, wantSecond)
	}
}

func TestUsageRowsMarkMaxingRecommendationInAlignedColumn(t *testing.T) {
	now := time.Date(2026, 7, 18, 0, 0, 0, 0, time.UTC)
	accounts := []SavedAuthAccount{
		{
			Email: "first@gmail.com",
			Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{PrimaryWindow: &CodexUsageWindow{
				UsedPercent: 4,
				ResetAt:     now.Add(4 * time.Hour).Unix(),
			}}},
		},
		{
			Email: "second@gmail.com",
			Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{PrimaryWindow: &CodexUsageWindow{
				UsedPercent: 3,
				ResetAt:     now.Add(2 * time.Hour).Unix(),
			}}},
		},
		{
			Email: "third@gmail.com",
			Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{PrimaryWindow: &CodexUsageWindow{
				UsedPercent: 10,
				ResetAt:     now.Add(time.Hour).Unix(),
			}}},
		},
	}

	rows := formatSavedAuthAccountRows(accounts, true, now)
	if len(rows) != 3 {
		t.Fatalf("len(rows) = %d, want 3", len(rows))
	}
	if !strings.HasSuffix(rows[0], " | -") || !strings.HasSuffix(rows[2], " | -") {
		t.Fatalf("non-recommended rows = %q / %q, want '-' markers", rows[0], rows[2])
	}
	if !strings.HasSuffix(rows[1], " | recommended") {
		t.Fatalf("recommended row = %q, want recommended marker", rows[1])
	}
	separator := strings.LastIndex(rows[0], " | ")
	for i, row := range rows[1:] {
		if got := strings.LastIndex(row, " | "); got != separator {
			t.Fatalf("row %d recommendation separator = %d, want %d", i+2, got, separator)
		}
	}
}

func TestParseLoadArgs(t *testing.T) {
	tests := []struct {
		name          string
		args          []string
		wantIndex     int
		wantNoRestart bool
		wantErr       bool
	}{
		{
			name:      "index only",
			args:      []string{"1"},
			wantIndex: 1,
		},
		{
			name:          "no restart after index",
			args:          []string{"1", "--no-restart"},
			wantIndex:     1,
			wantNoRestart: true,
		},
		{
			name:          "no restart before index",
			args:          []string{"--no-restart", "1"},
			wantIndex:     1,
			wantNoRestart: true,
		},
		{
			name:    "missing index",
			args:    []string{"--no-restart"},
			wantErr: true,
		},
		{
			name:    "duplicate index",
			args:    []string{"1", "2"},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index, noRestart, err := parseLoadArgs(tt.args)
			if tt.wantErr {
				if err == nil {
					t.Fatal("parseLoadArgs returned nil error")
				}
				return
			}

			if err != nil {
				t.Fatalf("parseLoadArgs returned error: %v", err)
			}
			if index != tt.wantIndex || noRestart != tt.wantNoRestart {
				t.Fatalf("parseLoadArgs = (%d, %t), want (%d, %t)", index, noRestart, tt.wantIndex, tt.wantNoRestart)
			}
		})
	}
}

func TestParseNextArgs(t *testing.T) {
	tests := []struct {
		name          string
		args          []string
		wantNoRestart bool
		wantErr       bool
	}{
		{
			name: "no args",
		},
		{
			name:          "no restart",
			args:          []string{"--no-restart"},
			wantNoRestart: true,
		},
		{
			name:    "unknown arg",
			args:    []string{"1"},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			noRestart, err := parseNoRestartArgs("next", tt.args)
			if tt.wantErr {
				if err == nil {
					t.Fatal("parseNoRestartArgs returned nil error")
				}
				return
			}

			if err != nil {
				t.Fatalf("parseNoRestartArgs returned error: %v", err)
			}
			if noRestart != tt.wantNoRestart {
				t.Fatalf("noRestart = %t, want %t", noRestart, tt.wantNoRestart)
			}
		})
	}
}

func TestParseMaxingArgs(t *testing.T) {
	noRestart, err := parseNoRestartArgs("maxing", []string{"--no-restart"})
	if err != nil {
		t.Fatalf("parseNoRestartArgs returned error: %v", err)
	}
	if !noRestart {
		t.Fatal("noRestart = false, want true")
	}

	if _, err := parseNoRestartArgs("maxing", []string{"unexpected"}); err == nil {
		t.Fatal("parseNoRestartArgs returned nil error for unexpected argument")
	}
}
