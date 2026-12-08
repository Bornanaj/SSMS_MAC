# Homebrew formula. Building from source is deliberate: a compiled app carries no
# quarantine attribute, so it opens without a Gatekeeper prompt.
#
#   brew tap bornanaj/ssms https://github.com/Bornanaj/SSMS_MAC.git
#   brew install --HEAD bornanaj/ssms/ssms-mac
class SsmsMac < Formula
  desc "Native macOS SQL Server client with Object Explorer, T-SQL editor and results grid"
  homepage "https://github.com/Bornanaj/SSMS_MAC"
  url "https://github.com/Bornanaj/SSMS_MAC/archive/refs/tags/v1.7.2.tar.gz"
  version "1.7.2"
  license "MIT"
  head "https://github.com/Bornanaj/SSMS_MAC.git", branch: "main"

  # No `depends_on xcode`: the Command Line Tools' Swift 6 is enough, and Xcode 15's
  # Swift 5.9/5.10 cannot read the package's swift-tools-version 6.0 anyway.
  depends_on macos: :sonoma

  def install
    # SwiftPM evaluates Package.swift under its own sandbox-exec, which cannot nest
    # inside the sandbox Homebrew builds in (std_swift_args adds this flag for the
    # same reason).
    ENV["SWIFT_BUILD_FLAGS"] = "--disable-sandbox"
    # This Mac's architecture only; the universal binary is for the published downloads.
    ENV["UNIVERSAL"] = "0"
    system "./Scripts/build-app.sh", "release"
    prefix.install "build/SSMS for Mac.app"
    bin.write_exec_script "#{prefix}/SSMS for Mac.app/Contents/MacOS/SSMS for Mac"
  end

  def caveats
    <<~EOS
      The app was compiled on this machine, so macOS opens it without a Gatekeeper
      prompt. Link it into /Applications with:

        ln -sfn "#{prefix}/SSMS for Mac.app" "/Applications/SSMS for Mac.app"
    EOS
  end

  test do
    assert_predicate prefix/"SSMS for Mac.app/Contents/MacOS/SSMS for Mac", :executable?
  end
end
