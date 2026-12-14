cask "foveo" do
  version "0.1.0"
  sha256 "2588928b6260e8fd68b4898126b890cf7e11d3088e05d1d3cd22b201e84a948e"

  url "https://github.com/LeonMiltiadou/foveo/releases/download/v#{version}/Foveo-#{version}.dmg"
  name "Foveo"
  desc "Visual context, screenshot annotations, and pin batches for AI coding agents"
  homepage "https://usefoveo.com"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "Foveo.app"

  uninstall quit:   "io.github.leonmiltiadou.foveo",
            script: {
              executable: "#{appdir}/Foveo.app/Contents/MacOS/Foveo",
              args:       ["--uninstall"],
              sudo:       false,
            }

  zap trash: [
    "~/.foveo",
    "~/Library/Caches/io.github.leonmiltiadou.foveo",
    "~/Library/HTTPStorages/io.github.leonmiltiadou.foveo",
    "~/Library/Preferences/io.github.leonmiltiadou.foveo.plist",
    "~/Library/Saved Application State/io.github.leonmiltiadou.foveo.savedState",
  ]
end
