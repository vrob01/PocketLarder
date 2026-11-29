package larder

import (
	"database/sql"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// maxBody caps every request body except sync's, which maxSyncBody caps.
const (
	maxBody     = 64 << 10
	maxSyncBody = 1 << 20
)

// maxLoggedPath caps the path an unmatched request logs, in bytes.
const maxLoggedPath = 256

type server struct {
	db          *sql.DB
	publicURL   string
	now         func() time.Time
	log         *slog.Logger
	redeemLimit *windowLimiter
	syncLimit   *windowLimiter
	authedLimit *windowLimiter
	trustProxy  bool
}

func newServer(db *sql.DB, publicURL string, trustProxy bool, log *slog.Logger) *server {
	return &server{db: db, publicURL: publicURL, now: time.Now, log: log, trustProxy: trustProxy,
		redeemLimit: &windowLimiter{max: 10, window: time.Minute},
		syncLimit:   &windowLimiter{max: 120, window: time.Minute},
		authedLimit: &windowLimiter{max: 60, window: time.Minute}}
}

// All clients share one window start, so a new window drops every count and the map holds only this minute's clients.
type windowLimiter struct {
	max    int
	window time.Duration
	start  time.Time
	n      map[string]int
	mu     sync.Mutex
}

func (l *windowLimiter) allow(key string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if now.Sub(l.start) >= l.window {
		l.start, l.n = now, map[string]int{}
	}
	if l.n[key] >= l.max {
		return false
	}
	l.n[key]++
	return true
}

// clientKey is the client's IPv4 address or IPv6 /64. With trustProxy it is the last X-Forwarded-For entry when that parses.
func clientKey(r *http.Request, trustProxy bool) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	addr, err := netip.ParseAddr(host)
	if trustProxy {
		if v := r.Header.Values("X-Forwarded-For"); len(v) > 0 {
			last := v[len(v)-1]
			if fwd, e := netip.ParseAddr(strings.Trim(last[strings.LastIndex(last, ",")+1:], " \t")); e == nil {
				addr, err = fwd, nil
			}
		}
	}
	if err != nil {
		return r.RemoteAddr
	}
	addr = addr.Unmap()
	if addr.Is6() {
		return netip.PrefixFrom(addr.WithZone(""), 64).Masked().String()
	}
	return addr.String()
}

// readJSON never logs or echoes the decoder's error, because it can quote the body.
func readJSON(w http.ResponseWriter, r *http.Request, limit int64, v any) bool {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	dec.DisallowUnknownFields()
	err := dec.Decode(v)
	var tooLarge *http.MaxBytesError
	switch {
	case errors.As(err, &tooLarge):
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "too_large"})
	case err != nil:
		invalid(w, "malformed_body")
	}
	return err == nil
}

// invalid answers 400 invalid with a detail code, the only error body that has one.
func invalid(w http.ResponseWriter, detail string) {
	writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid", "detail": detail})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

// errStatus maps each sentinel error to its status; the error's message is its code.
var errStatus = map[error]int{
	errInvalid:        http.StatusBadRequest,
	errUnauthorized:   http.StatusUnauthorized,
	errBadInvite:      http.StatusUnauthorized,
	errForbidden:      http.StatusForbidden,
	errNotFound:       http.StatusNotFound,
	errConflict:       http.StatusConflict,
	errLastAdmin:      http.StatusConflict,
	errTooManyInvites: http.StatusConflict,
	errInviteRedeemed: http.StatusConflict,
	errInviteExpired:  http.StatusGone,
}

func (s *server) fail(w http.ResponseWriter, r *http.Request, err error) {
	status, ok := errStatus[err]
	if !ok {
		s.log.Error("request failed", "method", r.Method, "pattern", r.Pattern, "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "internal"})
		return
	}
	writeJSON(w, status, map[string]string{"error": err.Error()})
}

// authed commits the authentication before h runs: with one connection, h's
// own transaction would wait forever on an open one.
func (s *server) authed(limit *windowLimiter, adminOnly bool, h func(http.ResponseWriter, *http.Request, device)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok {
			// A proxy may have dropped or replaced the header, so the client must not read this as signed out.
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "missing_token"})
			return
		}
		var d device
		err := withTx(s.db, func(tx *sql.Tx) (err error) {
			d, err = authenticate(tx, token, s.now())
			return err
		})
		if err != nil {
			s.fail(w, r, err)
			return
		}
		// Counted by the verified device, so nobody can spend another device's budget without its token.
		if !limit.allow(d.ID, s.now()) {
			writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "rate_limited"})
			return
		}
		if adminOnly && !d.IsAdmin {
			s.fail(w, r, errForbidden)
			return
		}
		h(w, r, d)
	}
}

// recheck re-reads the caller in the handler's transaction. A handler that
// reads a body waits on the client after authed has committed, and the device
// may be revoked or the member demoted meanwhile.
func recheck(tx *sql.Tx, deviceID string, asAdmin bool) error {
	var isAdmin bool
	err := tx.QueryRow("SELECT m.is_admin FROM devices d JOIN members m ON m.id = d.member_id WHERE d.id = ?", deviceID).Scan(&isAdmin)
	if errors.Is(err, sql.ErrNoRows) {
		return errUnauthorized
	}
	if err != nil {
		return err
	}
	if asAdmin && !isAdmin {
		return errForbidden
	}
	return nil
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	// A constant, so it needs no token, no rate limit and no database: the app checks it before it signs in.
	mux.HandleFunc("GET /v1/version", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"version": version})
	})
	mux.HandleFunc("POST /v1/invites/redeem", s.redeem)
	mux.HandleFunc("POST /v1/invites", s.authed(s.authedLimit, false, s.invite))
	mux.HandleFunc("POST /v1/invites/revoke", s.authed(s.authedLimit, false, s.revoke))
	mux.HandleFunc("GET /v1/invites", s.authed(s.authedLimit, false, s.invites))
	mux.HandleFunc("DELETE /v1/invites/{id}", s.authed(s.authedLimit, false, s.cancel))
	mux.HandleFunc("POST /v1/invites/clear", s.authed(s.authedLimit, false, s.clear))
	mux.HandleFunc("POST /v1/signout", s.authed(s.authedLimit, false, s.signOut))
	mux.HandleFunc("DELETE /v1/account", s.authed(s.authedLimit, false, s.deleteAccount))
	mux.HandleFunc("POST /v1/sync", s.authed(s.syncLimit, false, s.sync))
	mux.HandleFunc("GET /v1/admin/members", s.authed(s.authedLimit, true, s.members))
	mux.HandleFunc("PATCH /v1/admin/members/{id}", s.authed(s.authedLimit, true, s.patchMember))
	mux.HandleFunc("DELETE /v1/admin/members/{id}", s.authed(s.authedLimit, true, s.deleteMember))
	mux.HandleFunc("DELETE /v1/admin/devices/{id}", s.authed(s.authedLimit, true, s.revokeDevice))
	// The log line carries the method, the route pattern, the status and the duration, never a header, a body or
	// the query: secrets travel in headers and bodies. Only an unmatched request (pattern "") also logs its path,
	// so an admin can see what was asked for; a known route's path carries ids, so it stays out.
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK}
		mux.ServeHTTP(sw, r) // sets r.Pattern
		attrs := []any{"method", r.Method, "pattern", r.Pattern}
		if r.Pattern == "" {
			// Escaped, so the path is ASCII and the byte cut can't split a character.
			path := r.URL.EscapedPath()
			attrs = append(attrs, "path", path[:min(len(path), maxLoggedPath)])
		}
		s.log.Info("request", append(attrs, "status", sw.status, "duration", time.Since(start))...)
	})
}

type statusWriter struct {
	http.ResponseWriter
	status int
}

func (w *statusWriter) WriteHeader(status int) {
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}

func (s *server) redeem(w http.ResponseWriter, r *http.Request) {
	// Before anything else, so a 429 says nothing about the code.
	if !s.redeemLimit.allow(clientKey(r, s.trustProxy), s.now()) {
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "rate_limited"})
		return
	}
	var req struct {
		Code       string `json:"code"`
		DeviceName string `json:"device_name"`
	}
	if !readJSON(w, r, maxBody, &req) {
		return
	}
	var token string
	var d device
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		token, d, err = redeemInvite(tx, req.Code, req.DeviceName, s.now())
		return err
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"token": token, "member_id": d.MemberID, "device_id": d.ID})
}

// invite's fields are pointers because a field counts as given even when it is "".
func (s *server) invite(w http.ResponseWriter, r *http.Request, d device) {
	var req struct {
		MemberID      *string `json:"member_id"`
		NewMemberName *string `json:"new_member_name"`
	}
	if !readJSON(w, r, maxBody, &req) {
		return
	}
	if (req.MemberID != nil || req.NewMemberName != nil) && !d.IsAdmin {
		s.fail(w, r, errForbidden)
		return
	}
	if req.MemberID != nil && req.NewMemberName != nil {
		invalid(w, "member_id_and_new_member_name")
		return
	}
	memberID := d.MemberID
	if req.MemberID != nil {
		memberID = *req.MemberID
	}
	var code string
	var expires time.Time
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		if err = recheck(tx, d.ID, req.MemberID != nil || req.NewMemberName != nil); err != nil {
			return err
		}
		now := s.now()
		if req.NewMemberName != nil {
			if memberID, err = createMember(tx, *req.NewMemberName, false, now); err != nil {
				return err
			}
		}
		code, expires, err = createInvite(tx, memberID, &d.ID, now)
		return err
	})
	// createMember's name check is the only errInvalid in this transaction.
	if err == errInvalid {
		invalid(w, "bad_member_name")
		return
	}
	if err != nil {
		s.fail(w, r, err)
		return
	}
	id, _, _ := strings.Cut(code, ".")
	writeJSON(w, http.StatusCreated, map[string]string{
		"id":         id,
		"url":        inviteURL(s.publicURL, code),
		"expires_at": expires.UTC().Format(time.RFC3339),
		"member_id":  memberID,
	})
}

func (s *server) revoke(w http.ResponseWriter, r *http.Request, d device) {
	var req struct {
		MemberID *string `json:"member_id"`
	}
	if !readJSON(w, r, maxBody, &req) {
		return
	}
	memberID := d.MemberID
	if req.MemberID != nil {
		if !d.IsAdmin {
			s.fail(w, r, errForbidden)
			return
		}
		memberID = *req.MemberID
	}
	var n int
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		if err = recheck(tx, d.ID, req.MemberID != nil); err != nil {
			return err
		}
		n, err = revokeInvites(tx, memberID)
		return err
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]int{"revoked": n})
}

// invites lists the caller's own member's invites, or with a member_id parameter, even an empty one, an admin's pick.
func (s *server) invites(w http.ResponseWriter, r *http.Request, d device) {
	memberID := d.MemberID
	if query := r.URL.Query(); query.Has("member_id") {
		if !d.IsAdmin {
			s.fail(w, r, errForbidden)
			return
		}
		memberID = query.Get("member_id")
	}
	var invites []memberInvite
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		invites, err = listInvites(tx, memberID, s.now())
		return err
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string][]memberInvite{"invites": invites})
}

func (s *server) cancel(w http.ResponseWriter, r *http.Request, d device) {
	id := r.PathValue("id")
	if !validID(id) {
		s.fail(w, r, errNotFound)
		return
	}
	if err := withTx(s.db, func(tx *sql.Tx) error { return cancelInvite(tx, id, d) }); err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// clear takes the body of revoke, with the same rule for member_id.
func (s *server) clear(w http.ResponseWriter, r *http.Request, d device) {
	var req struct {
		MemberID *string `json:"member_id"`
	}
	if !readJSON(w, r, maxBody, &req) {
		return
	}
	memberID := d.MemberID
	if req.MemberID != nil {
		if !d.IsAdmin {
			s.fail(w, r, errForbidden)
			return
		}
		memberID = *req.MemberID
	}
	var n int
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		if err = recheck(tx, d.ID, req.MemberID != nil); err != nil {
			return err
		}
		n, err = clearInvites(tx, memberID, s.now())
		return err
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]int{"cleared": n})
}

func (s *server) signOut(w http.ResponseWriter, r *http.Request, d device) {
	if err := withTx(s.db, func(tx *sql.Tx) error { return deleteDevice(tx, d.ID) }); err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// deleteAccount deletes the token's own member and takes no member id, so nobody can delete another member through it.
func (s *server) deleteAccount(w http.ResponseWriter, r *http.Request, d device) {
	err := withTx(s.db, func(tx *sql.Tx) error {
		if err := recheck(tx, d.ID, false); err != nil {
			return err
		}
		return deleteAccount(tx, d.MemberID)
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) sync(w http.ResponseWriter, r *http.Request, d device) {
	var req struct {
		Ops []op `json:"ops"`
	}
	if !readJSON(w, r, maxSyncBody, &req) {
		return
	}
	if len(req.Ops) > maxOps {
		invalid(w, "too_many_ops")
		return
	}
	now := s.now()
	var resp struct {
		Rejected []rejection `json:"rejected"`
		Snapshot snapshot    `json:"snapshot"`
	}
	err := withTx(s.db, func(tx *sql.Tx) (err error) {
		if err = recheck(tx, d.ID, false); err != nil {
			return err
		}
		if resp.Rejected, err = applyBatch(tx, d, req.Ops, now); err != nil {
			return err
		}
		resp.Snapshot, err = buildSnapshot(tx, d)
		return err
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

type adminDevice struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	CreatedAt  string `json:"created_at"`
	LastSeenAt string `json:"last_seen_at"`
}

type adminMember struct {
	ID             string        `json:"id"`
	Name           string        `json:"name"`
	IsAdmin        bool          `json:"is_admin"`
	Privacy        string        `json:"privacy"`
	PendingInvites int           `json:"pending_invites"`
	Devices        []adminDevice `json:"devices"`
}

func (s *server) members(w http.ResponseWriter, r *http.Request, d device) {
	members := []adminMember{}
	err := withTx(s.db, func(tx *sql.Tx) error {
		rows, err := tx.Query(`SELECT m.id, m.name, m.is_admin, m.privacy,
  (SELECT count(*) FROM invites i WHERE i.member_id = m.id AND i.used_at IS NULL AND i.expires_at > ?),
  d.id, d.name, d.created_at, d.last_seen_at
FROM members m LEFT JOIN devices d ON d.member_id = m.id
ORDER BY m.id, d.id`, s.now().Unix())
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var m adminMember
			var devID, devName sql.NullString
			var created, seen sql.NullInt64
			if err := rows.Scan(&m.ID, &m.Name, &m.IsAdmin, &m.Privacy, &m.PendingInvites, &devID, &devName, &created, &seen); err != nil {
				return err
			}
			if len(members) == 0 || members[len(members)-1].ID != m.ID {
				m.Devices = []adminDevice{}
				members = append(members, m)
			}
			if devID.Valid {
				last := &members[len(members)-1]
				last.Devices = append(last.Devices, adminDevice{devID.String, devName.String,
					time.Unix(created.Int64, 0).UTC().Format(time.RFC3339), time.Unix(seen.Int64, 0).UTC().Format(time.RFC3339)})
			}
		}
		return rows.Err()
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string][]adminMember{"members": members})
}

func (s *server) patchMember(w http.ResponseWriter, r *http.Request, d device) {
	id := r.PathValue("id")
	if !validID(id) {
		s.fail(w, r, errNotFound)
		return
	}
	var req struct {
		IsAdmin *bool `json:"is_admin"`
	}
	if !readJSON(w, r, maxBody, &req) {
		return
	}
	if req.IsAdmin == nil {
		invalid(w, "missing_is_admin")
		return
	}
	err := withTx(s.db, func(tx *sql.Tx) error {
		if err := recheck(tx, d.ID, true); err != nil {
			return err
		}
		return setAdmin(tx, id, *req.IsAdmin)
	})
	if err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) deleteMember(w http.ResponseWriter, r *http.Request, d device) {
	id := r.PathValue("id")
	if !validID(id) {
		s.fail(w, r, errNotFound)
		return
	}
	if err := withTx(s.db, func(tx *sql.Tx) error { return removeMember(tx, id) }); err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) revokeDevice(w http.ResponseWriter, r *http.Request, d device) {
	id := r.PathValue("id")
	if !validID(id) {
		s.fail(w, r, errNotFound)
		return
	}
	if err := withTx(s.db, func(tx *sql.Tx) error { return deleteDevice(tx, id) }); err != nil {
		s.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
