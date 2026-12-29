# GRYNZ

**Every language. One command.**

GRYNZ is a native command-line tool for people who work in several languages. It runs a single source file, a project, or every project in a repository with the same few commands, using each language's own tools underneath.

```sh
grynz run hello.py          # one file
grynz test                  # the project you are in: cargo, go, npm, uv, ...
grynz build --all           # every project in the repository, dependencies first
grynz setup                 # install the toolchains and dependencies a repository needs
```

It does not replace Cargo, npm or Gradle. It works out which of them applies, runs it, and gives you back its output and exit status. `--dry-run` always shows the exact commands.

> **Preview.** Commands and settings may still change between versions. `v0.7.0-alpha` and older only handle single files.

[Releases](https://github.com/grynz-org/GRYNZ/releases) · [Website source](https://github.com/grynz-org/grynz-docs) · [Report an issue](https://github.com/grynz-org/GRYNZ/issues)

## Install

Download the file for your computer from the [releases page](https://github.com/grynz-org/GRYNZ/releases), unpack it, and put `grynz` in a directory on your PATH. It is a single program of about 2 MB with nothing else to install.

| Computer | File ends with |
| --- | --- |
| Windows, most PCs | `x86_64-windows.zip` |
| Windows on ARM | `aarch64-windows.zip` |
| Mac with Apple silicon | `aarch64-macos.tar.gz` |
| Mac with Intel | `x86_64-macos.tar.gz` |
| Linux, x64 | `x86_64-linux.tar.gz` |
| Linux on ARM | `aarch64-linux.tar.gz` |

The programs are not signed yet. If macOS refuses to open it, run `xattr -d com.apple.quarantine grynz` once. Later, `grynz upgrade` fetches the newest release. You can also [build it from source](#build-from-source).

## Commands

| Command | What it does |
| --- | --- |
| `grynz` | Show what this project is and what each command would run |
| `grynz new <language> <name>` | Start a project |
| `grynz setup [dir...]` | Install the toolchains and dependencies a repository needs |
| `grynz build [file\|dir]` | Compile a source file, or build the project |
| `grynz run [file\|dir] [args]` | Run a source file or the project |
| `grynz test [dir]` | Run the project's tests |
| `grynz lint [dir]` | Look for problems with the project's linter |
| `grynz fix [dir]` | Let the project's linter repair what it can |
| `grynz fmt [dir]` | Format the code with the project's formatter; `--check` only reports |
| `grynz clean [dir]` | Delete what builds have produced |
| `grynz deps [dir]` | Install the project's dependencies |
| `grynz watch [build\|run\|test]` | Do it again whenever files change |
| `grynz doctor` | Compare the tools the repository asks for with the installed ones |
| `grynz graph` | List the repository's projects and what they depend on |
| `grynz toolchain list\|install\|remove` | Manage toolchains installed by GRYNZ |
| `grynz cache [clear]` | Show or delete the build cache |
| `grynz upgrade` | Replace GRYNZ itself with the newest release; `--check` only looks |
| `grynz completions <shell>` | Print completions for Bash, Zsh, Fish or PowerShell |

`grynz help` lists every option. Three rules cover most of it:

- With `run`, options go **before** the file or directory. Everything after it goes to the program: `grynz run --release main.rs --port 80`.
- With the other commands, everything after `--` goes to the underlying tool: `grynz test -- --nocapture`.
- The exit status is that of the program or tool that ran. GRYNZ's own errors are `1`, `2` for wrong usage and `127` for a missing tool.

## New projects

```sh
grynz new rust hello
cd hello
grynz run
```

`grynz new` on its own lists the languages. Where a language has a generator, GRYNZ runs it: `cargo new`, `zig init`, `uv init`, `dotnet new`, `mix new`, `rebar3 new` or `gradle init`. Elsewhere it writes a few files that build and run as they are. Options for the generator go after `--`, as in `grynz new rust hello -- --lib`. A directory that already has something in it is left alone.

## Single files

| Language | `build` | `run` | Uses |
| --- | --- | --- | --- |
| C, C++ | executable | compile and run | `gcc`, `g++`, or what `[tools]` names |
| Rust | executable | compile and run | `rustc` |
| Go | executable | compile and run | `go` |
| Zig | executable | compile and run | `zig` |
| Java | `.class` files | `.java`, `.class`, `.jar` | `javac`, `java` |
| Kotlin | runnable `.jar` | `.kt`, `.kts` | `kotlinc`, `java` |
| Python | – | yes | `python` |
| JavaScript | – | yes | `node` |
| TypeScript | JavaScript, type-checked | yes, without type checking | `tsc` to build; `node`, or `tsx`, `bun` or `deno` with an older Node.js, to run |
| Erlang | `.beam` | `.erl`, `.beam`; `--entry` picks the function | `erlc`, `erl` |
| Elixir | `.beam` | `.ex`, `.exs` | `elixirc`, `elixir` |
| C# | .NET program | compile and run | `dotnet`, version 10 or newer |
| PHP | – | yes | `php` |
| Ruby | – | yes | `ruby` |

`--out <dir>` chooses where `build` puts its result. `run` compiles into a temporary directory and removes it afterwards.

## Projects

GRYNZ looks for a manifest in the current directory, then in the ones above it.

| Manifest | Uses |
| --- | --- |
| `Cargo.toml` | Cargo |
| `go.mod` | Go |
| `package.json` | npm, pnpm, Yarn or Bun, from `packageManager` or the lockfile |
| `pyproject.toml`, `requirements.txt`, `setup.py` | uv, Poetry or pip. With pip, `deps` creates `.venv` instead of touching the system Python |
| `build.zig` | Zig |
| `CMakeLists.txt` | CMake and CTest, in `build/` |
| `pom.xml` | Maven, through `mvnw` when present |
| `build.gradle`, `build.gradle.kts` | Gradle, through `gradlew` when present |
| `mix.exs` | Mix |
| `rebar.config` | Rebar3 |
| `*.sln`, `*.slnx`, `*.csproj`, `*.fsproj`, `*.vbproj` | .NET: C#, F# and Visual Basic |
| `composer.json` | Composer, PHPUnit or Pest, Laravel's `artisan` |
| `Gemfile` | Bundler, with RSpec, Rake and Rails |
| `Makefile`, `justfile` | the target or recipe of that name, where nothing above applies |

A `Makefile` or `justfile` often sits beside one of the others. Then it fills gaps: if a Python project has no way to `clean` but its `Makefile` does, that is what runs. `--as make` prefers it for one command. With `--all`, a `Makefile` above or inside another project is left out: it usually just calls the others, or regenerates files for them. Name its directory under `[project."..."]` in `grynz.toml` to include it.

When the answer is not clear, such as two lockfiles, several programs, or two manifests that both apply, GRYNZ says so and asks you to choose instead of guessing. Where both are needed, as with the dependencies of a Rust and Node.js project, it does both. Not every command exists everywhere: PHP, for example, needs no building.

### Building for another system

```sh
grynz build --target linux
grynz build --target windows-arm64 hello.c
```

`--target` takes `linux`, `macos` or `windows`, with `-x64` or `-arm64` after it when the processor differs from yours. GRYNZ tells the compiler in its own terms:

| Language | How | Needs |
| --- | --- | --- |
| Go | `GOOS` and `GOARCH` | nothing more; code that uses cgo needs a C compiler for that system |
| Zig | `-target`, or `-Dtarget` when `build.zig` offers it | nothing more |
| C and C++, also with CMake | Zig's C compiler | Zig. Libraries the program uses must exist for that system |
| Rust | `--target` | `rustup target add ...` once; the error names it. macOS programs can only be built on a Mac |
| C# and other .NET projects | `--runtime` | nothing more; one project at a time, not a solution |

Linux programs from Zig, C, C++ and Rust are static and use musl, so they do not depend on the distribution. CMake projects go to a directory per target, such as `build/linux-x64`.

### Linting, fixing, formatting and cleaning

GRYNZ uses what the project has set up, and does not pick a linter or formatter for you.

| Project | `lint` | `fix` | `fmt` |
| --- | --- | --- | --- |
| Cargo | Clippy | `cargo clippy --fix` | rustfmt |
| Go | golangci-lint if configured, else `go vet` | golangci-lint if configured, else `go fix` | `go fmt` |
| Node.js | the `lint` script, else ESLint, Biome or oxlint | the `lint:fix` or `fix` script, else ESLint, Biome or oxlint | the formatting script, else Prettier, Biome or oxfmt |
| Python | Ruff or Flake8, if configured | Ruff, if configured | Black or Ruff, if configured |
| Zig | – | – | `zig fmt` |
| Maven | Checkstyle, if configured | – | Spotless, if configured |
| Gradle | detekt or ktlint, if configured | ktlint or detekt, if configured | Spotless or ktlint, if configured |
| Mix | Credo, if it is a dependency | – | `mix format` |
| Rebar3 | rebar3_lint, if configured | – | erlfmt, if configured |
| .NET | – | `dotnet format style`, then `analyzers` | `dotnet format`, or CSharpier if it is one of the project's tools |
| PHP | the `lint` script, else PHPStan, Psalm or PHP_CodeSniffer, if configured | the `lint:fix` or `fix` script, else PHP_CodeSniffer, if configured | the formatting script, else Pint or PHP-CS-Fixer |
| Ruby | RuboCop or Standard | the same | the same |

`lint` only reports. A `lint` script that changes files, such as `eslint . --fix`, is passed over in favour of the linter itself.

`fix` changes your source files, with the fixes the linter considers safe unless the project says otherwise. A `lint` script that changes files counts as a fixer. What is left for you is printed, and most linters then exit with an error. Commit first, so that `git diff` shows what was changed; Cargo insists on it, unless you add `-- --allow-dirty`. Where there is no fixer, GRYNZ says so and changes nothing.

`clean` runs the build tool's own command, or the `clean` script of a Node.js project. For Zig and CMake it deletes the build directories. It also deletes the `outputs` listed in `grynz.toml`, but never anything outside the project or containing files that git tracks. `--dry-run` shows what would go.

## Repositories with several projects

With `--all`, the commands `build`, `test`, `lint`, `fix`, `fmt`, `clean` and `deps` cover every project. GRYNZ finds them, reads the local dependencies in their manifests, and works through them in order, in parallel where possible. Projects that depend on a failed one are skipped. Directories such as `node_modules`, `vendor`, `fixtures` and `templates` are not searched. Name directories to run only those and what they need: `grynz build --all apps/web`.

### Only what changed

```sh
grynz test --changed             # since your branch left the main one
grynz test --since HEAD~1        # since a branch or commit you name
```

GRYNZ asks git for the changed files, including uncommitted and new ones, and picks the projects they belong to and every project that depends on those. A file next to several projects, such as a shared lockfile, counts for all of them; documentation does not. A dependency that no manifest shows has to be listed under `depends` in `grynz.toml`. In CI, check out the full history.

### Build cache

Caching is off until you list what a project produces, because GRYNZ will not guess:

```toml
[project."apps/web"]
outputs = ["dist"]
```

After that, `build --all` restores the outputs when nothing relevant changed. Source files, commands, tool versions, configured environment variables and dependencies all count. If a build modifies its own inputs, nothing is stored and GRYNZ names the file. The cache is local to your machine. `--no-cache` skips it.

## Toolchains

After cloning a repository, one command prepares it:

```sh
grynz setup              # add --dry-run to see what it would do
```

It compares what the projects ask for with what you have, installs what is missing or too old, and then installs the projects' dependencies. Tools it cannot install are listed with the command that does. Installing dependencies can run code from the repository and its packages, as `npm install` does, so only set up repositories you trust.

**Each project gets the version it asks for.** If one needs Node.js 20 and another 22, both work side by side, also with `--all`. GRYNZ reads the manifests, `.nvmrc`, `.node-version`, `.python-version`, `.tool-versions` and `mise.toml`. Your system's own version is used whenever it fits.

You can also manage toolchains yourself:

```sh
grynz doctor                        # what is missing or too old
grynz toolchain install node@22     # the newest 22.x, and make it the default
grynz toolchain list
```

Zig, Go, Node.js, Python, Java, Kotlin, Bun, pnpm, uv, CMake, .NET and just come from official releases (Python from [python-build-standalone](https://github.com/astral-sh/python-build-standalone), Java from [Eclipse Temurin](https://adoptium.net)). Each download must match its published checksum before it is unpacked. They live in GRYNZ's own directory, are used only by GRYNZ, and do not change your PATH. On Linux they need glibc, except for Zig, Go and just. On Alpine and other systems with musl, install the rest with the system's package manager.

Rust is the exception: `grynz toolchain install rust` uses `rustup`, installing it first if necessary, in its usual place in your home directory.

Without a C or C++ compiler, GRYNZ compiles single files with `zig cc`. Erlang, Elixir, PHP, Ruby, Gradle, Maven, Poetry and Yarn have to be installed another way.

## Configuration

GRYNZ needs no configuration. To change something, add a `grynz.toml` at the top of the repository:

```toml
[tools]                       # which program fills a role
python = "/opt/python3.13/bin/python3"
cc = ["zig", "cc"]

[toolchains]                  # which version, over what manifests say
node = "22"

[env]                         # set for every command
RUST_BACKTRACE = "1"

[flags]                       # extra compiler flags for single files
c = ["-Wall"]

[commands]                    # replace what GRYNZ would run here
build = "make all"

[profile.ci.env]              # added by --profile ci
CI = "1"

[workspace]                   # what --all looks at
ignore = ["examples"]

[watch]
ignore = ["src/version.txt"]  # rewritten by the build itself

[project."services/api"]      # path relative to this file
ecosystem = "node"            # when a directory has several manifests
depends = ["libs/core"]       # a dependency the manifests do not show
outputs = ["dist"]            # turns on build caching
solution = "App.sln"          # for .NET, when a directory has several
```

The closest `grynz.toml` counts, starting from the file or directory you name.

GRYNZ keeps toolchains and the cache in `%LOCALAPPDATA%\grynz` on Windows and `~/.local/share/grynz` elsewhere. Set `GRYNZ_HOME` to move them.

## Build from source

You need Zig **0.17.1** or newer in the 0.17 series.

```sh
git clone https://github.com/grynz-org/GRYNZ.git
cd GRYNZ
zig build -Doptimize=safe
```

The program is `zig-out/bin/grynz` (`grynz.exe` on Windows). Put it in a directory on your PATH.

```sh
zig build test        # unit tests
zig build test-cli    # runs the real program against temporary projects
```

## Not there yet

These are plans, not features: sharing the build cache between machines, installing Erlang and Elixir, and explaining an unfamiliar repository in more depth than `grynz` and `grynz graph` do today.

## Repository map

```text
src/
  main.zig, app.zig, cli.zig   startup, commands, command line
  languages/                   one file per language, for single files
  ecosystems/                  one file per project type
  plan.zig, process.zig        what to run, and running it
  scaffold.zig                 starting a project
  target.zig                   the systems --target can build for
  upgrade.zig                  replacing grynz with a newer release
  workspace.zig, cache.zig     --all and the build cache
  toolchain.zig, doctor.zig    installing and checking tools
  setup.zig                    preparing a cloned repository
  changes.zig                  what git says has changed
test/                          command-line tests, with a fake compiler
packaging/                     Scoop, Homebrew and winget files, filled in for each release
docs/                          the website, a separate repository (submodule)
```

The website lives in [grynz-org/grynz-docs](https://github.com/grynz-org/grynz-docs). Commit and push changes there first, then update the `docs` pointer here.

## Contributing

A good bug report has the exact command, the output of `grynz doctor`, your operating system, and what you expected. Adding `--dry-run` to the command shows what GRYNZ was about to do.

## License

[Apache License 2.0](LICENSE).
