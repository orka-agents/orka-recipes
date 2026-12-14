#!/usr/bin/env bash
# Install Orka and a model gateway, and sign Orka in to GitHub as you.
#
#   ./setup.sh                     # installs Vekil and Orka, then the device sign-in
#   ./setup.sh --model-endpoint https://models.example.com   # your own model endpoint
#   gh auth token | ./setup.sh --gh-token                    # a token you provide
#
# Run ./setup.sh --help for the options.
set -euo pipefail
{ set +x; } 2>/dev/null

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

orka_version="0.4.0"
orka_chart="orka"
orka_repo="https://orka-agents.github.io/orka/charts"
orka_namespace="orka-system"
release="orka"
gateway_url=""
model_endpoint=""
model_key_secret=""
model_key_secret_key="token"
relay_image="docker.io/nginxinc/nginx-unprivileged:1.30-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03"
default_app_client_id="Iv23ct0jClrtBOvE3SWX"
token_secret="github-as-me"
context=""
install_orka=1
install_vekil=1
cred_mode="oauth"
wait_login=1
login_timeout="15m"
values_files=()
github_token=""
app_client_id=""
oauth_client_id=""
oauth_private=0
oauth_workflow=0
app_refresh=1

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

Installs a model gateway (Vekil, signed in to your GitHub Copilot plan, unless
you bring your own endpoint) and the Orka Helm chart, then signs Orka in to
GitHub as you. By default the sign-in is a device flow against the shared OAuth
App: the script prints a link and a code, you approve in a browser, and the
token goes into the Secret github-as-me in orka-system. The token is never
printed or passed as a command-line argument.

Options:
  --context NAME        kubectl/helm context (default: the current context)
  --orka-version VER    Orka chart version (default: 0.4.0)
  --orka-chart REF      chart to install instead of the released one, such as a
                        local path to manifest_staging/charts/orka from a checkout
  --values FILE         extra Helm values file for Orka (repeatable)
  --namespace NS        namespace for Orka and the Secret (default: orka-system)
  --token-secret NAME   Secret that holds the token (default: github-as-me)

Model gateway (pick one; the default installs Vekil):
  --model-endpoint URL  use an existing Anthropic- and OpenAI-compatible
                        endpoint instead of installing Vekil. A small relay Pod
                        in the Orka namespace forwards to it
  --model-key-secret NAME
                        with --model-endpoint, an existing Secret in the Orka
                        namespace that holds the endpoint's key; the relay sends
                        it as "Authorization: Bearer" and "x-api-key", so the
                        endpoint must use https://
  --model-key-secret-key KEY
                        the key inside that Secret (default: token)
  --gateway-url URL     a gateway Service inside the cluster, such as
                        http://<service>.<namespace>.svc:<port>, used as is

GitHub sign-in (pick one; the default is the OAuth device flow):
  --oauth-client-id ID  use your own OAuth App's Client ID instead of the shared
                        OAuth App
  --private             allow private repositories too (scope repo; the default
                        scope is public_repo)
  --workflow            allow changing .github/workflows files (scope workflow)
  --gh-token            read a GitHub token from stdin instead, for
                        organizations that restrict OAuth apps:
                        gh auth token | ./setup.sh --gh-token
  --github-app-client-id [ID]
                        sign in to a GitHub App with the device flow, so Orka's
                        actions show your avatar with the App's badge. Without
                        an ID it uses the shared App, which works only where
                        that App is installed (see app-token.sh)
  --no-app-refresh      with --github-app-client-id, skip the renewal CronJob
  --no-token            do not sign in to GitHub

Other:
  --only-token          only sign in (or store the token); install nothing
  --no-wait             do not wait for the Vekil sign-in to finish
  -h, --help            show this help

With --gh-token and a terminal on stdin and no pipe, setup.sh asks for the token
without echoing it.
EOF
}

die() { printf 'setup.sh: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) context="${2:?--context needs a value}"; shift 2 ;;
    --orka-version) orka_version="${2:?--orka-version needs a value}"; shift 2 ;;
    --orka-chart) orka_chart="${2:?--orka-chart needs a value}"; orka_repo=""; shift 2 ;;
    --values) values_files+=("${2:?--values needs a file}"); shift 2 ;;
    --namespace) orka_namespace="${2:?--namespace needs a value}"; shift 2 ;;
    --gateway-url) gateway_url="${2:?--gateway-url needs a URL}"; install_vekil=0; shift 2 ;;
    --model-endpoint) model_endpoint="${2:?--model-endpoint needs a URL}"; install_vekil=0; shift 2 ;;
    --model-key-secret) model_key_secret="${2:?--model-key-secret needs a Secret name}"; shift 2 ;;
    --model-key-secret-key) model_key_secret_key="${2:?--model-key-secret-key needs a key}"; shift 2 ;;
    --token-secret) token_secret="${2:?--token-secret needs a name}"; shift 2 ;;
    --only-token) install_orka=0; install_vekil=0; wait_login=0; shift ;;
    --no-token) cred_mode="none"; shift ;;
    --gh-token) cred_mode="gh-token"; shift ;;
    --oauth-client-id) oauth_client_id="${2:?--oauth-client-id needs a Client ID}"; shift 2 ;;
    --private) oauth_private=1; shift ;;
    --workflow) oauth_workflow=1; shift ;;
    --github-app-client-id)
      cred_mode="app"
      if [[ $# -ge 2 && "$2" != -* ]]; then app_client_id="$2"; shift 2; else app_client_id="$default_app_client_id"; shift; fi
      ;;
    --no-app-refresh) app_refresh=0; shift ;;
    --no-wait) wait_login=0; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

command -v kubectl >/dev/null 2>&1 || die "kubectl is required"
[[ "$orka_namespace" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || die "--namespace must be a Kubernetes namespace name"
[[ -z "$gateway_url" || -z "$model_endpoint" ]] || die "--gateway-url and --model-endpoint are alternatives; pass one"
[[ -z "$model_key_secret" || -n "$model_endpoint" ]] || die "--model-key-secret needs --model-endpoint"
[[ -z "$model_key_secret" || "$model_key_secret" =~ ^[a-z0-9]([-a-z0-9.]{0,200}[a-z0-9])?$ ]] || die "--model-key-secret must be a Kubernetes Secret name"
[[ "$model_key_secret_key" =~ ^[A-Za-z0-9._-]+$ ]] || die "--model-key-secret-key must be a Secret key name"
if [[ -n "$model_endpoint" ]]; then
  model_endpoint="${model_endpoint%/}"
  [[ "$model_endpoint" =~ ^(https?)://([A-Za-z0-9.-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] ||
    die "--model-endpoint must be an http(s) URL with a host, optional port and path, and no credentials, query or fragment"
  endpoint_scheme="${BASH_REMATCH[1]}"
  endpoint_host="$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')"
  if [[ "$endpoint_scheme" == http && -n "$model_key_secret" ]] &&
    ! [[ "$endpoint_host" == localhost ||
      "$endpoint_host" =~ ^127\.(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\.(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\.(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])$ ]]; then
    die "--model-key-secret sends a key to the endpoint, so --model-endpoint must use https:// (plain http:// is allowed only for loopback addresses)"
  fi
fi
if [[ "$oauth_private" == 1 || "$oauth_workflow" == 1 || -n "$oauth_client_id" ]]; then
  [[ "$cred_mode" == oauth ]] || die "--private, --workflow and --oauth-client-id belong to the OAuth sign-in; do not combine them with --gh-token, --github-app-client-id or --no-token"
fi
if [[ "$install_orka" == 1 ]]; then
  command -v helm >/dev/null 2>&1 || die "helm is required"
fi
if [[ "$cred_mode" != none ]]; then
  for tool in curl jq; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
  done
fi

kc() {
  if [[ -n "$context" ]]; then kubectl --context "$context" "$@"; else kubectl "$@"; fi
}

hc() {
  if [[ -n "$context" ]]; then helm --kube-context "$context" "$@"; else helm "$@"; fi
}

read_github_token() {
  local value=""
  if [[ -t 0 ]]; then
    printf 'Paste a GitHub token (input is hidden): ' >&2
    IFS= read -rs value || true
    printf '\n' >&2
  else
    IFS= read -r value || true
  fi
  value="${value%$'\r'}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  [[ -n "$value" ]] || die "no token on stdin; run: gh auth token | ./setup.sh --gh-token"
  [[ "$value" =~ ^[A-Za-z0-9_]+$ ]] || die "stdin must hold only the token"
  case "$value" in
    gho_* | ghp_* | ghu_* | github_pat_*) ;;
    *) log "warning: the token does not look like a GitHub token; storing it anyway" ;;
  esac
  github_token="$value"
}

write_token_secret() {
  printf '%s' "$github_token" |
    kc -n "$orka_namespace" create secret generic "$1" \
      --from-file=token=/dev/stdin --dry-run=client -o yaml |
    kc label --local -f - -o yaml app.kubernetes.io/part-of=orka-run-as-yourself |
    kc apply --server-side --force-conflicts --field-manager=orka-run-as-yourself -f - >/dev/null
}

store_github_token() {
  local role
  local -a stop_args=(--stop-renewal --namespace "$orka_namespace" --token-secret "$token_secret")
  [[ -z "$context" ]] || stop_args+=(--context "$context")
  log "Removing any token renewal left from an earlier sign-in"
  bash "$here/app-token.sh" "${stop_args[@]}"
  log "Storing the token in Secret $orka_namespace/$token_secret"
  write_token_secret "$token_secret"
  for role in read publication-read push forge; do
    if kc -n "$orka_namespace" get secret "$token_secret-$role" >/dev/null 2>&1; then
      log "Refreshing the scheduled shepherd's copy $orka_namespace/$token_secret-$role"
      write_token_secret "$token_secret-$role"
    fi
  done
  github_token=""
}

vekil_ready() {
  [[ "$(kc -n vekil-system get pods -l app.kubernetes.io/name=vekil \
    -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == *True* ]]
}

deploy_vekil() {
  local manifest
  log "Installing Vekil in vekil-system, open to Orka's provider proxy in $orka_namespace"
  manifest="$(sed "s/^\( *kubernetes\.io\/metadata\.name:\) orka-system$/\1 $orka_namespace/" "$here/manifests/vekil.yaml")"
  [[ "$(grep -c "kubernetes\.io/metadata\.name: $orka_namespace\$" <<<"$manifest")" == 1 ]] ||
    die "could not set the Orka namespace in manifests/vekil.yaml"
  kc apply -f - <<<"$manifest" >/dev/null
  gateway_url="http://vekil.vekil-system.svc:1337"
}

deploy_model_relay() {
  local manifest conf
  log "Installing the model relay in $orka_namespace for $model_endpoint"
  if [[ -n "$model_key_secret" ]]; then
    kc -n "$orka_namespace" get secret "$model_key_secret" -o jsonpath="{.data['$model_key_secret_key']}" 2>/dev/null |
      grep -q . || die "Secret $orka_namespace/$model_key_secret has no key $model_key_secret_key; create it first"
  fi
  kc get namespace "$orka_namespace" >/dev/null 2>&1 || kc create namespace "$orka_namespace" >/dev/null
  conf="$(sed -e "s|MODEL_ENDPOINT_PLACEHOLDER|$model_endpoint|" "$here/manifests/model-relay.conf.template")"
  if [[ -z "$model_key_secret" ]]; then
    conf="$(grep -v 'MODEL_API_KEY' <<<"$conf" | sed -e 's|# no key: ||')"
  else
    conf="$(grep -v '# no key:' <<<"$conf")"
  fi
  manifest="$(sed -e "s/^\( *namespace:\) orka-system\$/\1 $orka_namespace/" \
    -e "s|MODEL_RELAY_IMAGE_PLACEHOLDER|$relay_image|" \
    -e "s|MODEL_KEY_SECRET_PLACEHOLDER|${model_key_secret:-model-relay-no-key}|" \
    -e "s|MODEL_KEY_SECRET_KEY_PLACEHOLDER|$model_key_secret_key|" "$here/manifests/model-relay.yaml")"
  [[ "$(grep -c "^ *namespace: $orka_namespace\$" <<<"$manifest")" -ge 4 ]] ||
    die "could not set the Orka namespace in manifests/model-relay.yaml"
  kc -n "$orka_namespace" create configmap model-relay-conf --from-literal=default.conf.template="$conf" \
    --dry-run=client -o yaml |
    kc label --local -f - -o yaml app.kubernetes.io/part-of=orka-run-as-yourself |
    kc apply -f - >/dev/null
  kc apply -f - <<<"$manifest" >/dev/null
  kc -n "$orka_namespace" rollout restart deploy/model-relay >/dev/null 2>&1 || true
  kc -n "$orka_namespace" rollout status deploy/model-relay --timeout=180s >/dev/null ||
    die "the model relay did not start; check: kubectl -n $orka_namespace logs deploy/model-relay"
  gateway_url="http://model-relay.$orka_namespace.svc:8080"
}

show_device_code() {
  local line=""
  log "Waiting for Vekil to start its GitHub sign-in"
  for _ in $(seq 1 60); do
    if vekil_ready; then
      log "Vekil is already signed in"
      return 0
    fi
    line="$(kc -n vekil-system logs deploy/vekil --tail=200 2>/dev/null |
      grep -E 'github\.com/login/device' | tail -n 1 || true)"
    [[ -n "$line" ]] && break
    sleep 3
  done
  if [[ -z "$line" ]]; then
    log "Vekil has not shown a sign-in code yet. Watch for it with:"
    printf '    kubectl -n vekil-system logs deploy/vekil --follow\n' >&2
    return 0
  fi
  cat >&2 <<EOF

  Sign Vekil in to your GitHub Copilot plan. Vekil's log says:

    $line

  Open the address in a browser signed in to the GitHub account whose
  Copilot plan you want to use, enter the code, and approve the request.
  The code expires after a few minutes; restart Vekil for a new one:
    kubectl -n vekil-system rollout restart deploy/vekil

EOF
}

wait_for_login() {
  log "Waiting up to $login_timeout for the Vekil sign-in to finish"
  if kc -n vekil-system wait pod -l app.kubernetes.io/name=vekil \
    --for=condition=Ready --timeout="$login_timeout" >/dev/null; then
    log "Vekil is signed in and ready"
  else
    log "Vekil is not ready yet. Finish the sign-in, then check with:"
    printf '    kubectl -n vekil-system get pods -l app.kubernetes.io/name=vekil\n' >&2
  fi
}

deploy_orka() {
  local -a args=(upgrade --install "$release" "$orka_chart"
    --namespace "$orka_namespace" --create-namespace --wait --timeout 10m
    --set providerProxy.enabled=true
    --set-string "providerProxy.upstreamBaseURL=$gateway_url")
  local file
  if [[ -n "$orka_repo" ]]; then
    args+=(--repo "$orka_repo" --version "$orka_version")
  fi
  for file in "${values_files[@]}"; do
    args+=(--values "$file")
  done
  log "Installing Orka ${orka_repo:+$orka_version }in $orka_namespace (this takes a few minutes)"
  hc "${args[@]}" >/dev/null
}

if [[ "$cred_mode" == gh-token ]]; then
  read_github_token
fi
exec </dev/null

kc version --request-timeout=15s >/dev/null 2>&1 || die "cannot reach the cluster; check your kubectl context"

if [[ "$install_vekil" == 1 ]]; then
  deploy_vekil
  show_device_code
fi

if [[ "$install_orka" == 1 ]]; then
  if [[ -n "$model_endpoint" ]]; then deploy_model_relay; fi
  [[ -n "$gateway_url" ]] || die "no model gateway; pass --model-endpoint or --gateway-url, or let setup.sh install Vekil"
  deploy_orka
fi

case "$cred_mode" in
  oauth | app)
    kc get namespace "$orka_namespace" >/dev/null 2>&1 || die "namespace $orka_namespace does not exist; install Orka first"
    sign_in_args=(--namespace "$orka_namespace" --token-secret "$token_secret")
    [[ -z "$context" ]] || sign_in_args+=(--context "$context")
    if [[ "$cred_mode" == app ]]; then
      sign_in_args+=(--client-id "$app_client_id")
      [[ "$app_refresh" == 1 ]] || sign_in_args+=(--no-refresh-cronjob)
    else
      sign_in_args+=(--oauth)
      [[ -z "$oauth_client_id" ]] || sign_in_args+=(--client-id "$oauth_client_id")
      [[ "$oauth_private" == 0 ]] || sign_in_args+=(--private)
      [[ "$oauth_workflow" == 0 ]] || sign_in_args+=(--workflow)
    fi
    bash "$here/app-token.sh" "${sign_in_args[@]}"
    ;;
  gh-token)
    kc get namespace "$orka_namespace" >/dev/null 2>&1 || die "namespace $orka_namespace does not exist; install Orka first"
    store_github_token
    ;;
esac

if [[ "$install_vekil" == 1 && "$wait_login" == 1 ]]; then
  wait_for_login
fi

cat >&2 <<EOF

Done. Next:
  ./shepherd.sh https://github.com/<owner>/<repo>/pull/<number>
EOF
if [[ "$cred_mode" == none ]]; then
  cat >&2 <<EOF

GitHub is not signed in yet. Do that when you are ready:
  ./setup.sh --only-token
EOF
fi
if [[ "$install_vekil" == 1 ]]; then
  cat >&2 <<EOF

Check the models your Copilot plan offers through Vekil:
  kubectl -n vekil-system port-forward svc/vekil 1337:1337 &
  curl -s http://127.0.0.1:1337/v1/models
EOF
fi
