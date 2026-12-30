#!/bin/sh
# What the action does (action.yml has its inputs): `limen caps --diff` of
# each program against the commit before the change, then the run's summary,
# a warning on each line that adds a permission, and the comment.
#
# The repository's text, a pull request's above all, is only ever data here:
# `limen` writes it as code in the Markdown, and jq escapes it in the
# warnings.
set -eu
marker='<!-- limen-caps -->'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

have() { git rev-parse --verify --quiet --end-of-options "$1^{commit}" > /dev/null; }

# A pull request's checkout is the merge of it into its base, so the commit
# before the change is the merge's first parent, which actions/checkout
# leaves out unless told `fetch-depth: 2`.
case "${GITHUB_REF:-}" in
  refs/pull/*/merge)
    if [ "$(git rev-parse HEAD)" = "${GITHUB_SHA:-}" ]; then
      have HEAD^1 || git fetch --quiet --depth=2 origin "$GITHUB_SHA"
      BASE=$(git rev-parse HEAD^1)
    fi ;;
esac
case "${BASE:-}" in
  *[!0]*) ;;
  *) echo "::error::nothing to compare with: run this on pull_request, or on push to a branch that exists"; exit 2 ;;
esac
have "$BASE" || git fetch --quiet --depth=1 origin "$BASE"

# one `limen caps` for each FILE, or for each project
compare() { # FORM OUT
  : > "$2"
  if [ -n "$FILES" ]; then
    for f in $FILES; do limen caps "$f" --diff "$BASE" "$1" >> "$2"; done
  else
    git ls-files -- limen.toml '*/limen.toml' > "$work/tomls"
    [ -s "$work/tomls" ] || { echo "::error::no limen.toml in this repository: name the programs with \`files\`"; exit 2; }
    while IFS= read -r t; do
      (cd "$(dirname "$t")" && limen caps --diff "$BASE" "$1") >> "$2"
    done < "$work/tomls"
  fi
}
compare --json "$work/json"

jq -s '[.[].programs[]] | unique_by(.program)' "$work/json" > "$work/all"
gains=$(jq 'any(.[]; .gains)' "$work/all")
changed=$(jq 'any(.[]; .changes != [])' "$work/all")
echo "gains=$gains" >> "$GITHUB_OUTPUT"

{
  echo "$marker"
  echo "### Permissions"
  echo
  if [ "$changed" = true ]; then
    compare --markdown "$work/md"
    cat "$work/md"
  else
    echo "This change gives no program a permission, and takes none away."
  fi
} > "$work/body"
cat "$work/body" >> "$GITHUB_STEP_SUMMARY"

# a warning on each line that adds one; GitHub shows ten of a step
jq -r '
  def data: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  def property: data | gsub(":"; "%3A") | gsub(","; "%2C");
  [.[].changes[] | select(.change == "added" and .permission and .file != null)]
  | unique_by([.file, .line, .code]) | sort_by(.of == "function")[]
  | "::warning file=\(.file | property),line=\(.line),title=Permission added::\(
      "\(.what)\(if .name == "" then "" else " " + .name end): \(.code)\(if .was then ", was " + .was else "" end)" | data)"
' "$work/all"

# One comment, changed as the pull request changes. The first is written
# only when there is something to say. A token that may not comment, as in a
# pull request from a fork, leaves the warnings and the summary.
if [ "$COMMENT" = true ] && [ -n "${PR:-}" ]; then
  api="repos/$GITHUB_REPOSITORY/issues"
  if [ "$(wc -c < "$work/body")" -gt 60000 ]; then
    printf '%s\n### Permissions\n\nThere are too many changes for a comment: they are in [the summary of this run](%s/%s/actions/runs/%s).\n' "$marker" "$GITHUB_SERVER_URL" "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID" > "$work/body"
  fi
  jq -Rs '{body: .}' "$work/body" > "$work/comment"
  post() {
    id=$(gh api --paginate "$api/$PR/comments?per_page=100" --jq ".[] | select(.user.type == \"Bot\" and (.body | startswith(\"$marker\"))) | .id" | head -n 1) || return 1
    if [ -n "$id" ]; then
      gh api --method PATCH "$api/comments/$id" --input "$work/comment" > /dev/null
    elif [ "$changed" = true ]; then
      gh api --method POST "$api/$PR/comments" --input "$work/comment" > /dev/null
    fi
  }
  post || echo "::notice::could not comment on the pull request (it needs \`permissions: pull-requests: write\`, which one from a fork never has): the changes are in the summary of this run"
fi

if [ "$STRICT" = true ] && [ "$gains" = true ]; then
  echo "::error::this change adds a permission, and \`strict\` is on"
  exit 1
fi
