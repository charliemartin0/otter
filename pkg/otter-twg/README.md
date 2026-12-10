# otter-twg

Atlassian's Teamwork Graph CLI, `twg`, as the executable Atlassian publishes.

```console
$ twg --version
1.5.0
```

TWG CLI is Atlassian's own CLI for Jira, Confluence, Bitbucket, Jira Service
Management and the Teamwork Graph. An agent drives it the same way a person
does, so both roles install it next to `gh` and `aws`: a machine an agent works
on can reach the tracker without anyone hand-building a tool for it.

## Nothing is compiled

The AUR's `jira-cli` is a Go source build, and the ISO does not compile what it
can download. `jira-cli-bin` exists, but `twg` is Atlassian's own CLI, it covers
Jira and Confluence and Bitbucket, and it is what Charlie named as better.

Atlassian publishes one self-contained executable per platform under a
versioned name, with a checksum file beside it:

```
https://teamwork-graph.atlassian.com/cli/twg-linux-x64-v1.5.0
sha256  e3e2c8df…           (SHA256SUMS-v1.5.0 says the same)
```

The PKGBUILD downloads that file, checks the hash and installs it. `build()` is
empty on purpose. Two checks keep it that way:

- `tests/run.sh`, through makepkg's `check()` on every build, fails if the
  package declares a compiler or a build command, if the source binary's hash is
  not the pinned one, or if the binary does not answer `1.5.0`.
- `scripts/tests/binary-packages.sh`, run by every ISO build after the repo is
  built, extracts `usr/bin/twg` from the package and compares it byte for byte
  with the pinned release, so a rebuild cannot hide behind a similar version
  string.

`!strip` and `!debug` are load-bearing: the executable is a runtime with its
payload appended, and stripping rewrites the sections that payload lives in.

## No credentials

The package ships no token, no config file and no login. Signing in is the
person's own step, on their own machine:

```console
$ twg login     # OAuth in a browser, the person's account, the person's consent
$ twg setup     # agent skills, optional
$ twg doctor    # what this machine can and cannot reach right now
```

Neither the installer nor the first boot runs any of them, and nothing here
writes `TWG_*` variables into a shell profile.

## Upgrades and the CPU baseline

Upgrades come from the package (`otter-update`), not from `twg upgrade`: the
CLI would replace a file pacman owns. Moving upstream means a new `pkgver`, a
new hash from Atlassian's `SHA256SUMS-v<version>`, and a rebuild of the ISO.

Atlassian's x86_64 build assumes a Haswell-class CPU (AVX2), which is what
Otter's own x86_64-v3 baseline provides. A pre-2013 CPU is not a target this
distro supports; there, `twg` would fault when run, not when installed.

## License

Apache-2.0, from `atlassian/twg-cli`, shipped at
`/usr/share/licenses/otter-twg/LICENSE` and pinned by commit so the text under
the package cannot drift.
