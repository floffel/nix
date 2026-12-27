#!/bin/bash
#
# Create (or repair) the Matrix paging room and its webhook, on nixmatrix.
#
# Run on the nixmatrix container as root:  bash matrix-alerts-setup.sh
#
# Why a script instead of config: a hookshot webhook is a Matrix *state event*,
# and state events need a room ID that only exists at runtime. Everything that
# can be declarative lives in nixmatrix/hookshot.nix; this is the one runtime
# step, and it is idempotent, so re-running it after a switch (or after someone
# deletes the room) is the fix rather than a mystery.
#
# What it does:
#   1. acts as the appservice user (@hookshot) with the as_token from the
#      registration file hookshot and Synapse already share;
#   2. creates #alerts:minnecker.com (private, non-federated) and invites the
#      alerting user, remembering the room ID under /var/lib/secrets/hookshot;
#   3. writes the generic-webhook state event that turns POSTs into messages;
#   4. proves the path end to end by posting a test and reading it back out of
#      the room, because "the pager is configured" and "the pager delivered"
#      are different claims and only the second one is worth anything.
#
# The room is deliberately not encrypted: hookshot's E2EE needs its own storage
# and device state, and the room holds alert text about machines you already run
# on your own homeserver.

set -uo pipefail
PATH=/run/current-system/sw/bin:/run/current-system/sw/sbin:/usr/bin:/bin

HS=http://localhost:8008
DOMAIN=minnecker.com
BOT="@hookshot:${DOMAIN}"
ALERT_USER="${ALERT_USER:-@florian:${DOMAIN}}"
HOOK="${HOOK:-alerts}"
REG=${REG:-/var/lib/secrets/hookshot/registration.yaml}
ROOMFILE=${ROOMFILE:-/var/lib/secrets/hookshot/alerts-room}
WEBHOOK=${WEBHOOK:-http://10.20.20.19:9000/webhook/${HOOK}}

[ -r "$REG" ] || { echo "ERROR: no registration at $REG (run a switch first)"; exit 1; }
AS=$(sed -n 's/^as_token:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$REG")
[ -n "$AS" ] || { echo "ERROR: as_token not found in $REG"; exit 1; }

enc() { printf '%s' "$1" | sed -e 's/!/%21/g' -e 's/:/%3A/g' -e 's/@/%40/g'; }
BOTQ=$(enc "$BOT")

api() { # method path [json-body]
  local method=$1 path=$2 body=${3:-}
  # The appservice acts as its bot user through ?user_id=.  Note the ? vs &:
  # appending "&user_id=" to a path that has no query string turns the path
  # itself into "createRoom&user_id=..." and Synapse answers M_UNRECOGNIZED
  # ("Unrecognized request"), which reads like a permissions problem and is not.
  case "$path" in
    *\?*) sep="&" ;;
    *) sep="?" ;;
  esac
  if [ -n "$body" ]; then
    curl -sS -m 20 -X "$method" -H "Authorization: Bearer $AS" \
      -H 'Content-Type: application/json' --data "$body" \
      "${HS}${path}${sep}user_id=${BOTQ}" 2>&1
  else
    curl -sS -m 20 -X "$method" -H "Authorization: Bearer $AS" \
      "${HS}${path}${sep}user_id=${BOTQ}" 2>&1
  fi
}

# ------------------------------------------------------------------ room id ---
ROOM=""
if [ -s "$ROOMFILE" ]; then
  ROOM=$(head -1 "$ROOMFILE" | tr -d '[:space:]')
  if [ -n "$ROOM" ]; then
    if ! api GET "/_matrix/client/v3/rooms/$(enc "$ROOM")/state/m.room.create" \
        | grep -q '"creator"'; then
      echo "Stored room $ROOM is gone; creating a new one."
      ROOM=""
    fi
  fi
fi

if [ -n "$ROOM" ]; then
  echo "room: reusing $ROOM"
else
  echo "room: creating #alerts:${DOMAIN}"
  RES=$(api POST /_matrix/client/v3/createRoom "{
    \"name\": \"Alerts\",
    \"topic\": \"Machine alerts: Proxmox fleet, backups, monitoring.\",
    \"preset\": \"private_chat\",
    \"visibility\": \"private\",
    \"room_alias_name\": \"alerts\",
    \"invite\": [\"${ALERT_USER}\"],
    \"creation_content\": {\"m.federate\": false}
  }")
  ROOM=$(printf '%s' "$RES" | sed -n 's/.*"room_id":"\([^"]*\)".*/\1/p')
  [ -n "$ROOM" ] || { echo "ERROR: createRoom failed: $RES"; exit 1; }
  install -d -m 0750 -o root -g matrix-synapse "$(dirname "$ROOMFILE")"
  printf '%s\n' "$ROOM" > "$ROOMFILE"
  chmod 0640 "$ROOMFILE"
  chown root:matrix-synapse "$ROOMFILE"
  echo "room: $ROOM (stored in $ROOMFILE)"
fi

# The bot has to be able to talk; it is the creator, so it normally already is.
api PUT "/_matrix/client/v3/rooms/$(enc "$ROOM")/state/m.room.power_levels" \
  '{"users":{"'"$BOT"'":100,"'"$ALERT_USER"'":100},"events_default":0,"state_default":50,"users_default":0}' >/dev/null
# Invite again if the room was recreated or the user was never let in.
api POST "/_matrix/client/v3/rooms/$(enc "$ROOM")/invite" \
  '{"user_id":"'"$ALERT_USER"'"}' >/dev/null

# ------------------------------------------------------------------- the hook ---
# Single-quoted JS on purpose: it goes into a JSON string verbatim, so double
# quotes or backslashes here would need escaping and invite mistakes.
#
# msgtype m.text and the explicit mention are the point of this function, not
# decoration.  Hookshot defaults webhook output to m.notice, and Matrix's
# default push rules do not notify for m.notice; without these two fields the
# room would fill up silently and nothing would ever wake anyone.
TRANSFORM="var t = (data && typeof data.text === 'string' && data.text.length) ? data.text : JSON.stringify(data); result = { version: 'v2', msgtype: 'm.text', plain: t, mentions: { user_ids: ['"$ALERT_USER"'] }, hints: { showUrlPreviews: false } };"

RES=$(api PUT "/_matrix/client/v3/rooms/$(enc "$ROOM")/state/uk.half-shot.matrix-hookshot.generic.hook/${HOOK}" \
  "{\"name\":\"${HOOK}\",\"includeHookBody\":false,\"waitForComplete\":false,\"transformationFunction\":\"${TRANSFORM}\"}")
printf '%s' "$RES" | grep -q '"event_id"' || { echo "ERROR: hook state failed: $RES"; exit 1; }
echo "hook: ${HOOK} written to room state"

# ------------------------------------------------------- prove it delivered ---
TEXT="pager path test from $(hostname) at $(date -Is) -- no action needed"
CODE=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST "$WEBHOOK" \
  -H 'Content-Type: application/json' --data "{\"text\":\"${TEXT}\"}" 2>&1)
echo "webhook: POST $WEBHOOK -> HTTP $CODE"

sleep 3
LAST=$(api GET "/_matrix/client/v3/rooms/$(enc "$ROOM")/messages?dir=b&limit=5" \
  | grep -o '"text":"[^"]*"' | head -1)
case "$LAST" in
  *pager\ path\ test*) echo "delivered: $LAST" ;;
  *) echo "WARNING: the test message is not the newest event in the room; last text seen: ${LAST:-none}"
     echo "         check: journalctl -u matrix-hookshot -n 50"
     exit 1 ;;
esac

echo
echo "Pager is live."
echo "  room        : #alerts:${DOMAIN}  ($ROOM)"
echo "  webhook URL : $WEBHOOK"
echo "  payload     : {\"text\": \"...\"}  (markdown; anything else is JSON-stringified)"
