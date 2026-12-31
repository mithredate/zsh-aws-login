autoload -Uz add-zsh-hook
zmodload zsh/system

# A helper name starts with two underscores, because the Bash tool of Claude Code copies no function with exactly one.

# The cache dir is under ~/.aws, so a sandbox that hides ~/.aws hides the session too.
# Profile: the argument, else AWS_PROFILE, else default if it exists.
# A role profile cannot hold a login session, so the sign-in goes to the end of its source_profile chain.
# -r: read-only keys for Claude instead of a session.
aws-login() {
  # The Bash tool of Claude Code copies this function without the module. Then each shell has the same empty pid.
  zmodload zsh/system
  if [[ "${1:-}" == -r ]]; then
    __aws_login_readonly "${@:2}"
    return
  fi
  __aws_login_leave_readonly
  local profile=${1:-$AWS_PROFILE}
  if [[ -z "$profile" ]]; then
    if aws configure list-profiles | grep -qx default; then
      profile=default
    else
      print -u2 "usage: aws-login <profile>  (no AWS_PROFILE and no default profile)"
      return 1
    fi
  fi
  local login_profile=$(__aws_login_chain_end "$profile")
  if [[ -z "$AWS_LOGIN_CACHE_DIRECTORY" ]]; then
    local cache_dir
    cache_dir="$(mktemp -d "$HOME/.aws/aws-login.XXXXXX")" || return
    export AWS_LOGIN_CACHE_DIRECTORY="$cache_dir" AWS_LOGIN_CACHE_OWNER_PID=${sysparams[pid]}
  fi
  aws login --profile "$login_profile" || return
  asp "$profile"
}
compctl -K _aws_profiles aws-login

# Prints the end of the source_profile chain of a profile.
__aws_login_chain_end() {
  # The hop limit stops a source_profile cycle.
  local login_profile=$1 next i
  for i in {1..5}; do
    next=$(aws configure get source_profile --profile "$login_profile") || break
    [[ -n "$next" ]] || break
    login_profile=$next
  done
  print -r -- "$login_profile"
}

# Gives Claude keys of the read-only profiles that AWS_LOGIN_READONLY_PROFILES names.
__aws_login_readonly() {
  emulate -L zsh
  local -a profiles=(${(u)=AWS_LOGIN_READONLY_PROFILES})
  if (( $# || ! $#profiles )); then
    print -u2 "usage: aws-login -r  (AWS_LOGIN_READONLY_PROFILES names the read-only profiles)"
    return 1
  fi
  # Global, because the exit hook reads it when the shell ends during the sign-in.
  typeset -g _aws_login_readonly_session
  # The variable holds one directory, so a session that an earlier run could not delete goes first.
  __aws_login_delete_readonly_session
  [[ ! -e $_aws_login_readonly_session ]] || return 1
  _aws_login_readonly_session=$(mktemp -d "$HOME/.aws/aws-login.XXXXXX") || return
  {
    (__aws_login_write_readonly_keys $profiles) || return
  } always {
    __aws_login_delete_readonly_session
  }
  # rm has printed why it failed. The terminal keeps its variables, so its exit tries again.
  [[ ! -e $_aws_login_readonly_session ]] && __aws_login_delete_cache || return
  unset AWS_LOGIN_CACHE_DIRECTORY AWS_LOGIN_CACHE_OWNER_PID
  __aws_login_unset_keys
  # asp reads the profile list from these files.
  export AWS_CONFIG_FILE=$HOME/.aws/claude/config AWS_SHARED_CREDENTIALS_FILE=$HOME/.aws/claude/credentials
  asp "$profiles[1]"
}

# Takes a terminal where aws-login -r ran back to the admin config file.
__aws_login_leave_readonly() {
  [[ "${AWS_CONFIG_FILE:-}" == "$HOME/.aws/claude/config" ]] || return 0
  unset AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE
  unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_EB_PROFILE AWS_PROFILE_REGION
}

# Exported keys take priority over a profile.
__aws_login_unset_keys() {
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_CREDENTIAL_EXPIRATION
}

# Runs in a subshell, so the admin session and the keys never reach the terminal.
__aws_login_write_readonly_keys() {
  # Tracing would print the keys.
  setopt local_options no_xtrace
  # A sign-in that outlives the shell makes the deleted directory again.
  trap __aws_login_delete_readonly_session EXIT
  # A subshell that Ctrl-C ends runs no EXIT trap.
  trap 'exit 130' INT
  __aws_login_leave_readonly
  local session_dir=$_aws_login_readonly_session login_profile profile home
  export AWS_LOGIN_CACHE_DIRECTORY=$session_dir
  export AWS_CONFIG_FILE=${AWS_CONFIG_FILE:-$HOME/.aws/config}
  export AWS_SHARED_CREDENTIALS_FILE=${AWS_SHARED_CREDENTIALS_FILE:-$HOME/.aws/credentials}
  local -A role_arn source_profile region
  for profile; do
    if [[ "$profile" == default ]]; then
      print -u2 "aws-login: the read-only profile default needs another name, because aws-exec without -p would use its keys"
      return 1
    fi
    role_arn[$profile]=$(aws configure get role_arn --profile "$profile")
    source_profile[$profile]=$(aws configure get source_profile --profile "$profile")
    region[$profile]=$(aws configure get region --profile "$profile")
    if [[ -z "$role_arn[$profile]" || -z "$source_profile[$profile]" || -z "$region[$profile]" ]]; then
      print -u2 "aws-login: the read-only profile $profile needs a role_arn, a source_profile, and a region in ~/.aws/config"
      return 1
    fi
  done
  login_profile=$(__aws_login_chain_end "$source_profile[$1]")
  aws login --profile "$login_profile" || return
  local duration response credentials config
  local -a keys
  for profile; do
    duration=$(aws configure get duration_seconds --profile "$profile")
    # The AWS CLI caches the keys of a role in the middle of the chain under HOME. Here they end with the session dir.
    # Other calls keep the real HOME, because a version manager can need it to find aws.
    home=$HOME
    [[ "$source_profile[$profile]" == "$login_profile" ]] || home=$session_dir
    response=$(HOME=$home aws sts assume-role --profile "$source_profile[$profile]" --role-arn "$role_arn[$profile]" \
      --role-session-name aws-login ${duration:+--duration-seconds} $duration --output text \
      --query '[Credentials.AccessKeyId,Credentials.SecretAccessKey,Credentials.SessionToken]') || return
    keys=(${(ps:\t:)response})
    if (( $#keys != 3 )); then
      print -u2 "aws-login: the AssumeRole answer for $profile does not hold three keys"
      return 1
    fi
    credentials+="[$profile]
aws_access_key_id = $keys[1]
aws_secret_access_key = $keys[2]
aws_session_token = $keys[3]
"
    config+="[profile $profile]
region = $region[$profile]
"
  done
  # The new files start in the session dir, so a failure deletes them, and the move replaces each old file at once.
  umask 077
  print -rn -- "$credentials" > "$session_dir/credentials" || return
  print -rn -- "$config" > "$session_dir/config" || return
  local claude_dir=$HOME/.aws/claude
  mkdir -p "$claude_dir" && chmod 700 "$claude_dir" || return
  mv -f "$session_dir/config" "$claude_dir/config" && mv -f "$session_dir/credentials" "$claude_dir/credentials"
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
    __aws_login_unset_keys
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
# In a forked subshell, $$ is the pid of its parent.
__aws_login_delete_cache() {
  [[ "${AWS_LOGIN_CACHE_OWNER_PID:-}" != "${sysparams[pid]}" ]] || rm -rf "$AWS_LOGIN_CACHE_DIRECTORY"
}
add-zsh-hook zshexit __aws_login_delete_cache

__aws_login_delete_readonly_session() {
  [[ -z "${_aws_login_readonly_session:-}" ]] || rm -rf "$_aws_login_readonly_session"
}
add-zsh-hook zshexit __aws_login_delete_readonly_session
