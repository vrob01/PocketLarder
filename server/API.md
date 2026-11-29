# PocketLarder API, version 1

This is the contract between a PocketLarder server and its clients. It covers
pairing a device with an invite, syncing the household's lists, signing out and
the admin area.

## Basics

- **Base URL.** The server's public URL, for example `https://lists.example.com`.
  It is the same URL an invite URL carries in its `server` parameter. Every
  endpoint is under `/v1`.
- **JSON.** Request and response bodies are JSON. Endpoints that take a body
  need a JSON object: send `{}` when there is nothing to say. Responses with a
  body carry `Content-Type: application/json` and `Cache-Control: no-store`.
- **Authentication.** Every endpoint except `GET /v1/version` and
  `POST /v1/invites/redeem` needs the device token in this header:

  ```http
  Authorization: Bearer <token>
  ```

  No such header, or one without the `Bearer ` prefix, gives 401
  `missing_token`. A malformed, unknown or revoked token gives 401
  `unauthorized`. The `Errors:` list of each endpoint doesn't repeat
  `missing_token`. The token is checked before anything else about the request.
  Next comes the device's rate limit (429 `rate_limited`, see
  [Rate limits](#rate-limits)), then on admin endpoints admin rights (403
  `forbidden`), and only then the path and the body.
- **Body size.** A request body may be at most 64 KiB, or 1 MiB for
  `POST /v1/sync`. A larger one gives 413 `too_large`. A body that isn't valid
  JSON, has a field of the wrong type, has a field the endpoint doesn't know,
  or is empty gives 400 `invalid` with the detail `malformed_body`.
- **IDs** are lowercase UUIDs such as `3f367fb6-d649-4507-8a37-a0813a0cdfb7`.
  An id in a path that isn't in this form gives 404 `not_found`.
- **Timestamps** are RFC 3339 strings in UTC without fractions, such as
  `2026-10-27T10:00:00Z`.
- **Tokens and invite codes** are opaque strings. Don't parse them. The only
  exception is how an invite code ends, described under Invite URL.

## Errors

Every error with a JSON body has one of these two forms, and the body never
carries anything else:

```json
{"error": "<code>"}
```

```json
{"error": "invalid", "detail": "<detail>"}
```

Only 400 `invalid` carries `detail`, and it always does. A detail is a
machine-readable code, never prose, and it never quotes the request, so
clients show it as it is. The details are:

| Detail | Cause |
|---|---|
| `malformed_body` | The body isn't valid JSON, is empty, has a field of the wrong type or has a field the endpoint doesn't know. |
| `member_id_and_new_member_name` | `POST /v1/invites` got both `member_id` and `new_member_name`. |
| `bad_member_name` | The `new_member_name` of `POST /v1/invites` breaks the name rule. |
| `missing_is_admin` | `PATCH /v1/admin/members/{id}` has no `is_admin`, or it is `null`. |
| `too_many_ops` | `POST /v1/sync` has more than 500 ops. |

| Status | Code | Meaning |
|---|---|---|
| 400 | `invalid` | The body is malformed, a value in it isn't allowed, or a sync request has more than 500 ops. `detail` says which. |
| 401 | `unauthorized` | The device token is malformed, unknown or revoked. Treat the device as signed out. |
| 401 | `missing_token` | The request has no `Authorization` header with a `Bearer ` prefix. A proxy may have dropped or replaced the header. The device isn't signed out: it keeps its data and tries again later. |
| 401 | `invalid_invite` | The invite code is malformed, no invite has its id (it never existed, or it was revoked, cancelled or cleared), or its secret is wrong. |
| 403 | `forbidden` | The request needs an admin. |
| 404 | `not_found` | The member, device or invite doesn't exist, or the id isn't a lowercase UUID. |
| 409 | `conflict` | Another member already has that name. |
| 409 | `last_admin` | The request would leave the household's members without an admin. |
| 409 | `too_many_invites` | The member the invite is for already has 10 open invites, the most the server allows. |
| 409 | `invite_redeemed` | The invite was already redeemed, so it can't be redeemed again or cancelled. |
| 410 | `invite_expired` | The invite expired before it was redeemed. |
| 413 | `too_large` | The body is over 64 KiB, or over 1 MiB for `POST /v1/sync`. |
| 429 | `rate_limited` | Too many redemption attempts from this client, or too many signed-in requests from this device, in the current one-minute window. |
| 500 | `internal` | The server failed. Nothing about the cause is sent. |

A path or method the API doesn't have gets a plain-text 404 or 405, not a JSON
error.

## Invites

An invite lets one device sign in as one member. Each invite is bound to a
member: redeeming it adds a device for that member.

- **Invite URL.** An invite is handed over as this URL:

  ```
  pocketlarder://invite?server=<URL-encoded public URL>&code=<code>
  ```

  For example
  `pocketlarder://invite?server=https%3A%2F%2Flists.example.com&code=fdd4efb3-cf5b-44e7-bec4-94df8e478f5f.ArBLMeKiOpJu5jbcasIRDr8-zlqlbdWCoIfZ9EsLPio`.
  The same string is the QR code payload and the copyable text code. A client
  takes `server` as the base URL and sends `code` to `POST /v1/invites/redeem`.
  A code always ends in an ASCII letter, an ASCII digit, `-` or `_`, so a client
  reading the URL out of pasted text can drop anything after that, such as a
  full stop or a closing bracket.
- **Single-use and short-lived.** An invite can be redeemed once. One from
  `POST /v1/invites` expires 24 hours after it was created. One from
  `pocketlarder invite` expires after 24 hours or, with `--days <n>`, after
  n days, up to 30.
- **At most 10 open invites per member.** Open means neither redeemed nor
  expired, as `pending_invites` in `GET /v1/admin/members` counts them. They are
  counted for the member the invite is for, whichever device made them,
  invites from `pocketlarder invite` included. Over the cap, `POST /v1/invites`
  gets 409 `too_many_invites`, creates nothing and leaves the member's invites
  as they are. An invite stops counting once it is redeemed, revoked
  (`POST /v1/invites/revoke`, or signing out the device that made it),
  cancelled (`DELETE /v1/invites/{id}`) or expired. `pocketlarder invite`
  itself is not capped.
- **The secret first.** The server checks a code in this order:
  1. A malformed code gives 401 `invalid_invite`.
  2. So does a code whose id no invite has: it never existed, or it was
     revoked, cancelled or cleared, which deletes it.
  3. So does a code with the wrong secret, whatever state the invite is in.
  4. Only once the secret matched, an invite that was already redeemed gives
     409 `invite_redeemed`, also when it has expired since. So does a
     redemption that loses the race against another one of the same code.
  5. Then an expired invite gives 410 `invite_expired`.

  A wrong secret gets the same 401 `invalid_invite` whether an invite with
  that id exists, was redeemed or has expired: someone who knows an invite's
  id, but not its secret, can't tell its state from the answer. Only the
  code's holder learns why it can't be used. The answer's timing can differ:
  an unknown id is answered before any secret is compared, so in principle
  timing could tell an existing id from an unknown one. The rate limit below
  makes that impractical.
- **Rate limit.** Each client gets 10 redemption attempts per minute, counted
  in fixed one-minute windows. Every attempt counts, successful ones included.
  Further attempts get 429 `rate_limited`. The limit is checked before the
  request is read, so a 429 says nothing about the code. A client is an IPv4
  address or an IPv6 /64; an IPv4-mapped IPv6 address counts as its IPv4
  address. The address is the connection's or, with
  `POCKETLARDER_TRUST_PROXY=true`, the last `X-Forwarded-For` entry (see the
  hosting notes in the [README](../README.md)).
- **Device names.** The client names the device when it redeems an invite, and
  the name never makes redemption fail. The server cleans it:
  - Invisible and control characters are dropped.
  - Runs of whitespace collapse to one space, and leading and trailing
    whitespace is removed.
  - The name is cut to 64 characters (Unicode code points).
  - A name with nothing left becomes `"Unnamed device"`.
- **Listing, cancelling and clearing.** `GET /v1/invites` lists a member's
  invites, open, redeemed and expired, without their codes: the server keeps
  only a hash, so an invite can't be shown again. `DELETE /v1/invites/{id}`
  cancels one unredeemed invite, and `POST /v1/invites/clear` deletes a
  member's redeemed and expired invites. Any member may do this for their own
  invites, and an admin for any member's.
- **Revoking, cancelling or clearing invites doesn't sign anyone out.**
  `POST /v1/invites/revoke` and `DELETE /v1/invites/{id}` delete invites that
  haven't been redeemed, and `POST /v1/invites/clear` deletes redeemed and
  expired ones. Devices that already paired stay signed in. To sign one out, an
  admin uses `DELETE /v1/admin/devices/{id}`.

## Rate limits

- **Redemption.** Each client gets 10 attempts per minute, as described under
  Rate limit in [Invites](#invites).
- **Signed-in requests** are counted per device, after the token is checked. A
  request with a missing or bad token is never counted, so nobody can use up a
  device's budget without its token. A request refused with 403 `forbidden`
  counts.
- **`POST /v1/sync`** gets 120 requests per device per minute. That lets a
  queue of up to 60,000 ops (120 requests of 500 ops) through in one window.
- **Every other signed-in endpoint** shares one budget of 60 requests per
  device per minute.
- **Fixed windows.** Counts are kept in fixed one-minute windows.
- **Over budget** gives 429 `rate_limited`. It comes before the body is read,
  and nothing in the request is applied.
- **Restarts.** Counts live in memory and start over when the server restarts.

## Endpoints

| Method and path | Auth | Rate limit |
|---|---|---|
| `GET /v1/version` | none | none |
| `POST /v1/invites/redeem` | none | 10 per minute per client |
| `POST /v1/invites` | member | 60 per minute per device, shared |
| `POST /v1/invites/revoke` | member | 60 per minute per device, shared |
| `GET /v1/invites` | member | 60 per minute per device, shared |
| `DELETE /v1/invites/{id}` | member | 60 per minute per device, shared |
| `POST /v1/invites/clear` | member | 60 per minute per device, shared |
| `POST /v1/signout` | member | 60 per minute per device, shared |
| `DELETE /v1/account` | member | 60 per minute per device, shared |
| `POST /v1/sync` | member | 120 per minute per device |
| `GET /v1/admin/members` | admin | 60 per minute per device, shared |
| `PATCH /v1/admin/members/{id}` | admin | 60 per minute per device, shared |
| `DELETE /v1/admin/members/{id}` | admin | 60 per minute per device, shared |
| `DELETE /v1/admin/devices/{id}` | admin | 60 per minute per device, shared |

### GET /v1/version

Returns the server's version, MAJOR.MINOR.PATCH, so that a client can tell
whether it can work with this server before it signs in. No `Authorization`
header: one that is sent is ignored. The route answers a constant, so it has no
rate limit and reads no data. There is no request body.

```http
GET /v1/version
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{"version": "0.1.0"}
```

The route came with version 0.1.0. A server from before it answers with a
plain-text 404, `404 page not found`, like any path the API doesn't have.

Errors: none.

### POST /v1/invites/redeem

Redeems an invite code and pairs this device. No `Authorization` header.

```http
POST /v1/invites/redeem
Content-Type: application/json

{"code": "fdd4efb3-cf5b-44e7-bec4-94df8e478f5f.ArBLMeKiOpJu5jbcasIRDr8-zlqlbdWCoIfZ9EsLPio", "device_name": "Phone"}
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{"token": "902ce6e8-8fd1-4c91-80f4-de517bc0699f.5ScBr-9sICpv5jcJvuCpvsC_aggYC6337nbb9gHcyTs", "member_id": "7317f087-10f7-4bd2-b23e-c5d5726c04bd", "device_id": "902ce6e8-8fd1-4c91-80f4-de517bc0699f"}
```

The token is sent only this once. The server keeps only a hash of it, so a
lost token can't be recovered: the device needs a new invite. A token doesn't
expire. It stops working when the device signs out, when an admin revokes the
device, or when the member is removed.

Errors: 400 `invalid` (`malformed_body`), 401 `invalid_invite`,
409 `invite_redeemed`, 410 `invite_expired`, 413 `too_large`,
429 `rate_limited`.

### POST /v1/invites

Creates an invite. The body takes one of three forms:

- `{}` invites another device for the caller's own member. Any member may do
  this.
- `{"member_id": "<id>"}` invites a device for that member. Admins only.
- `{"new_member_name": "<name>"}` creates a new member, with their personal
  list, and invites their first device. The new member isn't an admin. Admins
  only.

A field counts as given when it is in the body, even as `""`. A non-admin who
gives either field gets 403 `forbidden`, and giving both gives 400 `invalid`
with the detail `member_id_and_new_member_name`.

A new member's name is cleaned first: Unicode compatibility normalisation
(NFKC), leading and trailing whitespace removed and runs of whitespace
collapsed to one space. What's left must be 1 to 100 characters with no
control or invisible characters, or the request gets 400 `invalid` with the
detail `bad_member_name`. Names are
unique ignoring case, so a name another member already has, in any case, gets
409 `conflict`.

```http
POST /v1/invites
Authorization: Bearer <token>
Content-Type: application/json

{"new_member_name": "Sam"}
```

```http
HTTP/1.1 201 Created
Content-Type: application/json

{"id": "fdd4efb3-cf5b-44e7-bec4-94df8e478f5f", "url": "pocketlarder://invite?server=https%3A%2F%2Flists.example.com&code=fdd4efb3-cf5b-44e7-bec4-94df8e478f5f.ArBLMeKiOpJu5jbcasIRDr8-zlqlbdWCoIfZ9EsLPio", "expires_at": "2026-10-28T09:00:00Z", "member_id": "7317f087-10f7-4bd2-b23e-c5d5726c04bd"}
```

`id` is the invite's id, the one `GET /v1/invites` lists. `DELETE
/v1/invites/{id}` takes it to cancel only this invite. `url` is the invite URL
to show as a QR code and as text. `member_id` is the member the invite signs in.

The invite belongs to the device that created it. Signing that device out, with
`POST /v1/signout` or `DELETE /v1/admin/devices/{id}`, cancels the invite if it
is still unredeemed. That includes the invites an admin's device made for
another member or a new member. Invites from `pocketlarder invite` belong to no
device, so a sign-out never cancels them.

When the member the invite is for already has 10 open invites, the request
gets 409 `too_many_invites` and creates nothing. A new member starts with none.

Errors: 400 `invalid` (`malformed_body`, `member_id_and_new_member_name` or
`bad_member_name`), 401 `unauthorized`, 403 `forbidden`, 404 `not_found`
(no member with that `member_id`), 409 `conflict`, 409 `too_many_invites`,
413 `too_large`, 429 `rate_limited`.

### POST /v1/invites/revoke

Deletes a member's unredeemed invites, so an invite sent to the wrong person
can't be used. The body is `{}` for the caller's own member, or
`{"member_id": "<id>"}` for another member, which needs an admin. Paired
devices stay signed in.

```http
POST /v1/invites/revoke
Authorization: Bearer <token>
Content-Type: application/json

{"member_id": "7317f087-10f7-4bd2-b23e-c5d5726c04bd"}
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{"revoked": 1}
```

`revoked` is how many invites were deleted, expired ones included.

Errors: 400 `invalid` (`malformed_body`), 401 `unauthorized`, 403 `forbidden`,
404 `not_found`, 413 `too_large`, 429 `rate_limited`.

### GET /v1/invites

Lists a member's invites: every invite of theirs the server still has, open,
redeemed and expired. There is no request body. Without a query, it lists the
caller's own member's invites, and any member may ask for those.
`?member_id=<id>` lists that member's invites and needs an admin. The parameter
counts as given when it is in the query, even empty: a non-admin who gives it,
even with their own id, gets 403 `forbidden`, and an admin naming an unknown
or malformed id gets 404 `not_found`.

```http
GET /v1/invites?member_id=7317f087-10f7-4bd2-b23e-c5d5726c04bd
Authorization: Bearer <token>
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{
  "invites": [
    {"id": "fdd4efb3-cf5b-44e7-bec4-94df8e478f5f", "state": "open", "expires_at": "2026-10-28T09:00:00Z"},
    {"id": "0b9b1f0e-6a43-4c8e-9a3d-2f8f6c1d7e55", "state": "redeemed", "expires_at": "2026-10-27T18:30:00Z"},
    {"id": "5c2e7d1a-93b4-4f0e-8d61-7a0c4b9e2f13", "state": "expired", "expires_at": "2026-10-26T08:15:00Z"}
  ]
}
```

- Each invite has exactly `id`, `state` and `expires_at`. The list never
  carries a code, a secret, a hash or an invite URL: the server keeps only a
  hash of the secret, so an open invite can't be shown again.
- `state` is worked out on the server when it answers, by the same rule
  redemption uses: `redeemed` once the invite was redeemed, otherwise
  `expired` from `expires_at` on, otherwise `open`. A client shows it as it is
  and doesn't compare `expires_at` with its own clock.
- Invites are ordered by `expires_at`, latest first, then by `id`.
- A member without invites gets `{"invites": []}`.

Errors: 401 `unauthorized`, 403 `forbidden`, 404 `not_found`,
429 `rate_limited`.

### DELETE /v1/invites/{id}

Cancels one invite: the server deletes it, so its code stops working. The
member's other invites stay as they are. There is no request body. An
unredeemed invite is cancelled whether it is open or expired. Any member may
cancel their own member's invites, and an admin any member's.

```http
DELETE /v1/invites/fdd4efb3-cf5b-44e7-bec4-94df8e478f5f
Authorization: Bearer <token>
```

```http
HTTP/1.1 204 No Content
```

Nothing is deleted when the request is refused:

- An unknown invite, or an id that isn't a lowercase UUID, gives 404
  `not_found`.
- Another member's invite gives a non-admin the same 404 `not_found`, whatever
  its state, so nobody can find out which ids exist.
- A redeemed invite gives 409 `invite_redeemed`. Its device stays signed in.

Errors: 401 `unauthorized`, 404 `not_found`, 409 `invite_redeemed`,
429 `rate_limited`.

### POST /v1/invites/clear

Deletes a member's redeemed and expired invites, so that they leave the list.
Open invites stay and still work, and devices that paired with a cleared
invite stay signed in. The body is `{}` for the caller's own member, or
`{"member_id": "<id>"}` for another member, which needs an admin, as for
`POST /v1/invites/revoke`.

```http
POST /v1/invites/clear
Authorization: Bearer <token>
Content-Type: application/json

{}
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{"cleared": 2}
```

`cleared` is how many invites were deleted.

Errors: 400 `invalid` (`malformed_body`), 401 `unauthorized`, 403 `forbidden`,
404 `not_found`, 413 `too_large`, 429 `rate_limited`.

### POST /v1/signout

Signs this device out: the server deletes it, and its token stops working.
The unredeemed invites this device created are cancelled too, including those
it made for other members. Other invites of the member stay valid. There is no
request body.

```http
POST /v1/signout
Authorization: Bearer <token>
```

```http
HTTP/1.1 204 No Content
```

Errors: 401 `unauthorized`, 429 `rate_limited`.

### DELETE /v1/account

Deletes the caller's own member. Any member may call it. There is no request
body. It deletes the member as `DELETE /v1/admin/members/{id}` does: all their
devices, this one included, are signed out, and their invites (including those
their devices created for other members), personal list and its entries are
deleted. Their entries on shared lists and the catalog stay.

The only admin gets 409 `last_admin` while other members exist. As the only
member, the deletion goes through and leaves the household with no members;
`pocketlarder invite --new-admin <name>` starts it over.

```http
DELETE /v1/account
Authorization: Bearer <token>
```

```http
HTTP/1.1 204 No Content
```

Errors: 401 `unauthorized`, 409 `last_admin`, 429 `rate_limited`.

### GET /v1/admin/members

Lists every member with their devices. Admins only.

```http
GET /v1/admin/members
Authorization: Bearer <token>
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{
  "members": [
    {
      "id": "3f367fb6-d649-4507-8a37-a0813a0cdfb7",
      "name": "Alex",
      "is_admin": true,
      "privacy": "open",
      "pending_invites": 0,
      "devices": [
        {"id": "41c68cb8-2f63-4d34-92b5-26d3521f739d", "name": "Tablet", "created_at": "2026-10-20T08:15:00Z", "last_seen_at": "2026-10-27T10:00:00Z"}
      ]
    },
    {
      "id": "7317f087-10f7-4bd2-b23e-c5d5726c04bd",
      "name": "Sam",
      "is_admin": false,
      "privacy": "hidden",
      "pending_invites": 0,
      "devices": [
        {"id": "902ce6e8-8fd1-4c91-80f4-de517bc0699f", "name": "Phone", "created_at": "2026-10-27T09:30:00Z", "last_seen_at": "2026-10-27T09:45:12Z"}
      ]
    },
    {
      "id": "850c282d-bf55-4b61-acbe-afcce2a7a6c4",
      "name": "Robin",
      "is_admin": false,
      "privacy": "open",
      "pending_invites": 1,
      "devices": []
    }
  ]
}
```

- Members and each member's devices are ordered by id. The order means
  nothing else.
- `privacy` is the member's personal list setting: `open`, `readonly` or
  `hidden`.
- `pending_invites` counts the member's invites that are neither redeemed nor
  expired. A member who was invited but never paired has `"devices": []` and
  can be removed like any other member.
- `last_seen_at` is the time of the device's last authenticated request.

Errors: 401 `unauthorized`, 403 `forbidden`, 429 `rate_limited`.

### PATCH /v1/admin/members/{id}

Makes a member an admin, or removes their admin rights. Admins only. The body
must have `is_admin`, a boolean. The change applies from the member's next
request.

```http
PATCH /v1/admin/members/7317f087-10f7-4bd2-b23e-c5d5726c04bd
Authorization: Bearer <token>
Content-Type: application/json

{"is_admin": true}
```

```http
HTTP/1.1 204 No Content
```

Errors: 400 `invalid` (`missing_is_admin` for no `is_admin` or a `null` one,
`malformed_body` for one that isn't a boolean), 401 `unauthorized`,
403 `forbidden`, 404 `not_found`, 409 `last_admin` (the only admin can't
remove their own admin rights), 413 `too_large`, 429 `rate_limited`.

### DELETE /v1/admin/members/{id}

Removes a member. Admins only. Their devices are signed out, and their
invites, personal list and its entries are deleted. Because their devices are
signed out, the unredeemed invites those devices created are cancelled too,
including ones made for other members. An admin may remove themselves when
another admin is left.

```http
DELETE /v1/admin/members/850c282d-bf55-4b61-acbe-afcce2a7a6c4
Authorization: Bearer <token>
```

```http
HTTP/1.1 204 No Content
```

Errors: 401 `unauthorized`, 403 `forbidden`, 404 `not_found`, 409 `last_admin`
(the only admin can't be removed), 429 `rate_limited`.

### DELETE /v1/admin/devices/{id}

Signs a device out by deleting it. Its token stops working. Admins only. This
works for any device, the caller's own included. The unredeemed invites the
device created are cancelled too, including those it made for other members.
Other invites of the member stay valid.

```http
DELETE /v1/admin/devices/902ce6e8-8fd1-4c91-80f4-de517bc0699f
Authorization: Bearer <token>
```

```http
HTTP/1.1 204 No Content
```

Errors: 401 `unauthorized`, 403 `forbidden`, 404 `not_found`,
429 `rate_limited`.

## Sync

A client keeps a full local copy of everything its member may see, and works
on that copy offline. Every change the member makes is an op: the client
applies it to its copy, queues it, and sends the queue to `POST /v1/sync`. The
server applies the ops in one transaction and answers with a snapshot of
everything the member may see after them.

### POST /v1/sync

Applies queued ops and returns a snapshot. Any member.

The body is `{"ops": [...]}` with at most 500 ops. A longer queue goes in
several requests, in queue order, each sent after the one before got its
response. `{"ops": []}` applies nothing and just fetches a snapshot. Each op
carries an `op_id`, a `type` and the fields its type lists under
[Operations](#operations). Send no other fields: one the API doesn't know
makes the whole request 400 `invalid` with the detail `malformed_body`.

```http
POST /v1/sync
Authorization: Bearer <token>
Content-Type: application/json

{"ops": [
  {"op_id": "c1556fb5-68a1-4d4b-874c-0a7d69c81dcc", "type": "entry.add", "id": "ae94504a-2040-4e7b-bfea-d548f7d2f25e", "list_id": "8832e435-0cdc-4290-b837-bbcc46e65f42", "text": "Burrito spice", "quantity": "2"},
  {"op_id": "dd597075-5860-45fb-91e7-bd55836bf114", "type": "entry.buy", "id": "f4c9ecca-9050-43c7-b9af-3533815f47b4"}
]}
```

```http
HTTP/1.1 200 OK
Content-Type: application/json

{
  "rejected": [
    {"op_id": "dd597075-5860-45fb-91e7-bd55836bf114", "reason": "not_found"}
  ],
  "snapshot": {
    "me": {"member_id": "3f367fb6-d649-4507-8a37-a0813a0cdfb7", "device_id": "41c68cb8-2f63-4d34-92b5-26d3521f739d", "is_admin": true},
    "members": [
      {"id": "3f367fb6-d649-4507-8a37-a0813a0cdfb7", "name": "Alex", "is_admin": true, "privacy": "open"},
      {"id": "7317f087-10f7-4bd2-b23e-c5d5726c04bd", "name": "Sam", "is_admin": false, "privacy": "hidden"}
    ],
    "lists": [
      {"id": "25662915-e490-432f-9165-23d1318ebafd", "owner_id": null, "name": "Party", "color": "teal", "archived": false, "writable": true},
      {"id": "8832e435-0cdc-4290-b837-bbcc46e65f42", "owner_id": "3f367fb6-d649-4507-8a37-a0813a0cdfb7", "name": null, "color": null, "archived": false, "writable": true}
    ],
    "stores": [
      {"id": "56058b71-5fd8-4e28-8784-5a26ddd960c0", "name": "Corner shop", "position": 0}
    ],
    "categories": [
      {"id": "5cb64f0a-df16-48a1-bb51-7896414bc438", "store_id": "56058b71-5fd8-4e28-8784-5a26ddd960c0", "name": "Dairy", "position": 0}
    ],
    "items": [
      {"id": "6c052e92-3357-493b-9e07-65ae1fb0802f", "name": "Milk", "default_store_id": "56058b71-5fd8-4e28-8784-5a26ddd960c0"}
    ],
    "placements": [
      {"item_id": "6c052e92-3357-493b-9e07-65ae1fb0802f", "store_id": "56058b71-5fd8-4e28-8784-5a26ddd960c0", "category_id": "5cb64f0a-df16-48a1-bb51-7896414bc438"}
    ],
    "entries": [
      {"id": "785a8c25-38e6-4526-80ca-290927283c0f", "list_id": "8832e435-0cdc-4290-b837-bbcc46e65f42", "item_id": "6c052e92-3357-493b-9e07-65ae1fb0802f", "text": "Milk", "quantity": "", "note": "", "store_id": "56058b71-5fd8-4e28-8784-5a26ddd960c0", "created_at": "2026-10-26T18:30:00Z", "bought_at": "2026-10-27T09:12:40Z"},
      {"id": "ae94504a-2040-4e7b-bfea-d548f7d2f25e", "list_id": "8832e435-0cdc-4290-b837-bbcc46e65f42", "item_id": null, "text": "Burrito spice", "quantity": "2", "note": "", "store_id": null, "created_at": "2026-10-27T10:00:00Z", "bought_at": null}
    ]
  }
}
```

`rejected` lists the ops that changed nothing, each with its `op_id` and a
`reason`: `invalid`, `forbidden`, `not_found` or `conflict`. It is `[]` when
every op applied.

Errors: 400 `invalid` (`malformed_body`, or `too_many_ops` for more than 500
ops),
401 `unauthorized`, 413 `too_large` (over 1 MiB), 429 `rate_limited`. On any
error nothing in the request was applied.

### The snapshot

Every array is present, and `[]` when empty.

- `me`: the caller's `member_id` and `device_id`, and `is_admin`.
- `members`: every member of the household, with `id`, `name`, `is_admin` and
  `privacy` (`open`, `readonly` or `hidden`). Members who were invited but
  never paired are included.
- `lists`: the lists the caller sees, with `id`, `owner_id`, `name`, `color`,
  `archived` and `writable`. `owner_id` is the member whose personal list it
  is, or `null` for a shared list. `name` and `color` are `null` on personal
  lists. `archived` and `writable` are booleans.
- `stores` (`id`, `name`, `position`), `categories` (`id`, `store_id`, `name`,
  `position`), `items` (`id`, `name`, `default_store_id`) and `placements`
  (`item_id`, `store_id`, `category_id`): the household catalog, all of it, for
  every member. An item's `default_store_id` is `null` until it has one. A
  placement is the item's category in that store.
- `entries`: `id`, `list_id`, `item_id`, `text`, `quantity`, `note`,
  `store_id`, `created_at` and `bought_at`. `item_id` and `store_id` are `null`
  until the entry is filed. `quantity` and `note` are `""` when not set.
  `bought_at` is `null` while the entry is open.

Stores and categories are ordered by `position`, then `id`. Placements are
ordered by `item_id`, then `store_id`. Everything else is ordered by `id`, and
that order means nothing else.

What a member sees:

- Every shared list, archived ones included, their own personal list, and
  every other member's personal list unless its owner set it to `hidden`.
- A hidden list and its entries, recently bought ones included, never reach
  another member's device. Admins get no exception.
- `writable` says whether the caller's ops on the list apply. It is `true` for
  shared lists, the caller's own list and other members' `open` lists, and
  `false` for `readonly` lists. Ops on a list that isn't writable, hidden ones
  included, are rejected `forbidden`.
- Every open entry of each list the member sees, plus the newest 50 bought
  entries of each of those lists. Older bought entries stay on the server but
  aren't sent.

**Not filed yet.** A client shows an entry under "Not filed yet" when it has
no `item_id`, no `store_id`, or no placement for its (`item_id`, `store_id`).

### Operations

Every op has an `op_id`, a lowercase UUID the client makes for it, and a
`type`. An op whose `op_id` isn't a lowercase UUID, or whose `type` isn't one
below, is rejected `invalid`. The ids a client creates, the `id` of
`entry.add`, `list.create`, `store.create` and `category.create` and the
`new_item_id` of `entry.place`, are lowercase UUIDs too.

Text is cleaned before it is stored: Unicode normalisation (NFC), leading and
trailing whitespace removed and runs of whitespace collapsed to one space.
What's left must not be empty, must have no control characters, and must fit
its limit in characters (Unicode code points): `text` and `name` 100,
`quantity` 32 and `note` 200. A value that fails is `invalid`.

Fields marked `?` are optional. Every entry op except `entry.add` gives
`not_found` when the entry doesn't exist and `forbidden` when its list isn't
writable. Any member may run the list, store, category and item ops. In
them, an id that names something that doesn't exist, malformed ones
included, is `not_found`.

#### entry.add

Fields: `id`, `list_id`, `item_id?`, `text?`, `store_id?`, `quantity?`,
`note?`.

Adds an open entry to the list.

- With `item_id`: the entry's `text` is the item's name, and a `text` in the
  op is ignored. Its store is `store_id`, or else the item's default store.
- Without `item_id`: `text` is required, and the entry is unfiled, with no
  item and no store. Giving `store_id` is `invalid`.
- `quantity` and `note` are `""` when absent or `""`.
- An `id` that an entry already has makes the op do nothing, without a
  rejection.

Rejected: `not_found` (the list, the item or the store doesn't exist),
`forbidden` (the list isn't writable), `invalid` (a bad `id`, no `text`
without `item_id`, a `store_id` without `item_id`, or a value that fails
cleaning).

#### entry.update

Fields: `id`, `quantity?`, `note?`.

Sets each field that is present. `""` clears it.

Rejected: `not_found`, `forbidden`, `invalid` (neither field, or a value that
fails cleaning).

#### entry.buy

Fields: `id`.

Crosses the entry off. `bought_at` is the time the first `entry.buy` reached
the server, and buying the entry again keeps that time.

Rejected: `not_found`, `forbidden`.

#### entry.unbuy

Fields: `id`.

Makes the entry open again: `bought_at` becomes `null`.

Rejected: `not_found`, `forbidden`.

#### entry.delete

Fields: `id`.

Deletes the entry.

Rejected: `not_found`, `forbidden`.

#### entry.place

Fields: `id`, `store_id`, `category_id?`, `new_item_id?`.

Files an entry in a store, or moves it to another store.

- `store_id` must exist. A `category_id` must be a category of that store.
- An entry with no item needs `category_id` and `new_item_id`. If an item has
  the entry's text as its name, ignoring case, the entry links to that item.
  Otherwise a new item is created with `new_item_id` as its id, the entry's
  text as its name and `store_id` as its default store.
- On an entry that has an item, `new_item_id` is ignored.
- Then the entry's store becomes `store_id`. If `category_id` is given, it
  becomes the item's placement in that store. An item without a default store
  gets `store_id`.

Rejected: `not_found` (the entry or the store doesn't exist), `forbidden`,
`invalid` (a `category_id` that doesn't exist or is in another store, or, on
an entry with no item, a missing `category_id` or a bad `new_item_id`),
`conflict` (`new_item_id` is already another item's id).

#### member.set_privacy

Fields: `privacy`.

Sets the privacy of the caller's own personal list:

- `open`: other members see it and may change it.
- `readonly`: other members see it, and their ops on it are rejected
  `forbidden`.
- `hidden`: other members don't get the list or its entries at all, and their
  ops on it are rejected `forbidden`.

The owner always sees and changes their own list. Hidden covers the list and
its entries, not the catalog: an item created by filing an entry from a hidden
list is in every member's snapshot, like the rest of the catalog.

Rejected: `invalid` (anything but `open`, `readonly` or `hidden`).

#### list.create

Fields: `id`, `name`, `color`.

Creates a shared list, not archived. `color` is one of `red`, `orange`,
`yellow`, `green`, `teal`, `blue`, `purple`, `pink` or `gray`.

Rejected: `invalid` (a bad `id`, a missing `name` or one that fails cleaning,
or a missing `color` or one not in the list above), `conflict` (`id` is
already a list's id).

#### list.update

Fields: `id`, `name?`, `color?`, `archived?`.

Sets each field that is present on a shared list. `archived` is a boolean. An
archived list stays in every member's snapshot, with `archived` true.

Rejected: `not_found` (the list doesn't exist), `forbidden` (a personal list,
the caller's own included), `invalid` (no field, a `name` that fails
cleaning, or a `color` not in the list under `list.create`).

#### store.create

Fields: `id`, `name`.

Creates a store after all the others: its `position` is one more than the
highest, or 0 for the first store.

Rejected: `invalid` (a bad `id`, or a missing `name` or one that fails
cleaning), `conflict` (`id` is already a store's id).

#### store.rename

Fields: `id`, `name`.

Sets the store's name.

Rejected: `not_found`, `invalid` (a missing `name` or one that fails
cleaning).

#### store.delete

Fields: `id`.

Deletes the store, its categories and every placement in it. Items that had
it as their default store have none, and entries filed in it lose their
`store_id`. The entries themselves stay, keep their item and text, and show
under "Not filed yet".

Rejected: `not_found`.

#### store.reorder

Fields: `ids`.

Reorders the stores. The stores listed in `ids` take positions from 0 up in
the order given, and every other store follows them in its previous order, so
the positions run from 0 to one less than the number of stores. Ids that
aren't a store's are ignored, and an id listed twice counts where it first
appears. An empty or absent `ids` keeps the order and only renumbers.
Unlisted stores follow instead of being dropped, so that a stale client can't
knock out a store it has never heard of.

Never rejected.

#### category.create

Fields: `id`, `store_id`, `name`.

Creates a category after the store's others: its `position` is one more than
the highest in that store, or 0 for the store's first category.

Rejected: `not_found` (the store doesn't exist), `invalid` (a bad `id`, or a
missing `name` or one that fails cleaning), `conflict` (`id` is already a
category's id).

#### category.rename

Fields: `id`, `name`.

Sets the category's name.

Rejected: `not_found`, `invalid` (a missing `name` or one that fails
cleaning).

#### category.delete

Fields: `id`.

Deletes the category and the placements that use it. Entries keep their
`item_id` and `store_id`, and an entry whose item lost its placement in that
store shows under "Not filed yet".

Rejected: `not_found`.

#### category.reorder

Fields: `store_id`, `ids`.

Reorders the store's categories by the same rule as `store.reorder`, within
that store only. A category of another store is an unknown id here, and the
other store's order doesn't change.

Rejected: `not_found` (the store doesn't exist).

#### item.update

Fields: `id`, `name?`, `default_store_id?`.

Sets each field that is present. `default_store_id` `""` clears the default
store. A new `name` must not be another item's name, ignoring case; changing
only the case of the item's own name is fine. Renaming an item doesn't change
the `text` of its entries.

Rejected: `not_found` (the item or a non-empty `default_store_id` doesn't
exist), `invalid` (neither field, or a `name` that fails cleaning),
`conflict` (another item has that name, ignoring case).

#### item.place

Fields: `id`, `store_id`, `category_id`.

Makes `category_id` the item's placement in `store_id`, replacing the one it
had there. The item's default store and its entries don't change.

Rejected: `not_found` (the item or the store doesn't exist), `invalid` (a
missing `category_id`, or one that doesn't exist or is in another store).

#### item.delete

Fields: `id`.

Deletes the item and its placements. Its entries lose their `item_id` but keep
their `text` and `store_id`, and show under "Not filed yet".

Rejected: `not_found`.

### Rules

- **Ops are idempotent by `op_id`.** The server remembers every `op_id` it
  has applied for 90 days, and skips an op whose `op_id` it remembers, without
  a rejection. A batch sent again after a lost response therefore changes
  nothing twice, and doesn't bring back an entry deleted since.
- **A 200 consumes every op in the request.** Each op was applied, skipped as
  a repeat or rejected. The client drops all of them from its queue, whether
  or not they are in `rejected`. A rejected op's effect isn't in the snapshot,
  so it leaves the client's copy when the snapshot replaces it.
- **Any other status applies nothing.** The client keeps the batch and sends
  it again later, unchanged. A batch within the limits above never gets 400 or
  413, and a 401 `unauthorized` means the device is signed out.
- **Ops apply in the order they arrive**, within a request and across
  requests, and the last one wins: when two members change the same thing,
  the change that reaches the server last stays.
- **Each snapshot replaces the client's whole local copy.** Anything not in it
  is gone from the client. This is how a list that was just hidden, with its
  entries, leaves other members' devices.

**The client's duty.** The server can't see a client's queue. The client keeps
every op the server hasn't acknowledged with a 200, both those still queued
and those in a request awaiting its response, and re-applies them, in queue
order, on top of every snapshot it receives. This way a sync never undoes a
local change: an entry crossed off offline stays crossed off until its
`entry.buy` reaches the server.
