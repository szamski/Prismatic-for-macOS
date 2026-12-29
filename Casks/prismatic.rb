# Homebrew cask for Prismatic.
#
# Place this in a tap repository named `homebrew-tap` under your GitHub account
# (github.com/szamski/homebrew-tap → Casks/prismatic.rb), then users can:
#
#   brew install szamski/tap/prismatic
#
# After each release: run `scripts/notarize.sh`, upload `Prismatic.zip` to the GitHub
# release tagged `v<version>`, then update `version` and `sha256` below.

cask "prismatic" do
  version "1.1.0"
  sha256 "cf59470851104a471302aba0515b0420824182b6848a69a2550995381813047d"

  url "https://github.com/szamski/Prismatic-for-macOS/releases/download/v#{version}/Prismatic.zip"
  name "Prismatic"
  desc "Menu-bar RGB control for SteelSeries Arena 7 speakers and Apex Pro keyboards"
  homepage "https://github.com/szamski/Prismatic-for-macOS"

  depends_on macos: ">= :sonoma"

  app "Prismatic.app"

  zap trash: [
    "~/Library/Application Support/Prismatic",
    "~/Library/Preferences/szamowski.prismledmacos.plist",
  ]
end
