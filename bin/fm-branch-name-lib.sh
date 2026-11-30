# shellcheck shell=bash
# Single owner of the branch-name shape Firstmate accepts from an operator.
# Usage: . bin/fm-branch-name-lib.sh
#
# bin/fm-pr-merge.sh compares the --expect-base <branch> an operator supplies
# with the forge's own base, and persists that base into private task metadata.
# bin/fm-spawn.sh and bin/fm-brief.sh --base-branch are validated by
# bin/fm-dod-lib.sh's fm_base_branch_valid instead.
# The accepted shape is a deliberately conservative subset of what
# git check-ref-format would allow, because git is not required to be present to
# reject an input and a name that survives this predicate must also be safe to
# write as one `key=value` metadata line and to print inside a refusal.
# Accepted: one or more of A-Z a-z 0-9 . _ - /, with no leading dash, no leading
# or trailing slash, no empty path component, no '..', and no component that
# begins with a dot or ends in '.lock'.

fm_branch_name_valid() {  # <name>
  local name=$1 component rest
  case "$name" in
    ''|-*|/*|*/) return 1 ;;
    *[!A-Za-z0-9._/-]*) return 1 ;;
    *..*|*//*) return 1 ;;
  esac
  rest=$name
  while [ -n "$rest" ]; do
    component=${rest%%/*}
    case "$rest" in
      */*) rest=${rest#*/} ;;
      *) rest= ;;
    esac
    case "$component" in
      ''|.*|*.lock) return 1 ;;
    esac
  done
  return 0
}
