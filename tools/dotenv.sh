# Settings of this machine, which do not belong in the project, read from
# the project's .env: KEY=value lines, not committed. Sourced by the tools:
#
#   . "$ROOT/tools/dotenv.sh"
#   dotenv "$ROOT/.env" CI_REMOTE CI_REMOTE_DIR
#
# Only the keys named are taken, and only those the environment does not
# set already; quotes around a value are dropped. The file is read, not
# run.

dotenv() {
  dotenv_file=$1
  shift
  [ -f "$dotenv_file" ] || return 0
  # The last line counts without a line break too.
  while IFS='=' read -r dotenv_key dotenv_value || [ -n "$dotenv_key" ]; do
    for dotenv_wanted in "$@"; do
      [ "$dotenv_key" = "$dotenv_wanted" ] || continue
      eval "dotenv_set=\${$dotenv_key+set}"
      [ -z "$dotenv_set" ] || continue
      dotenv_value=${dotenv_value%"$(printf '\r')"}
      case "$dotenv_value" in \"*\" | \'*\') dotenv_value=${dotenv_value#?}; dotenv_value=${dotenv_value%?} ;; esac
      export "$dotenv_key=$dotenv_value"
    done
  done < "$dotenv_file"
}
