defmodule FlareAppTemplate.Http.HttpRouter do
  use Phoenix.Router
  pipeline :browser do plug :accepts, ["html"] end
  pipeline :api do plug :accepts, ["json"] end

  scope "/auth" do
    pipe_through :api
    post "/login",    FlareAppTemplate.Http.Controllers.AuthController, :login
    post "/register", FlareAppTemplate.Http.Controllers.AuthController, :register
    post "/guest",    FlareAppTemplate.Http.Controllers.AuthController, :guest
  end

  # ── OPTIONAL: force-update / minimum-version endpoint (currently OFF) ──────
  # To enable: uncomment this scope (it MUST stay above the "/*path" catch-all)
  # and create the controller below. Then enable the client checks in
  # MainActivity.java (Android) and MainViewController.swift (iOS).
  #
  # scope "/app" do
  #   pipe_through :api
  #   get "/version", FlareAppTemplate.Http.Controllers.VersionController, :show
  # end
  #
  # File: lib/flare_app_template/http/controllers/version_controller.ex
  #
  # defmodule FlareAppTemplate.Http.Controllers.VersionController do
  #   use Phoenix.Controller, formats: [:json]
  #
  #   def show(conn, _params) do
  #     json(conn, %{
  #       android_min_version_code: 1,   # versionCode in app/build.gradle
  #       android_update_url: "https://play.google.com/store/apps/details?id=com.example.flare_android_client",
  #       ios_min_build: 1,              # CFBundleVersion in Info.plist
  #       ios_update_url: "https://apps.apple.com/app/id0000000000",
  #       message: "A new version of the app is available. Please update to continue."
  #     })
  #   end
  # end

  scope "/" do
    pipe_through :browser
    get "/*path", FlareAppTemplate.Http.Controllers.PageController, :index
  end
end
