#!/usr/bin/env bash
# Sign Orka in to GitHub as you with GitHub's device flow, and store the token
# in the Secret the other modes use.
#
#   ./app-token.sh --oauth            # the shared OAuth App (setup.sh's default)
#   ./app-token.sh                    # the shared GitHub App, for the App badge
#   ./app-token.sh --client-id Iv23liExampleClientId   # your own GitHub App
#
# When GitHub's reply carries a refresh token, the access token expires (8 hours)
# and the script installs a CronJob that renews it. Without one, the token does
# not expire and nothing is renewed.
#
# Run ./app-token.sh --help for the options. setup.sh runs this after installing
# Orka (setup.sh --github-app-client-id for the App mode).
set -euo pipefail
{ set +x; } 2>/dev/null

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

default_oauth_client_id="Ov23liCRbY0Tpu8QbrHg"
default_app_client_id="Iv23ct0jClrtBOvE3SWX"
client_id=""
oauth=0
want_private=0
want_workflow=0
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
Usage: ./app-token.sh [--oauth] [options]

Signs you in with GitHub's device flow. It prints one link with the code filled
in, waits while you approve in a browser, and then stores the token in the
Secret github-as-me, key token, in orka-system, plus the copies the scheduled
shepherd uses if they exist. Only the client ID is needed; no client secret is
ever used.

With --oauth it signs in to the shared OAuth App "Orka Assist" (or your own
OAuth App with --client-id). The token acts as you and is limited to the
scopes you approve: public_repo by default, plus repo with --private and
workflow with --workflow. It also asks for offline_access. If GitHub's reply
carries a refresh token, the token expires (after 8 hours) and the renewal
CronJob renews it. If it carries none, the token does not expire until you
revoke it, nothing is renewed, and the script says so.

Without --oauth it signs in to a GitHub App, so Orka's actions show your avatar
with the App's badge: the shared App by default, or your own with --client-id.
If the App's user tokens expire (the default), it also stores the refresh token
in the Secret github-as-me-refresh and installs a CronJob that renews the access
token before it expires. The CronJob can read and update only those Secrets.

Only enter a code that you started yourself, by running this script. Never enter
a code that someone else sends you.

Options:
  --oauth               sign in to an OAuth App instead of a GitHub App
  --private             with --oauth, also allow private repositories (scope repo)
  --workflow            with --oauth, also allow changing .github/workflows
                        files (scope workflow)
  --client-id ID        the Client ID to use, from the App's settings page. The
                        default is the shared OAuth App with --oauth and the
                        shared GitHub App otherwise
  --namespace NS        namespace of Orka and the Secrets (default: orka-system)
  --token-secret NAME   Secret that holds the token (default: github-as-me)
  --context NAME        kubectl context (default: the current context)
  --no-refresh-cronjob  store the tokens but do not install the renewal CronJob
  --refresh             renew the stored token once if it expires soon; this is
                        what the CronJob runs
  --stop-renewal        delete the renewal CronJob, its Jobs and the refresh
                        Secret, and store nothing (setup.sh --gh-token runs this)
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
    --oauth) oauth=1; shift ;;
    --private) want_private=1; shift ;;
    --workflow) want_workflow=1; shift ;;
    --namespace) namespace="${2:?--namespace needs a value}"; shift 2 ;;
    --token-secret) token_secret="${2:?--token-secret needs a name}"; shift 2 ;;
    --context) context="${2:?--context needs a value}"; shift 2 ;;
    --no-refresh-cronjob) install_cronjob=0; shift ;;
    --refresh) mode="refresh"; shift ;;
    --stop-renewal) mode="stop-renewal"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

if [[ -z "$client_id" ]]; then
  if [[ "$oauth" == 1 ]]; then client_id="$default_oauth_client_id"; else client_id="$default_app_client_id"; fi
fi
[[ "$oauth" == 1 || ( "$want_private" == 0 && "$want_workflow" == 0 ) ]] || die "--private and --workflow need --oauth"
scope=""
if [[ "$oauth" == 1 ]]; then
  scope="public_repo"
  [[ "$want_private" == 0 ]] || scope+=" repo"
  [[ "$want_workflow" == 0 ]] || scope+=" workflow"
  scope+=" offline_access"
fi
[[ "$client_id" =~ ^[A-Za-z0-9._-]+$ ]] || die "--client-id must be a Client ID, not an App ID"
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
  reply="$(form "client_id=$client_id" ${scope:+"scope=$scope"} | oauth_post /login/device/code)" ||
    die "could not reach $github_url to start the device flow"
  if [[ -n "$(jq -r '.error // empty' <<<"$reply")" ]]; then
    die "GitHub refused the device flow: $(jq -r '.error + ": " + (.error_description // "")' <<<"$reply"). Check the Client ID and that Enable Device Flow is ticked in the App's settings, or try again in a few minutes."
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

  if [[ "$oauth" == 1 ]]; then
    cat >&2 <<EOF

  Sign Orka in to GitHub as you. Open this link in a browser signed in to the
  GitHub account whose pull requests Orka should work on, check the consent
  screen, and approve:

    $verify_uri?user_code=$user_code

  If the code is not filled in, open $verify_uri and enter $user_code.
  Only enter a code that you started yourself; never one that someone else sends.
  The consent screen asks for: $scope. Waiting for you to approve (the code
  expires in a few minutes)...

EOF
  else
    cat >&2 <<EOF

  Sign in to your GitHub App. Open this link in a browser signed in to the
  account that owns the App and the repositories, then approve:

    $verify_uri?user_code=$user_code

  If the code is not filled in, open $verify_uri and enter $user_code.
  Only enter a code that you started yourself; never one that someone else sends.
  Waiting for you to approve (the code expires in a few minutes)...

EOF
  fi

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
  local token="$1" granted="${2:-}" user installs
  user="$(printf 'Authorization: Bearer %s\n' "$token" |
    curl -sS --max-time 30 -H @- -H 'Accept: application/vnd.github+json' "$api_url/user" 2>/dev/null |
    jq -r '.login // empty' 2>/dev/null || true)"
  if [[ -z "$user" ]]; then
    log "warning: could not check the token against $api_url/user"
    return 0
  fi
  if [[ "$oauth" == 1 ]]; then
    log "Signed in as $user${granted:+, scopes: $granted}"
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
  manifest="$(sed -e "s/github-as-me/$token_secret/g" \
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

# Stop any renewal before a new token is stored. A renewal CronJob or Job left
# from an earlier sign-in, App or OAuth, would otherwise write its own token
# back over the new one. Deleting the CronJob in the foreground also deletes
# its Jobs; the new token is stored only once no renewal Pod is left running.
stop_renewal() {
  local left="" attempt
  kc -n "$namespace" delete cronjob app-token-refresh --ignore-not-found \
    --cascade=foreground --wait=true --timeout=120s >/dev/null ||
    die "could not delete the renewal CronJob $namespace/app-token-refresh; delete it and sign in again"
  kc -n "$namespace" delete jobs -l app.kubernetes.io/name=app-token-refresh --ignore-not-found \
    --cascade=foreground --wait=true --timeout=120s >/dev/null ||
    die "could not delete the renewal Jobs in $namespace; delete them and sign in again"
  for attempt in $(seq 1 60); do
    left="$(kc -n "$namespace" get pods -l app.kubernetes.io/name=app-token-refresh \
      --field-selector=status.phase!=Succeeded,status.phase!=Failed -o name)" ||
      die "could not check for renewal Pods in $namespace"
    [[ -z "$left" ]] && return 0
    sleep 2
  done
  die "a renewal Pod is still running in $namespace ($left); wait for it to finish and sign in again"
}

# Without a refresh token there is nothing to renew, so the refresh Secret from
# an earlier sign-in goes too.
drop_refresh_secret() {
  kc -n "$namespace" delete secret "$refresh_secret" --ignore-not-found >/dev/null ||
    die "could not delete the Secret $namespace/$refresh_secret; delete it and sign in again"
}

login() {
  local reply access refresh granted check
  kc version --request-timeout=15s >/dev/null 2>&1 || die "cannot reach the cluster; check your kubectl context"
  kc get namespace "$namespace" >/dev/null 2>&1 || die "namespace $namespace does not exist; install Orka first"
  for check in "delete cronjobs" "delete jobs" "list pods" "delete secrets"; do
    # shellcheck disable=SC2086 # verb and resource, split on purpose
    [[ "$(kc -n "$namespace" auth can-i $check 2>/dev/null || true)" == yes ]] ||
      die "you cannot $check in $namespace, which replacing the stored token needs"
  done
  reply="$(device_login)"
  access="$(jq -r '.access_token' <<<"$reply")"
  refresh="$(jq -r '.refresh_token // empty' <<<"$reply")"
  granted="$(jq -r '.scope // ""' <<<"$reply")"
  verify_token "$access" "$granted"
  stop_renewal
  [[ -n "$refresh" ]] || drop_refresh_secret
  log "Storing the token in Secret $namespace/$token_secret"
  store_tokens "$access" "$refresh" "$(jq -r '.expires_in // 28800' <<<"$reply")" \
    "$(jq -r '.refresh_token_expires_in // 15897600' <<<"$reply")"
  access=""
  if [[ "$oauth" == 1 ]]; then
    if [[ -z "$refresh" ]]; then
      log "warning: GitHub returned no refresh token, so this OAuth token does not expire and nothing is renewed. Revoke it on GitHub: Settings, Applications, Authorized OAuth Apps, Orka Assist."
    elif [[ "$install_cronjob" == 1 ]]; then
      install_refresh_cronjob
      log "The token lasts about 8 hours and is renewed automatically. Revoke it on GitHub: Settings, Applications, Authorized OAuth Apps, Orka Assist."
    else
      log "Skipped the renewal CronJob. The token lasts about 8 hours; renew it with app-token.sh --refresh or sign in again."
    fi
    cat >&2 <<EOF

Done. Orka now acts as you. Next:
  ./shepherd.sh https://github.com/<owner>/<repo>/pull/<number>
EOF
    return 0
  fi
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
elif [[ "$mode" == "stop-renewal" ]]; then
  stop_renewal
  drop_refresh_secret
else
  exec </dev/null
  login
fi
