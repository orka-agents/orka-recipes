#!/usr/bin/env bash
# Sign in as a GitHub App you own, so Orka's actions show your avatar with the
# App's badge. Runs GitHub's device flow, stores the user access token in the
# same Secret the other modes use, and keeps it fresh with a CronJob.
#
#   ./app-token.sh --client-id Iv23liExampleClientId
#
# Run ./app-token.sh --help for the options. setup.sh --github-app-client-id
# runs this after installing Orka.
set -euo pipefail
{ set +x; } 2>/dev/null

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

client_id=""
namespace="orka-system"
token_secret="github-as-me"
refresh_secret=""
context=""
github_url="${APP_TOKEN_GITHUB_URL:-https://github.com}"
api_url="${APP_TOKEN_API_URL:-https://api.github.com}"
sleep_scale="${APP_TOKEN_SLEEP_SCALE:-1}"
refresh_margin="${APP_TOKEN_REFRESH_MARGIN:-3600}"
install_cronjob=1
mode="login"
label="app.kubernetes.io/part-of=orka-run-as-yourself"
roles=(read publication-read push forge)

usage() {
  cat <<'EOF'
Usage: ./app-token.sh --client-id ID [options]

Signs you in to your own GitHub App with the device flow. It prints one link
with the code filled in, waits while you approve in a browser, and then stores
the user access token (ghu_...) in the Secret github-as-me, key token, in
orka-system, plus the copies the scheduled shepherd uses if they exist. Only the
client ID is needed; the App's client secret is never used.

If the App's user tokens expire (the default), it also stores the refresh token
in the Secret github-as-me-refresh and installs a CronJob that renews the access
token before it expires. The CronJob can read and update only those Secrets.

Options:
  --client-id ID        the App's Client ID, from its settings page (required)
  --namespace NS        namespace of Orka and the Secrets (default: orka-system)
  --token-secret NAME   Secret that holds the token (default: github-as-me)
  --context NAME        kubectl context (default: the current context)
  --no-refresh-cronjob  store the tokens but do not install the renewal CronJob
  --refresh             renew the stored token once if it expires soon; this is
                        what the CronJob runs
  -h, --help            show this help

Environment: APP_TOKEN_GITHUB_URL and APP_TOKEN_API_URL replace
https://github.com and https://api.github.com.
EOF
}

die() { printf 'app-token.sh: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --client-id) client_id="${2:?--client-id needs a value}"; shift 2 ;;
    --namespace) namespace="${2:?--namespace needs a value}"; shift 2 ;;
    --token-secret) token_secret="${2:?--token-secret needs a name}"; shift 2 ;;
    --context) context="${2:?--context needs a value}"; shift 2 ;;
    --no-refresh-cronjob) install_cronjob=0; shift ;;
    --refresh) mode="refresh"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[[ -n "$client_id" ]] || die "--client-id is required (the App's Client ID, not its App ID)"
[[ "$client_id" =~ ^[A-Za-z0-9._-]+$ ]] || die "--client-id must be the App's Client ID"
[[ "$namespace" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || die "--namespace must be a Kubernetes namespace name"
[[ "$token_secret" =~ ^[a-z0-9]([-a-z0-9.]{0,200}[a-z0-9])?$ ]] || die "--token-secret must be a Kubernetes Secret name"
[[ "$sleep_scale" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "APP_TOKEN_SLEEP_SCALE must be a number"
[[ "$refresh_margin" =~ ^[0-9]+$ ]] || die "APP_TOKEN_REFRESH_MARGIN must be a number of seconds"
refresh_secret="$token_secret-refresh"

for tool in kubectl curl jq; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

kc() {
  if [[ -n "$context" ]]; then kubectl --context "$context" "$@"; else kubectl "$@"; fi
}

# Wait for the number of seconds GitHub asked for; APP_TOKEN_SLEEP_SCALE
# shortens that for tests.
nap() {
  sleep "$(awk -v s="$1" -v k="$sleep_scale" 'BEGIN { printf "%.3f", s * k }')"
}

# POST a form body from stdin to a GitHub OAuth endpoint and print the JSON
# reply. GitHub answers errors such as authorization_pending with HTTP 200.
# Transient failures are retried; the body can hold a token, so it never goes
# on a command line.
oauth_post() {
  local path="$1" body reply attempt
  body="$(cat)"
  for attempt in 1 2 3 4 5; do
    if reply="$(printf '%s' "$body" |
      curl -sS --max-time 30 -X POST -H 'Accept: application/json' \
        --data @- "$github_url$path" 2>/dev/null)" &&
      jq -e 'type == "object"' >/dev/null 2>&1 <<<"$reply"; then
      printf '%s' "$reply"
      return 0
    fi
    nap $((attempt * 2))
  done
  return 1
}

# Build a form body from name=value pairs. Values go to jq through the
# environment, so a token never appears on a command line.
form() {
  local out="" pair
  for pair in "$@"; do
    out+="${out:+&}${pair%%=*}=$(V="${pair#*=}" jq -rn 'env.V | @uri')"
  done
  printf '%s' "$out"
}

# Write one Secret's data from a JSON object of plain strings in $1. Replaces
# the data keys of an existing Secret (get and update only), keeping its UID;
# a missing Secret is created when $3 is "create", skipped when it is "may",
# and an error when it is "must".
put_secret() {
  local name="$1" data="$2" need="$3" existing updated attempt
  for attempt in 1 2 3 4 5; do
    existing="$(kc -n "$namespace" get secret "$name" -o json 2>/dev/null || true)"
    if [[ -z "$existing" ]]; then
      case "$need" in
        may) return 0 ;;
        must) die "Secret $namespace/$name not found; run app-token.sh --client-id ... again" ;;
        create) existing="$(jq -n --arg name "$name" --arg ns "$namespace" \
          '{apiVersion: "v1", kind: "Secret", type: "Opaque", metadata: {name: $name, namespace: $ns}, data: {}}')" ;;
      esac
    fi
    updated="$(printf '%s' "$existing" | NEW_DATA="$data" jq \
      '.metadata.labels["app.kubernetes.io/part-of"] = "orka-run-as-yourself"
       | .data = ((.data // {}) + (env.NEW_DATA | fromjson | map_values(@base64)))')"
    if [[ -z "$(printf '%s' "$existing" | jq -r '.metadata.uid // empty')" ]]; then
      printf '%s' "$updated" | kc create -f - >/dev/null 2>&1 && return 0
    else
      printf '%s' "$updated" | kc replace -f - >/dev/null 2>&1 && return 0
    fi
    sleep 1
  done
  die "could not write Secret $namespace/$name"
}

# Store a new access token and refresh token. The refresh token is the one
# value that cannot be fetched again, so it is written first, marked as needing
# a renewal, and only marked current once every copy of the access token holds
# the new value.
store_tokens() {
  local access="$1" refresh="$2" access_ttl="$3" refresh_ttl="$4" now role
  now="$(date +%s)"
  if [[ -n "$refresh" ]]; then
    put_secret "$refresh_secret" "$(jq -n --arg r "$refresh" --arg x "$((now + refresh_ttl))" \
      '{refresh_token: $r, refresh_expires_at: $x, access_expires_at: "0"}')" create
  fi
  put_secret "$token_secret" "$(jq -n --arg t "$access" '{token: $t}')" create
  for role in "${roles[@]}"; do
    put_secret "$token_secret-$role" "$(jq -n --arg t "$access" '{token: $t}')" may
  done
  if [[ -n "$refresh" ]]; then
    put_secret "$refresh_secret" "$(jq -n --arg e "$((now + access_ttl))" '{access_expires_at: $e}')" must
  fi
}

# Print the number of a field from a token reply, or fail with GitHub's error.
token_reply_ok() {
  local reply="$1" error description
  error="$(jq -r '.error // empty' <<<"$reply")"
  if [[ -n "$error" ]]; then
    description="$(jq -r '.error_description // empty' <<<"$reply")"
    printf '%s%s' "$error" "${description:+: $description}" >&2
    return 1
  fi
  jq -e '(.access_token | type == "string") and (.access_token | test("^[A-Za-z0-9_]+$"))' >/dev/null <<<"$reply"
}

device_login() {
  local reply device_code user_code verify_uri interval deadline now error next token_reply expires
  reply="$(form "client_id=$client_id" | oauth_post /login/device/code)" ||
    die "could not reach $github_url to start the device flow"
  if [[ -n "$(jq -r '.error // empty' <<<"$reply")" ]]; then
    die "GitHub refused the device flow: $(jq -r '.error + ": " + (.error_description // "")' <<<"$reply"). Check the Client ID and that Enable Device Flow is ticked in the App's settings."
  fi
  device_code="$(jq -r '.device_code // empty' <<<"$reply")"
  user_code="$(jq -r '.user_code // empty' <<<"$reply")"
  verify_uri="$(jq -r '.verification_uri // empty' <<<"$reply")"
  interval="$(jq -r '.interval // 5' <<<"$reply")"
  expires="$(jq -r '.expires_in // 900' <<<"$reply")"
  [[ "$expires" =~ ^[0-9]+$ ]] || die "GitHub's device flow reply was not understood"
  deadline="$(($(date +%s) + expires))"
  [[ -n "$device_code" && -n "$user_code" && -n "$verify_uri" && "$interval" =~ ^[0-9]+$ ]] ||
    die "GitHub's device flow reply was not understood"
  [[ "$user_code" =~ ^[A-Za-z0-9-]+$ ]] || die "GitHub's device flow reply was not understood"

  cat >&2 <<EOF

  Sign in to your GitHub App. Open this link in a browser signed in to the
  account that owns the App and the repositories, then approve:

    $verify_uri?user_code=$user_code

  If the code is not filled in, open $verify_uri and enter $user_code.
  Waiting for you to approve (the code expires in a few minutes)...

EOF

  while :; do
    nap "$interval"
    now="$(date +%s)"
    ((now <= deadline + 5)) || die "the sign-in code expired; run app-token.sh again"
    if ! token_reply="$(form "client_id=$client_id" "device_code=$device_code" \
      "grant_type=urn:ietf:params:oauth:grant-type:device_code" | oauth_post /login/oauth/access_token)"; then
      die "could not reach $github_url to finish the sign-in"
    fi
    error="$(jq -r '.error // empty' <<<"$token_reply")"
    case "$error" in
      "")
        token_reply_ok "$token_reply" || die "GitHub's token reply did not hold a token"
        printf '%s' "$token_reply"
        return 0
        ;;
      authorization_pending) ;;
      slow_down)
        next="$(jq -r '.interval // empty' <<<"$token_reply")"
        if [[ "$next" =~ ^[0-9]+$ && "$next" -gt "$interval" ]]; then interval="$next"; else interval=$((interval + 5)); fi
        log "GitHub asked to slow down; checking every ${interval}s"
        ;;
      expired_token) die "the sign-in code expired before you approved it; run app-token.sh again" ;;
      access_denied) die "the sign-in was cancelled on GitHub" ;;
      *) die "GitHub refused the sign-in: $error" ;;
    esac
  done
}

# Check what the new token reaches, without printing it.
verify_token() {
  local token="$1" user installs
  user="$(printf 'Authorization: Bearer %s\n' "$token" |
    curl -sS --max-time 30 -H @- -H 'Accept: application/vnd.github+json' "$api_url/user" 2>/dev/null |
    jq -r '.login // empty' 2>/dev/null || true)"
  if [[ -z "$user" ]]; then
    log "warning: could not check the token against $api_url/user"
    return 0
  fi
  installs="$(printf 'Authorization: Bearer %s\n' "$token" |
    curl -sS --max-time 30 -H @- -H 'Accept: application/vnd.github+json' "$api_url/user/installations" 2>/dev/null |
    jq -r '[.installations[]?.account.login] | join(", ")' 2>/dev/null || true)"
  log "Signed in as $user"
  if [[ -n "$installs" ]]; then
    log "The App is installed on: $installs. Actions show the badge only in repositories owned by those accounts."
  else
    log "warning: the App is not installed on any account you can reach. Install it: your App's settings, Install App."
  fi
}

install_refresh_cronjob() {
  local manifest
  manifest="$(sed -e "s/\\bgithub-as-me\\b/$token_secret/g" \
    -e "s/^\\( *namespace:\\) orka-system\$/\\1 $namespace/" \
    -e "s/APP_CLIENT_ID_PLACEHOLDER/$client_id/" "$here/manifests/app-token-refresh.yaml")"
  [[ "$(grep -c "^ *namespace: $namespace\$" <<<"$manifest")" -ge 4 ]] ||
    die "could not set the namespace in manifests/app-token-refresh.yaml"
  log "Installing the renewal CronJob app-token-refresh in $namespace"
  kc -n "$namespace" create configmap app-token-script --from-file=app-token.sh="$here/app-token.sh" \
    --dry-run=client -o yaml |
    kc label --local -f - -o yaml "$label" |
    kc apply -f - >/dev/null
  kc apply -f - <<<"$manifest" >/dev/null
}

refresh_once() {
  local state now access_exp refresh_exp refresh reply error
  state="$(kc -n "$namespace" get secret "$refresh_secret" -o json 2>/dev/null)" ||
    die "Secret $namespace/$refresh_secret not found; run app-token.sh --client-id ... again"
  access_exp="$(jq -r '.data.access_expires_at // "" | @base64d' <<<"$state")"
  refresh_exp="$(jq -r '.data.refresh_expires_at // "" | @base64d' <<<"$state")"
  [[ "$access_exp" =~ ^[0-9]+$ && "$refresh_exp" =~ ^[0-9]+$ ]] || die "Secret $refresh_secret is malformed"
  now="$(date +%s)"
  if ((refresh_exp - now < 14 * 86400)); then
    log "warning: the refresh token expires in under 14 days; run app-token.sh --client-id ... again to sign in anew"
  fi
  if ((access_exp - now > refresh_margin)); then
    log "The access token is good for another $(((access_exp - now) / 60)) minutes; nothing to do"
    return 0
  fi
  refresh="$(jq -r '.data.refresh_token // "" | @base64d' <<<"$state")"
  [[ -n "$refresh" ]] || die "Secret $refresh_secret has no refresh token"
  state=""
  if ! reply="$(form "client_id=$client_id" "grant_type=refresh_token" "refresh_token=$refresh" | oauth_post /login/oauth/access_token)"; then
    die "could not reach $github_url to renew the token; the next run tries again"
  fi
  refresh=""
  if ! error="$(token_reply_ok "$reply" 2>&1)"; then
    case "$error" in
      bad_refresh_token*) die "GitHub no longer accepts the refresh token (expired, or already used); run app-token.sh --client-id ... again" ;;
      "") die "GitHub's renewal reply did not hold a token" ;;
      *) die "GitHub refused the renewal: ${error%%:*}" ;;
    esac
  fi
  [[ "$(jq -r '.refresh_token // empty' <<<"$reply")" != "" ]] || die "GitHub's renewal reply held no refresh token"
  store_tokens "$(jq -r '.access_token' <<<"$reply")" "$(jq -r '.refresh_token' <<<"$reply")" \
    "$(jq -r '.expires_in // 28800' <<<"$reply")" "$(jq -r '.refresh_token_expires_in // 15897600' <<<"$reply")"
  log "Renewed the access token in $namespace/$token_secret"
}

login() {
  local reply access refresh
  kc version --request-timeout=15s >/dev/null 2>&1 || die "cannot reach the cluster; check your kubectl context"
  kc get namespace "$namespace" >/dev/null 2>&1 || die "namespace $namespace does not exist; install Orka first"
  reply="$(device_login)"
  access="$(jq -r '.access_token' <<<"$reply")"
  refresh="$(jq -r '.refresh_token // empty' <<<"$reply")"
  verify_token "$access"
  log "Storing the token in Secret $namespace/$token_secret"
  store_tokens "$access" "$refresh" "$(jq -r '.expires_in // 28800' <<<"$reply")" \
    "$(jq -r '.refresh_token_expires_in // 15897600' <<<"$reply")"
  access=""
  if [[ -z "$refresh" ]]; then
    log "This App's user tokens do not expire, so there is nothing to renew. GitHub is ending that option for new Apps; leave Expire user authorization tokens ticked."
  elif [[ "$install_cronjob" == 1 ]]; then
    install_refresh_cronjob
  else
    log "Skipped the renewal CronJob. The token lasts about 8 hours; renew it with app-token.sh --refresh or sign in again."
  fi
  cat >&2 <<EOF

Done. Orka now acts through your GitHub App. Next:
  ./shepherd.sh https://github.com/<owner>/<repo>/pull/<number>
EOF
}

if [[ "$mode" == "refresh" ]]; then
  refresh_once
else
  exec </dev/null
  login
fi
