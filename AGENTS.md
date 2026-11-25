# Agent instructions

## Changelog

The changelog is built from `Changelog:` trailers on commits. Nobody edits a
changelog file by hand. overhead's `cliff.toml` renders the trailers between
version tags into the release notes.

**When.** Add a trailer when a user of this project would notice the change:
new or removed API, a changed default or behaviour, a bug they could hit, a
bumped toolchain or SDK version they get. `feat`, `fix`, `perf` and breaking
(`!`) commits must have one. If such a commit is invisible to users (a fix
to tests or CI, say), write `Changelog: skip`. Other types (`chore`, `docs`,
`refactor`, `test`, `ci`, `build`, `style`) add one only when users notice,
for example a `chore` that bumps the default SDK.

**What to write.** One line saying what is different for the user, not how it
was done and not why.

- Name the user-facing thing (rule, attribute, flag, command), in backticks.
- Present tense. Capital letter or backtick first, no trailing period, at most
  100 characters.
- Say nothing about internals, file names, root causes, investigations or
  history. The commit body is where the how and why go.
- One change per line. A commit that makes two user-visible changes gets two
  trailers. A change that took five commits gets one trailer, on the commit
  that makes it usable.

```
Changelog: `flutter_ios_extension` builds iOS app extensions
Changelog: `flutter_bazel run` finds devices that answer mDNS slowly
Changelog: Default Dart SDK is 3.13.4
Changelog: Removed `flutter_app.foo`; use `bar`
```

Not these:

```
Changelog: Fixed a race in the mDNS retry loop by waiting out the window   # how
Changelog: Refactored asset bundling so hot restart works                   # how
Changelog: Because users hit X, we now Y                                    # why
```

**Where.** The trailer goes near the end of the message with the other
trailers, each entry on one line of its own. Every line starting `Changelog:` is
an entry wherever it sits, and anything may follow it, an attribution paragraph
included. Mark breaking changes with `!` in the subject (`feat(ios)!: ...`), not
a `BREAKING CHANGE:` footer, which git does not treat as a trailer.

**Checks.** `bazel run @overhead//changelog:check` checks the commit subject
and the trailers of a message file (`-- <file>`), the commits of a range
(`-- --range <revs>`) or those a push added (`-- --push <before> <after>`).
It runs as the `commit-msg` hook, and in CI on every push
where the repo has CI. To install the hook, `uv tool install prek`, then
`prek install -f` (without `-f`, prek keeps an existing hook and runs both).
The hook runs the check from `.bazel_env/bin`. Set that up in each checkout,
and again after a `bazel clean` or a bump of overhead's pin, with
`bazel run @overhead//:bazel_env`; a hook
failing with "No such file or directory" means it is missing.
`bazel run @overhead//changelog` prints the unreleased notes so you can see how
they read.

## Tooling

This is a Dart family of projects. Write repo tooling in Dart, as a
`dart_binary` run with `bazel run`. Do not add shell scripts or wrapper
scripts. When a rule can call a tool directly (multitool's `workspace_root`
with `args`, say), use it rather than a script that only forwards arguments.
Shell is acceptable only where an outside interface requires it, such as the
`release_prep.sh` the bazel-contrib release workflow calls; keep it to the
lines that interface needs.

Tooling these repositories share lives in overhead, a module in rules_dart's
`overhead/` that each takes as a dev dependency: the commit policy, release
notes, the tool pins, the lock checks. Its release workflows are rules_dart's
`.github/workflows/overhead-*.yaml`. Change any of it there, not in a copy.
What only one repository needs stays in that repository.

## Public repository

This repository is public: it names only itself and the public projects it
depends on or serves, never private ones, and a comment that came from a
downstream report describes the behaviour, not who reported it.

## Verification

Work is done when you have seen it work, not when it builds. `bazel test`
and `build_test` passing is necessary and not sufficient. Before calling a
change done:

1. Run `bazel test //...` in the root and in every e2e workspace the change
   reaches.
2. Run the web rendering checks of the e2e suite ([docs/TESTING.md](docs/TESTING.md) § 5).
3. For web changes, read the output files (`bazel-bin/*/index.html` and the
   like) and confirm what they contain.
4. For macOS changes, run the runtime test, in `e2e/apps`:
   `bazel test --config=machine //macos_example:verify_macos_app_test --strategy=TestRunner=standalone`.
5. For Linux and Windows changes, run the VM-based visual checks where you can.
6. For changes to the dev tool's reload path (`tools/dev_tool/lib/run_command.dart`,
   `vm_service_client.dart`, `hot_reload/**`, `session.dart`), check both hot
   reload and hot restart by hand against `e2e/apps/macos_example` through
   `flutter_bazel`, as docs/TESTING.md's "Hot reload / hot restart (manual)"
   describes.

docs/TESTING.md's "Quick reference: what to test when" says which of these a
change needs.

Never run `bazel clean`: when Bazel seems to be the problem, the mistake is in
what was asked of it. A failing test is investigated and fixed, whether or not
your change caused it.

Platform rules follow the two-tier pattern: a convenience macro (tier 1) over
composable rules (tier 2).
