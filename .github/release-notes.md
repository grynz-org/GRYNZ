<!-- 0.8.0-alpha -->
GRYNZ has been rebuilt. It used to compile single files. Now it also builds, runs, tests and looks after whole projects, with the tools they already use.

## Install

Download the file for your computer below, unpack it, and put `grynz` in a folder on your PATH. It is one small program that needs nothing else to start.

| Computer | File ends with |
| --- | --- |
| Windows, most PCs | `x86_64-windows.zip` |
| Windows on ARM | `aarch64-windows.zip` |
| Mac with Apple silicon | `aarch64-macos.tar.gz` |
| Mac with Intel | `x86_64-macos.tar.gz` |
| Linux, x64 | `x86_64-linux.tar.gz` |
| Linux on ARM | `aarch64-linux.tar.gz` |

The programs are not signed yet. If macOS refuses to open it, run `xattr -d com.apple.quarantine grynz` once. Windows may show a SmartScreen warning.

## New

- **Projects:** `build`, `run`, `test`, `deps`, `lint`, `fix`, `fmt` and `clean` for Cargo, Go, Node.js, Python, Zig, CMake, Maven, Gradle, Mix, Rebar3, .NET, Composer, Bundler, Make and just. `grynz` on its own shows what each would run.
- **Single files in 15 languages.** C#, PHP and Ruby are new, and `run` now compiles and starts a program in one go.
- **Repositories with several projects:** `--all` works through them in the right order, `--changed` picks only what your changes affect, and builds can be cached.
- **`grynz setup`** installs the toolchains and dependencies a cloned repository asks for.
- **`grynz new`** starts a project in 16 languages.
- **`--target`** builds for Windows, macOS or Linux from any of the three. Rust programs for macOS still need a Mac.
- **`grynz watch`, `grynz doctor`** and shell completions.
- **`grynz upgrade`** will fetch later releases. Versions up to 0.7.0 do not have it, so download this one yourself.

## Changed

- `build` no longer turns Python and JavaScript into programs with Nuitka and pkg. It runs them with Python and Node.js instead.
- There is no separate installer any more.
- Java programs are started by file, as in `grynz run Main.java`, not by class name with `--out`.
- The licence is now Apache-2.0.

## Known limits

- Installing toolchains has been tried on Windows and Linux, but not yet on a Mac.
- The ARM versions for Windows and Linux, and the one for Intel Macs, are built but have not been tried on such computers.
- On Alpine and other systems with musl, only some toolchains can be installed. GRYNZ says which.

`SHA256SUMS` lists the checksums of all files.
