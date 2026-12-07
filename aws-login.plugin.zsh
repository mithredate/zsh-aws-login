autoload -Uz add-zsh-hook

# The cache dir is under ~/.aws, so a sandbox that hides ~/.aws hides the session too.
# Profile: the argument, else AWS_PROFILE, else default if it exists.
aws-login() {
  local profile=${1:-$AWS_PROFILE}
  if [[ -z "$profile" ]]; then
    if aws configure list-profiles 2>/dev/null | grep -qx default; then
      profile=default
    else
      print -u2 "usage: aws-login <profile>  (no AWS_PROFILE and no default profile)"
      return 1
    fi
  fi
  if [[ -z "$AWS_LOGIN_CACHE_DIRECTORY" ]]; then
    local cache_dir
    cache_dir="$(mktemp -d "$HOME/.aws/aws-login.XXXXXX")" || return
    export AWS_LOGIN_CACHE_DIRECTORY="$cache_dir" AWS_LOGIN_CACHE_OWNER_PID=$$
  fi
  aws login --profile "$profile" || return
  asp "$profile"
}
compctl -K _aws_profiles aws-login

# Runs one command with keys exported from a profile, for tools whose AWS SDK cannot read a login session.
# The keys and the unset profile variables stay in a subshell. Profile: -p <profile>, else default.
aws-exec() {
  local profile=default
  if [[ "$1" == -p ]]; then
    profile=$2
    set -- "${@:3}"
  fi
  if [[ -z "$profile" || $# -eq 0 ]]; then
    print -u2 "usage: aws-exec [-p <profile>] <command> [args...]"
    return 1
  fi
  local exports
  exports="$(aws configure export-credentials --profile "$profile" --format env)" || return
  (
    eval "$exports"
    unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_EB_PROFILE
    "$@"
  )
}

# Child shells inherit the variables. Only the shell that made the dir may delete it.
_aws_login_delete_cache() {
  [[ "$AWS_LOGIN_CACHE_OWNER_PID" == "$$" ]] && rm -rf "$AWS_LOGIN_CACHE_DIRECTORY"
}
add-zsh-hook zshexit _aws_login_delete_cache
