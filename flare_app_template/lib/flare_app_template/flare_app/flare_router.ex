defmodule FlareAppTemplate.FlareApp.FlareRouter do
  use Flare.Router

  screen "home",    FlareAppTemplate.FlareApp.Screens.Home,    dock: true
  screen "counter", FlareAppTemplate.FlareApp.Screens.Counter, dock: true
  # Full-screen example (hides the dock):
  # screen "poster", FlareAppTemplate.FlareApp.Screens.Poster, dock: false

  screen "dock", FlareAppTemplate.FlareApp.Dock
end
