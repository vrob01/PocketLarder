package larder

import (
	"net/http"
	"testing"
)

// count runs a SELECT count(*) query.
func (e *testEnv) count(query string, args ...any) int {
	e.t.Helper()
	var n int
	if err := e.db.QueryRow(query, args...).Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func TestDeleteAccountCascades(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	sam, _ := e.member("Sam", false)
	kim, a := e.member("Kim", false)
	_, pair := e.invite(a, map[string]any{})
	var b struct {
		Token string `json:"token"`
	}
	e.decode(e.call("POST", "/v1/invites/redeem", "", redeemBody(pair)), http.StatusOK, &b)
	_, own := e.invite(a, map[string]any{})
	// An admin, but not the sole one, so that Kim can invite Sam and still delete the account.
	e.wantStatus(e.call("PATCH", "/v1/admin/members/"+kim, admin, map[string]bool{"is_admin": true}), http.StatusNoContent)
	forSam, forSamCode := e.invite(a, map[string]string{"member_id": sam})

	list := e.personalList(kim)
	store := e.store("Grocer")
	milk := addOp(list, "Milk")
	place := placeOp(milk.ID, store, e.category(store, "Dairy"))
	shared := nameOp("list.create", newID(), "Party")
	shared.Color = ptr("teal")
	bread := addOp(shared.ID, "Bread")
	rejected, _ := e.sync(a, milk, place, shared, bread)
	wantRejected(t, rejected)

	w := e.call("DELETE", "/v1/account", a, nil)
	if w.Code != http.StatusNoContent || w.Body.Len() != 0 {
		t.Fatalf("delete account: %d %q, want 204 with no body", w.Code, w.Body)
	}

	for _, check := range []struct {
		what  string
		query string
		arg   string
		want  int
	}{
		{"Kim's member row", "SELECT count(*) FROM members WHERE id = ?", kim, 0},
		{"Kim's devices", "SELECT count(*) FROM devices WHERE member_id = ?", kim, 0},
		{"Kim's invites", "SELECT count(*) FROM invites WHERE member_id = ?", kim, 0},
		{"the invite Kim made for Sam", "SELECT count(*) FROM invites WHERE id = ?", forSam.ID, 0},
		{"Kim's personal list", "SELECT count(*) FROM lists WHERE owner_id = ?", kim, 0},
		{"entries on Kim's list", "SELECT count(*) FROM entries WHERE list_id = ?", list, 0},
		{"the entry on the shared list", "SELECT count(*) FROM entries WHERE id = ?", bread.ID, 1},
		{"the item Kim filed", "SELECT count(*) FROM items WHERE id = ?", place.NewItemID, 1},
	} {
		if got := e.count(check.query, check.arg); got != check.want {
			t.Errorf("%s: %d rows, want %d", check.what, got, check.want)
		}
	}
	if got := e.count("SELECT count(*) FROM members WHERE id IN (?, ?)", alex, sam); got != 2 {
		t.Errorf("%d of Alex and Sam left, want 2", got)
	}
	for _, code := range []string{own, forSamCode} {
		e.wantError(e.call("POST", "/v1/invites/redeem", "", redeemBody(code)), http.StatusUnauthorized, "invalid_invite")
	}
	for _, token := range []string{b.Token, a} {
		e.wantError(e.call("POST", "/v1/sync", token, map[string][]op{"ops": {}}), http.StatusUnauthorized, "unauthorized")
	}
}

func TestDeleteAccountLastAdmin(t *testing.T) {
	e := newTestEnv(t)
	alex, admin := e.member("Alex", true)
	e.member("Sam", false)
	list := e.personalList(alex)
	rejected, _ := e.sync(admin, addOp(list, "Milk"))
	wantRejected(t, rejected)

	e.wantError(e.call("DELETE", "/v1/account", admin, nil), http.StatusConflict, "last_admin")

	if got := e.count("SELECT count(*) FROM members WHERE id = ? AND is_admin", alex); got != 1 {
		t.Errorf("Alex's admin row: %d, want 1", got)
	}
	if got := e.count("SELECT count(*) FROM devices WHERE member_id = ?", alex); got != 1 {
		t.Errorf("Alex has %d devices, want 1", got)
	}
	if got := e.personalList(alex); got != list {
		t.Errorf("Alex's list is %s, want %s", got, list)
	}
	if got := e.count("SELECT count(*) FROM entries WHERE list_id = ?", list); got != 1 {
		t.Errorf("Alex's list has %d entries, want 1", got)
	}
	// The token still works.
	e.sync(admin)
}

func TestDeleteAccountOnlyMember(t *testing.T) {
	e := newTestEnv(t)
	_, admin := e.member("Alex", true)

	e.wantStatus(e.call("DELETE", "/v1/account", admin, nil), http.StatusNoContent)

	if got := e.count("SELECT count(*) FROM members"); got != 0 {
		t.Errorf("%d members left, want 0", got)
	}
	// What pocketlarder invite --new-admin does, so the household starts over.
	e.member("Alex", true)
}
