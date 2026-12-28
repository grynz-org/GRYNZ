class Grynz < Formula
  desc "One command to build, run and test projects in many languages"
  homepage "https://github.com/grynz-org/GRYNZ"
  version "@VERSION@"
  license "Apache-2.0"

  on_macos do
    on_arm do
      url "@URL@/grynz-@VERSION@-aarch64-macos.tar.gz"
      sha256 "@SHA256:aarch64-macos@"
    end
    on_intel do
      url "@URL@/grynz-@VERSION@-x86_64-macos.tar.gz"
      sha256 "@SHA256:x86_64-macos@"
    end
  end

  on_linux do
    on_arm do
      url "@URL@/grynz-@VERSION@-aarch64-linux.tar.gz"
      sha256 "@SHA256:aarch64-linux@"
    end
    on_intel do
      url "@URL@/grynz-@VERSION@-x86_64-linux.tar.gz"
      sha256 "@SHA256:x86_64-linux@"
    end
  end

  def install
    bin.install "grynz"
    generate_completions_from_executable(bin/"grynz", "completions", shells: [:bash, :zsh, :fish])
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/grynz --version")
  end
end
