package main

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestEmailFromIDToken(t *testing.T) {
	token := testJWT(`{"alg":"none"}`, `{"email":"codingmase@gmail.com"}`)

	email, err := EmailFromIDToken(token)
	if err != nil {
		t.Fatalf("EmailFromIDToken returned error: %v", err)
	}

	if email != "codingmase@gmail.com" {
		t.Fatalf("email = %q, want %q", email, "codingmase@gmail.com")
	}
}

func TestSaveAuthCreatesSwitchDirAndCopiesAuthByEmail(t *testing.T) {
	homeDir := t.TempDir()
	codexDir := filepath.Join(homeDir, codexDirName)
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatalf("create codex dir: %v", err)
	}

	authJSON := `{
  "auth_mode": "chatgpt",
  "OPENAI_API_KEY": null,
  "tokens": {
    "id_token": "` + testJWT(`{"alg":"none"}`, `{"email":"codingmase@gmail.com"}`) + `",
    "access_token": "access",
    "refresh_token": "refresh",
    "account_id": "account"
  },
  "last_refresh": "2026-05-21T05:41:59.325633Z"
}`

	sourcePath := filepath.Join(codexDir, authFileName)
	if err := os.WriteFile(sourcePath, []byte(authJSON), 0o600); err != nil {
		t.Fatalf("write auth file: %v", err)
	}

	result, err := SaveAuth(homeDir)
	if err != nil {
		t.Fatalf("SaveAuth returned error: %v", err)
	}

	wantPath := filepath.Join(homeDir, switchDirName, "codingmase@gmail.com.auth.json")
	if result.DestinationPath != wantPath {
		t.Fatalf("destination path = %q, want %q", result.DestinationPath, wantPath)
	}

	copied, err := os.ReadFile(wantPath)
	if err != nil {
		t.Fatalf("read copied auth: %v", err)
	}

	if string(copied) != authJSON {
		t.Fatal("copied auth content does not match source")
	}
}

func TestSaveAuthReturnsLoginMessageWhenAuthFileDoesNotExist(t *testing.T) {
	_, err := SaveAuth(t.TempDir())
	if err == nil {
		t.Fatal("SaveAuth returned nil error")
	}

	if err.Error() != loginRequiredError {
		t.Fatalf("error = %q, want %q", err.Error(), loginRequiredError)
	}

	if errors.Is(err, os.ErrNotExist) {
		t.Fatal("error should be the user-facing login message, not the raw missing file error")
	}
}

func TestLogoutSavesCurrentAuthThenDeletesCodexAuth(t *testing.T) {
	homeDir := t.TempDir()
	authJSON := mustWriteAuthFile(t, homeDir, "codingmase@gmail.com")

	result, err := Logout(homeDir)
	if err != nil {
		t.Fatalf("Logout returned error: %v", err)
	}

	if result.Email != "codingmase@gmail.com" {
		t.Fatalf("email = %q, want codingmase@gmail.com", result.Email)
	}

	if _, err := os.Stat(filepath.Join(homeDir, codexDirName, authFileName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("auth file stat error = %v, want missing file", err)
	}

	savedAuth, err := os.ReadFile(savedAuthPath(homeDir, "codingmase@gmail.com"))
	if err != nil {
		t.Fatalf("read saved auth: %v", err)
	}
	if string(savedAuth) != authJSON {
		t.Fatal("saved auth does not match deleted auth")
	}
}

func TestLogoutReturnsLoginMessageWhenAuthFileDoesNotExist(t *testing.T) {
	_, err := Logout(t.TempDir())
	if err == nil {
		t.Fatal("Logout returned nil error")
	}
	if err.Error() != loginRequiredError {
		t.Fatalf("error = %q, want %q", err.Error(), loginRequiredError)
	}
}

func TestListSavedAuthEmails(t *testing.T) {
	homeDir := t.TempDir()
	switchDir := filepath.Join(homeDir, switchDirName)
	if err := os.MkdirAll(switchDir, 0o700); err != nil {
		t.Fatalf("create switch dir: %v", err)
	}

	files := []string{
		"jhone@gmail.com.auth.json",
		"ignore.txt",
		"codingmase@gmail.com.auth.json",
		".auth.json",
	}
	for _, file := range files {
		if err := os.WriteFile(filepath.Join(switchDir, file), []byte("{}"), 0o600); err != nil {
			t.Fatalf("write %s: %v", file, err)
		}
	}

	emails, err := ListSavedAuthEmails(homeDir)
	if err != nil {
		t.Fatalf("ListSavedAuthEmails returned error: %v", err)
	}

	want := []string{"codingmase@gmail.com", "jhone@gmail.com"}
	if !reflect.DeepEqual(emails, want) {
		t.Fatalf("emails = %#v, want %#v", emails, want)
	}
}

func TestListSavedAuthAccountsMarksActiveAccount(t *testing.T) {
	homeDir := t.TempDir()
	mustWriteAuthFile(t, homeDir, "jhone@gmail.com")

	switchDir := filepath.Join(homeDir, switchDirName)
	if err := os.MkdirAll(switchDir, 0o700); err != nil {
		t.Fatalf("create switch dir: %v", err)
	}

	files := []string{
		"jhone@gmail.com.auth.json",
		"codingmase@gmail.com.auth.json",
	}
	for _, file := range files {
		if err := os.WriteFile(filepath.Join(switchDir, file), []byte("{}"), 0o600); err != nil {
			t.Fatalf("write %s: %v", file, err)
		}
	}

	accounts, err := ListSavedAuthAccounts(homeDir)
	if err != nil {
		t.Fatalf("ListSavedAuthAccounts returned error: %v", err)
	}

	want := []SavedAuthAccount{
		{Email: "codingmase@gmail.com", IsActive: false},
		{Email: "jhone@gmail.com", IsActive: true},
	}
	if !reflect.DeepEqual(accounts, want) {
		t.Fatalf("accounts = %#v, want %#v", accounts, want)
	}
}

func TestListSavedAuthAccountsDoesNotMarkActiveWhenAuthFileDoesNotExist(t *testing.T) {
	homeDir := t.TempDir()
	switchDir := filepath.Join(homeDir, switchDirName)
	if err := os.MkdirAll(switchDir, 0o700); err != nil {
		t.Fatalf("create switch dir: %v", err)
	}

	files := []string{
		"jhone@gmail.com.auth.json",
		"codingmase@gmail.com.auth.json",
	}
	for _, file := range files {
		if err := os.WriteFile(filepath.Join(switchDir, file), []byte("{}"), 0o600); err != nil {
			t.Fatalf("write %s: %v", file, err)
		}
	}

	accounts, err := ListSavedAuthAccounts(homeDir)
	if err != nil {
		t.Fatalf("ListSavedAuthAccounts returned error: %v", err)
	}

	want := []SavedAuthAccount{
		{Email: "codingmase@gmail.com", IsActive: false},
		{Email: "jhone@gmail.com", IsActive: false},
	}
	if !reflect.DeepEqual(accounts, want) {
		t.Fatalf("accounts = %#v, want %#v", accounts, want)
	}
}

func TestListSavedAuthEmailsReturnsEmptyWhenSwitchDirDoesNotExist(t *testing.T) {
	emails, err := ListSavedAuthEmails(t.TempDir())
	if err != nil {
		t.Fatalf("ListSavedAuthEmails returned error: %v", err)
	}

	if len(emails) != 0 {
		t.Fatalf("emails = %#v, want empty list", emails)
	}
}

func TestLoadSavedAuthCopiesSelectedAccountAndSavesCurrentSession(t *testing.T) {
	homeDir := t.TempDir()
	currentAuth := mustWriteAuthFile(t, homeDir, "current@gmail.com")
	targetAuth := testAuthJSON("target@gmail.com")
	otherAuth := testAuthJSON("other@gmail.com")

	mustWriteSavedAuthFile(t, homeDir, "target@gmail.com", targetAuth)
	mustWriteSavedAuthFile(t, homeDir, "other@gmail.com", otherAuth)

	result, err := LoadSavedAuth(homeDir, 2)
	if err != nil {
		t.Fatalf("LoadSavedAuth returned error: %v", err)
	}

	if !result.Loaded || result.Email != "target@gmail.com" {
		t.Fatalf("result = %#v, want loaded target@gmail.com", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != targetAuth {
		t.Fatal("active auth was not replaced with selected saved auth")
	}

	savedCurrent, err := os.ReadFile(savedAuthPath(homeDir, "current@gmail.com"))
	if err != nil {
		t.Fatalf("read saved current auth: %v", err)
	}
	if string(savedCurrent) != currentAuth {
		t.Fatal("current auth was not saved before loading target")
	}
}

func TestLoadSavedAuthDoesNothingWhenSelectedAccountIsAlreadyActive(t *testing.T) {
	homeDir := t.TempDir()
	currentAuth := mustWriteAuthFile(t, homeDir, "current@gmail.com")
	mustWriteSavedAuthFile(t, homeDir, "current@gmail.com", testAuthJSON("current@gmail.com"))

	result, err := LoadSavedAuth(homeDir, 1)
	if err != nil {
		t.Fatalf("LoadSavedAuth returned error: %v", err)
	}

	if !result.AlreadyActive || result.Loaded {
		t.Fatalf("result = %#v, want already active without load", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != currentAuth {
		t.Fatal("active auth should not change when selected account is already active")
	}
}

func TestLoadSavedAuthWorksWhenCurrentAuthFileDoesNotExist(t *testing.T) {
	homeDir := t.TempDir()
	targetAuth := testAuthJSON("target@gmail.com")
	mustWriteSavedAuthFile(t, homeDir, "target@gmail.com", targetAuth)

	result, err := LoadSavedAuth(homeDir, 1)
	if err != nil {
		t.Fatalf("LoadSavedAuth returned error: %v", err)
	}

	if !result.Loaded || result.Email != "target@gmail.com" {
		t.Fatalf("result = %#v, want loaded target@gmail.com", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != targetAuth {
		t.Fatal("active auth was not created from selected saved auth")
	}
}

func TestLoadSavedAuthReturnsErrorForMissingAccountNumber(t *testing.T) {
	homeDir := t.TempDir()
	mustWriteSavedAuthFile(t, homeDir, "target@gmail.com", testAuthJSON("target@gmail.com"))

	_, err := LoadSavedAuth(homeDir, 2)
	if err == nil {
		t.Fatal("LoadSavedAuth returned nil error")
	}
}

func TestNextSavedAuthLoadsNextAccount(t *testing.T) {
	homeDir := t.TempDir()
	mustWriteAuthFile(t, homeDir, "a@gmail.com")
	targetAuth := testAuthJSON("b@gmail.com")

	mustWriteSavedAuthFile(t, homeDir, "a@gmail.com", testAuthJSON("a@gmail.com"))
	mustWriteSavedAuthFile(t, homeDir, "b@gmail.com", targetAuth)

	result, err := NextSavedAuth(homeDir)
	if err != nil {
		t.Fatalf("NextSavedAuth returned error: %v", err)
	}

	if !result.Loaded || result.Email != "b@gmail.com" {
		t.Fatalf("result = %#v, want loaded b@gmail.com", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != targetAuth {
		t.Fatal("active auth was not replaced with next saved auth")
	}
}

func TestNextSavedAuthWrapsToFirstAccount(t *testing.T) {
	homeDir := t.TempDir()
	mustWriteAuthFile(t, homeDir, "b@gmail.com")
	targetAuth := testAuthJSON("a@gmail.com")

	mustWriteSavedAuthFile(t, homeDir, "a@gmail.com", targetAuth)
	mustWriteSavedAuthFile(t, homeDir, "b@gmail.com", testAuthJSON("b@gmail.com"))

	result, err := NextSavedAuth(homeDir)
	if err != nil {
		t.Fatalf("NextSavedAuth returned error: %v", err)
	}

	if !result.Loaded || result.Email != "a@gmail.com" {
		t.Fatalf("result = %#v, want loaded a@gmail.com", result)
	}
}

func TestNextSavedAuthLoadsFirstAccountWhenCurrentAuthFileDoesNotExist(t *testing.T) {
	homeDir := t.TempDir()
	targetAuth := testAuthJSON("a@gmail.com")

	mustWriteSavedAuthFile(t, homeDir, "a@gmail.com", targetAuth)
	mustWriteSavedAuthFile(t, homeDir, "b@gmail.com", testAuthJSON("b@gmail.com"))

	result, err := NextSavedAuth(homeDir)
	if err != nil {
		t.Fatalf("NextSavedAuth returned error: %v", err)
	}

	if !result.Loaded || result.Email != "a@gmail.com" {
		t.Fatalf("result = %#v, want loaded a@gmail.com", result)
	}
}

func TestNextSavedAuthDoesNothingWithOneSavedAccount(t *testing.T) {
	homeDir := t.TempDir()
	currentAuth := mustWriteAuthFile(t, homeDir, "current@gmail.com")
	mustWriteSavedAuthFile(t, homeDir, "only@gmail.com", testAuthJSON("only@gmail.com"))

	result, err := NextSavedAuth(homeDir)
	if err != nil {
		t.Fatalf("NextSavedAuth returned error: %v", err)
	}

	if result.Loaded || !result.AlreadyActive {
		t.Fatalf("result = %#v, want no load", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != currentAuth {
		t.Fatal("active auth should not change when only one saved account exists")
	}
}

func TestSelectMaxingAccountPrefersOver95PercentThenEarliestReset(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	accounts := []SavedAuthAccount{
		maxingTestAccount(4, 96, now),
		maxingTestAccount(2, 97, now),
		maxingTestAccount(1, 90, now),
	}

	index, err := selectMaxingAccountIndex(accounts, now)
	if err != nil {
		t.Fatalf("selectMaxingAccountIndex returned error: %v", err)
	}
	if index != 1 {
		t.Fatalf("index = %d, want 1", index)
	}
}

func TestSelectMaxingAccountUsesNearestResetWhenNoneExceed95Percent(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	accounts := []SavedAuthAccount{
		maxingTestAccount(4, 95, now),
		maxingTestAccount(1, 40, now),
		maxingTestAccount(2, 90, now),
	}

	index, err := selectMaxingAccountIndex(accounts, now)
	if err != nil {
		t.Fatalf("selectMaxingAccountIndex returned error: %v", err)
	}
	if index != 1 {
		t.Fatalf("index = %d, want 1", index)
	}
}

func TestSelectMaxingAccountSkipsUnavailableUsage(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	accounts := []SavedAuthAccount{
		{UsageError: "unavailable"},
		{Usage: &CodexUsageResponse{}},
		maxingTestAccount(-1, 99, now),
	}

	if _, err := selectMaxingAccountIndex(accounts, now); err == nil {
		t.Fatal("selectMaxingAccountIndex returned nil error")
	}
}

func TestMaxingSavedAuthLoadsSelectedAccount(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	homeDir := t.TempDir()
	mustWriteAuthFile(t, homeDir, "a@gmail.com")

	aAuth := strings.Replace(testAuthJSON("a@gmail.com"), `"access_token": "access"`, `"access_token": "a-token"`, 1)
	bAuth := strings.Replace(testAuthJSON("b@gmail.com"), `"access_token": "access"`, `"access_token": "b-token"`, 1)
	cAuth := strings.Replace(testAuthJSON("c@gmail.com"), `"access_token": "access"`, `"access_token": "c-token"`, 1)
	mustWriteSavedAuthFile(t, homeDir, "a@gmail.com", aAuth)
	mustWriteSavedAuthFile(t, homeDir, "b@gmail.com", bAuth)
	mustWriteSavedAuthFile(t, homeDir, "c@gmail.com", cAuth)

	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		var usedPercent float64
		var resetAt int64
		switch request.Header.Get("Authorization") {
		case "Bearer a-token":
			usedPercent, resetAt = 4, now.Add(4*time.Hour).Unix()
		case "Bearer b-token":
			usedPercent, resetAt = 3, now.Add(2*time.Hour).Unix()
		case "Bearer c-token":
			usedPercent, resetAt = 10, now.Add(time.Hour).Unix()
		default:
			return jsonResponse(http.StatusUnauthorized, `{}`), nil
		}
		body := fmt.Sprintf(`{"rate_limit":{"primary_window":{"used_percent":%g,"reset_at":%d}}}`, usedPercent, resetAt)
		return jsonResponse(http.StatusOK, body), nil
	})}

	result, err := MaxingSavedAuth(homeDir, CodexUsageClient{HTTPClient: client}, now)
	if err != nil {
		t.Fatalf("MaxingSavedAuth returned error: %v", err)
	}
	if !result.Loaded || result.Email != "b@gmail.com" {
		t.Fatalf("result = %#v, want loaded b@gmail.com", result)
	}

	activeAuth, err := os.ReadFile(filepath.Join(homeDir, codexDirName, authFileName))
	if err != nil {
		t.Fatalf("read active auth: %v", err)
	}
	if string(activeAuth) != bAuth {
		t.Fatal("active auth was not replaced with the selected account")
	}
}

func maxingTestAccount(resetHours int, remaining float64, now time.Time) SavedAuthAccount {
	return SavedAuthAccount{Usage: &CodexUsageResponse{RateLimit: CodexRateLimitDetails{
		PrimaryWindow: &CodexUsageWindow{
			UsedPercent: 100 - remaining,
			ResetAt:     now.Add(time.Duration(resetHours) * time.Hour).Unix(),
		},
	}}}
}

func mustWriteAuthFile(t *testing.T, homeDir, email string) string {
	t.Helper()

	codexDir := filepath.Join(homeDir, codexDirName)
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatalf("create codex dir: %v", err)
	}

	authJSON := testAuthJSON(email)
	if err := os.WriteFile(filepath.Join(codexDir, authFileName), []byte(authJSON), 0o600); err != nil {
		t.Fatalf("write auth file: %v", err)
	}

	return authJSON
}

func mustWriteSavedAuthFile(t *testing.T, homeDir, email, authJSON string) {
	t.Helper()

	switchDir := filepath.Join(homeDir, switchDirName)
	if err := os.MkdirAll(switchDir, 0o700); err != nil {
		t.Fatalf("create switch dir: %v", err)
	}

	if err := os.WriteFile(savedAuthPath(homeDir, email), []byte(authJSON), 0o600); err != nil {
		t.Fatalf("write saved auth file: %v", err)
	}
}

func testAuthJSON(email string) string {
	return `{
  "auth_mode": "chatgpt",
  "OPENAI_API_KEY": null,
  "tokens": {
    "id_token": "` + testJWT(`{"alg":"none"}`, `{"email":"`+email+`"}`) + `",
    "access_token": "access",
    "refresh_token": "refresh",
    "account_id": "account"
  },
  "last_refresh": "2026-05-21T05:41:59.325633Z"
}`
}

func testJWT(header, payload string) string {
	return base64.RawURLEncoding.EncodeToString([]byte(header)) + "." +
		base64.RawURLEncoding.EncodeToString([]byte(payload)) + ".signature"
}

func TestEmailFromIDTokenRejectsPathsAsEmail(t *testing.T) {
	for _, email := range []string{"../escape@x.com", "a/b@x.com", "..", "."} {
		if _, err := EmailFromIDToken(testJWT(`{"alg":"none"}`, `{"email":"`+email+`"}`)); err == nil {
			t.Fatalf("EmailFromIDToken(%q) returned nil error", email)
		}
	}
}

func TestSaveAuthReplacesLooseSavedFileWithPrivateOne(t *testing.T) {
	homeDir := t.TempDir()
	mustWriteAuthFile(t, homeDir, "me@gmail.com")
	mustWriteSavedAuthFile(t, homeDir, "me@gmail.com", "old")
	if err := os.Chmod(savedAuthPath(homeDir, "me@gmail.com"), 0o644); err != nil {
		t.Fatal(err)
	}

	if _, err := SaveAuth(homeDir); err != nil {
		t.Fatalf("SaveAuth returned error: %v", err)
	}

	info, err := os.Stat(savedAuthPath(homeDir, "me@gmail.com"))
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("saved auth mode = %o, want 600", perm)
	}
	entries, _ := os.ReadDir(filepath.Join(homeDir, switchDirName))
	if len(entries) != 1 {
		t.Fatalf("switch dir has %d entries, want only the saved file", len(entries))
	}
}
