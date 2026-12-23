#!/bin/bash
#
# jamf_recovery_lock.sh
#
# Author:   Ellie Romero (https://github.com/SudoSunshine)
# Version:  1.7.0
# Updated:  2026-12-21
#
# Sets, views or clears the Recovery Lock password on one Apple silicon Mac.
#
# Run:      From Terminal, not as a Jamf policy. Answer the prompts.
#           No flags except --version.
# Requires: macOS (plutil) and curl.
# Privileges:
#   Read Computers (to read the Mac's inventory) and View MDM command information
#   in Jamf Pro API (to poll the command). Set and clear need Send Set Recovery
#   Lock Command. Reading Jamf's stored password needs View Recovery Lock.
#   Names as listed on the Jamf Pro instance used for testing (GET /v1/api-role-privileges).
# API:      The v4 inventory and view-recovery-lock-password endpoints are listed in
#           the 11.30.2 API reference. Confirm them on older servers before relying on
#           them: a 404 on the inventory endpoint is a version question. A 404 on the
#           stored-password endpoint is not read as "no password": it is reported as
#           not confirmed.
#
# WHAT IT DOES NOT DO
#   It does not store the password it sets. View shows Jamf's stored copy, which is
#   not a reading from the Mac and can be out of date (PI-1425). An acknowledgement
#   means the Mac processed the command, not that the password is now what you typed
#   or that it is gone. Check the Mac's recovery screen after every set and clear.
#
# SAFETY
#   The password is typed blind and is never printed, logged or put on a command
#   line. Requests and responses pass through a private working directory (mode 700,
#   files 600). Each request and response file is removed after its call. The exception
#   is the token file, which lasts the session and is removed on exit. Responses include
#   Jamf's answer when you view or check the stored password.
#   The directory is removed on exit, and the API token is invalidated.
#
#   A Mac with a recoveryOS password cannot be reached in recovery without it. Set
#   the password only if you have recorded it somewhere you can find it again.
#
# Exit codes:
#   0    Done
#   1    Failed, or a setup step failed
#   2    No answer from Jamf yet
#   3    Cancelled
#   129, 130, 143  Interrupted (HUP, INT, TERM)
################################################################################



# ============================================================================
# 1. Settings
# ============================================================================
VERSION="1.7.0"

JAMF_URL="${JAMF_URL:-}"
AUTH_METHOD="${JAMF_AUTH_METHOD:-}"

# curl limits. A stalled server would otherwise hang the run, and -sS prints the
# reason for a DNS or TLS failure rather than a bare HTTP 000.
CURL_OPTS=(-sS --connect-timeout 15 -m 90)

# Polling. An HTTP 201 only means the command was queued.
POLL_ATTEMPTS=10
POLL_INTERVAL=6

# Seconds to wait at any prompt before giving up, so an unattended run can't hang.
PROMPT_TIMEOUT=300

# Internal state. Not for editing.
TOKEN=""
HTTP_CODE=""
HTTP_BODY=""
ASK_RESULT=""
HAS_TTY=""
WORK_DIR=""
CLIENT_ID=""; CLIENT_SECRET=""
AUTH_HDR=""        # path to the private file holding the Authorization header
JAMF_USER=""; JAMF_PASS=""
C_ID=""; C_NAME=""; C_MGMT=""; C_SERIAL=""
OP=""; CMD_TYPE=""; PW=""; CMD_UUID=""
STORED=""          # yes, no, or empty: whether Jamf holds a password for the Mac



# ============================================================================
# 2. Helpers
# ============================================================================
# 2.1 log: print a timestamped line to stderr. Args: level (INFO, WARN or ERROR), message.
log() {
  printf '%s [%-5s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >&2
}

# 2.2 json_escape: escape text for use inside a JSON string. Args: text. Prints the result.
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

# 2.3 trim: remove spaces at the start and end. Args: text. Prints the result.
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# 2.4 jget: print one value from the last JSON response. Args: key path, for example
#     results.0.commandState.
jget() { printf '%s' "$HTTP_BODY" | plutil -extract "$1" raw -o - - 2>/dev/null; }

# 2.5 api: make one Jamf API call. Args: method, URL, [curl options]. Sets HTTP_CODE and HTTP_BODY.
# Sends the token when AUTH_HDR is set. Returns 1 if there was no HTTP response (network problem).
api() {
  local method="$1" url="$2" body="${WORK_DIR}/body"
  shift 2
  HTTP_CODE=$(curl "${CURL_OPTS[@]}" -X "$method" -H @"${AUTH_HDR:-/dev/null}" \
    -H "Accept: application/json" -o "$body" -w '%{http_code}' "$@" "$url")
  HTTP_BODY=$(cat "$body" 2>/dev/null)
  rm -f "$body"
  if [[ "$HTTP_CODE" == "000" ]]; then
    log WARN "No HTTP response from ${JAMF_URL}. Check the network, then try again."
    return 1
  fi
}

# 2.6 preflight: exit 1 unless this is macOS with curl and plutil installed.
preflight() {
  [[ "$(uname -s)" == "Darwin" ]] || { log ERROR "macOS is required (this script uses plutil)."; exit 1; }
  local bin
  for bin in curl plutil; do
    command -v "$bin" >/dev/null 2>&1 || { log ERROR "Required command not found: ${bin}"; exit 1; }
  done
}

# 2.7 has_tty: return 0 if a terminal is available for questions.
# Opens /dev/tty, because a permission check passes under launchd and cron where open() fails.
has_tty() {
  if [[ -z "$HAS_TTY" ]]; then
    if { : </dev/tty; } 2>/dev/null; then HAS_TTY=1; else HAS_TTY=0; fi
  fi
  [[ "$HAS_TTY" -eq 1 ]]
}

# 2.8 need_tty: exit 1 if there is no terminal to ask questions in.
need_tty() {
  has_tty && return 0
  log ERROR "This script asks questions, so it needs a Terminal window. Run it from Terminal."
  exit 1
}

# 2.9 ask_value: ask a question with an optional default. Args: prompt, default.
# The answer is set in ASK_RESULT.
ask_value() {
  local val="" prompt
  if [[ -n "$2" ]]; then prompt="  $1 [$2]: "; else prompt="  $1: "; fi
  need_tty
  printf '%s' "$prompt" >/dev/tty
  if ! IFS= read -r -t "$PROMPT_TIMEOUT" val </dev/tty; then
    ASK_RESULT=""; log WARN "No answer (timed out or input closed)."; return 1
  fi
  [[ -n "$2" && -z "$val" ]] && val="$2"
  ASK_RESULT=$(trim "$val")
}

# 2.10 read_secret: read a secret with typing hidden. Args: prompt, variable name.
# Sets the named variable, never stdout, so $( ) cannot capture it.
read_secret() {
  local prompt="$1" var="$2" v=""
  need_tty
  printf '  %s: ' "$prompt" >/dev/tty
  if ! IFS= read -rs -t "$PROMPT_TIMEOUT" v </dev/tty; then
    printf '\n' >/dev/tty; return 1   # timed out or input closed: never loop on an empty read
  fi
  printf '\n' >/dev/tty
  printf -v "$var" '%s' "$v"
}

# 2.11 need_value: use the value in a variable, or ask for it if it is empty. Args: variable name,
#     prompt, [secret].
# A third argument of "secret" hides the typing.
need_value() {
  local var="$1" label="$2"
  [[ -n "${!var}" ]] && return 0
  if [[ "${3:-}" == secret ]]; then
    read_secret "$label" "$var" || return 1
  else
    ask_value "$label" ""
    printf -v "$var" '%s' "$ASK_RESULT"
  fi
}

# 2.12 http_reason: print a short meaning for an HTTP status code. Args: code.
# Definitions from Jamf's API docs.
http_reason() {
  case "$1" in
    000) echo "no response from the server (network, DNS or TLS)" ;;
    200) echo "request successful" ;;
    201) echo "request to create or update resource successful" ;;
    202) echo "accepted for processing, not completed" ;;
    204) echo "request successful, resource deleted" ;;
    400) echo "bad request: check the request syntax, especially the body" ;;
    401) echo "authentication failed: check the credentials" ;;
    403) echo "invalid permissions: the account lacks the privilege for this resource" ;;
    404) echo "not found" ;;
    409) echo "conflict with the current state of the resource" ;;
    412) echo "precondition failed" ;;
    413) echo "payload too large" ;;
    414) echo "request URI too long" ;;
    500) echo "internal server error: retry, or contact Jamf if it persists" ;;
    503) echo "service unavailable" ;;
    *)   echo "not in Jamf's list of status codes" ;;
  esac
}

# 2.13 validate_settings: check the Jamf Pro URL and auth method. Adds https:// if it is missing.
#     Exits 1 on error.
validate_settings() {
  [[ -n "$JAMF_URL" ]] || { log ERROR "A Jamf Pro URL is required."; exit 1; }
  case "$JAMF_URL" in
    http://*)  log ERROR "Use https, not http."; exit 1 ;;
    https://*) : ;;
    *)         JAMF_URL="https://${JAMF_URL}" ;;
  esac
  JAMF_URL="${JAMF_URL%/}"
  [[ "$AUTH_METHOD" == "oauth" || "$AUTH_METHOD" == "basic" ]] || {
    log ERROR "Auth method must be oauth or basic."; exit 1; }
}

# 2.14 cleanup: end the session on exit. Invalidates the token and removes the work directory.
# Set up as the EXIT trap below. A password lives in the work directory for one request at most.
# The directive below stops shellcheck from flagging it as unused.
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
  PW=""
  { stty echo </dev/tty; } 2>/dev/null || true
  if [[ -n "$TOKEN" ]]; then
    api POST "${JAMF_URL}/api/v1/auth/invalidate-token"
    case "$HTTP_CODE" in
      2*) log OK "Token invalidated (HTTP ${HTTP_CODE})." ;;
      000) log INFO "Token not invalidated; it expires on its own." ;;   # api already said why
      *)  log WARN "Could not invalidate the token (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE")). It expires on its own." ;;
    esac
    TOKEN=""
  fi
  [[ -n "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
}



# ============================================================================
# 3. Authentication
# ============================================================================
# 3.1 write_auth_header: write the Authorization header to a private file in WORK_DIR. Uses TOKEN.
# curl reads it with -H @file, so the token never shows in a process list.
write_auth_header() {
  AUTH_HDR="${WORK_DIR}/auth.hdr"
  ( umask 077; printf 'Authorization: Bearer %s\n' "$TOKEN" >"$AUTH_HDR" )
}

# 3.2 get_token: get an API token with the chosen auth method. Returns non-zero on failure.
# Credentials reach curl on stdin, never on the command line.
get_token() {
  log INFO "Requesting access token (${AUTH_METHOD})."
  AUTH_HDR=""   # the token requests must not carry an old token
  case "$AUTH_METHOD" in
    oauth)
      CLIENT_ID="${CLIENT_ID:-${JAMF_CLIENT_ID:-}}"
      CLIENT_SECRET="${CLIENT_SECRET:-${JAMF_CLIENT_SECRET:-}}"
      need_value CLIENT_ID "API client ID"
      need_value CLIENT_SECRET "API client secret" secret
      [[ -n "$CLIENT_ID" && -n "$CLIENT_SECRET" ]] || { log ERROR "Client ID and secret are both required."; return 1; }
      api POST "${JAMF_URL}/api/v1/oauth/token" --config - \
        -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode "grant_type=client_credentials" \
        < <(printf 'data-urlencode = "client_secret=%s"\ndata-urlencode = "client_id=%s"\n' \
              "$(json_escape "$CLIENT_SECRET")" "$(json_escape "$CLIENT_ID")")
      TOKEN=$(jget "access_token")
      ;;
    basic)
      JAMF_USER="${JAMF_USER:-${JAMF_USERNAME:-}}"
      JAMF_PASS="${JAMF_PASS:-${JAMF_PASSWORD:-}}"
      need_value JAMF_USER "Jamf Pro username"
      need_value JAMF_PASS "Jamf Pro password" secret
      [[ -n "$JAMF_USER" && -n "$JAMF_PASS" ]] || { log ERROR "Username and password are both required."; return 1; }
      api POST "${JAMF_URL}/api/v1/auth/token" --config - \
        < <(printf 'user = "%s"\n' "$(json_escape "${JAMF_USER}:${JAMF_PASS}")")
      TOKEN=$(jget "token")
      ;;
  esac
  JAMF_PASS=""; CLIENT_SECRET=""; HTTP_BODY=""   # the token response is not needed again

  if [[ -z "$TOKEN" || "$TOKEN" == "null" ]]; then
    TOKEN=""
    log ERROR "Could not get a token (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE"))."
    if [[ "$HTTP_CODE" == "401" ]]; then
      log ERROR "401 means the credentials were rejected. Check the client ID and secret, or the"
      log ERROR "password, and that the API client or account has the privileges listed at the top."
    fi
    return 1
  fi
  write_auth_header
  log OK "Token obtained."
  return 0
}

# 3.3 check_server: print the Jamf Pro version at startup. Never fatal.
check_server() {
  api GET "${JAMF_URL}/api/v1/jamf-pro-version" && [[ "$HTTP_CODE" == "200" ]] && log INFO "Jamf Pro $(jget version)."
  return 0
}



# ============================================================================
# 4. Choosing the Mac
# ============================================================================
# 4.1 pick_computer: choose the Mac to act on, and refuse one that cannot take the command. Sets
#     C_ID and related variables.
# A command sent to an ineligible Mac gets HTTP 201 and is never acknowledged, so refusing here matters.
# Uses general.managementId, not the user-channel ID, which is accepted and never acknowledges.
pick_computer() {
  local id name mgmt serial
  ask_value "Computer ID (the number at the end of the Mac's page in Jamf Pro)" "$C_ID"
  id="$ASK_RESULT"
  [[ "$id" =~ ^[0-9]+$ ]] || { log ERROR "A computer ID is a number."; return 1; }

  api GET "${JAMF_URL}/api/v4/computers-inventory/${id}?section=GENERAL&section=HARDWARE" || return 1
  if [[ "$HTTP_CODE" != "200" ]]; then
    log ERROR "Could not read computer ${id} (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE"))."
    [[ "$HTTP_CODE" == "403" ]] && log ERROR "The credentials need Read Computers."
    return 1
  fi

  name=$(jget "general.name")
  mgmt=$(trim "$(jget "general.managementId")")
  serial=$(jget "hardware.serialNumber")

  if [[ -z "$mgmt" || "$mgmt" == "null" ]]; then
    log ERROR "Computer ${id} has no device management ID in inventory. Check it is enrolled."; return 1
  fi
  if [[ "$(jget "general.platform")" != "Mac" ]]; then
    log ERROR "Computer ${id} is not a Mac."; return 1
  fi
  if [[ "$(jget "general.remoteManagement.managed")" != "true" ]]; then
    log ERROR "Computer ${id} is not managed, so it cannot take an MDM command."; return 1
  fi
  if [[ "$(jget "hardware.appleSilicon")" != "true" ]]; then
    log ERROR "Computer ${id} is not Apple silicon. Recovery Lock applies to Apple silicon only."; return 1
  fi

  C_ID="$id"; C_NAME="$name"; C_MGMT="$mgmt"; C_SERIAL="$serial"
  log OK "Computer ${id} '${name}' is a managed Apple silicon Mac."
  return 0
}



# ============================================================================
# 5. Password
# ============================================================================
# 5.1 choose_operation: ask whether to set, view or clear the Recovery Lock password. Sets OP.
choose_operation() {
  {
    echo
    echo "  What do you want to do?"
    echo "    1) Set a new Recovery Lock password"
    echo "    2) View the password Jamf holds for this Mac (Jamf's copy, not the Mac's)"
    echo "    3) Clear the Recovery Lock password (removes it)"
    echo
  } >&2
  ask_value "Choose" "1"
  case "$ASK_RESULT" in
    1|set)   OP="set";   CMD_TYPE="SET_RECOVERY_LOCK" ;;
    2|view)  OP="view";  CMD_TYPE="" ;;
    3|clear) OP="clear"; CMD_TYPE="SET_RECOVERY_LOCK" ;;
    *) log ERROR "Not a valid choice: '${ASK_RESULT}'."; return 1 ;;
  esac
  return 0
}

# 5.2 fetch_stored: read whether Jamf holds a Recovery Lock password for C_ID into STORED (yes or
#     no).
# Returns 1 if the read fails. This is Jamf's copy, not a reading from the Mac (PI-1425). Needs View Recovery Lock.
fetch_stored() {
  local v=""
  STORED=""
  api GET "${JAMF_URL}/api/v4/computers-inventory/${C_ID}/view-recovery-lock-password" || return 1
  case "$HTTP_CODE" in
    200) : ;;
    404) # Not read as "no password": a 404 can mean no password is stored, or that this server
         # lacks the endpoint, and the two look the same from here. Reported as not confirmed.
         STORED=""; HTTP_BODY=""
         log WARN "Jamf returned 404 for the stored password. It may mean none is stored, or that this server lacks the endpoint. Not confirmed."
         return 1 ;;
    403) log WARN "Cannot read Jamf's stored password (403). This needs View Recovery Lock."; return 1 ;;
    *)   log WARN "Jamf's stored password could not be read (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE"))."; return 1 ;;
  esac
  v=$(jget "recoveryLockPassword")
  if [[ -n "$v" && "$v" != "null" ]]; then STORED="yes"; else STORED="no"; fi
  if [[ "$1" == "show" && "$STORED" == "yes" ]]; then
    {
      echo
      echo "  Jamf's stored Recovery Lock password for ${C_NAME}:"
      printf '    %s\n' "$v"
      echo
      echo "  This is Jamf's copy, not a reading from the Mac, and it can be out of date"
      echo "  (PI-1425). It is not logged. Clear the screen when you have finished."
      echo
    } >/dev/tty
  fi
  v=""; HTTP_BODY=""
  return 0
}

# 5.3 view_stored: show whether Jamf holds a Recovery Lock password for the Mac.
view_stored() {
  fetch_stored show || return 1
  [[ "$STORED" == "yes" ]] || log INFO "Jamf holds no Recovery Lock password for computer ${C_ID}."
}

# 5.4 has_control: return 0 if text contains a control character. Args: text.
# A control character cannot go in the JSON body, so it is refused before sending.
has_control() { [[ "$1" == *[[:cntrl:]]* ]]; }

# 5.5 read_password: ask for the new password twice, typed blind. Sets PW. Clear skips this step.
# Set asks twice, because a typo would leave a Mac nobody can recover into.
read_password() {
  local p1="" p2=""
  # Clear sends an empty password and needs none typed. Its confirmation is in confirm.
  if [[ "$OP" == "clear" ]]; then PW=""; return 0; fi
  while :; do
    read_secret "New Recovery Lock password" p1 || return 1
    [[ -n "$p1" ]] || { log WARN "The password cannot be empty."; continue; }
    has_control "$p1" && { log WARN "The password contains a control character, which cannot be sent. Try again."; continue; }
    read_secret "New Recovery Lock password, again" p2 || return 1
    [[ "$p1" == "$p2" ]] && break
    log WARN "Those did not match. Try again."
  done
  PW="$p1"
  p1=""; p2=""
  return 0
}



# ============================================================================
# 6. Send and check
# ============================================================================
# 6.1 confirm: ask for confirmation before a command is sent. Returns 0 to go ahead.
confirm() {
  {
    echo
    printf '  Computer    %s  %s\n' "$C_ID" "$C_NAME"
    printf '  Serial      %s\n' "$C_SERIAL"
    case "$OP" in
      set)    printf '  Action      Set a new Recovery Lock password\n' ;;
      clear)  printf '  Action      Remove the Recovery Lock password\n' ;;
    esac
    echo
  } >&2
  if [[ "$OP" == "clear" ]]; then
    {
      echo "  This removes the Recovery Lock password. Until another is set, anyone with"
      echo "  physical access can reach Startup Options and recovery."
      echo
      echo "  Apple requires the current password to change or remove one. This script"
      echo "  sends no current password, so the Mac may refuse. A refusal leaves the"
      echo "  password in place."
      echo
    } >&2
    ask_value "Type CLEAR to remove the password" ""
    if [[ "$ASK_RESULT" != "CLEAR" ]]; then
      log INFO "Not cleared. Nothing was sent."
      return 3
    fi
    return 0
  fi
  if [[ "$OP" == "set" ]]; then
    {
      echo "  Recovery Lock gates recovery on this Mac. This script does not store the"
      echo "  password, so record it before you continue."
      echo
      echo "  If the Mac already has a password, Apple requires the current one to change"
      echo "  it. This script cannot send one, so the Mac may refuse."
      echo
    } >&2
  fi
  ask_value "Proceed? [y/N]" ""
  case "$ASK_RESULT" in
    y|Y|yes|YES|Yes) return 0 ;;
    *) log INFO "Cancelled. Nothing was sent."; return 3 ;;
  esac
}

# 6.2 post_command: send one command body to the Jamf command endpoint.
# The body goes through a private file, so the password never appears on the command line.
post_command() {
  local endpoint="$1" client="$2" file="${WORK_DIR}/request.json"
  printf '{"clientData":[%s],"commandData":{"commandType":"%s","newPassword":"%s"}}' \
    "$client" "$CMD_TYPE" "$(json_escape "$PW")" >"$file"
  log INFO "Sending ${CMD_TYPE} to computer ${C_ID} (${endpoint})."
  api POST "${JAMF_URL}${endpoint}" -H "Content-Type: application/json" --data-binary "@${file}"
  rm -f "$file"
}

# 6.3 send_command: set or clear the Recovery Lock password on the Mac.
# A clear is a set with an empty password.
send_command() {
  local href u client_plain shown
  client_plain="{\"managementId\":\"$(json_escape "$C_MGMT")\"}"
  post_command "/api/v2/mdm/commands" "$client_plain"

  if [[ "$HTTP_CODE" != "201" ]]; then
    log ERROR "Not queued (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE"))."
    if [[ "$HTTP_CODE" == "401" ]]; then
      # Client tokens can be short-lived, and the prompts can take longer than that. Nothing was sent.
      log ERROR "The token expired while you were answering the prompts. Nothing was sent to the Mac."
      log ERROR "Run the script again and answer the prompts promptly, or ask for a longer token lifetime on the API client."
    fi
    if [[ -n "$HTTP_BODY" ]]; then
      if [[ -z "$PW" ]]; then
        printf '%s\n' "$HTTP_BODY" >&2
      elif [[ -n "${PW//[[:space:]]/}" ]]; then
        shown="${HTTP_BODY//"$PW"/[REDACTED]}"
        shown="${shown//"$(json_escape "$PW")"/[REDACTED]}"
        printf '%s\n' "$shown" >&2
      else
        log WARN "Response body not shown: it may repeat a password made only of spaces."
      fi
    fi
    return 1
  fi

  # The 201 body is {id, href}. The uuid is what the status check polls on.
  # Jamf returns an array of {id, href}. A bare object is accepted as well.
  u=$(jget "0.id")
  [[ -n "$u" && "$u" != "null" ]] || u=$(jget "id")
  if [[ -z "$u" || "$u" == "null" ]]; then
    href=$(jget "0.href")
    [[ -n "$href" && "$href" != "null" ]] || href=$(jget "href")
    case "$href" in
      *uuids=*) u="${href##*uuids=}"; u="${u%%&*}" ;;
      *)        u="${href##*/}" ;;
    esac
  fi
  CMD_UUID="$u"
  return 0
}

# 6.4 poll_command: check the command result, up to POLL_ATTEMPTS times. Args: command UUID.
# Returns 0 acknowledged, 1 refused by the Mac, 2 no answer yet.
poll_command() {
  local uuid="$1" n=0 state="" err
  while [[ "$n" -lt "$POLL_ATTEMPTS" ]]; do
    n=$((n + 1))
    sleep "$POLL_INTERVAL"
    api GET "${JAMF_URL}/api/v2/mdm/commands?filter=uuid%3D%3D${uuid}"
    if [[ "$HTTP_CODE" == "401" ]]; then
      log WARN "Token expired while polling. Authenticating again."
      get_token || return 2
      continue
    fi
    if [[ "$HTTP_CODE" != "200" ]]; then
      log WARN "Status lookup returned HTTP ${HTTP_CODE} ($(http_reason "$HTTP_CODE")); retrying."
      continue
    fi
    state=$(jget "results.0.commandState")
    log INFO "Attempt ${n}: commandState ${state:-unknown}."
    case "$state" in
      ACKNOWLEDGED) return 0 ;;
      ERROR|COMMAND_FORMAT_ERROR)
        err=$(jget "results.0.commandError.errorEnglishDescription")
        log ERROR "The Mac refused the command: ${err:-no description was given}."
        return 1 ;;
      NOT_NOW)
        [[ "$n" -eq 1 ]] && log INFO "NOT_NOW means the Mac deferred the command, usually because it is locked or busy. It retries by itself." ;;
    esac
  done
  log WARN "No answer after the polling window (last state: ${state:-unknown})."
  return 2
}



# ============================================================================
# 7. One pass
# ============================================================================
# 7.1 check_token: check whether the API token is still valid.
# Returns 0 valid, 1 expired (401), 2 no answer or another error.
check_token() {
  api GET "${JAMF_URL}/api/v1/jamf-pro-version" || return 2   # no response: network problem
  [[ "$HTTP_CODE" == "200" ]] && return 0
  [[ "$HTTP_CODE" == "401" ]] && return 1                     # token expired
  return 2
}

# 7.2 worse: print the more serious of two result codes. Args: two codes.
# 1 outranks 2, 2 outranks 3, 3 outranks 0.
worse() {
  local a="$1" b="$2" sa sb
  case "$a" in 1) sa=3 ;; 2) sa=2 ;; 3) sa=1 ;; *) sa=0 ;; esac
  case "$b" in 1) sb=3 ;; 2) sb=2 ;; 3) sb=1 ;; *) sb=0 ;; esac
  if [[ "$sb" -gt "$sa" ]]; then printf '%s' "$b"; else printf '%s' "$a"; fi
}

# 7.3 run_one: run one full pass: choose a Mac and an operation, send the command, then report.
# Returns the result code.
run_one() {
  local rc
  PW=""; CMD_UUID=""; OP=""; CMD_TYPE=""
  pick_computer || return 1
  choose_operation || return 1

  if [[ "$OP" == "view" ]]; then
    view_stored
    return $?
  fi

  read_password || return 1
  confirm
  rc=$?
  if [[ "$rc" -ne 0 ]]; then PW=""; return "$rc"; fi

  # For a clear, record what Jamf holds first, so the after-check has something to
  # compare against.
  if [[ "$OP" == "clear" ]]; then
    if fetch_stored; then log INFO "Jamf holds a Recovery Lock password for this Mac before the clear: ${STORED}."; fi
  fi

  # The prompts above can take longer than a short-lived token. Check it now, so a
  # password that has been typed and confirmed is not lost to an expired token.
  check_token
  case "$?" in
    1) log WARN "The token expired while you were answering the prompts. Authenticating again."
       get_token || { PW=""; return 1; } ;;
  esac

  send_command || { PW=""; return 1; }
  PW=""

  if [[ -z "$CMD_UUID" ]]; then
    log WARN "The command was queued, but no ID came back, so its status cannot be checked here."
    log WARN "Check the Mac's command history in Jamf Pro."
    return 2
  fi

  poll_command "$CMD_UUID"
  rc=$?
  if [[ "$rc" -ne 0 ]]; then log INFO "Command ID ${CMD_UUID}. Find it in the computer's management command history in Jamf Pro."; fi
  if [[ "$rc" -eq 0 ]]; then
    case "$OP" in
      set)
        log OK "The Mac acknowledged the new password. Check that recovery asks for it."
        if fetch_stored; then
          if [[ "$STORED" == "yes" ]]; then
            log INFO "Jamf holds a Recovery Lock password for this Mac now (Jamf's copy, PI-1425)."
          else
            log WARN "Jamf holds no Recovery Lock password for this Mac after the set. Its copy may not be updated (PI-1425)."
          fi
        else
          log WARN "Jamf's copy could not be confirmed after the set. The Mac's recovery screen is the test."
        fi ;;
      clear)
        log WARN "The Mac acknowledged the clear. That means it processed the command, not that"
        log WARN "the password is gone. Check that recovery no longer asks for one."
        if fetch_stored; then
          if [[ "$STORED" == "yes" ]]; then
            log WARN "Jamf still holds a Recovery Lock password for this Mac. Either the Mac did not"
            log WARN "clear it, or Jamf's copy is not updated by this command (PI-1425). The Mac decides."
          else
            log OK "Jamf no longer holds a Recovery Lock password for this Mac."
          fi
        else
          log WARN "Jamf's copy could not be confirmed after the clear. The Mac's recovery screen is the test."
        fi ;;
    esac
  fi
  return "$rc"
}



# ============================================================================
# 8. Main
# ============================================================================
if [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then echo "jamf_recovery_lock.sh ${VERSION}"; exit 0; fi
preflight

if [[ -z "$JAMF_URL" ]]; then
  need_tty
  ask_value "Jamf Pro URL (the host is enough, e.g. acme.jamfcloud.com)" ""
  JAMF_URL="$ASK_RESULT"
fi
if [[ -z "$AUTH_METHOD" ]]; then
  need_tty
  ask_value "Auth method - 1) API client (recommended)  2) username and password" "1"
  case "$ASK_RESULT" in
    1|oauth) AUTH_METHOD="oauth" ;;
    2|basic) AUTH_METHOD="basic" ;;
    *)       AUTH_METHOD="$ASK_RESULT" ;;
  esac
fi
validate_settings
need_tty

umask 077
WORK_DIR=$(mktemp -d) || { log ERROR "Could not create a private working directory."; exit 1; }
chmod 700 "$WORK_DIR"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

get_token || exit 1
check_server

RC_ALL=0
while :; do
  run_one
  RC_ALL=$(worse "$RC_ALL" "$?")

  echo >&2
  ask_value "Run another command with this token? [y/N]" ""
  case "$ASK_RESULT" in
    y|Y|yes|YES|Yes) : ;;
    *) break ;;
  esac

  check_token
  case "$?" in
    0) : ;;
    1)
      # Client ID and username are kept, so only a typed secret or password is asked for
      # again. Credentials given in the environment are not asked for at all.
      log WARN "The token has expired. Authenticating again (secrets typed earlier are not kept, so you may be asked for them)."
      get_token || { RC_ALL=$(worse "$RC_ALL" 1); break; } ;;
    *)
      log WARN "Could not check the token (HTTP ${HTTP_CODE}: $(http_reason "$HTTP_CODE")). Trying the next command anyway." ;;
  esac
done

exit "$RC_ALL"
