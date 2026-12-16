# termdown

## Every change must build and work on both supported Macs

This is a hard rule for every change, not a release-time check. TermDown has to build from source with Homebrew and run on both of these:

- **Apple silicon with the newest Swift** (Swift 6.4 today, Swift Build as the default build system, Homebrew 7).
- **Intel with Swift 6.2** (Swift 6.2.3 today). Homebrew no longer builds bottles for Intel, so the formula always builds from source there.

Before merging a pull request:

1. `swift build -c release` and `swift test` pass with the newest Swift.
2. `swift build -c release` passes with Swift 6.2 on Intel.
3. If the change touches the formula or `scripts/release.sh`, `brew upgrade termdown` (or `brew install`) works on both.

Code that only one compiler accepts is the usual break. Swift 6.4 infers types that Swift 6.2 cannot, for example a local variable that has the same name as a method its own initializer calls (`let ring = item.flatMap { ring(for: $0) }`). When in doubt, write the type and use `self.`.

The formula builds with `--build-system native`: Swift Build runs clang with a cleaned environment that Homebrew's compiler shims refuse. Keep that flag in `scripts/release.sh`, which writes the formula.
