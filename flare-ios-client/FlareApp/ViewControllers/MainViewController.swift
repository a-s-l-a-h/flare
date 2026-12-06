import UIKit

/// Headless entry-point router for the app.
///
/// Shows NO UI. It immediately replaces the window's root view controller with
/// LoginViewController, so LoginViewController (not this class) sits underneath
/// FlareClientViewController. When Flare dismisses itself on Sign Out, the user
/// lands on LoginViewController.
///
/// Kept intentionally so developers building a bigger app can add startup logic
/// here (force-update gate, deep-link routing, onboarding) or turn this into a
/// native hub that launches Flare alongside other native view controllers.
class MainViewController: UIViewController {

    private var hasRouted = false

    override func viewDidLoad() {
        super.viewDidLoad()
        // Same background as LoginViewController => no visible flash on startup.
        view.backgroundColor = UIColor(red: 248/255, green: 249/255, blue: 250/255, alpha: 1)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasRouted else { return }
        hasRouted = true
        routeToLogin()
    }

    private func routeToLogin() {
        let loginVC = LoginViewController()
        if let window = view.window {
            window.rootViewController = loginVC
        } else {
            // Fallback (should not normally happen once the view has appeared).
            loginVC.modalPresentationStyle = .fullScreen
            present(loginVC, animated: false)
        }
    }

    /*
    ── OPTIONAL: Force-update gate (OFF). To enable: ─────────────────────────────
    1) Enable GET /app/version on the server (http_router.ex).
    2) Delete the opening and closing comment markers around the code below.
    3) In viewDidAppear(_:), replace `routeToLogin()` with:
           let raw = UserDefaults.standard.string(forKey: "last_http_url") ?? "http://localhost:4000/"
           let url = URL(string: raw)
           let scheme = url?.scheme == "https" ? "https" : "http"
           let host = url?.host ?? "localhost"
           let portStr = url?.port != nil ? ":\(url!.port!)" : ""
           checkAppVersionAndProceed(baseHttpUrl: "\(scheme)://\(host)\(portStr)")
       (Or pass your fixed production baseHttpUrl directly.)
    NOTE: only app versions that contain this check can be forced to update.

    private func checkAppVersionAndProceed(baseHttpUrl: String) {
        guard let url = URL(string: "\(baseHttpUrl)/app/version") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.showVersionCheckRetry(baseHttpUrl: baseHttpUrl)
                    return
                }
                let minBuild = json["ios_min_build"] as? Int ?? 0
                let current = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
                if current < minBuild {
                    let msg = json["message"] as? String ?? "Please update the app to continue."
                    let storeUrl = (json["ios_update_url"] as? String).flatMap(URL.init)
                    let alert = UIAlertController(title: "Update Required", message: msg, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "Update Now", style: .default) { [weak self] _ in
                        if let storeUrl = storeUrl { UIApplication.shared.open(storeUrl) }
                        // Re-show so the alert cannot be dismissed (the user cannot bypass the update).
                        self?.present(alert, animated: true)
                    })
                    self.present(alert, animated: true)
                } else {
                    self.routeToLogin()
                }
            }
        }.resume()
    }

    private func showVersionCheckRetry(baseHttpUrl: String) {
        let alert = UIAlertController(title: "Connection problem",
                                      message: "Could not check for updates. Check your connection and try again.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in
            self?.checkAppVersionAndProceed(baseHttpUrl: baseHttpUrl)
        })
        present(alert, animated: true)
    }
    */
}



    /*
    ── OPTIONAL: Force-update gate (OFF). To enable: ─────────────────────────────
    1) Enable GET /app/version on the server (http_router.ex).
    2) Delete the opening and closing comment markers around the code below.
    3) In onConnectClicked(), replace the whole
       "if let storedToken = ... { ... } else { ... }" part with:
           checkAppVersionAndProceed(baseHttpUrl: baseHttpUrl, wsUrl: wsUrl,
                                     entryScreen: entryScreen, entryParams: entryParams)
    NOTE: only app versions that contain this check can be forced to update.

    private func checkAppVersionAndProceed(baseHttpUrl: String, wsUrl: String,
                                           entryScreen: String, entryParams: [String: Any]?) {
        guard let url = URL(string: "\(baseHttpUrl)/app/version") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.showVersionCheckRetry(baseHttpUrl: baseHttpUrl, wsUrl: wsUrl,
                                               entryScreen: entryScreen, entryParams: entryParams)
                    return
                }
                let minBuild = json["ios_min_build"] as? Int ?? 0
                let current = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
                if current < minBuild {
                    let msg = json["message"] as? String ?? "Please update the app to continue."
                    let storeUrl = (json["ios_update_url"] as? String).flatMap(URL.init)
                    let alert = UIAlertController(title: "Update Required", message: msg, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "Update Now", style: .default) { [weak self] _ in
                        if let storeUrl = storeUrl { UIApplication.shared.open(storeUrl) }
                        // Re-show so the alert cannot be dismissed (the user cannot bypass the update).
                        self?.present(alert, animated: true)
                    })
                    self.present(alert, animated: true)
                } else {
                    self.proceed(baseHttpUrl: baseHttpUrl, wsUrl: wsUrl, entryScreen: entryScreen, entryParams: entryParams)
                }
            }
        }.resume()
    }

    private func proceed(baseHttpUrl: String, wsUrl: String, entryScreen: String, entryParams: [String: Any]?) {
        if let storedToken = UserDefaults.standard.string(forKey: "flare_auth_token") {
            FlareClientViewController.launch(from: self, wsUrl: wsUrl, entryScreen: entryScreen, token: storedToken, entryParams: entryParams)
        } else {
            let loginVC = LoginViewController()
            loginVC.baseHttpUrl = baseHttpUrl
            loginVC.wsUrl = wsUrl
            loginVC.entryScreen = entryScreen
            loginVC.entryParams = entryParams
            loginVC.modalPresentationStyle = .fullScreen
            present(loginVC, animated: true)
        }
    }

    private func showVersionCheckRetry(baseHttpUrl: String, wsUrl: String,
                                       entryScreen: String, entryParams: [String: Any]?) {
        let alert = UIAlertController(title: "Connection problem",
                                      message: "Could not check for updates. Check your connection and try again.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in
            self?.checkAppVersionAndProceed(baseHttpUrl: baseHttpUrl, wsUrl: wsUrl,
                                            entryScreen: entryScreen, entryParams: entryParams)
        })
        present(alert, animated: true)
    }
    */
