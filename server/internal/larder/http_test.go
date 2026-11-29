package larder

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

type testEnv struct {
	t    *testing.T
	db   *sql.DB
	srv  *server
	h    http.Handler
	now  time.Time
	logs *bytes.Buffer
}

func newTestEnv(t *testing.T) *testEnv {
	e := &testEnv{t: t, db: testDB(t), now: testNow, logs: &bytes.Buffer{}}
	e.srv = newServer(e.db, "https://lists.example.test", false, slog.New(slog.NewTextHandler(e.logs, nil)))
	e.srv.now = func() time.Time { return e.now }
	e.h = e.srv.routes()
	return e
}

func (e *testEnv) call(method, path, token string, body any) *httptest.ResponseRecorder {
	e.t.Helper()
	var b bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&b).Encode(body); err != nil {
			e.t.Fatal(err)
		}
	}
	r := httptest.NewRequest(method, path, &b)
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	return w
}

// member creates a member and an invite in the database, then redeems it over HTTP.
func (e *testEnv) member(name string, admin bool) (memberID, token string) {
	e.t.Helper()
	var code string
	err := withTx(e.db, func(tx *sql.Tx) (err error) {
		if memberID, err = createMember(tx, name, admin, e.now); err != nil {
			return err
		}
		code, _, err = createInvite(tx, memberID, nil, e.now, 24*time.Hour)
		return err
	})
	if err != nil {
		e.t.Fatal(err)
	}
	var resp struct {
		Token string `json:"token"`
	}
	e.decode(e.call("POST", "/v1/invites/redeem", "", map[string]string{"code": code, "device_name": "Phone"}), http.StatusOK, &resp)
	return memberID, resp.Token
}

// decode checks the status and decodes the body into v.
func (e *testEnv) decode(w *httptest.ResponseRecorder, status int, v any) {
	e.t.Helper()
	if w.Code != status {
		e.t.Fatalf("status %d %s, want %d", w.Code, w.Body, status)
	}
	if err := json.Unmarshal(w.Body.Bytes(), v); err != nil {
		e.t.Fatalf("decode %s: %v", w.Body, err)
	}
}

// wantInvalid checks for a 400 whose body is exactly {"error": "invalid", "detail": detail}.
func (e *testEnv) wantInvalid(w *httptest.ResponseRecorder, detail string) {
	e.t.Helper()
	var body map[string]any
	json.Unmarshal(w.Body.Bytes(), &body)
	if want := map[string]any{"error": "invalid", "detail": detail}; w.Code != http.StatusBadRequest || !reflect.DeepEqual(body, want) {
		e.t.Errorf("got %d %s, want 400 %v", w.Code, w.Body, want)
	}
}

// wantError checks the status and the error code in the body.
func (e *testEnv) wantError(w *httptest.ResponseRecorder, status int, code string) {
	e.t.Helper()
	var body struct {
		Error string `json:"error"`
	}
	json.Unmarshal(w.Body.Bytes(), &body)
	if w.Code != status || body.Error != code {
		e.t.Errorf("got %d %s, want %d %q", w.Code, w.Body, status, code)
	}
}

func (e *testEnv) wantStatus(w *httptest.ResponseRecorder, status int) {
	e.t.Helper()
	if w.Code != status {
		e.t.Errorf("got %d %s, want %d", w.Code, w.Body, status)
	}
}

type inviteResponse struct {
	ID        string `json:"id"`
	URL       string `json:"url"`
	ExpiresAt string `json:"expires_at"`
	MemberID  string `json:"member_id"`
}

// invite posts body to /v1/invites, wants 201 and returns the response and the code from its URL.
func (e *testEnv) invite(token string, body any) (inviteResponse, string) {
	e.t.Helper()
	var resp inviteResponse
	e.decode(e.call("POST", "/v1/invites", token, body), http.StatusCreated, &resp)
	_, code, _ := strings.Cut(resp.URL, "&code=")
	return resp, code
}

// hookReader runs hook on its first Read. Handlers read the body only after
// authentication has committed, so hook can change the database in between.
type hookReader struct {
	hook func()
	io.Reader
}

func (h *hookReader) Read(p []byte) (int, error) {
	if h.hook != nil {
		h.hook()
		h.hook = nil
	}
	return h.Reader.Read(p)
}

// callHooked is call with hook run when the handler starts reading the body.
func (e *testEnv) callHooked(hook func(), method, path, token string, body any) *httptest.ResponseRecorder {
	e.t.Helper()
	b, err := json.Marshal(body)
	if err != nil {
		e.t.Fatal(err)
	}
	r := httptest.NewRequest(method, path, &hookReader{hook, bytes.NewReader(b)})
	r.Header.Set("Authorization", "Bearer "+token)
	w := httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	return w
}

func redeemBody(code string) map[string]string {
	return map[string]string{"code": code, "device_name": "Phone"}
}

func TestRedeemThenSignOut(t *testing.T) {
	e := newTestEnv(t)
	var alex, code string
	err := withTx(e.db, func(tx *sql.Tx) error {
		alex = mustCreateMember(t, tx, "Alex", true)
		code = mustCreateInvite(t, tx, alex)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}

	w := e.call("POST", "/v1/invites/redeem", "", redeemBody(code))
	if ct, cc := w.Header().Get("Content-Type"), w.Header().Get("Cache-Control"); ct != "application/json" || cc != "no-store" {
		t.Errorf("Content-Type %q, Cache-Control %q; want application/json, no-store", ct, cc)
	}
	var resp struct {
		Token    string `json:"token"`
		MemberID string `json:"member_id"`
		DeviceID string `json:"device_id"`
	}
	e.decode(w, http.StatusOK, &resp)
	if resp.Token == "" || resp.MemberID != alex || !validID(resp.DeviceID) {
		t.Fatalf("redeem = %+v, want a token, member %s and a device id", resp, alex)
	}

	w = e.call("POST", "/v1/signout", resp.Token, nil)
	if w.Code != http.StatusNoContent || w.Body.Len() != 0 {
		t.Errorf("signout: %d %q, want 204 with no body", w.Code, w.Body)
	}
	e.wantError(e.call("POST", "/v1/signout", resp.Token, nil), http.StatusUnauthorized, "unauthorized")
}

func TestAuthRequired(t *testing.T) {
	e := newTestEnv(t)
	id := newID()
	for _, route := range []string{
		"POST /v1/invites",
		"POST /v1/invites/revoke",
		"GET /v1/invites",
		"DELETE /v1/invites/" + id,
		"POST /v1/invites/clear",
		"POST /v1/signout",
		"DELETE /v1/account",
		"POST /v1/sync",
		"GET /v1/admin/members",
		"PATCH /v1/admin/members/" + id,
		"DELETE /v1/admin/members/" + id,
		"DELETE /v1/admin/devices/" + id,
	} {
		method, path, _ := strings.Cut(route, " ")
		e.wantError(e.call(method, path, "", map[string]any{}), http.StatusUnauthorized, "missing_token")
		e.wantError(e.call(method, path, "x.y", map[string]any{}), http.StatusUnauthorized, "unauthorized")
	}

	// A valid token only counts with the Bearer scheme.
	_, token := e.member("Alex", true)
	r := httptest.NewRequest("GET", "/v1/admin/members", nil)
	r.Header.Set("Authorization", "Token "+token)
	w := httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	e.wantError(w, http.StatusUnauthorized, "missing_token")
}

func TestVersionRoute(t *testing.T) {
	e := newTestEnv(t)
	// No token, and a bad one, which the route ignores.
	for _, token := range []string{"", "x.y"} {
		w := e.call("GET", "/v1/version", token, nil)
		if ct, cc := w.Header().Get("Content-Type"), w.Header().Get("Cache-Control"); w.Code != http.StatusOK || ct != "application/json" || cc != "no-store" {
			t.Fatalf("token %q: %d, Content-Type %q, Cache-Control %q", token, w.Code, ct, cc)
		}
		if want := `{"version":"` + version + `"}` + "\n"; w.Body.String() != want {
			t.Fatalf("token %q: body %q, want %q", token, w.Body, want)
		}
	}
}

func TestVersionNotRateLimited(t *testing.T) {
	e := newTestEnv(t)
	// Past the sync limit of 120, the highest one, from one client in one window.
	for i := range 130 {
		if w := e.call("GET", "/v1/version", "", nil); w.Code != http.StatusOK {
			t.Fatalf("call %d: %d %s", i+1, w.Code, w.Body)
		}
	}
}

func TestRedeemRateLimited(t *testing.T) {
	e := newTestEnv(t)
	var code string
	err := withTx(e.db, func(tx *sql.Tx) error {
		code = mustCreateInvite(t, tx, mustCreateMember(t, tx, "Alex", true))
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	bogus := redeemBody(newID() + ".bogus")
	for range 10 {
		e.wantError(e.call("POST", "/v1/invites/redeem", "", bogus), http.StatusUnauthorized, "invalid_invite")
	}
	// The limit comes first, so even a valid code is refused.
	e.wantError(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("POST", "/v1/invites/redeem", "", nil), http.StatusTooManyRequests, "rate_limited") // before the body is read

	e.now = e.now.Add(time.Minute)
	e.wantError(e.call("POST", "/v1/invites/redeem", "", bogus), http.StatusUnauthorized, "invalid_invite")
	e.wantStatus(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusOK)
}

// redeemFrom sends a redeem request from remote with the given X-Forwarded-For lines.
func (e *testEnv) redeemFrom(remote string, code string, xff ...string) *httptest.ResponseRecorder {
	e.t.Helper()
	var b bytes.Buffer
	if err := json.NewEncoder(&b).Encode(redeemBody(code)); err != nil {
		e.t.Fatal(err)
	}
	r := httptest.NewRequest("POST", "/v1/invites/redeem", &b)
	r.RemoteAddr = remote
	for _, v := range xff {
		r.Header.Add("X-Forwarded-For", v)
	}
	w := httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	return w
}

// exhaust spends the 10 attempts of the client behind remote.
func (e *testEnv) exhaust(remote string, xff ...string) {
	e.t.Helper()
	for range 10 {
		e.wantError(e.redeemFrom(remote, newID()+".bogus", xff...), http.StatusUnauthorized, "invalid_invite")
	}
}

func (e *testEnv) limited(remote string, xff ...string) bool {
	e.t.Helper()
	return e.redeemFrom(remote, newID()+".bogus", xff...).Code == http.StatusTooManyRequests
}

func TestRedeemRateLimitPerClient(t *testing.T) {
	e := newTestEnv(t)
	var code string
	err := withTx(e.db, func(tx *sql.Tx) error {
		code = mustCreateInvite(t, tx, mustCreateMember(t, tx, "Alex", true))
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	e.exhaust("192.0.2.1:1234")
	e.wantError(e.redeemFrom("192.0.2.1:1234", newID()+".bogus"), http.StatusTooManyRequests, "rate_limited")
	w := e.redeemFrom("192.0.2.2:1234", code)
	e.wantStatus(w, http.StatusOK)
	if !strings.Contains(w.Body.String(), "token") {
		t.Errorf("body %q has no token", w.Body.String())
	}
}

func TestRedeemRateLimitIPv6(t *testing.T) {
	e := newTestEnv(t)
	e.exhaust("[2001:db8:1:2::1]:1234")
	if !e.limited("[2001:db8:1:2:ffff::2]:1234") {
		t.Error("same /64 not limited")
	}
	if e.limited("[2001:db8:1:3::1]:1234") {
		t.Error("other /64 limited")
	}
	e.exhaust("192.0.2.1:1234")
	if !e.limited("[::ffff:192.0.2.1]:1234") {
		t.Error("mapped address does not share its IPv4 budget")
	}
}

func TestRedeemRateLimitTrustProxyOff(t *testing.T) {
	e := newTestEnv(t)
	e.exhaust("192.0.2.1:1234", "198.51.100.1")
	if !e.limited("192.0.2.1:1234", "198.51.100.2") {
		t.Error("X-Forwarded-For changed the client with the switch off")
	}
}

func TestRedeemRateLimitTrustProxyOn(t *testing.T) {
	e := newTestEnv(t)
	e.srv.trustProxy = true
	e.exhaust("192.0.2.1:1234", "203.0.113.9, 198.51.100.1")
	for name, xff := range map[string][]string{
		"forged earlier entry": {"203.0.113.77, 198.51.100.1"},
		"earlier line":         {"203.0.113.78", "198.51.100.1"},
		"padding":              {"198.51.100.1 \t"},
	} {
		if !e.limited("192.0.2.9:1234", xff...) {
			t.Errorf("%s: not limited", name)
		}
	}
	if e.limited("192.0.2.1:1234", "198.51.100.2") {
		t.Error("another last entry shares the budget")
	}
	if e.limited("192.0.2.1:1234", "198.51.100.3, 198.51.100.1", "198.51.100.4") {
		t.Error("earlier line used")
	}
}

func TestRedeemRateLimitTrustProxyFallback(t *testing.T) {
	e := newTestEnv(t)
	e.srv.trustProxy = true
	e.exhaust("192.0.2.1:1234")
	for _, xff := range [][]string{nil, {"unknown"}, {"198.51.100.7:443"}, {""}, {"198.51.100.1,"}, {"[2001:db8::1]"}, {"example.test"}} {
		if !e.limited("192.0.2.1:1234", xff...) {
			t.Errorf("xff %q: not counted as the connection", xff)
		}
	}
}

func TestClientKeyUnparsableRemoteAddr(t *testing.T) {
	r := httptest.NewRequest("GET", "/", nil)
	r.RemoteAddr = "not-an-address"
	if got := clientKey(r, true); got != "not-an-address" {
		t.Errorf("key = %q", got)
	}
}

func TestRedeemLimiterDropsExpired(t *testing.T) {
	e := newTestEnv(t)
	for _, a := range []string{"192.0.2.1:1", "192.0.2.2:1", "192.0.2.3:1"} {
		e.redeemFrom(a, newID()+".bogus")
	}
	e.now = e.now.Add(time.Minute)
	e.redeemFrom("192.0.2.4:1", newID()+".bogus")
	if n := len(e.srv.redeemLimit.n); n != 1 {
		t.Errorf("limiter holds %d entries, want 1", n)
	}
}

func TestSyncRateLimit(t *testing.T) {
	e := newTestEnv(t)
	_, alex := e.member("Alex", true)
	_, sam := e.member("Sam", false)
	empty := map[string]any{"ops": []any{}}
	// 120 rounds of up to 500 ops: 60,000 ops is the largest queue that drains in one fresh window.
	for range 120 {
		e.wantStatus(e.call("POST", "/v1/sync", alex, empty), http.StatusOK)
	}
	e.wantError(e.call("POST", "/v1/sync", alex, empty), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("POST", "/v1/sync", alex, nil), http.StatusTooManyRequests, "rate_limited") // before the body is read

	e.wantStatus(e.call("POST", "/v1/sync", sam, empty), http.StatusOK)
	e.wantStatus(e.call("POST", "/v1/invites/revoke", alex, map[string]any{}), http.StatusOK) // a separate budget

	e.now = e.now.Add(time.Minute)
	e.wantStatus(e.call("POST", "/v1/sync", alex, empty), http.StatusOK)
}

func TestSignedInRateLimit(t *testing.T) {
	e := newTestEnv(t)
	_, alex := e.member("Alex", true)
	_, sam := e.member("Sam", false)
	// A request refused 403 still counts.
	for range 60 {
		e.wantError(e.call("GET", "/v1/admin/members", sam, nil), http.StatusForbidden, "forbidden")
	}
	e.wantError(e.call("POST", "/v1/invites", sam, map[string]any{}), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("POST", "/v1/signout", sam, nil), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("POST", "/v1/invites", sam, nil), http.StatusTooManyRequests, "rate_limited") // before the body is read
	e.wantError(e.call("GET", "/v1/invites", sam, nil), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("DELETE", "/v1/invites/"+newID(), sam, nil), http.StatusTooManyRequests, "rate_limited")
	e.wantError(e.call("POST", "/v1/invites/clear", sam, map[string]any{}), http.StatusTooManyRequests, "rate_limited")
	e.wantStatus(e.call("POST", "/v1/sync", sam, map[string]any{"ops": []any{}}), http.StatusOK)
	e.wantStatus(e.call("GET", "/v1/admin/members", alex, nil), http.StatusOK)

	e.now = e.now.Add(time.Minute)
	e.wantStatus(e.call("POST", "/v1/invites", sam, map[string]any{}), http.StatusCreated)
	e.wantStatus(e.call("POST", "/v1/signout", sam, nil), http.StatusNoContent)
}

func TestRateLimitCountsOnlyAuthenticated(t *testing.T) {
	e := newTestEnv(t)
	_, token := e.member("Alex", true)
	deviceID, _, _ := strings.Cut(token, ".")
	empty := map[string]any{"ops": []any{}}
	for range 200 {
		e.wantError(e.call("POST", "/v1/sync", deviceID+".wrong", empty), http.StatusUnauthorized, "unauthorized")
		e.wantError(e.call("POST", "/v1/invites/revoke", deviceID+".wrong", map[string]any{}), http.StatusUnauthorized, "unauthorized")
		e.wantError(e.call("POST", "/v1/sync", "", empty), http.StatusUnauthorized, "missing_token")
		e.wantError(e.call("POST", "/v1/invites/revoke", "", map[string]any{}), http.StatusUnauthorized, "missing_token")
	}

	for range 120 {
		e.wantStatus(e.call("POST", "/v1/sync", token, empty), http.StatusOK)
	}
	for range 60 {
		e.wantStatus(e.call("POST", "/v1/invites/revoke", token, map[string]any{}), http.StatusOK)
	}
}

func TestInvitePermissions(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	kim, user := e.member("Kim", false)

	own, _ := e.invite(user, map[string]any{})
	if !strings.HasPrefix(own.URL, "pocketlarder://invite?server=https%3A%2F%2Flists.example.test&code=") {
		t.Errorf("url = %q", own.URL)
	}
	if want := e.now.Add(24 * time.Hour).UTC().Format(time.RFC3339); own.MemberID != kim || own.ExpiresAt != want {
		t.Errorf("own invite: member %s, expires %s; want %s, %s", own.MemberID, own.ExpiresAt, kim, want)
	}

	for _, body := range []map[string]string{{"new_member_name": "Sam"}, {"member_id": alex}, {"member_id": ""}, {"member_id": kim}} {
		e.wantError(e.call("POST", "/v1/invites", user, body), http.StatusForbidden, "forbidden")
	}

	sam, code := e.invite(admin, map[string]string{"new_member_name": "Sam"})
	var name string
	var isAdmin bool
	if err := e.db.QueryRow("SELECT name, is_admin FROM members WHERE id = ?", sam.MemberID).Scan(&name, &isAdmin); err != nil || name != "Sam" || isAdmin {
		t.Errorf("new member: %q, admin %v, %v; want Sam, not admin", name, isAdmin, err)
	}
	var redeemed struct {
		MemberID string `json:"member_id"`
	}
	e.decode(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusOK, &redeemed)
	if redeemed.MemberID != sam.MemberID {
		t.Errorf("Sam's invite redeemed for %s, want %s", redeemed.MemberID, sam.MemberID)
	}
	e.wantError(e.call("POST", "/v1/invites", admin, map[string]string{"new_member_name": "sam"}), http.StatusConflict, "conflict")
	e.wantInvalid(e.call("POST", "/v1/invites", admin, map[string]string{"new_member_name": ""}), "bad_member_name")
	e.wantInvalid(e.call("POST", "/v1/invites", admin, map[string]string{"new_member_name": "a\u200bb"}), "bad_member_name")

	if forKim, _ := e.invite(admin, map[string]string{"member_id": kim}); forKim.MemberID != kim {
		t.Errorf("admin invite for Kim: member %s, want %s", forKim.MemberID, kim)
	}
	e.wantInvalid(e.call("POST", "/v1/invites", admin, map[string]string{"member_id": kim, "new_member_name": "Robin"}), "member_id_and_new_member_name")
	e.wantError(e.call("POST", "/v1/invites", admin, map[string]string{"member_id": newID()}), http.StatusNotFound, "not_found")

	// Alex's request is authenticated, then he loses admin rights before its body arrives.
	w := e.callHooked(func() {
		if _, err := e.db.Exec("UPDATE members SET is_admin = 0 WHERE id = ?", alex); err != nil {
			t.Error(err)
		}
	}, "POST", "/v1/invites", admin, map[string]string{"new_member_name": "Robin"})
	e.wantError(w, http.StatusForbidden, "forbidden")
	var robins int
	if err := e.db.QueryRow("SELECT count(*) FROM members WHERE name = 'Robin'").Scan(&robins); err != nil || robins != 0 {
		t.Errorf("%d members named Robin, %v; want 0", robins, err)
	}
}

type listedDevice struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	CreatedAt  string `json:"created_at"`
	LastSeenAt string `json:"last_seen_at"`
}

type listedMember struct {
	ID             string         `json:"id"`
	Name           string         `json:"name"`
	IsAdmin        bool           `json:"is_admin"`
	Privacy        string         `json:"privacy"`
	PendingInvites int            `json:"pending_invites"`
	Devices        []listedDevice `json:"devices"`
}

func TestAdminMembers(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	sam, user := e.member("Sam", false) // one redeemed invite
	err := withTx(e.db, func(tx *sql.Tx) error {
		_, _, err := createInvite(tx, sam, nil, e.now.Add(-25*time.Hour), 24*time.Hour) // one expired an hour ago
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	e.now = e.now.Add(time.Hour)
	e.invite(user, map[string]any{}) // one pending, and Sam's last request
	samSeen := e.now.Format(time.RFC3339)
	e.now = e.now.Add(time.Hour)

	var got struct{ Members []listedMember }
	e.decode(e.call("GET", "/v1/admin/members", admin, nil), http.StatusOK, &got)
	created := testNow.Format(time.RFC3339)
	want := []listedMember{
		{ID: alex, Name: "Alex", IsAdmin: true, Privacy: "open", PendingInvites: 0, Devices: []listedDevice{{Name: "Phone", CreatedAt: created, LastSeenAt: e.now.Format(time.RFC3339)}}},
		{ID: sam, Name: "Sam", IsAdmin: false, Privacy: "open", PendingInvites: 1, Devices: []listedDevice{{Name: "Phone", CreatedAt: created, LastSeenAt: samSeen}}},
	}
	if sam < alex {
		want[0], want[1] = want[1], want[0]
	}
	for _, m := range got.Members {
		for i := range m.Devices {
			if !validID(m.Devices[i].ID) {
				t.Errorf("device id %q", m.Devices[i].ID)
			}
			m.Devices[i].ID = ""
		}
	}
	if !reflect.DeepEqual(got.Members, want) {
		t.Errorf("members = %+v\nwant %+v", got.Members, want)
	}
	e.wantError(e.call("GET", "/v1/admin/members", user, nil), http.StatusForbidden, "forbidden")

	robin, _ := e.invite(admin, map[string]string{"new_member_name": "Robin"})
	w := e.call("GET", "/v1/admin/members", admin, nil)
	if !strings.Contains(w.Body.String(), `"devices":[]`) {
		t.Errorf(`no "devices":[] in %s`, w.Body)
	}
	e.decode(w, http.StatusOK, &got)
	i := slices.IndexFunc(got.Members, func(m listedMember) bool { return m.ID == robin.MemberID })
	if i < 0 || got.Members[i].Name != "Robin" || got.Members[i].PendingInvites != 1 || len(got.Members[i].Devices) != 0 {
		t.Errorf("Robin missing or wrong in %s", w.Body)
	}
}

func TestHTTPRevokeInvites(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	sam, user := e.member("Sam", false)

	_, code := e.invite(user, map[string]any{})
	var revoked struct {
		Revoked int `json:"revoked"`
	}
	e.decode(e.call("POST", "/v1/invites/revoke", user, map[string]any{}), http.StatusOK, &revoked)
	if revoked.Revoked != 1 {
		t.Errorf("revoked %d, want 1", revoked.Revoked)
	}
	e.wantError(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusUnauthorized, "invalid_invite")

	e.wantError(e.call("POST", "/v1/invites/revoke", user, map[string]string{"member_id": alex}), http.StatusForbidden, "forbidden")
	_, code = e.invite(user, map[string]any{})
	e.decode(e.call("POST", "/v1/invites/revoke", admin, map[string]string{"member_id": sam}), http.StatusOK, &revoked)
	if revoked.Revoked != 1 {
		t.Errorf("admin revoked %d of Sam's invites, want 1", revoked.Revoked)
	}
	e.wantError(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusUnauthorized, "invalid_invite")
	e.wantError(e.call("POST", "/v1/invites/revoke", admin, map[string]string{"member_id": newID()}), http.StatusNotFound, "not_found")

	// Revoking invites leaves paired devices signed in.
	e.wantStatus(e.call("POST", "/v1/invites/revoke", user, map[string]any{}), http.StatusOK)

	// Alex's revoke is authenticated, then he loses admin rights before its body arrives.
	_, code = e.invite(user, map[string]any{})
	w := e.callHooked(func() {
		if _, err := e.db.Exec("UPDATE members SET is_admin = 0 WHERE id = ?", alex); err != nil {
			t.Error(err)
		}
	}, "POST", "/v1/invites/revoke", admin, map[string]string{"member_id": sam})
	e.wantError(w, http.StatusForbidden, "forbidden")
	e.wantStatus(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusOK)
}

// openInvites counts the member's unredeemed invite rows.
func (e *testEnv) openInvites(memberID string) int {
	e.t.Helper()
	var n int
	if err := e.db.QueryRow("SELECT count(*) FROM invites WHERE member_id = ? AND used_at IS NULL", memberID).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func TestInviteCap(t *testing.T) {
	e := newTestEnv(t)
	_, admin := e.member("Alex", true)
	sam, user := e.member("Sam", false)
	var codes []string
	for range maxOpenInvites {
		_, code := e.invite(user, map[string]any{})
		codes = append(codes, code)
	}
	e.wantError(e.call("POST", "/v1/invites", user, map[string]any{}), http.StatusConflict, "too_many_invites")
	e.wantError(e.call("POST", "/v1/invites", admin, map[string]string{"member_id": sam}), http.StatusConflict, "too_many_invites")
	if n := e.openInvites(sam); n != maxOpenInvites {
		t.Errorf("Sam has %d unredeemed invites after the refusals, want %d", n, maxOpenInvites)
	}
	e.invite(admin, map[string]any{}) // the cap is per member

	// A redeemed invite stops counting.
	e.wantStatus(e.call("POST", "/v1/invites/redeem", "", redeemBody(codes[0])), http.StatusOK)
	e.invite(user, map[string]any{})
	e.wantError(e.call("POST", "/v1/invites", user, map[string]any{}), http.StatusConflict, "too_many_invites")

	// The CLI isn't capped.
	err := withTx(e.db, func(tx *sql.Tx) error {
		_, _, err := createInvite(tx, sam, nil, e.now, 24*time.Hour)
		return err
	})
	if err != nil {
		t.Fatalf("CLI invite at the cap: %v", err)
	}

	var revoked struct {
		Revoked int `json:"revoked"`
	}
	e.decode(e.call("POST", "/v1/invites/revoke", user, map[string]any{}), http.StatusOK, &revoked)
	if revoked.Revoked != maxOpenInvites+1 {
		t.Errorf("revoked %d, want %d", revoked.Revoked, maxOpenInvites+1)
	}
	e.invite(user, map[string]any{})

	// Expired invites stop counting at exactly 24 hours.
	for range maxOpenInvites - 1 {
		e.invite(user, map[string]any{})
	}
	e.wantError(e.call("POST", "/v1/invites", user, map[string]any{}), http.StatusConflict, "too_many_invites")
	e.now = e.now.Add(24 * time.Hour)
	e.invite(user, map[string]any{})
}

// Parallel requests can't pass the cap: the count and the insert share a transaction.
func TestInviteCapParallel(t *testing.T) {
	e := newTestEnv(t)
	sam, user := e.member("Sam", false)
	statuses := make([]int, 2*maxOpenInvites)
	var wg sync.WaitGroup
	for i := range statuses {
		wg.Go(func() {
			r := httptest.NewRequest("POST", "/v1/invites", strings.NewReader("{}"))
			r.Header.Set("Authorization", "Bearer "+user)
			w := httptest.NewRecorder()
			e.h.ServeHTTP(w, r)
			statuses[i] = w.Code
		})
	}
	wg.Wait()
	counts := map[int]int{}
	for _, s := range statuses {
		counts[s]++
	}
	if want := map[int]int{http.StatusCreated: maxOpenInvites, http.StatusConflict: maxOpenInvites}; !reflect.DeepEqual(counts, want) {
		t.Errorf("statuses %v, want %v", counts, want)
	}
	if n := e.openInvites(sam); n != maxOpenInvites {
		t.Errorf("Sam has %d unredeemed invites, want %d", n, maxOpenInvites)
	}
}

func TestHTTPLastAdminGuard(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	e.wantError(e.call("PATCH", "/v1/admin/members/"+alex, admin, map[string]bool{"is_admin": false}), http.StatusConflict, "last_admin")
	e.wantError(e.call("DELETE", "/v1/admin/members/"+alex, admin, nil), http.StatusConflict, "last_admin")
	e.wantError(e.call("PATCH", "/v1/admin/members/not-a-uuid", admin, map[string]bool{"is_admin": true}), http.StatusNotFound, "not_found")
	e.wantError(e.call("DELETE", "/v1/admin/members/not-a-uuid", admin, nil), http.StatusNotFound, "not_found")
	e.wantInvalid(e.call("PATCH", "/v1/admin/members/"+alex, admin, map[string]any{}), "missing_is_admin")
	e.wantInvalid(e.call("PATCH", "/v1/admin/members/"+alex, admin, map[string]any{"is_admin": nil}), "missing_is_admin")
	e.wantError(e.call("PATCH", "/v1/admin/members/"+newID(), admin, map[string]bool{"is_admin": true}), http.StatusNotFound, "not_found")

	// With a second admin, Sam can demote Alex and then remove him.
	sam, samToken := e.member("Sam", false)
	e.wantStatus(e.call("PATCH", "/v1/admin/members/"+sam, admin, map[string]bool{"is_admin": true}), http.StatusNoContent)
	// Alex's PATCH is authenticated, then Sam demotes him before its body arrives.
	w := e.callHooked(func() {
		e.wantStatus(e.call("PATCH", "/v1/admin/members/"+alex, samToken, map[string]bool{"is_admin": false}), http.StatusNoContent)
	}, "PATCH", "/v1/admin/members/"+alex, admin, map[string]bool{"is_admin": true})
	e.wantError(w, http.StatusForbidden, "forbidden")
	e.wantError(e.call("GET", "/v1/admin/members", admin, nil), http.StatusForbidden, "forbidden")
	e.wantStatus(e.call("DELETE", "/v1/admin/members/"+alex, samToken, nil), http.StatusNoContent)
	e.wantError(e.call("POST", "/v1/invites/revoke", admin, map[string]any{}), http.StatusUnauthorized, "unauthorized")
	e.wantError(e.call("DELETE", "/v1/admin/members/"+sam, samToken, nil), http.StatusConflict, "last_admin")
}

func TestRevokeDevice(t *testing.T) {
	e := newTestEnv(t)
	_, admin := e.member("Alex", true)
	sam, user := e.member("Sam", false)
	device, _, _ := strings.Cut(user, ".")

	e.wantError(e.call("DELETE", "/v1/admin/devices/"+device, user, nil), http.StatusForbidden, "forbidden")
	// Sam's invite request is authenticated, then his device is revoked before its body arrives.
	w := e.callHooked(func() {
		e.wantStatus(e.call("DELETE", "/v1/admin/devices/"+device, admin, nil), http.StatusNoContent)
	}, "POST", "/v1/invites", user, map[string]any{})
	e.wantError(w, http.StatusUnauthorized, "unauthorized")
	var pending int
	if err := e.db.QueryRow("SELECT count(*) FROM invites WHERE member_id = ? AND used_at IS NULL", sam).Scan(&pending); err != nil || pending != 0 {
		t.Errorf("Sam has %d pending invites, %v; want 0", pending, err)
	}
	e.wantError(e.call("POST", "/v1/invites/revoke", user, map[string]any{}), http.StatusUnauthorized, "unauthorized")
	e.wantError(e.call("DELETE", "/v1/admin/devices/"+device, admin, nil), http.StatusNotFound, "not_found")
	e.wantError(e.call("DELETE", "/v1/admin/devices/not-a-uuid", admin, nil), http.StatusNotFound, "not_found")
}

// A signed-out device takes the invites it made with it, but not its member's other invites.
func TestSignOutCancelsDeviceInvites(t *testing.T) {
	for _, route := range []string{"POST /v1/signout", "DELETE /v1/admin/devices/{id}"} {
		t.Run(route, func(t *testing.T) {
			e := newTestEnv(t)
			_, admin := e.member("Alex", true)
			signOut := func(token string) {
				t.Helper()
				if route == "POST /v1/signout" {
					e.wantStatus(e.call("POST", "/v1/signout", token, nil), http.StatusNoContent)
					return
				}
				device, _, _ := strings.Cut(token, ".")
				e.wantStatus(e.call("DELETE", "/v1/admin/devices/"+device, admin, nil), http.StatusNoContent)
			}
			redeem := func(code string) *httptest.ResponseRecorder {
				return e.call("POST", "/v1/invites/redeem", "", redeemBody(code))
			}

			kim, a := e.member("Kim", false)
			_, pair := e.invite(a, map[string]any{})
			var b struct {
				Token string `json:"token"`
			}
			e.decode(redeem(pair), http.StatusOK, &b)
			_, fromA := e.invite(a, map[string]any{})
			_, fromB := e.invite(b.Token, map[string]any{})
			var fromCLI string
			err := withTx(e.db, func(tx *sql.Tx) error {
				fromCLI = mustCreateInvite(t, tx, kim)
				return nil
			})
			if err != nil {
				t.Fatal(err)
			}
			signOut(a)
			e.wantError(redeem(fromA), http.StatusUnauthorized, "invalid_invite")
			e.wantStatus(redeem(fromB), http.StatusOK)
			e.wantStatus(redeem(fromCLI), http.StatusOK)

			// An admin's device also takes the invites it made for other members.
			_, forKim := e.invite(admin, map[string]string{"member_id": kim})
			_, forSam := e.invite(admin, map[string]string{"new_member_name": "Sam"})
			signOut(admin)
			e.wantError(redeem(forKim), http.StatusUnauthorized, "invalid_invite")
			e.wantError(redeem(forSam), http.StatusUnauthorized, "invalid_invite")
		})
	}
}

func TestSecretsNeverLogged(t *testing.T) {
	e := newTestEnv(t)
	var code string
	err := withTx(e.db, func(tx *sql.Tx) error {
		code = mustCreateInvite(t, tx, mustCreateMember(t, tx, "Alex", true))
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	var resp struct {
		Token string `json:"token"`
	}
	e.decode(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusOK, &resp)
	device, _, _ := strings.Cut(resp.Token, ".")
	other, _ := newSecret()
	wrong := device + "." + other
	e.wantError(e.call("GET", "/v1/admin/members", wrong, nil), http.StatusUnauthorized, "unauthorized")
	_, created := e.invite(resp.Token, map[string]any{})
	e.db.Close() // a database failure logs the error, not the request
	e.wantError(e.call("POST", "/v1/invites/redeem", "", redeemBody(created)), http.StatusInternalServerError, "internal")

	logs := e.logs.String()
	if !strings.Contains(logs, "/v1/invites/redeem") || !strings.Contains(logs, `msg="request failed" method=POST pattern="POST /v1/invites/redeem" err="sql: database is closed"`) {
		t.Fatalf("requests or the database failure with its route not logged:\n%s", logs)
	}
	for _, secret := range []string{code, resp.Token, wrong, created} {
		_, part, _ := strings.Cut(secret, ".")
		if strings.Contains(logs, secret) || strings.Contains(logs, part) {
			t.Errorf("logs contain the secret %q:\n%s", secret, logs)
		}
	}
}

func TestBodyLimits(t *testing.T) {
	e := newTestEnv(t)
	_, token := e.member("Alex", true)
	big := map[string]string{"code": strings.Repeat("x", 100<<10)}

	w := e.call("POST", "/v1/invites/redeem", "", big)
	if body := strings.TrimSpace(w.Body.String()); w.Code != http.StatusRequestEntityTooLarge || body != `{"error":"too_large"}` {
		t.Errorf("100 KiB redeem: %d %s, want 413", w.Code, body)
	}
	// The detail never quotes the body.
	e.wantInvalid(e.call("POST", "/v1/invites/redeem", "", map[string]string{"code": "x", "device_name": "Phone", "extra": "y"}), "malformed_body")
	e.wantInvalid(e.call("POST", "/v1/invites/redeem", "", nil), "malformed_body")
	e.wantInvalid(e.call("POST", "/v1/invites/redeem", "", map[string]int{"code": 1}), "malformed_body")
	r := httptest.NewRequest("POST", "/v1/invites/redeem", strings.NewReader("nope"))
	w = httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	e.wantInvalid(w, "malformed_body")
	e.wantError(e.call("POST", "/v1/invites", token, big), http.StatusRequestEntityTooLarge, "too_large")
}

func TestRequestLogPath(t *testing.T) {
	e := newTestEnv(t)
	long := "/" + strings.Repeat("a", 300)
	for _, c := range []struct{ target, want string }{
		{"/nope/x?secret=abc", ` pattern="" path=/nope/x status=404 `},
		{long + "?secret=abc", ` pattern="" path=` + long[:maxLoggedPath] + ` status=404 `},
		{"/n\u00f6pe\u202e?secret=abc", ` pattern="" path=/n%C3%B6pe%E2%80%AE status=404 `},
		{"/v1/sync?secret=abc", ` pattern="" path=/v1/sync status=405 `}, // only POST is routed
		{"/v1/version?secret=abc", ` pattern="GET /v1/version" status=200 `},
	} {
		e.logs.Reset()
		e.h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", c.target, nil))
		if logs := e.logs.String(); !strings.Contains(logs, c.want) || strings.Contains(logs, "secret") {
			t.Errorf("GET %s logged %q, want it to contain %q and no query", c.target, logs, c.want)
		}
	}
}
