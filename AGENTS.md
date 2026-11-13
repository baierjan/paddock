# AGENTS.md: Paddock

Paddock builds hardened, krun/microVM-backed Podman sandboxes for AI coding CLIs.
The entire project is Bash + Containerfiles: no package manager, no build system, no CI.

## Commands

```bash
./test_paddock.sh    # lint + tests; the only verification step
./paddock.sh build   # unconditionally (re)build the image; extra args go to `podman build` (e.g. --no-cache)
./paddock.sh run     # build if needed, then launch
podman container runlabel run paddock:latest   # equivalent, needs no checkout
```

The image always builds/runs as tag `paddock:latest` regardless of which Containerfile backs it.
See "The Containerfile is personally overridable" below.

`test_paddock.sh` is offline: it shims `podman` via a generated `mock_bin/` on `PATH` and asserts
the exact logged command lines. It does **not** need podman/krun installed. Keep it that way: new
tests must go through the mock, never a real container runtime.

**Lint gate:** the suite runs `shellcheck` over every `*.sh` in the repo (`mock_*` excluded) *before*
the functional tests and aborts on any finding: all shell here must stay shellcheck-clean, warnings
included. New scripts are picked up automatically. If `shellcheck` is absent the suite prints
`SKIP: ... LINT GATE NOT ENFORCED` and continues, so a green run on a host without it proves less
than it appears; `ShellCheck` ships in the image, so running inside a paddock sandbox always
enforces the gate.

### Test-suite gotchas

- On failure (`set -e`) cleanup is skipped and `mock_bin/` and `mock_home/` are left in the repo
  root; they are placed relative to `BASH_SOURCE`, not the CWD, so they land there wherever you
  invoke the suite from. `.gitignore` covers both, but delete them before `git add` regardless.
- Each test states its own preconditions via `MOCK_IMAGES` (space-separated tags that "exist") and
  `MOCK_IMAGE_LABEL` (the image's baked-in `run` label; defaults to the current, up-to-date one, so
  the staleness check stays inert; set it, typically to `""`, to simulate a stale/labelless image).
  There is no shared mock state and no ordering between tests; keep it that way rather than
  reintroducing appended handlers.
- `reset_log()` clears the mock log at the start of every test, so cross-test contamination isn't
  the concern `assert_last_log` guards against. Tests 2-4 use it because a build can legitimately
  precede the final action within a *single* test (e.g. Test 3 rebuilds a stale image before
  launching it). Exact-match on the tail line proves the launch happened **last**, not merely that
  it happened somewhere in that test's log.
- Tests 7-10 read the run label off the logged `podman build ... --label run=...` command line
  (`tail -n 1` of the mock log right after a `build`), not off a file: `run_label()` bakes it in
  via `podman build`, it is never written to the Containerfile. `$${}HOME`/`$${}PWD` inside it are
  asserted in that exact, unreparsed spelling (matched verbatim): that is what `run_label()`
  actually hands to `--label`, and it is real podman's own reparse, not this mock, that turns it
  into literal `$HOME`/`$PWD` for `podman container runlabel` to expand later. See "The run label
  lives in paddock.sh" for why that specific spelling, and not a plain or `\$`-escaped
  `$HOME`/`$PWD`, is required.
- The mock answers `image inspect` with `${MOCK_IMAGE_LABEL-${BAKED_LABEL}}`: `BAKED_LABEL` is
  `LABEL` (the raw `run_label()` output test constant) with its `$${}` boxing collapsed to a single
  `$`, mirroring podman's own `--label` reparse (see "The run label lives in paddock.sh"), so it's
  what a real `image inspect` would actually show. Test 3 sets `MOCK_IMAGE_LABEL=""` to force the
  rebuild path in `run`; Test 2 asserts the opposite (no spurious rebuild) with the default.
- Test 6 creates and removes a real `Containerfile` under the mock `HOME`'s
  `.local/share/paddock/` to exercise the override described in "The Containerfile is personally
  overridable" below. Since `HOME` is redirected to `mock_home/` for the whole suite (see above),
  it never touches a real `~/.local/share/paddock/`; a failure mid-test leaves it under
  `mock_home/`, which is deleted along with it.
- Tests 11 and 12 both move/mutate the real shipped `profile/Containerfile` (not a mock copy). A
  `restore_containerfile` `trap ... EXIT` restores it on every exit path, including a failing
  assertion under `set -e`; without it, a failure mid-test would leave the working tree without
  a Containerfile.
- Test 24b runs the entrypoint with `PADDOCK_NESTED=1` against the same stubs as Test 24 (plus
  `chown`/`install`/`chmod`) and asserts the tmpfs mount, the runtime dir, and the exact `setpriv`
  capability flags; it also asserts the default path mounts no storage tmpfs. Test 27b covers
  `run -n` argv, `PADDOCK_CTR_SIZE` validation, and that `build` bakes no nesting env.
- Tests 14-23 exercise `-w`, symlink safety, and command execution via direct `podman run`.
  Because Tests 7-10 overwrite the mock's `BAKED_LABEL` with scratch build labels, `BAKED_LABEL`
  is re-initialized before Test 14 so subsequent `run` tests don't see a spurious label mismatch.
  The mock podman records flattened command lines into `MOCK_LOG` and delimited argv tokens into
  `MOCK_ARGV_LOG` (`<arg1><arg2>...`); Tests 14, 19, 20, and 21 assert exact argv boundaries using
  `assert_argv` to guarantee flag arguments and paths with spaces do not get merged or split.

## The run label lives in paddock.sh

`sandbox_flags()` in `paddock.sh` is the **sole** definition of every mount, annotation and security
flag, not the Containerfile. `build()` passes it to `podman build --label run=...` at build time,
so it still ends up baked into the image. When launched without arguments, `paddock.sh run` delegates
to `podman container runlabel run paddock:latest`. When launched with `-w` or a custom command,
`paddock.sh run` parses options with `getopts` (supporting `-w <folder>`, `-n`, `-p`, `-P <publish>`, `-h`,
and `--` before commands starting with a hyphen), validates that `-w` stays within the workspace
using `cd -P` and physical prefix matching, and executes `podman run` directly using the same
`sandbox_flags()`, ensuring arguments and folder paths are passed cleanly as argv without being
mangled by `runlabel`'s string-splitting.

**A literal, still-unexpanded `$HOME`/`$PWD` cannot be spelled as `$HOME`/`$PWD` or `\$HOME`/`\$PWD`
in this value: it must be `$${}HOME`/`$${}PWD`.** `podman build --label run=...` re-injects the
value as a *synthesized* `LABEL "run"="..."` instruction and reparses it through Dockerfile's own
environment-variable substitution (`imagebuildah/executor.go` builds the instruction text via Go's
`%q`; `imagebuilder`'s own `shell_parser.go`, not the `moby/buildkit` shell package used elsewhere
in this codebase, then reparses it), the same mechanism that expands `${ARG}`/`${ENV}` references
elsewhere in a Containerfile:

- A bare `$HOME`/`$PWD` resolves against the *build's* environment instead of surviving to
  `podman container runlabel`: `$PWD` came back empty (`os.Environ()` on the build host rarely has
  it, matching podman's own `containers_runlabel.go` comment: "it appears PWD is not in the os env
  list"), while `$HOME` silently baked in the *builder's* home directory, permanently, which only
  looked correct because the same user built and ran the image.
- `\$HOME` does not survive either: `%q` unconditionally doubles a literal backslash (`\` → `\\`),
  and `imagebuilder`'s reparse only removes one level of that doubling (`\\` → `\`), leaving a bare,
  unescaped `$PWD` right behind it: the same failure as above, just introduced through escaping
  that looks like it should have worked.
- `$${}HOME` does survive, because of how `imagebuilder`'s parser (`shellWord.processDollar()`)
  reads a bare `$` one character at a time: the first `$` is immediately followed by a second `$`,
  which isn't a valid identifier character, so `processName()` returns empty and that first `$` is
  emitted as a literal `$`. The second `$` then sees `{` next, parses `${}` as an *empty* variable
  name, and resolves it to `""` via a plain, always-succeeds lookup. The trailing `HOME` was never
  part of either token; it's ordinary text with no leading `$`, so it passes through untouched.
  Concatenated, `$` + `""` + `HOME` reads back out as the literal text `$HOME`. `%q` doesn't touch
  any of this either, since none of `$`, `{`, `}` need escaping in a Go string literal.

The label moved out of the Containerfile specifically because a static `LABEL` instruction cannot
read host state at build time: `run_label()` resolves `PADDOCK_RAM_MIB` / `PADDOCK_CPUS` /
`PADDOCK_PIDS_LIMIT` / `PADDOCK_TMP_SIZE` (env vars, defaulting to today's values) and, if
`XDG_DATA_HOME` is set, an XDG-aware home path, none of which a Containerfile can express.

**An `XDG_DATA_HOME` that is itself `$HOME`-relative keeps the portable `$HOME` token.** Setting
`XDG_DATA_HOME` doesn't automatically mean giving up portability: `run_label()` checks whether
its value is `$HOME` itself or `$HOME` plus a fixed suffix (the common case, e.g. the XDG default
of `$HOME/.local/share`, and anything else `$HOME`-relative) and, if so, bakes in only that suffix
next to the still-literal `$${}HOME` token, exactly as if `XDG_DATA_HOME` had never been set. Only
an `XDG_DATA_HOME` pointing somewhere genuinely unrelated to `$HOME` (e.g. `/mnt/xdg-data`) loses
portability, since there is then no `$HOME`-relative form left to express.

Consequences worth knowing:

- **The limits are baked into the image**, so an out-of-date image would apply out-of-date limits.
  `ensure_image()` guards the `PADDOCK_*`/`XDG_DATA_HOME` part of this: `paddock.sh run` reads the
  image's already-baked `run` label back (`podman image inspect --format
  '{{index .Config.Labels "run"}}'`) and rebuilds if it no longer matches what `run_label()` would
  produce right now. This deliberately does **not** use the image's own `Created` time: a fully
  cache-hit `podman build` reuses the existing image ID and never bumps it, so a mtime-based
  staleness check could go stale once and then never self-heal, rebuilding on every single `run`
  forever. Comparing the label instead is idempotent: once rebuilt, the freshly baked label matches
  `run_label()` again and `run` stops rebuilding.
- **This does NOT cover a Containerfile/entrypoint.sh edit that leaves `run_label()`'s output
  unchanged** (e.g. a version bump in the Containerfile). There is deliberately no automatic
  detection for that any more: `build` and `rebuild` used to be two separate commands (conditional
  vs. unconditional); they are now just one (`build`, always unconditional), and picking up a
  Containerfile-only change is an explicit `./paddock.sh build`. A bare `podman container runlabel`
  never builds anything either way, mtime-based or not.
- **The mock cannot see the flags.** Since podman resolves the label internally, `test_paddock.sh`
  only observes `podman container runlabel run <tag>`. Test 7 therefore asserts the required
  controls textually against the `podman build --label run=...` argument on the logged command line
  (`--cap-drop ALL`, `--read-only`, `no-new-privileges`, `--user ai`, `--userns keep-id`, `noexec`
  on `/tmp`, `--network pasta`, `--runtime krun`, the presence of `--pids-limit` / `krun.ram_mib` /
  `krun.cpus`). Test 8 that the four `PADDOCK_*` env vars actually change those values, Test 9
  that a `$HOME`-relative `XDG_DATA_HOME` keeps the `$${}HOME` spelling and only bakes in the
  suffix, Test 10 that a non-`$HOME`-relative one bakes in a fully resolved path instead. Add new
  security flags to Test 7's list.
- **`build` forwards its args to `podman build`**, placed after `--label` and before the context
  dir. They never enter `run_label()`, so the staleness check is unaffected; `ensure_image()`'s
  implicit builds pass none. Test 28.
- `README.md` describes the flags **by name, with no numeric values**. Do not re-add concrete limits.

`runlabel` expands only `$HOME`, `$PWD`, `$IMAGE`, `$NAME` and `$OPT1..3` (the last three via hidden
`--opt1..3` flags); everything else silently becomes `""`. The man page's VARIABLES section omits
`HOME` and the `OPT`s; trust `pkg/domain/infra/abi/containers_runlabel.go` over the docs. Two
consequences: the label cannot express anything derived (no `basename`, no string ops), which is
exactly why `XDG_DATA_HOME` has to be resolved in bash at build time rather than left as a token for
podman to expand later (it is not on that substitution list and would silently become `""`); and
because podman does `os.Expand` then `shlex.Split`, **a `$PWD` or `$HOME` containing a space breaks
the argv** (it fails loudly as image-not-found, not silently).

The baked-in label deliberately omits `--name` so concurrent launches from different directories get
unique auto-generated names. A path cannot go there anyway: podman's `NameRegex` is
`^[a-zA-Z0-9][a-zA-Z0-9_.-]*$`, which rejects `$PWD` for its slashes.

**Port publishing is per-invocation, never in the label.** `-P SPEC` appends `--publish SPEC`
verbatim (safe: direct `podman run` passes it as one argv token, unlike the shlex-split label);
`-p` is shorthand for `--publish 127.0.0.1:4096:4096`. Both go through `sandbox_flags()`'s
optional trailing args, passed only by the direct call, so `run_label()` (and its staleness check)
stays unchanged; either option forces the direct path. Verified on a real host: plain `--publish`
with `--network pasta` and `krun.use_passt=1` reaches the guest (krun's own passt sits behind
podman's pasta). The entrypoint's `/tmp` remount needs a real `--tmpfs /tmp` mount, so
hand-written `podman run` lines must include it. Tests 25-27.
opencode 2's shared service takes hostname/port/cors/password/env from
`~/.config/opencode/service.json`, written by `opencode service set`; the `server` block in
`opencode.json` is ignored. The home bind mount masks that file, so the image cannot ship it;
`docs/setup.md` tells users to set it in their own home. Standalone `opencode serve` ignores it and
takes `--hostname`/`--port`. The distro build has no web UI and disables runtime npm installs
(plugins need `OPENCODE_ALLOW_NPM_INSTALL=1` in the service env).

## Nested podman (`run -n`)

`run -n` appends `--env PADDOCK_NESTED=1 --env PADDOCK_CTR_SIZE=<size>` to the direct `podman run`
path, so like `-p`/`-P` it forces that path, is combinable with them, and leaves `run_label()` and
its staleness check unchanged; bare `run` and `runlabel` never enable nesting. `PADDOCK_CTR_SIZE`
is a host env var (default `8g`) validated like `PADDOCK_TMP_SIZE` (integer, optional `k`/`m`/`g`).
It is not baked into the label. Tests 24b and 27b.

The root-only branch of `profile/entrypoint.sh` acts on `PADDOCK_NESTED=1` only: it mounts a tmpfs
(`size=PADDOCK_CTR_SIZE`) at `/var/lib/paddock/containers` owned by `ai`, creates
`/run/user/<uid>` (mode 700) on a fresh tmpfs over `/run` (the podman-provided `/run` is virtiofs,
where even guest root cannot create directories; the entrypoint recreates the empty
`/run/.containerenv` marker) and exports `XDG_RUNTIME_DIR`, makes
`/dev/net/tun` mode 666, and calls `setpriv` with
`--inh-caps=+setuid,+setgid --ambient-caps=+setuid,+setgid
--bounding-set=-all,+setuid,+setgid --nnp` instead of `-all` for both. The default path is
unchanged. The stock `newuidmap`/`newgidmap` carry no setuid bit, so the ambient capabilities are
what lets multi-uid user namespaces work under `--nnp`. The cost: every `ai` process holds
`CAP_SETUID` and `CAP_SETGID` and nothing else, a weaker posture, hence opt-in.

- **Storage is tmpfs.** The home and `/tmp` are virtiofs, and overlayfs cannot use virtiofs as
  upperdir (measured). The `vfs` driver on the home was rejected: slow, multi-uid `chown` fails,
  concurrent sandboxes share one home while storage locks are not coherent across VMs, and it
  clutters the home git repo. The tmpfs counts against guest RAM and holds ephemeral images that
  are pulled again every run, so size `PADDOCK_CTR_SIZE` together with `PADDOCK_RAM_MIB`.
- **Image side.** Containerfile layer 4 installs `crun`, `podman` and `python3-podman-compose`,
  creates `/var/lib/paddock/containers`, and copies `profile/containers.conf` and
  `profile/storage.conf` to `/etc/containers/{containers,storage}.conf.d/paddock.conf`:
  cgroups disabled, netavark `firewall_driver = "none"`, `crun`, and native overlay on
  `rootless_storage_path` (a `[storage]` key, not `[storage.options]`).
  These files are inert without `-n`. Podman caches an "overlay unsupported" probe in the runroot
  (`/run/user/<uid>/containers`); it is fresh on every launch because `/run` is a new tmpfs, so
  `fuse-overlayfs` (a podman dependency, but `/dev/fuse` is unreadable to `ai`) is not picked.
- **Limits.** The guest kernel is monolithic with no netfilter, so netavark's nftables driver
  fails ("nft ... Operation not supported") and `firewall_driver = "none"` is required
  (`NETAVARK_FW` in the environment is not honored by podman here; the containers.conf key is).
  Bridge networks, aardvark DNS, outbound traffic and `--publish` then work, with no
  inter-network isolation. cgroups are disabled, so `--memory`/`--cpus` are ignored. Nothing
  needing netfilter or kernel modules works (kind, minikube, docker-in-docker). No `docker`
  binary or socket service is provided.
- **Verified by hand in a `run -n` guest** (not by the suite, which only asserts argv, entrypoint
  commands and `setpriv` flags through stubs): alpine and postgres (uid 70) run on native overlay,
  and a two-service compose project resolves services by name over the default bridge network.
- **The packaged install must ship `profile/containers.conf` and `profile/storage.conf`** next to
  `profile/Containerfile` (`paddock.spec`), as the image build copies them.

## The Containerfile is personally overridable

The image can be overridden without touching the shipped tree: `containerfile()` checks
`~/.local/share/paddock/Containerfile` first and falls back to the shipped `profile/Containerfile`
only if no override exists. It lives under `~/.local/share/paddock/`, alongside the persistent
sandbox home (`run()`'s `~/.local/share/paddock/home`), because that tree is already the project's
convention for machine-local, never-shipped state, and, unlike a path inside the repo/install
tree, it is writable regardless of whether `paddock.sh` was checked out from git or installed
system-wide (e.g. from a package, under a read-only `/usr/share/paddock`).

Regardless of which file backs it, the image tag is always `paddock:latest` (the `IMAGE` constant),
never derived from the Containerfile. This is deliberate: `podman container runlabel run
paddock:latest` and every doc reference to that tag must keep working whether or not a personal
override exists. The run label is unaffected by which Containerfile is in play either: `run_label()`
is always baked in via `--label run=...` at build time, so an override gets the exact same
paddock.sh-baked label as the shipped Containerfile, winning over anything the override's own
`LABEL run` might independently declare.

Worth knowing:

- **`ensure_image()` validates the Containerfile even when the image already exists.** The tag never
  changes, but that alone doesn't prove the Containerfile behind it (shipped or overridden) is still
  there, e.g. the override could have been deleted since the image was last built. `ensure_image()`
  checks for it unconditionally, before the "does the tag already exist" fast path, to close this.
  Test 12 pins it by temporarily moving the shipped Containerfile aside.
- **An override Containerfile still builds with the repo/install root as its context**
  (`podman build -f <containerfile> "$ROOT_DIR"`; see "Build context" under Architecture
  constraints). A `COPY` in an override resolves relative to `$ROOT_DIR`, not to the override's own
  location under `~/.local/share/paddock/`.

## The sandbox home is versioned in a bare repo

`paddock.sh init [URL]` creates `~/.local/share/paddock/home.git` (bare; cloned from `URL` if
given) with the sandbox home as its work tree; `paddock.sh git ...` is host git on it, run from
inside the home. There is no restore command: after `rm -rf home`, `paddock.sh init` recreates the
home and `paddock.sh git checkout -f` brings the tracked files back (it works with or without an
index; git cannot check out into a missing work tree) and overwrites existing ones. `run` never
restores, and `home_git()` has no side effects: it only checks that the repo and home exist and
runs git. `init` does all setup and is safe to repeat. `init URL` runs `read-tree HEAD`
because a bare clone's empty index would make the first commit delete every file. `init` re-applies
the repo config (idempotent), so a half-created or hand-made repo is repaired. A bare
`podman container runlabel` cannot restore either: run `init` and `git checkout -f` first.

- **The git dir must never be mounted into the sandbox.** A guest-writable `config` or `hooks`
  would run on the host at the next git call. Tracked work-tree files are guest-writable by design;
  review `paddock.sh git diff` before committing.
- **Untracked files are hidden** (`status.showUntrackedFiles no`) but `git add .` would stage the
  whole home; that is left to the user on purpose. A guest `.gitignore` could override any
  `info/exclude` guard anyway.
- **Secrets use a sops clean/smudge filter** (`sops-filter.sh`). `configure_home_git()` stores it,
  `attr.tree`, and the hooks in `home.git/config`, so plain `git --git-dir=… --work-tree=…` behaves
  like `paddock.sh git`. The commands hold the absolute script path in single quotes (a quote in
  the path is unsupported); only `init` writes them, so a moved checkout needs `init` again.
  `filter.sops.required=true` makes a missing or stale filter fail loudly instead of storing
  plaintext. git exports `GIT_DIR` to filters and hooks, so their `git cat-file` works.
- **`.gitattributes` and `.sops.yaml` are tracked, but read from `HEAD`**, never from the
  guest-writable home: `attr.tree=HEAD` for attributes, and the filter passes
  `sops --config <HEAD:.sops.yaml>` (empty if not committed, so encryption fails loudly instead of
  sops finding a `.sops.yaml` in the home). A guest edit takes effect only once the user commits it
  (sops follows key services named in its config, e.g. `hc_vault_transit_uri`, with the host's
  credentials). Nothing is encrypted by default; `service.json` in the docs is only an example.
- **Reading attributes from `HEAD` has two gaps, closed by config-based hooks** (`hook.<name>.*`,
  git 2.54+; older git ignores them silently, and there is deliberately no version check): a
  secret committed together with its new rule is staged unfiltered, so a `pre-commit` hook (`check`)
  rejects filtered paths whose staged blob lacks the sops MAC; and a pull writes files under the
  old `HEAD`'s attributes, so `post-merge`/`post-checkout` (`refresh`) re-checks out filtered files
  that still contain ciphertext.
- **sops output is non-deterministic**, so `clean` reuses the staged ciphertext when it decrypts
  to the same content as a fresh encryption of the input (it compares with the index, like git
  does, not with `HEAD`); otherwise git sees a modification forever. The comparison goes through
  sops on both sides because sops re-formats JSON. If the staged blob cannot be decrypted (no key)
  it emits the fresh ciphertext; an encrypt failure aborts (`required=true`), never staging stale
  or plaintext content. The `diff` textconv is JSON-only.
- Decrypted files are written with the caller's umask; the home's privacy is that of the user's
  home directory, as it was before.
- **The packaged install must ship `sops-filter.sh`** next to `paddock.sh` (`paddock.spec`).
- Tests 29-39 use real `git` (they skip without it) and a reversible fake `sops` in `mock_bin/`
  whose ciphertext differs on every call. `/dev/stdin` does not exist in every environment
  (paddock sandboxes lack it), so the fake reads stdin with plain `cat`. They never run real sops,
  so sops flag changes need a manual check.

## Architecture constraints

- **Pristine home**: `/home/ai` must stay completely empty in the image (`useradd --no-create-home`,
  manual `mkdir`). The host home bind-mount over `/home/ai` would otherwise mask baked-in files.
  Put shell config in `/etc/bash.bashrc` (starship is initialized there), never in `/home/ai`.
- **Entrypoint privilege drop**: `profile/entrypoint.sh` re-execs itself via `setpriv` when
  the guest kernel boots it as UID 0 (krun does this despite `--user ai`). No `cd` is needed
  around this: cwd is a process attribute (`fs_struct`), untouched by `exec` or by credential
  syscalls (`setuid`/`setgid`/`initgroups`), so it survives the re-exec on its own. The final
  command is routed through `bash --login -c 'exec "$@"' paddock "$@"` so login profile scripts
  (`/etc/profile`, `~/.bash_profile`) are always sourced before executing either interactive
  `bash` or an overridden command. The interactive default is therefore a non-login shell under
  that login shell: only exported variables survive from login files, so functions, aliases and
  `shopt` settings belong in `~/.bashrc`, and `logout` does not work (use `exit`). The `setpriv`
  call drops all inheritable and bounding capabilities; `PADDOCK_NESTED=1` swaps that for
  `setuid`/`setgid` (see "Nested podman").
- **Guest mount hardening**: krun mounts `--tmpfs /tmp` as a plain virtiofs share and ignores
  its options, so the same root-only branch of the entrypoint bind-remounts `/tmp`
  `noexec,nosuid,nodev` before dropping privileges. A failed remount aborts the launch
  (`set -e`) instead of starting unhardened. The rootfs needs no remount: krun enforces
  `--read-only` host-side (writes fail with EROFS even as root) while the guest's `/proc/mounts`
  still says `rw`. Test 24 covers the remount with stubs; it cannot prove the guest kernel
  accepts it. The host-side tmpfs does get `noexec,nosuid,nodev` and `size=`, but the guest sees
  it as a virtiofs submount with default flags and only the size limit carries over. libkrun
  1.19.x's init ignores the spec's tmpfs options, so this remount is the only in-guest fix today.
- **`tty` noise is silenced in `/etc/bash.bashrc`**: `aaa_base` runs `tty` for `GPG_TTY` behind a
  `test -t` that is always true, and under krun stdin is `/dev/console`, where `ttyname` fails
  (`ttyname error: Inappropriate ioctl for device`, once per sourcing). The Containerfile `sed`
  only redirects that call's stderr, and its `grep` fails the build if `aaa_base` changes the line.
- **Build context is the repo root** (`podman build -f profile/Containerfile $ROOT_DIR`);
  `profile/Containerfile` relies on this for `COPY profile/entrypoint.sh`.
- **The image is x86_64-only.** It unconditionally installs the Google Cloud CLI from the
  `cloud-sdk-el10-x86_64` repo, which publishes no other architecture. There is no build-time
  switch to opt out: assistants (`opencode` + `@google/gemini-cli`) are fixed, not selectable.
- Host prerequisites for `run`: rootless podman, the `krun` runtime, and `pasta`. `run` and the
  test suite also need GNU `realpath` (coreutils); macOS is not supported.

## Conventions

**`profile/Containerfile`:** each `zypper` layer follows `zypper --non-interactive install
--no-recommends` → `zypper clean --all && rm -rf /var/cache/zypp/* /tmp/* /var/tmp/*`. Keep package
lists alphabetized (ASCII order: `ShellCheck` sorts before lowercase names). It is a plain
Containerfile by design: do not add a DSL, config parser, or generator layer, and do not reintroduce
per-profile layering. The one deliberate exception is the run label: see "The run label lives in
paddock.sh" for why it is assembled in `paddock.sh` instead of a static `LABEL run` here.
`profile/containers.conf` and `profile/storage.conf` are plain drop-ins for the nested podman
setup; see "Nested podman".

**`paddock.sh`:** portable Bash, `set -e`, and user-facing output through the existing `info()` /
`error()` helpers (`error()` exits 1) rather than bare `echo`. Declare-and-assign separately when
the value comes from a subshell (`local x; x="$(...)"`); SC2155 is enforced.

## Docs

`GEMINI.md` is a **symlink to this file** (Gemini CLI auto-loads that filename); edit `AGENTS.md`
only. `README.md` is user-facing. Trust `paddock.sh` and the Containerfile over both.
