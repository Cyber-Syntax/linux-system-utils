#!/usr/bin/env bash

#TODO: able to parse description not only checkbox
#TODO: make a todo.md file with parent checkbox and subcheckbox and than desc for each subcheckbox 

set -euo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly DEFAULT_TODO_FILE="docs/todo.md"

create_issues=false
todo_file="$DEFAULT_TODO_FILE"
repo=""

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Create one GitHub parent issue for every top-level TODO in a Markdown file.
Indented checklist items are added to the parent issue description.

Options:
  --create             Create issues. Default is dry-run.
  --repo OWNER/REPO    GitHub repository. Defaults to gh repo view.
  --todo-file PATH     Markdown backlog to read. Defaults to $DEFAULT_TODO_FILE.
  -h, --help           Show this help.
EOF
}

while (($# > 0)); do
  case "$1" in
  --create)
    create_issues=true
    ;;
  --repo)
    [[ $# -ge 2 ]] || {
      echo "Missing value for --repo" >&2
      exit 2
    }
    repo="$2"
    shift
    ;;
  --todo-file)
    [[ $# -ge 2 ]] || {
      echo "Missing value for --todo-file" >&2
      exit 2
    }
    todo_file="$2"
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "Unknown option: $1" >&2
    usage >&2
    exit 2
    ;;
  esac
  shift
done

[[ -f "$todo_file" ]] || {
  echo "TODO file not found: $todo_file" >&2
  exit 1
}

if [[ "$create_issues" == true ]]; then
  command -v gh >/dev/null || {
    echo "gh is required for --create" >&2
    exit 1
  }
  if [[ -z "$repo" ]]; then
    repo=$(gh repo view --json nameWithOwner --jq '.nameWithOwner')
  fi
  [[ -n "$repo" ]] || {
    echo "Could not determine GitHub repository" >&2
    exit 1
  }
fi

declare -a titles=()
declare -a bodies=()

current_title=""
current_body=""
readonly TOP_LEVEL_CHECKBOX_RE='^- \[ \] (.+)$'
readonly NESTED_CHECKBOX_RE='^[[:space:]]{2,}- \[[ x]\] .+$'
flush_parent() {
  [[ -n "$current_title" ]] || return 0
  titles+=("$current_title")
  bodies+=("$current_body")
}

while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ $TOP_LEVEL_CHECKBOX_RE ]]; then
    flush_parent
    current_title="${BASH_REMATCH[1]}"
    current_body=$'## Goal\n\n'
    current_body+="$current_title"$'\n\n## Subtasks\n'
  elif [[ -n "$current_title" ]]; then
    if [[ "$line" =~ $NESTED_CHECKBOX_RE ]]; then
      current_body+="$line"$'\n'
    elif [[ "$line" =~ ^[[:space:]]{4,}[^-[:space:]].*$ ]]; then
      current_body+="$line"$'\n'
    fi
  fi
done <"$todo_file"
flush_parent

create_issue() {
  local title="$1"
  local body="$2"
  gh api "repos/$repo/issues" -X POST \
    -f "title=$title" \
    -f "body=$body" \
    -f 'labels[]=enhancement' \
    --jq '[.number, .html_url] | @tsv'
}

echo "TODO file: $todo_file"
echo "Repository: ${repo:-not queried in dry-run}"
echo "Parent issues: ${#titles[@]}"
if [[ "$create_issues" == true ]]; then
  echo "Mode: create"
else
  echo "Mode: dry-run"
fi

for index in "${!titles[@]}"; do
  title="${titles[$index]}"
  body="${bodies[$index]}"

  if [[ "$create_issues" == true ]]; then
    issue_data=$(create_issue "$title" "$body")
    printf 'CREATED #%s %s\n' ${issue_data%%$'\t'*} "${issue_data#*$'\t'}"
  else
    printf '\n--- %s ---\n%s' "$title" "$body"
  fi
done
