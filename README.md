# zsh-aws-login

`aws-login` is an oh-my-zsh plugin. Its `aws-login` command starts an AWS session that only the current terminal and its child processes can use.

## Why

By default, `aws login` keeps the temporary credentials and the refresh token in one fixed directory. Every terminal and every process of your user can then use them. `aws-login` gives each terminal a new directory in `~/.aws`. When the shell that ran `aws-login` exits, the plugin deletes the directory. The plugin also deletes it when you close the terminal window, because the window sends `SIGHUP` to the shell.

A sandbox that hides `~/.aws` also hides the session. An example is the Claude Code sandbox with `~/.aws` in `sandbox.credentials.files`.

## Install

1. Clone the repo into the custom plugins directory of oh-my-zsh:

   ```sh
   git clone https://github.com/mithredate/zsh-aws-login "${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/plugins/aws-login"
   ```

2. Add `aws-login` after `aws` in `plugins=(...)` in `~/.zshrc`. The plugin uses `asp` and the profile completion from the `aws` plugin.
3. Open a new terminal.

Every new shell runs the plugin. Do not put the clone in a directory that an agent or a sandboxed command can write.

To update, run `git pull` in the plugin directory.

## Configure ~/.aws/config

Make one login profile for each account. `aws login` writes `login_session` into the profile that you sign in with. Do not write it by hand.

```ini
[profile login-x]
region = eu-central-1

[profile login-y]
region = eu-central-1

[profile staging-x]
role_arn = arn:aws:iam::<account>:role/<role>
source_profile = login-x
region = eu-central-1
```

## Use

```sh
aws-login login-x    # Sign in with login-x, then run `asp login-x`.
aws-login login-y    # Sign in with login-y in the same terminal.
aws-login staging-x  # Sign in with the profile that staging-x chains to by source_profile, then run `asp staging-x`.
aws-login            # Sign in with $AWS_PROFILE. If it is empty, use the default profile.
```

Without an argument, `AWS_PROFILE`, and a `default` profile, `aws-login` fails and starts nothing.

A second `aws-login` in the same terminal, or in a child shell, uses the same directory. Sessions for different accounts can share it: the AWS CLI names each token file with a hash of the session ARN.

### Tools that cannot read a login session

Some tools use an AWS SDK that is older than `aws login`. An example is an older Terraform AWS provider, which fails with `no valid credential sources`. Run such a tool with `aws-exec`:

```sh
aws-exec terraform plan                # Run one command with keys from the default profile.
aws-exec -p login-y terraform plan     # Run one command with keys from login-y.
```

`aws-exec` gets fresh keys with `aws configure export-credentials`. In a subshell, it unsets the keys and tokens that the terminal already has, exports the fresh keys, unsets `AWS_PROFILE`, `AWS_DEFAULT_PROFILE`, and `AWS_EB_PROFILE`, and runs the command. A set profile can take the place of the exported keys in some tools. The terminal keeps no keys.

Without `-p`, `aws-exec` uses the profile `default` and ignores `AWS_PROFILE`. It sets `AWS_REGION` and `AWS_DEFAULT_REGION` from the profile when the terminal has none.

Tab completion works after `-p` (profiles) and for the command and its own arguments, for example `aws-exec terraform pl<TAB>`.

## Limits

- The AWS CLI keeps the keys of each role in `~/.aws/cli/cache` as plain JSON. Any process that can read the file can use the keys until they expire.
- If the owner shell gets `SIGKILL`, the directory stays.
- Keys from a login profile can have as little as 5 minutes left when `aws-exec` gets them, because the AWS CLI refreshes them only in their last 5 minutes. For a Terraform apply, run `aws-exec terraform plan -out=tfplan`, then `aws-exec terraform apply tfplan`, so that no prompt waits for you while the keys run out.
- A tool that names a profile in its own configuration, such as `profile` in a Terraform provider block, reads that profile and not the exported keys.

## Test

```sh
zsh test.zsh
```
