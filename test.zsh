#!/usr/bin/env zsh
# Runs aws-login with a fake HOME and a fake aws command. Run: zsh test.zsh
plugin=${0:A:h}/aws-login.plugin.zsh
failed=0

expect() {
  if eval "$2"; then print "ok    $1"; else print "FAIL  $1"; failed=1; fi
}

# macOS mktemp ignores TMPDIR without a template.
home=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
mkdir -m 700 $home/.aws
cat > $home/session.zsh <<EOF
aws() { [[ \$1 == configure ]] && return 1; print -r -- "\$AWS_LOGIN_CACHE_DIRECTORY \$*" > $home/aws-call }
asp() { print -r -- "\$1" > $home/asp-call }
source $plugin
aws-login login-x
print -r -- "\$AWS_LOGIN_CACHE_DIRECTORY" > $home/cache-dir
zsh -f -c "source $plugin"
[[ -d \$AWS_LOGIN_CACHE_DIRECTORY ]] && touch $home/kept-after-child
EOF
HOME=$home zsh -f $home/session.zsh
cache_dir=$(<$home/cache-dir)

expect 'the cache dir is under ~/.aws' '[[ $cache_dir == $home/.aws/aws-login.* ]]'
expect 'aws login gets the cache dir and the profile argument' '[[ $(<$home/aws-call) == "$cache_dir login --profile login-x" ]]'
expect 'asp gets the profile argument' '[[ $(<$home/asp-call) == login-x ]]'
expect 'a child shell keeps the cache dir when it exits' '[[ -e $home/kept-after-child ]]'
expect 'the owner shell deletes the cache dir when it exits' '[[ -n $cache_dir && ! -d $cache_dir ]]'

no_aws_home=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
HOME=$no_aws_home zsh -f -c "aws() { [[ \$1 == login ]] && touch $no_aws_home/aws-call }; source $plugin; aws-login login-x" 2>/dev/null
expect 'aws login does not run when the cache dir cannot be made' '[[ ! -e $no_aws_home/aws-call ]]'

# Without an argument: AWS_PROFILE, then the default profile, then an error.
# A role profile signs in with the end of its source_profile chain, and asp gets the role profile.
# $1 = AWS_PROFILE value, $2 = profiles that aws configure list-profiles prints,
# $3 = source_profile settings as profile=source words, $4 = the aws-login argument.
# The fake aws prints nothing and returns 1 for a profile that has no source_profile.
# Prints: status|aws login call|asp call.
login_run() {
  local h; h=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
  mkdir -m 700 $h/.aws
  HOME=$h AWS_PROFILE=$1 zsh -f -c "
    aws() {
      if [[ \$2 == list-profiles ]]; then
        print -l $2
      elif [[ \$2 == get ]]; then
        local pair
        for pair in $3; do [[ \${pair%%=*} == \$5 ]] && { print -r -- \${pair#*=}; return }; done
        return 1
      else
        print -r -- \"\$*\" > $h/aws-call
      fi
    }
    asp() { print -r -- \"\$1\" > $h/asp-call }
    source $plugin
    aws-login $4 2>/dev/null; print \$? > $h/status"
  print -r -- "$(<$h/status)|$(cat $h/aws-call 2>/dev/null)|$(cat $h/asp-call 2>/dev/null)"
  rm -rf $h
}
expect 'no argument uses AWS_PROFILE' '[[ $(login_run login-y "default login-y") == "0|login --profile login-y|login-y" ]]'
expect 'no argument and no AWS_PROFILE uses default' '[[ $(login_run "" "default login-x") == "0|login --profile default|default" ]]'
expect 'no argument, no AWS_PROFILE, no default fails' '[[ $(login_run "" "login-x") == "1||" ]]'
expect 'a role profile signs in with its source profile' '[[ $(login_run "" "login-x staging-x" "staging-x=login-x" staging-x) == "0|login --profile login-x|staging-x" ]]'
expect 'no argument and a role AWS_PROFILE signs in with its source profile' '[[ $(login_run staging-x "login-x staging-x" "staging-x=login-x") == "0|login --profile login-x|staging-x" ]]'
expect 'a source_profile cycle ends and still signs in' '[[ $(login_run "" "a b" "a=b b=a" a) == "0|login --profile "[ab]"|a" ]]'

# A closed window sends SIGHUP. No alive file means the shell ended on the signal, not at the end of its input.
hup_home=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
mkdir -m 700 $hup_home/.aws $hup_home/zdot
cat > $hup_home/zdot/.zshrc <<EOF
aws() { : }
asp() { : }
source $plugin
aws-login login-x
print -r -- "\$AWS_LOGIN_CACHE_DIRECTORY" > $hup_home/cache-dir
EOF
printf '%s\n' 'kill -HUP $$' "touch $hup_home/alive" | HOME=$hup_home ZDOTDIR=$hup_home/zdot zsh -i >/dev/null 2>&1
hup_cache_dir=$(<$hup_home/cache-dir)
expect 'the owner shell deletes the cache dir on SIGHUP' '[[ ! -e $hup_home/alive && -n $hup_cache_dir && ! -d $hup_cache_dir ]]'

# aws-exec runs one command with keys from a profile. The keys stay in a subshell.
# The variables that the tests read. Each run starts without them, so the terminal that runs the suite cannot change a result.
aws_env='AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_CREDENTIAL_EXPIRATION AWS_PROFILE AWS_DEFAULT_PROFILE AWS_EB_PROFILE AWS_REGION AWS_DEFAULT_REGION'
typeset -A got

# Runs aws-exec in a new shell and fills $got. Before the call, the shell has AWS_PROFILE, AWS_DEFAULT_PROFILE,
# AWS_EB_PROFILE, and AWS_SECURITY_TOKEN set.
# $1 = the aws-exec options, $2 = the command (default: a shell that writes the variables it has),
# $3 = more setup for the shell before the call.
# The fake aws: profile broken fails the export. Profile garbled prints an export that fails when loaded.
# Profile bare exports no session token and has no region.
# Any other profile exports key-, secret-, and token-<profile> and has the region region-of-<profile>.
# $got has status, export-call, region-call, and stderr, and child.<VAR> and parent.<VAR> for each variable
# of $aws_env. The parent values are from after the call. <unset> means that the variable was not set.
exec_run() {
  local h; h=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
  cat > $h/dump.zsh <<EOF
dump() {
  local v
  for v in $aws_env; do print -r -- "\${1}.\$v=\${(P)v-<unset>}"; done
}
EOF
  cat > $h/child.zsh <<EOF
source $h/dump.zsh
dump child > $h/child-vars
EOF
  cat > $h/run.zsh <<EOF
unset $aws_env
aws() {
  case "\$2" in
    export-credentials)
      print -r -- "\$*" > $h/export-call
      [[ \$4 == broken ]] && return 1
      [[ \$4 == garbled ]] && { print -r -- false; return }
      print -r -- "export AWS_ACCESS_KEY_ID=key-\$4"
      print -r -- "export AWS_SECRET_ACCESS_KEY=secret-\$4"
      [[ \$4 == bare ]] || print -r -- "export AWS_SESSION_TOKEN=token-\$4" ;;
    get)
      print -r -- "\$*" > $h/region-call
      [[ \$5 == bare ]] && return 1
      print -r -- "region-of-\$5" ;;
  esac
}
source $plugin
source $h/dump.zsh
export AWS_PROFILE=pinned AWS_DEFAULT_PROFILE=pinned AWS_EB_PROFILE=pinned AWS_SECURITY_TOKEN=old-security
$3
aws-exec $1 ${2:-zsh -f $h/child.zsh}
print \$? > $h/status
dump parent > $h/parent-vars
EOF
  zsh -f $h/run.zsh 2> $h/stderr
  got=()
  local line f
  for f in child-vars parent-vars; do
    for line in ${(f)"$(cat $h/$f 2>/dev/null)"}; do got[${line%%=*}]=${line#*=}; done
  done
  got[status]=$(<$h/status)
  got[export-call]=$(cat $h/export-call 2>/dev/null)
  got[region-call]=$(cat $h/region-call 2>/dev/null)
  got[stderr]=$(<$h/stderr)
  rm -rf $h
}

exec_run "-p login-y"
expect 'aws-exec returns 0 when the command succeeds' '[[ $got[status] == 0 ]]'
expect 'aws-exec -p gets the keys of the profile you name' '[[ $got[export-call] == "configure export-credentials --profile login-y --format env" ]]'
expect 'the command sees the access key' '[[ $got[child.AWS_ACCESS_KEY_ID] == key-login-y ]]'
expect 'the command sees the secret key' '[[ $got[child.AWS_SECRET_ACCESS_KEY] == secret-login-y ]]'
expect 'the command sees the session token' '[[ $got[child.AWS_SESSION_TOKEN] == token-login-y ]]'
expect 'aws-exec -p reads the region of the profile you name' '[[ $got[region-call] == "configure get region --profile login-y" ]]'
expect 'the command sees AWS_REGION from the profile' '[[ $got[child.AWS_REGION] == region-of-login-y ]]'
expect 'the command sees AWS_DEFAULT_REGION from the profile' '[[ $got[child.AWS_DEFAULT_REGION] == region-of-login-y ]]'
expect 'the command sees no profile variable' '[[ $got[child.AWS_PROFILE]$got[child.AWS_DEFAULT_PROFILE]$got[child.AWS_EB_PROFILE] == "<unset><unset><unset>" ]]'
expect 'the terminal has no key or token after the call' '[[ $got[parent.AWS_ACCESS_KEY_ID]$got[parent.AWS_SECRET_ACCESS_KEY]$got[parent.AWS_SESSION_TOKEN] == "<unset><unset><unset>" ]]'
expect 'the terminal has no region after the call' '[[ $got[parent.AWS_REGION]$got[parent.AWS_DEFAULT_REGION] == "<unset><unset>" ]]'
expect 'the terminal keeps its profile after the call' '[[ $got[parent.AWS_PROFILE] == pinned ]]'

exec_run ""
expect 'aws-exec uses the default profile and ignores AWS_PROFILE' '[[ $got[export-call] == "configure export-credentials --profile default --format env" ]]'

exec_run "-p broken"
expect 'aws-exec returns the status of the failed export' '[[ $got[status] == 1 ]]'
expect 'aws-exec runs nothing when the export fails' '[[ -z $got[child.AWS_ACCESS_KEY_ID] ]]'

exec_run "-p garbled"
expect 'aws-exec returns the status of an export that does not load' '[[ $got[status] == 1 ]]'
expect 'aws-exec runs nothing when the export does not load' '[[ -z $got[child.AWS_ACCESS_KEY_ID] ]]'

exec_run "-p login-y" "" "export AWS_REGION=parent-region AWS_DEFAULT_REGION=parent-default-region"
expect 'a region in the terminal wins over the profile region' '[[ $got[child.AWS_REGION] == parent-region ]]'
expect 'a default region in the terminal wins over the profile region' '[[ $got[child.AWS_DEFAULT_REGION] == parent-default-region ]]'

exec_run "" "zsh -fc 'exit 7'"
expect 'aws-exec returns the status of the command' '[[ $got[status] == 7 ]]'

# The profile bare has no session token and no region. The terminal has old keys that must not reach the command.
exec_run "-p bare" "" "export AWS_ACCESS_KEY_ID=old-key AWS_SESSION_TOKEN=old-token AWS_CREDENTIAL_EXPIRATION=old-expiry"
expect 'the command sees the new access key, not the old one' '[[ $got[child.AWS_ACCESS_KEY_ID] == key-bare ]]'
expect 'the command sees no old session token' '[[ $got[child.AWS_SESSION_TOKEN] == "<unset>" ]]'
expect 'the command sees no old credential expiration' '[[ $got[child.AWS_CREDENTIAL_EXPIRATION] == "<unset>" ]]'
expect 'the command sees no AWS_SECURITY_TOKEN' '[[ $got[child.AWS_SECURITY_TOKEN] == "<unset>" ]]'
expect 'the command sees no region when the profile has none' '[[ $got[child.AWS_REGION] == "<unset>" ]]'
expect 'the terminal keeps its own session token' '[[ $got[parent.AWS_SESSION_TOKEN] == old-token ]]'

# The first condition shows that the trace is on. The second is the point: no key reaches stderr.
exec_run "-p login-y" "" "setopt xtrace"
expect 'aws-exec keeps the keys out of xtrace' '[[ $got[stderr] == *aws-exec* && $got[stderr] != *secret-* ]]'

# $1 = the aws-exec options, with no command. Prints: status|whether aws ran.
exec_usage() {
  local h; h=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
  zsh -f -c "aws() { touch $h/aws-call }; source $plugin; aws-exec $1 2>/dev/null; print \$? > $h/status" 2>/dev/null
  print -r -- "$(<$h/status)|$([[ -e $h/aws-call ]] && print aws ran || print no aws)"
  rm -rf $h
}
expect 'aws-exec without a command fails and calls no aws' '[[ $(exec_usage "") == "1|no aws" ]]'
expect 'aws-exec -p without a command fails and calls no aws' '[[ $(exec_usage "-p login-y") == "1|no aws" ]]'

# Aliases are not expanded inside a function, so aws-exec expands an alias for the command itself.
expect 'aws-exec runs an alias for the command' '[[ $(zsh -f -c "aws() { print -r -- AWS_ACCESS_KEY_ID=k }; source $plugin; alias say=\"print -r -- got\"; aws-exec say it") == "got it" ]]'

# aws-login -r writes keys of the read-only profiles to files. Each run uses the fake home $ro_home.
# There, aws is a script on PATH, so that it is a real process with arguments and an environment.
# $ro_home/calls gets one line for each aws and asp call. The fake sign-in puts an admin session into the cache dir,
# then runs $ro_home/on-login. The keys of role-x after the first sign-in are key-role-x-1, secret-role-x-1, and token-role-x-1.
# AssumeRole fails without the admin session, and for role-broken. For role-short, its answer has no session token.
terminal_env="$aws_env AWS_PROFILE_REGION AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_LOGIN_CACHE_DIRECTORY AWS_LOGIN_CACHE_OWNER_PID"
ro_homes=()
new_ro_home() {
  ro_home=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
  ro_homes+=($ro_home)
  mkdir -m 700 $ro_home/.aws $ro_home/bin
  touch $ro_home/calls
  cat > $ro_home/.aws/config <<'EOF'
[default]
region = region-default

[profile login-x]
region = region-login

[profile claude-x]
role_arn = role-x
source_profile = login-x
region = region-x
duration_seconds = 43200

[profile claude-y]
role_arn = role-y
source_profile = login-x
region = region-y

[profile claude-z]
role_arn = role-z
source_profile = login-z
region = region-z

[profile claude-broken]
role_arn = role-broken
source_profile = login-x
region = region-broken

[profile claude-short]
role_arn = role-short
source_profile = login-x
region = region-short

[profile no-role]
source_profile = login-x
region = region-z

[profile no-source]
role_arn = role-z
region = region-z

[profile staging-x]
role_arn = role-staging
source_profile = login-x

[profile claude-chained]
role_arn = role-chained
source_profile = staging-x
region = region-chained
EOF
  cat > $ro_home/bin/aws <<'EOF'
#!/bin/sh
calls=${0%/bin/aws}/calls
printf '%s\n' "aws $*" >> "$calls"
config=${AWS_CONFIG_FILE:-$HOME/.aws/config}
# $1 = file, $2 = section, $3 = key
ini() { awk -v s="[$2]" -v k="$3" '/^\[/ { on = $0 == s } on && $1 == k { print $3; found = 1 } END { exit !found }' "$1"; }
case "$1 $2" in
  "configure list-profiles") sed -n 's/^\[\(profile \)*\(.*\)\]$/\2/p' "$config" ;;
  "configure get")
    section="profile $5"; [ "$5" = default ] && section=default
    ini "$config" "$section" "$3" ;;
  "configure export-credentials")
    credentials=${AWS_SHARED_CREDENTIALS_FILE:-$HOME/.aws/credentials}
    key=$(ini "$credentials" "$4" aws_access_key_id) || exit 253
    echo "export AWS_ACCESS_KEY_ID=$key" ;;
  "login --profile")
    echo admin > "$AWS_LOGIN_CACHE_DIRECTORY/session" || exit
    [ ! -e "$HOME/on-login" ] || . "$HOME/on-login" ;;
  "sts assume-role")
    [ -e "$AWS_LOGIN_CACHE_DIRECTORY/session" ] || exit 255
    while [ $# -gt 0 ]; do
      case "$1" in --profile) profile=$2 ;; --role-arn) role=$2 ;; esac
      shift
    done
    grep -qxF "[profile $profile]" "$config" || exit 255
    # The AWS CLI caches the keys of a role that it assumes for a profile.
    if ini "$config" "profile $profile" role_arn > /dev/null; then
      mkdir -p "$HOME/.aws/cli/cache"
      echo admin > "$HOME/.aws/cli/cache/$profile.json"
      echo "cache $profile" >> "$calls"
    fi
    [ "$role" != role-broken ] || exit 254
    [ "$role" != role-short ] || { printf 'key\tsecret\n'; exit; }
    id=$role-$(grep -c '^aws login' "$calls")
    printf 'key-%s\tsecret-%s\ttoken-%s\n' "$id" "$id" "$id" ;;
esac
EOF
  chmod +x $ro_home/bin/aws
  cat > $ro_home/terminal.zsh <<EOF
AWS_LOGIN_READONLY_PROFILES="claude-x claude-y"
asp() {
  emulate -L zsh
  print -r -- "asp \$1 \$AWS_CONFIG_FILE \$AWS_SHARED_CREDENTIALS_FILE" >> $ro_home/calls
  grep -qxF -e "[profile \$1]" -e "[\$1]" \${AWS_CONFIG_FILE:-$ro_home/.aws/config} || return
  export AWS_PROFILE=\$1 AWS_DEFAULT_PROFILE=\$1 AWS_EB_PROFILE=\$1 AWS_PROFILE_REGION=from-asp
}
source $plugin
EOF
}

# Waits up to 10 seconds until the condition $1 holds.
wait_until() {
  repeat 100; do eval "$1" && return; sleep 0.1; done
  return 1
}

# Runs the commands $1 in a new terminal of $ro_home. zsh -c runs no exit hook when its last command is external.
terminal() {
  HOME=$ro_home PATH=$ro_home/bin:$PATH zsh -f -c "unset $terminal_env; source $ro_home/terminal.zsh; $1"
}

# $1 = AWS_LOGIN_READONLY_PROFILES, $2 = arguments after -r, $3 = more setup. Prints: status|stdout|stderr|sign-ins.
ro_refusal() {
  new_ro_home
  terminal "$3; AWS_LOGIN_READONLY_PROFILES='$1'; aws-login -r $2" > $ro_home/stdout 2> $ro_home/stderr
  print -r -- "$?|$(<$ro_home/stdout)|$(<$ro_home/stderr)|$(grep -c '^aws login' $ro_home/calls)"
  rm -rf $ro_home
}
expect '-r with an empty list prints a usage line and opens no browser' '[[ $(ro_refusal "" "") == "1||usage: aws-login -r"*"|0" ]]'
expect '-r with an unset list prints a usage line and opens no browser' '[[ $(ro_refusal "'"'; unset AWS_LOGIN_READONLY_PROFILES; : '"'" "") == "1||usage: aws-login -r"*"|0" ]]'
expect '-r with a profile argument prints a usage line and opens no browser' '[[ $(ro_refusal "claude-x" login-x) == "1||usage: aws-login -r"*"|0" ]]'
expect '-r names a profile that does not exist and opens no browser' '[[ $(ro_refusal "claude-x nope" "") == "1||"*nope*"|0" ]]'
expect '-r names a login profile in the list and opens no browser' '[[ $(ro_refusal "claude-x login-x" "") == "1||"*login-x*"|0" ]]'
expect '-r names a profile without a role_arn and opens no browser' '[[ $(ro_refusal "claude-x no-role" "") == "1||"*no-role*"|0" ]]'
expect '-r names a profile without a source_profile and opens no browser' '[[ $(ro_refusal "claude-x no-source" "") == "1||"*no-source*"|0" ]]'
expect '-r names a profile without a region and opens no browser' '[[ $(ro_refusal "claude-x staging-x" "") == "1||"*staging-x*"|0" ]]'
# aws-exec without -p would run with the keys of a read-only profile default.
expect '-r names a role profile default and opens no browser' '[[ $(ro_refusal default "" "print -l \"[default]\" \"role_arn = role-x\" \"source_profile = login-x\" \"region = region-x\" > \$HOME/.aws/config") == "1||"*default*"|0" ]]'

# $1 = number of the sign-in that the keys come from.
credentials_of_run() {
  print -r -- "[claude-x]
aws_access_key_id = key-role-x-$1
aws_secret_access_key = secret-role-x-$1
aws_session_token = token-role-x-$1
[claude-y]
aws_access_key_id = key-role-y-$1
aws_secret_access_key = secret-role-y-$1
aws_session_token = token-role-y-$1"
}
config_of_run='[profile claude-x]
region = region-x
[profile claude-y]
region = region-y'
admin_dirs() { print -l $ro_home/.aws/aws-login.*(N) }

new_ro_home
mkdir -m 755 $ro_home/.aws/claude
print old > $ro_home/.aws/claude/credentials
print old > $ro_home/.aws/claude/config
# A reader that opened the old file still sees the old content only if the run replaced the file as a whole.
ln $ro_home/.aws/claude/credentials $ro_home/old-credentials
ln $ro_home/.aws/claude/config $ro_home/old-config
print -r -- 'echo "$AWS_LOGIN_CACHE_DIRECTORY" > "$HOME/sign-in-dir"' > $ro_home/on-login
# The exit hook would hide an admin session that -r left, so the checks for one look before the shell exits.
terminal "umask 022; aws-login -r && print -l $ro_home/.aws/aws-login.*(N) > $ro_home/dirs-after-r"
expect '-r returns 0 on success' '[[ $? == 0 ]]'
expect '-r signs in with a session directory under ~/.aws' '[[ $(<$ro_home/sign-in-dir) == $ro_home/.aws/aws-login.* ]]'
expect '-r signs in once, with the login profile of the read-only profiles' '[[ $(grep "^aws login" $ro_home/calls) == "aws login --profile login-x" ]]'
expect '-r replaces the credentials file with the keys of each read-only profile' '[[ $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) ]]'
expect '-r replaces the config file with the region of each read-only profile' '[[ $(<$ro_home/.aws/claude/config) == $config_of_run ]]'
expect '-r asks for the duration_seconds of the profile' '[[ $(grep "role-arn role-x" $ro_home/calls) == *"--duration-seconds 43200"* ]]'
expect '-r asks for no duration when the profile has none' '[[ $(grep "role-arn role-y" $ro_home/calls) == *role-y* && $(grep "role-arn role-y" $ro_home/calls) != *duration* ]]'
expect '-r sets mode 700 on the directory and mode 600 on both files' '[[ $(cd $ro_home/.aws && ls -ld claude claude/* | cut -c1-10 | tr "\n" " ") == "drwx------ -rw------- -rw------- " ]]'
expect 'a reader of the old files sees no change' '[[ $(<$ro_home/old-credentials)$(<$ro_home/old-config) == oldold ]]'
expect 'the admin session of -r is gone after success' '[[ -e $ro_home/dirs-after-r && -z $(<$ro_home/dirs-after-r) ]]'
terminal 'aws-login -r'
expect 'a second -r run writes new keys' '[[ $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 2) ]]'

terminal 'AWS_LOGIN_READONLY_PROFILES="claude-x claude-x"; aws-login -r'
expect '-r writes one section for a profile that the list names twice' '[[ $(grep "^\[" $ro_home/.aws/claude/credentials) == "[claude-x]" ]]'

new_ro_home
terminal 'AWS_LOGIN_READONLY_PROFILES="claude-x claude-z"; aws-login -r'
expect '-r signs in with the login profile of the first read-only profile, not of a later one' '[[ $(grep "^aws login" $ro_home/calls) == "aws login --profile login-x" ]]'

# claude-chained has a role profile between it and the login profile.
new_ro_home
terminal 'AWS_LOGIN_READONLY_PROFILES=claude-chained; aws-login -r && print -l $HOME/.aws/**/staging-x.json(ND) > $HOME/cached-after-success'
expect '-r signs in with the end of the source_profile chain' '[[ $? == 0 && $(grep "^aws login" $ro_home/calls) == "aws login --profile login-x" && $(<$ro_home/.aws/claude/credentials) == "[claude-chained]"*key-role-chained-1* ]]'
terminal 'AWS_LOGIN_READONLY_PROFILES="claude-chained claude-broken"; aws-login -r || print -l $HOME/.aws/**/staging-x.json(ND) > $HOME/cached-after-failure'
expect 'the keys of a role in the middle of the chain are gone after success and after a failure' '[[ $(grep "^cache" $ro_home/calls) == "cache staging-x
cache staging-x" && -e $ro_home/cached-after-success && -e $ro_home/cached-after-failure && -z $(<$ro_home/cached-after-success)$(<$ro_home/cached-after-failure) ]]'

# A failed run after a good one. $1 = the list, $2 = the on-login script. Prints: failed|kept files|admin sessions.
ro_failure() {
  new_ro_home
  terminal 'aws-login -r'
  print -r -- "$2" > $ro_home/on-login
  terminal "AWS_LOGIN_READONLY_PROFILES='$1'; aws-login -r && print -n worked || print -n failed
    print -l $ro_home/.aws/aws-login.*(N) > $ro_home/dirs-after-r"
  [[ $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) && $(<$ro_home/.aws/claude/config) == $config_of_run ]] && print -n "|kept"
  print "|$(<$ro_home/dirs-after-r)"
  rm -rf $ro_home
}
expect 'a failed sign-in keeps both files and leaves no admin session' '[[ $(ro_failure "claude-x claude-y" "exit 1") == "failed|kept|" ]]'
expect 'one failed AssumeRole keeps both files and leaves no admin session' '[[ $(ro_failure "claude-x claude-broken" "") == "failed|kept|" ]]'
expect 'an AssumeRole answer without a key keeps both files and leaves no admin session' '[[ $(ro_failure "claude-x claude-short" "") == "failed|kept|" ]]'

# What -r does to the variables of the terminal. A dump has one line for each variable of $terminal_env.
dump_env="for v in $terminal_env; do print -r -- \"\$v=\${(P)v-<unset>}\"; done"
# $1 = commands. Dumps the variables after them to $ro_home/dump.
terminal_dump() { terminal "$1; { $dump_env } > $ro_home/dump" }
old_keys='export AWS_ACCESS_KEY_ID=old AWS_SECRET_ACCESS_KEY=old AWS_SESSION_TOKEN=old AWS_SECURITY_TOKEN=old AWS_CREDENTIAL_EXPIRATION=old'
readonly_dump() {
  print -r -- "AWS_ACCESS_KEY_ID=<unset>
AWS_SECRET_ACCESS_KEY=<unset>
AWS_SESSION_TOKEN=<unset>
AWS_SECURITY_TOKEN=<unset>
AWS_CREDENTIAL_EXPIRATION=<unset>
AWS_PROFILE=claude-x
AWS_DEFAULT_PROFILE=claude-x
AWS_EB_PROFILE=claude-x
AWS_REGION=<unset>
AWS_DEFAULT_REGION=<unset>
AWS_PROFILE_REGION=from-asp
AWS_CONFIG_FILE=$ro_home/.aws/claude/config
AWS_SHARED_CREDENTIALS_FILE=$ro_home/.aws/claude/credentials
AWS_LOGIN_CACHE_DIRECTORY=<unset>
AWS_LOGIN_CACHE_OWNER_PID=<unset>"
}

new_ro_home
terminal_dump "$old_keys; aws-login -r"
expect 'the terminal has the two files, the first read-only profile, no key, and no admin session' '[[ $(<$ro_home/dump) == $(readonly_dump) ]]'
expect 'asp gets the first read-only profile and sees the two files' '[[ $(grep "^asp" $ro_home/calls) == "asp claude-x $ro_home/.aws/claude/config $ro_home/.aws/claude/credentials" ]]'
expect 'both files stay when the shell exits' '[[ $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) && $(<$ro_home/.aws/claude/config) == $config_of_run ]]'

new_ro_home
terminal_dump "aws-login login-x; aws-login -r; print -l $ro_home/.aws/aws-login.*(N) > $ro_home/dirs-after-r"
expect 'an earlier admin session of this shell is gone after -r' '[[ $(<$ro_home/dump) == $(readonly_dump) && -z $(<$ro_home/dirs-after-r) ]]'

new_ro_home
terminal "aws-login login-x
  zsh -f -c 'source $ro_home/terminal.zsh; aws-login -r; $dump_env' > $ro_home/dump
  [[ -e \$AWS_LOGIN_CACHE_DIRECTORY/session ]] && touch $ro_home/kept"
expect 'an admin session of a parent shell stays, and the child shell leaves it' '[[ -e $ro_home/kept && $(<$ro_home/dump) == $(readonly_dump) ]]'

# A forked subshell has the same $$ as its parent.
new_ro_home
terminal "aws-login login-x
  (aws-login -r; $dump_env) > $ro_home/dump
  [[ -e \$AWS_LOGIN_CACHE_DIRECTORY/session ]] && touch $ro_home/kept"
expect 'an admin session of a parent shell stays, and the subshell leaves it' '[[ -e $ro_home/kept && $(<$ro_home/dump) == $(readonly_dump) ]]'

new_ro_home
terminal "(aws-login login-x; aws-login -r; $dump_env) > $ro_home/dump"
expect 'an earlier admin session of this subshell is gone after -r' '[[ $(<$ro_home/dump) == $(readonly_dump) && -z $(admin_dirs) ]]'

new_ro_home
terminal_dump "aws-login -r; aws-login -r"
expect '-r works again in the same terminal' '[[ $(<$ro_home/dump) == $(readonly_dump) && $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 2) ]]'

# The options of the terminal do not change the result. claude-y has no duration_seconds, and the terminal has no session.
for option in err_return err_exit no_unset ksh_arrays; do
  new_ro_home
  terminal_dump "setopt $option; aws-login -r" 2> $ro_home/stderr
  expect "-r works with $option" '[[ $(<$ro_home/dump) == $(readonly_dump) && $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) && -z $(<$ro_home/stderr) ]]'
done
# Without braces, a subscript is plain text with ksh_arrays, so the owner of a session would differ between the options.
new_ro_home
terminal_dump "setopt ksh_arrays; aws-login login-x; aws-login -r; print -l $ro_home/.aws/aws-login.*(N) > $ro_home/dirs-after-r"
expect 'an earlier admin session that this shell made with ksh_arrays is gone after -r' '[[ $(<$ro_home/dump) == $(readonly_dump) && -z $(<$ro_home/dirs-after-r) ]]'
new_ro_home
terminal 'aws-login login-x; setopt ksh_arrays'
expect 'the owner shell deletes the cache dir when it exits with ksh_arrays' '[[ $(grep -c "^aws login" $ro_home/calls) == 1 && -z $(admin_dirs) ]]'
expect '-r with an unset list prints the usage line with no_unset' '[[ $(ro_refusal "'"'; unset AWS_LOGIN_READONLY_PROFILES; : '"'" "" "setopt no_unset") == "1||usage: aws-login -r"*"|0" ]]'
new_ro_home
terminal 'aws-login login-x; setopt no_unset; aws-login; aws-login default' 2> $ro_home/stderr
expect 'aws-login without -r works with no_unset in a terminal with a session' '[[ $(grep "^aws login" $ro_home/calls) == "aws login --profile login-x
aws login --profile login-x
aws login --profile default" && -z $(<$ro_home/stderr) ]]'
terminal 'setopt no_unset' 2> $ro_home/stderr
expect 'a shell without a session exits with no error with no_unset' '[[ $? == 0 && -z $(<$ro_home/stderr) ]]'

# $1 = commands before aws-login, $2 = its arguments. Prints the last sign-in, the last asp call, and the variables,
# without the parts that differ in each terminal.
login_after() {
  new_ro_home
  terminal_dump "$1; aws-login $2"
  grep '^aws login' $ro_home/calls | tail -1
  grep '^asp' $ro_home/calls | tail -1
  sed -e "s|$ro_home||" -e 's/\(aws-login\.\).*/\1/' -e 's/\(OWNER_PID=\)[0-9]*$/\1/' $ro_home/dump
  rm -rf $ro_home
}
expect 'a bare aws-login after -r signs in with default' '[[ $(login_after "aws-login -r" "") == "aws login --profile default
asp default "* ]]'
expect 'a bare aws-login after -r does the same as in a new terminal' '[[ $(login_after "aws-login -r" "") == $(login_after : "") ]]'
expect 'aws-login with a profile after -r does the same as in a new terminal' '[[ $(login_after "aws-login -r" login-x) == $(login_after : login-x) ]]'
expect 'aws-login keeps the config file that the user set' '[[ $(login_after "export AWS_CONFIG_FILE=\$HOME/.aws/config" login-x) == *"AWS_CONFIG_FILE=/.aws/config"* ]]'
expect 'a failed sign-in after -r leaves the read-only profile' '[[ $(login_after "aws-login -r; echo exit 1 > \$HOME/on-login" login-x) == *"AWS_PROFILE=<unset>"*"AWS_PROFILE_REGION=<unset>"* ]]'

new_ro_home
terminal "aws-login -r
  aws-exec touch $ro_home/exec-ran; print \$? > $ro_home/exec-status
  aws-exec -p claude-x env > $ro_home/exec-env" 2>/dev/null
expect 'aws-exec without -p fails after -r' '[[ $(<$ro_home/exec-status) != 0 && ! -e $ro_home/exec-ran ]]'
expect 'aws-exec -p runs the command with the read-only keys after -r' '[[ $(grep "^AWS_ACCESS_KEY_ID=" $ro_home/exec-env) == AWS_ACCESS_KEY_ID=key-role-x-1 ]]'

# The Bash tool of Claude Code copies the functions of the terminal, except each name with exactly one leading underscore.
# It loads no module.
zsh -f -c "source $plugin; functions \${(k)functions:#_[^_]*}" > $home/copied-functions
plugin=$home/copied-functions new_ro_home
terminal "aws-login staging-x
  (aws-login -r); [[ -e \$AWS_LOGIN_CACHE_DIRECTORY/session ]] && touch $ro_home/kept
  aws-login -r; { $dump_env } > $ro_home/dump
  export AWS_SESSION_TOKEN=old; aws-exec -p claude-x env > $ro_home/exec-env" 2> $ro_home/stderr
expect 'aws-login signs in with the end of the chain in the Bash tool' '[[ $(grep "^aws login" $ro_home/calls | head -1) == "aws login --profile login-x" ]]'
expect 'an admin session of a parent shell stays in the Bash tool' '[[ -e $ro_home/kept ]]'
expect 'aws-login -r works in the Bash tool' '[[ $(<$ro_home/dump) == $(readonly_dump) && $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 3) && -z $(admin_dirs) ]]'
expect 'aws-exec passes no old session token in the Bash tool' '[[ $(grep -E "^AWS_(ACCESS_KEY_ID|SESSION_TOKEN)=" $ro_home/exec-env) == AWS_ACCESS_KEY_ID=key-role-x-3 ]]'
expect 'no function is missing in the Bash tool' '[[ -z $(<$ro_home/stderr) ]]'

# Ctrl-C and a closed window end each process of the job, so the subshell that called aws-login -r cannot clean up.
# $1 = the signal. Prints the sign-ins and the admin sessions that are left.
signal_in_subshell() {
  new_ro_home
  print -r -- "kill -$1 \$(cat \$HOME/subshell) \$PPID; exit 1" > $ro_home/on-login
  terminal "(print \$sysparams[pid] > $ro_home/subshell; aws-login -r); :" 2>/dev/null
  wait_until '[[ -z $(admin_dirs) ]]'
  print "$(grep -c "^aws login" $ro_home/calls)|$(admin_dirs)"
  rm -rf $ro_home
}
expect 'Ctrl-C in a subshell leaves no admin session' '[[ $(signal_in_subshell INT) == "1|" ]]'
expect 'SIGHUP in a subshell leaves no admin session' '[[ $(signal_in_subshell HUP) == "1|" ]]'

# $1 = the list, $2 = the on-login script. The terminal has an earlier admin session and exported keys.
ro_failure_env() {
  new_ro_home
  terminal "$old_keys; aws-login login-x; { $dump_env } > $ro_home/before
    print -r -- '$2' > $ro_home/on-login
    AWS_LOGIN_READONLY_PROFILES='$1'; aws-login -r
    { $dump_env } > $ro_home/after
    [[ -e \$AWS_LOGIN_CACHE_DIRECTORY/session ]] && print -n 'session kept|'"
  [[ $(<$ro_home/before) == *AWS_PROFILE=login-x* && $(<$ro_home/before) == $(<$ro_home/after) ]] && print same env
  rm -rf $ro_home
}
expect 'a failed sign-in does not change the terminal' '[[ $(ro_failure_env "claude-x claude-y" "exit 1") == "session kept|same env" ]]'
expect 'one failed AssumeRole does not change the terminal' '[[ $(ro_failure_env "claude-x claude-broken" "") == "session kept|same env" ]]'

# rm cannot delete the directory that $ro_home/undeletable names. The terminal has an earlier admin session.
# $1 = commands before -r, $2 = the on-login script. Prints the result, and the admin sessions after rm works again and the shell exits.
new_ro_home_with_rm() {
  new_ro_home
  cat > $ro_home/bin/rm <<'EOF'
#!/bin/sh
[ ! -e "$HOME/undeletable" ] || [ "$2" != "$(cat "$HOME/undeletable")" ] || exit 1
exec /bin/rm "$@"
EOF
  chmod +x $ro_home/bin/rm
}
failed_deletion() {
  new_ro_home_with_rm
  terminal "aws-login login-x; $1; { $dump_env } > $ro_home/before
    print -r -- '$2' > $ro_home/on-login
    aws-login -r && print -n worked || print -n failed
    { $dump_env } > $ro_home/after
    rm $ro_home/undeletable; :"
  [[ $(<$ro_home/before) == *AWS_PROFILE=login-x* && $(<$ro_home/before) == $(<$ro_home/after) ]] && print -n '|same env'
  print "|$(admin_dirs)"
  rm -rf $ro_home
}
expect '-r fails when it cannot delete its admin session' '[[ $(failed_deletion : "echo \$AWS_LOGIN_CACHE_DIRECTORY > \$HOME/undeletable") == "failed|same env|" ]]'
expect '-r fails when it cannot delete the earlier admin session' '[[ $(failed_deletion "print -r -- \$AWS_LOGIN_CACHE_DIRECTORY > \$HOME/undeletable" "") == "failed|same env|" ]]'

# The first -r cannot delete its admin session. $1 = commands before the second -r.
# Prints the result of the second -r, the sign-ins, and the admin sessions after rm works again and the shell exits.
retry_after_failed_deletion() {
  new_ro_home_with_rm
  print -r -- 'echo $AWS_LOGIN_CACHE_DIRECTORY > $HOME/undeletable' > $ro_home/on-login
  terminal "aws-login -r; rm $ro_home/on-login; $1
    aws-login -r && print -n worked || print -n failed
    rm -f $ro_home/undeletable; :" 2>/dev/null
  print "|$(grep -c '^aws login' $ro_home/calls)|$(admin_dirs)"
  rm -rf $ro_home
}
expect 'a second -r deletes the admin session that the first one could not delete' '[[ $(retry_after_failed_deletion "rm \$HOME/undeletable") == "worked|2|" ]]'
expect 'a second -r opens no browser while the admin session of the first one cannot be deleted' '[[ $(retry_after_failed_deletion :) == "failed|1|" ]]'

# Runs the lines from stdin in an interactive shell of $ro_home. Returns when the shell and all its children ended.
interactive() {
  { print -r -- "unset $terminal_env; source $ro_home/terminal.zsh; print \$\$ > $ro_home/pid"; cat } |
    HOME=$ro_home PATH=$ro_home/bin:$PATH zsh -f -i 2>&1 | cat > /dev/null
}

# Ctrl-C reaches the sign-in and the subshell around it, not the interactive shell. The shell drops the input that it
# has read, so the next line repeats until the shell runs it.
new_ro_home
cat > $ro_home/on-login <<'EOF'
touch "$HOME/interrupted"
kill -INT $PPID $$
EOF
after_ctrl_c="{ $dump_env } > $ro_home/after; print -l $ro_home/.aws/aws-login.*(N) > $ro_home/dirs-after-ctrl-c"
{
  print -r -- "{ $dump_env } > $ro_home/before; aws-login -r"
  wait_until '[[ -e $ro_home/interrupted ]]'
  wait_until 'print -r -- $after_ctrl_c; [[ -e $ro_home/dirs-after-ctrl-c ]]'
} | interactive
expect 'the admin session of -r is gone after Ctrl-C' '[[ -e $ro_home/dirs-after-ctrl-c && -z $(<$ro_home/dirs-after-ctrl-c) ]]'
expect 'Ctrl-C does not change the terminal and writes no keys' '[[ -s $ro_home/after && $(<$ro_home/after) == $(<$ro_home/before) && ! -e $ro_home/.aws/claude/credentials ]]'

# The window closes while the sign-in is open, and the sign-in ends after the shell. A sign-in makes a missing cache dir.
new_ro_home
cat > $ro_home/on-hup <<'EOF'
shell=$(cat "$HOME/pid")
kill -HUP $shell
tries=0
while kill -0 $shell && [ $tries -lt 100 ]; do sleep 0.1; tries=$((tries + 1)); done
ls -d "$HOME"/.aws/aws-login.* > "$HOME/dirs-after-hup"
mkdir -p "$AWS_LOGIN_CACHE_DIRECTORY"
echo admin > "$AWS_LOGIN_CACHE_DIRECTORY/session"
EOF
print -r -- "aws-login login-x
mv $ro_home/on-hup $ro_home/on-login
aws-login -r
touch $ro_home/alive" | interactive
expect 'SIGHUP during the sign-in deletes each admin session of the shell' '[[ ! -e $ro_home/alive && -e $ro_home/dirs-after-hup && -z $(<$ro_home/dirs-after-hup) ]]'
expect 'a sign-in that ends after the shell leaves no admin session' '[[ $(grep -c "^aws login" $ro_home/calls) == 2 && -z $(admin_dirs) ]]'

new_ro_home
print -r -- "aws-login -r
kill -HUP \$\$
touch $ro_home/alive" | interactive
expect 'both files stay on SIGHUP' '[[ ! -e $ro_home/alive && $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) && $(<$ro_home/.aws/claude/config) == $config_of_run ]]'

# Where a key could leak: the arguments and the environment of each process, the output, the trace, and the terminal.
# Each tool that could handle the files records its arguments, its environment, and the modes of the files it gets.
new_ro_home
mkdir $ro_home/seen
cat > $ro_home/bin/recorder <<'EOF'
#!/bin/sh
printf '%s\n' "${0##*/} $*" >> "$HOME/seen/args"
/usr/bin/env >> "$HOME/seen/env"
[ "${0##*/}" != mv ] || ls -l "$2" >> "$HOME/moved"
PATH=/usr/bin:/bin exec "${0##*/}" "$@"
EOF
chmod +x $ro_home/bin/recorder
for tool in awk cat chmod cp env install mkdir mktemp mv rm sed tee; do ln -s recorder $ro_home/bin/$tool; done
terminal "umask 022; setopt xtrace all_export; aws-login -r > $ro_home/seen/stdout 2> $ro_home/seen/stderr
  unsetopt xtrace; typeset -x > $ro_home/seen/terminal-env" 2>/dev/null
cp $ro_home/calls $ro_home/seen/
expect 'the run with the recorder works and has a trace' '[[ $(<$ro_home/.aws/claude/credentials) == $(credentials_of_run 1) && $(<$ro_home/seen/stderr) == *aws-login* && $(<$ro_home/seen/args) == *mv* ]]'
expect 'no key is in an argument, an environment, the output, or the trace' '[[ -z $(grep -lE "(key|secret|token)-role" $ro_home/seen/*) ]]'
expect 'both files have mode 600 before the move, with no chmod on them' '[[ $(cut -c1-10 $ro_home/moved | tr "\n" " ") == "-rw------- -rw------- " && $(grep ^chmod $ro_home/seen/args) == "chmod 700 $ro_home/.aws/claude" ]]'

rm -rf $home $no_aws_home $hup_home $ro_homes
exit $failed
