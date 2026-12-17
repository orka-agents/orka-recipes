fixture="$(mktemp -d)"
export fixture
trap 'rm -rf "$fixture"' EXIT
unset SHEPHERD_GITHUB_TOKEN_FILE
export PATH="$fixture:$PATH"

cat >"$fixture/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$*" == "api graphql --input -" ]] || { touch "$fixture/write"; exit 1; }
query="$(jq -er .query)"
[[ "$query" == *latestOpinionatedReviews* && "$query" == *reviewDecision* ]] || exit 1
case "$query" in
  *'search('*)
    [[ "$query" == *lastReply* && "$query" == *updatedAt* && "$query" == *submittedAt* ]] || exit 1
    cat "$fixture/list" ;;
  *'viewer {'*) echo read >>"$fixture/reads"; cat "$fixture/pr" ;;
  *) cat "$fixture/recheck" ;;
esac
EOF
cat >"$fixture/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  *'create configmap '*) echo '{"metadata":{}}' ;;
  *'apply '*) cat >/dev/null ;;
  *'get namespace '*|*'get secret '*) ;;
  *'get tasks '*) cat "$fixture/tasks" ;;
  *'get task '*) exit 1 ;;
  'create -f -') cat >"$fixture/task" ;;
  *) exit 1 ;;
esac
EOF
echo '{"items":[]}' >"$fixture/tasks"
chmod +x "$fixture/gh" "$fixture/kubectl"
base="$(jq -n '{
  data: {viewer:{login:"me",databaseId:1}, repository:{nameWithOwner:"org/repo",pullRequest:{
    number:7, author:{login:"me"}, repository:{nameWithOwner:"org/repo"}, title:"Example", state:"OPEN",
    headRepository:{nameWithOwner:"me/repo"}, headRefName:"topic", headRefOid:("a"*40), baseRefOid:("b"*40),
    mergeable:"MERGEABLE", mergeStateStatus:"CLEAN", isDraft:false, reviewDecision:null, updatedAt:(now | todate),
    latestOpinionatedReviews:{nodes:[],pageInfo:{hasNextPage:false}},
    commits:{nodes:[{commit:{statusCheckRollup:{state:"SUCCESS",contexts:{nodes:[]}}}}]},
    reviewThreads:{nodes:[]}, reviews:{nodes:[]}
  }}}
}')"
url=https://github.com/org/repo/pull/7
run() {
  ./shepherd.sh "$@" >"$fixture/out" 2>"$fixture/log" || { cat "$fixture/log"; exit 1; }
}
pr() {
  jq ".data.repository.pullRequest |= ($1)" <<<"$base" >"$fixture/pr"
}
