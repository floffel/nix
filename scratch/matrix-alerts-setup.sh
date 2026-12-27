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
#   3. mints the hookId, records it in the bot's room account data and only
#      *then* writes the generic-webhook state event that turns POSTs into
#      messages (see the hookId section below for why that order is required);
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
HOOKIDFILE=${HOOKIDFILE:-/var/lib/secrets/hookshot/alerts-hookid}
HOOK_HOST=${HOOK_HOST:-http://10.20.20.19:9000}
# The hookId is a path segment, not the hook's name: hookshot serves
# /webhook/<hookId> and looks the connection up by that id.  It is therefore a
# bearer secret -- the hookshot source says so in as many words -- which is why
# it lands in /var/lib/secrets and never in the Nix store or this repo.
HOOKID_URL=""

[ -r "$REG" ] || { echo "ERROR: no registration at $REG (run a switch first)"; exit 1; }
AS=$(sed -n 's/^as_token:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$REG")
[ -n "$AS" ] || { echo "ERROR: as_token not found in $REG"; exit 1; }

enc() { printf '%s' "$1" | sed -e 's/!/%21/g' -e 's/:/%3A/g' -e 's/@/%40/g'; }
BOTQ=$(enc "$BOT")
HOOK_EVT="uk.half-shot.matrix-hookshot.generic.hook"
# The identity a generic hook actually posts as.
HOOK_USER="@_webhooks_${HOOK}:${DOMAIN}"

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
    # Liveness = "the room still answers".  Do not probe for a field: m.room.create
    # used to carry "creator" and spec v1.2 dropped it, so a field test reports a
    # healthy room as deleted and the next run then fails on the taken alias.
    # M_NOT_FOUND is the only answer that means "gone".
    PROBE=$(api GET "/_matrix/client/v3/rooms/$(enc "$ROOM")/state/m.room.create")
    case "$PROBE" in
      *M_NOT_FOUND*) echo "Stored room $ROOM is gone; creating a new one." ; ROOM="" ;;
      *) echo "room: reusing $ROOM" ;;
    esac
  fi
fi

if [ -z "$ROOM" ]; then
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
  if [ -z "$ROOM" ]; then
    # The alias outliving the stored room id is the normal way to get here -- a
    # room created by an earlier run, or by hand.  Follow the alias rather than
    # inventing a second alerts room, because two alert rooms means alerts in
    # whichever one nobody is looking at.
    case "$RES" in
      *M_ROOM_IN_USE*)
        echo "alias #alerts:${DOMAIN} already points at a room; following it"
        ROOM=$(api GET "/_matrix/client/v3/directory/room/$(enc "#alerts:${DOMAIN}")" \
          | sed -n 's/.*"room_id":"\([^"]*\)".*/\1/p')
        ;;
    esac
  fi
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
# Each generic hook posts as its own user, @_webhooks_<hook>:<domain>, not as
# @hookshot.  Hookshot does invite it on demand, but the first POST after a room
# is recreated then spends a round trip on "M_FORBIDDEN: You are not invited to
# this room" before recovering.  Invite it here so the first alert of an
# incident is the one that arrives, not the one that retries.
api POST "/_matrix/client/v3/rooms/$(enc "$ROOM")/invite" \
  '{"user_id":"'"$HOOK_USER"'"}' >/dev/null

# ------------------------------------------------------------------ the id ---
# A generic hook's id lives in the *bot's* room account data, as
# { "<hookId>": "<stateKey>" }, and hookshot only ever mints one itself when
# the state event came from a human.  Written by the appservice user, the
# lookup refuses: "No hookId found ... Refusing to generate a hookId as it's
# owned by us."  So we do what hookshot's own provisioning code does -- write
# the account data first, then the state -- and keep the id in a file so the
# webhook URL survives a re-run instead of silently changing under Alertmanager.
if [ -s "$HOOKIDFILE" ]; then
  HOOKID=$(head -1 "$HOOKIDFILE" | tr -d '[:space:]')
  echo "hookId: reusing $(printf '%s' "$HOOKID" | cut -c1-8)..."
else
  HOOKID=$(cat /proc/sys/kernel/random/uuid)
  install -d -m 0750 -o root -g matrix-synapse "$(dirname "$HOOKIDFILE")"
  printf '%s\n' "$HOOKID" > "$HOOKIDFILE"
  chmod 0640 "$HOOKIDFILE"
  chown root:matrix-synapse "$HOOKIDFILE"
  echo "hookId: minted $(printf '%s' "$HOOKID" | cut -c1-8)... (stored in $HOOKIDFILE)"
fi
HOOKID_URL="${HOOK_HOST}/webhook/${HOOKID}"

RES=$(api PUT "/_matrix/client/v3/user/${BOTQ}/rooms/$(enc "$ROOM")/account_data/${HOOK_EVT}" \
  "{\"${HOOKID}\":\"${HOOK}\"}")
# Room account data writes answer with an empty object, so the only failure
# signal is an errcode; grepping for a success marker would fail every time.
printf '%s' "$RES" | grep -q '"errcode"' && { echo "ERROR: account data failed: $RES"; exit 1; }
echo "hookId: recorded in the bot's room account data"

# ------------------------------------------------------------------- the hook ---
# Single-quoted JS on purpose: it goes into a JSON string verbatim, so double
# quotes or backslashes here would need escaping and invite mistakes.
#
# Two things here are the point, not decoration:
#
# msgtype m.text.  Hookshot defaults webhook output to m.notice, and Matrix's
# default push rules do not notify for m.notice; without this the room would
# fill up silently and nothing would ever wake anyone.
#
# The mention, and when it is applied.  A mention is what makes a phone buzz,
# so it has to mean something: mentioning on every message trains you to
# ignore the pager, which is worse than no pager.  The bridge prefixes critical
# payloads with the red-circle marker, so the marker is the contract between the
# two files, and it is the whole notification policy in one substring: red
# mentions you and nothing else does, which is what lets Element's "mentions
# only" setting wake you for incidents while the amber warnings and the green
# nightly all-clear wait in the room to be read.  Amber and green come from the
# same bridge (nixmonitoring/matrix-bridge.py) and are deliberately unmentioned.
# If you change a prefix there, change the marker here too -- and re-run this
# script, because the transform function lives in room state.
# No double quotes and no backslashes: this string is embedded in JSON.
CRIT_MARK="🔴"
TRANSFORM="var t = (data && typeof data.text === 'string' && data.text.length) ? data.text : JSON.stringify(data); var r = { version: 'v2', msgtype: 'm.text', plain: t, hints: { showUrlPreviews: false } }; if (t.indexOf('"$CRIT_MARK"') !== -1) { r.mentions = { user_ids: ['"$ALERT_USER"'] }; } result = r;"

RES=$(api PUT "/_matrix/client/v3/rooms/$(enc "$ROOM")/state/${HOOK_EVT}/${HOOK}" \
  "{\"name\":\"${HOOK}\",\"includeHookBody\":false,\"waitForComplete\":false,\"transformationFunction\":\"${TRANSFORM}\"}")
printf '%s' "$RES" | grep -q '"event_id"' || { echo "ERROR: hook state failed: $RES"; exit 1; }
echo "hook: ${HOOK} written to room state"

# ------------------------------------------------------- prove it delivered ---
# One POST, one read back from the room.  Reading the room is the only proof
# that counts: the webhook answers 202 as soon as it has queued the message,
# so an HTTP 202 with nothing in the room is exactly what a broken pager looks
# like from the outside.
post_test() {
  # The red-circle marker is what turns a room message into a phone buzz (see
  # TRANSFORM above), so the test carries it: a test that only proves the
  # message arrived has not proved you will be woken by it.  It will buzz.
  local text="🔴 pager path test from $(hostname) at $(date -Is) -- no action needed"
  local code
  code=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST "$HOOKID_URL" \
    -H 'Content-Type: application/json' --data "{\"text\":\"${text}\"}" 2>&1)
  echo "webhook: POST -> HTTP $code"
  sleep 3
  # Matrix text messages carry the text in "body"; there is no "text" field,
  # and hookshot's HTML goes in "formatted_body" (note the leading quote: it
  # is what stops this matching the HTML copy).
  LAST=$(api GET "/_matrix/client/v3/rooms/$(enc "$ROOM")/messages?dir=b&limit=5" \
    | grep -o '"body":"[^"]*"' | head -1)
  case "$LAST" in
    *pager\ path\ test*) return 0 ;;
    *) return 1 ;;
  esac
}

if post_test; then
  echo "delivered: $LAST"
else
  # A re-run writes the same state content as the run before it, and Synapse
  # deduplicates identical state events -- same sender, same state_key, same
  # content means the same event_id, so hookshot is never told about it.  The
  # hook then looks configured and stays dead.  Restarting makes hookshot read
  # the whole room state again, which is the supported way to pick that up.
  echo "not delivered yet (last body: ${LAST:-none}); restarting hookshot to re-read room state"
  systemctl restart matrix-hookshot
  for _ in $(seq 1 40); do
    [ "$(systemctl show -p ActiveState --value matrix-hookshot)" = active ] && break
    sleep 1
  done
  sleep 3
  if post_test; then
    echo "delivered: $LAST"
  else
    echo "ERROR: still not delivering; last body seen: ${LAST:-none}"
    echo "       check: journalctl -u matrix-hookshot -n 50"
    exit 1
  fi
fi

echo
echo "Pager is live."
echo "  room        : #alerts:${DOMAIN}  ($ROOM)"
echo "  webhook URL : $HOOKID_URL"
echo "  payload     : {\"text\": \"...\"}  (markdown; anything else is JSON-stringified)"
echo
echo "Lights: red mentions you, amber and green stay silent.  Set the room in"
echo "Element to Notifications -> Mentions and keywords, and only red buzzes."
echo
echo "The webhook URL is a secret (it is the only credential for posting)."
echo "Install it on nixmonitoring as root:"
echo "  install -d -m 0750 /var/lib/secrets/matrix-bridge"
echo "  printf 'MATRIX_WEBHOOK_URL=%s\n' '$HOOKID_URL' \\"
echo "    > /var/lib/secrets/matrix-bridge/webhook.env"
echo "  chmod 0640 /var/lib/secrets/matrix-bridge/webhook.env"
echo "  systemctl restart matrix-bridge"
