#!/usr/bin/env bash
# Install Orka and Vekil, and store your GitHub token for Orka's publisher.
#
#   gh auth token | ./setup.sh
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
token_secret="github-as-me"
context=""
install_orka=1
install_vekil=1
read_token=1
wait_login=1
login_timeout="15m"
values_files=()
github_token=""
app_client_id=""
app_refresh=1

usage() {
  cat <<'EOF'
Usage: gh auth token | ./setup.sh [options]

Installs Vekil (a model gateway signed in to your GitHub Copilot plan) and the
Orka Helm chart, then stores the GitHub token read from stdin in the Secret
github-as-me in orka-system. The token is never printed or passed as a
command-line argument.

Options:
  --context NAME        kubectl/helm context (default: the current context)
  --orka-version VER    Orka chart version (default: 0.4.0)
  --orka-chart REF      chart to install instead of the released one, such as a
                        local path to manifest_staging/charts/orka from a checkout
  --values FILE         extra Helm values file for Orka (repeatable)
  --namespace NS        namespace for Orka and the Secret (default: orka-system)
  --gateway-url URL     use this model gateway instead of installing Vekil
  --token-secret NAME   Secret that holds the token (default: github-as-me)
  --only-token          only create or refresh the token Secret
  --github-app-client-id ID
                        sign in to your own GitHub App with the device flow
                        instead of reading a token, so Orka's actions show your
                        avatar with the App's badge (see app-token.sh)
  --no-app-refresh      with --github-app-client-id, skip the renewal CronJob
  --no-token            do not read a token
  --no-wait             do not wait for the Vekil sign-in to finish
  -h, --help            show this help

With a terminal on stdin and no pipe, setup.sh asks for the token without
echoing it.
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
    --token-secret) token_secret="${2:?--token-secret needs a name}"; shift 2 ;;
    --only-token) install_orka=0; install_vekil=0; wait_login=0; shift ;;
    --no-token) read_token=0; shift ;;
    --github-app-client-id) app_client_id="${2:?--github-app-client-id needs the Client ID of your App}"; read_token=0; shift 2 ;;
    --no-app-refresh) app_refresh=0; shift ;;
    --no-wait) wait_login=0; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

command -v kubectl >/dev/null 2>&1 || die "kubectl is required"
[[ "$orka_namespace" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || die "--namespace must be a Kubernetes namespace name"
if [[ "$install_orka" == 1 ]]; then
  command -v helm >/dev/null 2>&1 || die "helm is required"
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
  [[ -n "$value" ]] || die "no token on stdin; run: gh auth token | ./setup.sh"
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

if [[ "$read_token" == 1 ]]; then
  read_github_token
fi
exec </dev/null

kc version --request-timeout=15s >/dev/null 2>&1 || die "cannot reach the cluster; check your kubectl context"

if [[ "$install_vekil" == 1 ]]; then
  deploy_vekil
  show_device_code
fi

if [[ "$install_orka" == 1 ]]; then
  [[ -n "$gateway_url" ]] || die "no model gateway; pass --gateway-url or let setup.sh install Vekil"
  deploy_orka
fi

if [[ -n "$app_client_id" ]]; then
  kc get namespace "$orka_namespace" >/dev/null 2>&1 || die "namespace $orka_namespace does not exist; install Orka first"
  app_args=(--client-id "$app_client_id" --namespace "$orka_namespace" --token-secret "$token_secret")
  [[ -z "$context" ]] || app_args+=(--context "$context")
  [[ "$app_refresh" == 1 ]] || app_args+=(--no-refresh-cronjob)
  bash "$here/app-token.sh" "${app_args[@]}"
fi

if [[ "$read_token" == 1 ]]; then
  kc get namespace "$orka_namespace" >/dev/null 2>&1 || die "namespace $orka_namespace does not exist; install Orka first"
  store_github_token
fi

if [[ "$install_vekil" == 1 && "$wait_login" == 1 ]]; then
  wait_for_login
fi

cat >&2 <<EOF

Done. Next:
  ./shepherd.sh https://github.com/<owner>/<repo>/pull/<number>

Check the models your Copilot plan offers through Vekil:
  kubectl -n vekil-system port-forward svc/vekil 1337:1337 &
  curl -s http://127.0.0.1:1337/v1/models
EOF
