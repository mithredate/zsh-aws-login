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

# aws-exec runs one command with keys from a profile. The keys and the unset profile stay in a subshell.
# $1 = the aws-exec options. Prints: status|aws call|what the command saw|key and profile in the shell after.
exec_run() {
  local h; h=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
  cat > $h/run.zsh <<EOF
aws() {
  print -r -- "\$*" > $h/aws-call
  [[ \$4 == broken ]] && return 1
  print -r -- "export AWS_ACCESS_KEY_ID=key-\$4"
}
source $plugin
export AWS_PROFILE=pinned AWS_DEFAULT_PROFILE=pinned
aws-exec $1 zsh -fc 'print -r -- "\$AWS_ACCESS_KEY_ID \${AWS_PROFILE-unset} \${AWS_DEFAULT_PROFILE-unset}" > $h/seen'
print \$? > $h/status
print -r -- "\${AWS_ACCESS_KEY_ID-unset} \$AWS_PROFILE" > $h/after
EOF
  zsh -f $h/run.zsh 2>/dev/null
  print -r -- "$(<$h/status)|$(cat $h/aws-call 2>/dev/null)|$(cat $h/seen 2>/dev/null)|$(<$h/after)"
  rm -rf $h
}
expect 'aws-exec uses the default profile' '[[ $(exec_run "") == "0|configure export-credentials --profile default --format env|key-default unset unset|unset pinned" ]]'
expect 'aws-exec -p uses the profile you name' '[[ $(exec_run "-p login-y") == "0|configure export-credentials --profile login-y --format env|key-login-y unset unset|unset pinned" ]]'
expect 'aws-exec runs nothing when the export fails' '[[ $(exec_run "-p broken") == "1|configure export-credentials --profile broken --format env||unset pinned" ]]'

usage_home=$(mktemp -d "${TMPDIR:-/tmp}/aws-login-test.XXXXXX") || exit 1
zsh -f -c "aws() { touch $usage_home/aws-call }; source $plugin; aws-exec 2>/dev/null; print \$? > $usage_home/status" 2>/dev/null
expect 'aws-exec without a command fails and calls no aws' '[[ $(<$usage_home/status) == 1 && ! -e $usage_home/aws-call ]]'

rm -rf $home $no_aws_home $hup_home $usage_home
exit $failed
