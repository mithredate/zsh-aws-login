autoload -Uz add-zsh-hook

# The cache dir is under ~/.aws, so a sandbox that hides ~/.aws hides the session too.
# Profile: the argument, else AWS_PROFILE, else default if it exists.
# A role profile cannot hold a login session, so the sign-in goes to the end of its source_profile chain.
aws-login() {
  if [[ "$1" == -r ]]; then
    _aws_login_readonly "${@:2}"
    return
  fi
  local profile=${1:-$AWS_PROFILE}
  if [[ -z "$profile" ]]; then
    if aws configure list-profiles | grep -qx default; then
      profile=default
    else
      print -u2 "usage: aws-login <profile>  (no AWS_PROFILE and no default profile)"
      return 1
    fi
  fi
  # The hop limit stops a source_profile cycle.
  local login_profile=$profile next i
  for i in {1..5}; do
    next=$(aws configure get source_profile --profile "$login_profile") || break
    [[ -n "$next" ]] || break
    login_profile=$next
  done
  if [[ -z "$AWS_LOGIN_CACHE_DIRECTORY" ]]; then
    local cache_dir
    cache_dir="$(mktemp -d "$HOME/.aws/aws-login.XXXXXX")" || return
    export AWS_LOGIN_CACHE_DIRECTORY="$cache_dir" AWS_LOGIN_CACHE_OWNER_PID=$$
  fi
  aws login --profile "$login_profile" || return
  asp "$profile"
}
compctl -K _aws_profiles aws-login

# Gives Claude keys of the read-only profiles that AWS_LOGIN_READONLY_PROFILES names.
_aws_login_readonly() {
  local -a profiles=(${(u)=AWS_LOGIN_READONLY_PROFILES})
  if (( $# || ! $#profiles )); then
    print -u2 "usage: aws-login -r  (AWS_LOGIN_READONLY_PROFILES names the read-only profiles)"
    return 1
  fi
  local profile
  local -A role_arn source_profile
  for profile in $profiles; do
    role_arn[$profile]=$(aws configure get role_arn --profile "$profile")
    source_profile[$profile]=$(aws configure get source_profile --profile "$profile")
    if [[ -z "$role_arn[$profile]" || -z "$source_profile[$profile]" ]]; then
      print -u2 "aws-login: the read-only profile $profile needs a role_arn and a source_profile in ~/.aws/config"
      return 1
    fi
  done
}

# Runs one command with keys exported from a profile, for tools whose AWS SDK cannot read a login session.
# The keys stay in a subshell. Profile: -p <profile>, else default. AWS_PROFILE is ignored.
aws-exec() {
  # Tracing would print the keys.
  setopt local_options no_xtrace
  local profile=default
  if [[ "$1" == -p ]]; then
    profile=$2
    set -- "${@:3}"
  fi
  if [[ -z "$profile" || $# -eq 0 ]]; then
    print -u2 "usage: aws-exec [-p <profile>] <command> [args...]"
    return 1
  fi
  local exports region
  exports="$(aws configure export-credentials --profile "$profile" --format env)" || return
  region=$(aws configure get region --profile "$profile")
  (
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_CREDENTIAL_EXPIRATION
    unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_EB_PROFILE
    eval "$exports" || exit
    [[ -n "$region" ]] && export AWS_REGION=${AWS_REGION:-$region} AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION:-$region}
    # An alias for the command runs as its definition.
    [[ -n $aliases[$1] ]] && set -- ${(z)aliases[$1]} "${@:2}"
    "$@"
  )
}
# -p completes profiles as aws-login does. The rest completes the command, then the command's own arguments.
_aws_exec() { _arguments '-p[profile]:profile:{_aws_profiles; compadd -a reply}' '*:: :_normal' }
(( $+functions[compdef] )) && compdef _aws_exec aws-exec

# Child shells inherit the variables. Only the shell that made the dir may delete it.
_aws_login_delete_cache() {
  [[ "$AWS_LOGIN_CACHE_OWNER_PID" == "$$" ]] && rm -rf "$AWS_LOGIN_CACHE_DIRECTORY"
}
add-zsh-hook zshexit _aws_login_delete_cache
