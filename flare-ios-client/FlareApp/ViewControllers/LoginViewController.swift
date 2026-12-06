import UIKit
import FlareClient

/// Login / Register / Guest screen AND the place where the server URL is chosen.
///
/// NAVIGATION MODEL (mirrors the web client's app.js):
///   - Token saved -> go straight into Flare (FlareClientViewController)
///   - No token    -> show this Login UI
///   - Flare is presented FROM this controller and this controller is never
///     dismissed. FlareClientViewController.clearStorage() removes the token and
///     calls dismiss(), so Sign Out lands right back here.
class LoginViewController: UIViewController {

    // ── PRODUCTION SWITCH ───────────────────────────────────────────────────
    // nil                -> dev mode: show the inline "Server URL" bar.
    // "https://x.com/"   -> production: URL is locked, the bar is hidden.
    private let fixedServerUrl: String? = nil

    // Same UserDefaults keys that FlareClientViewController uses.
    private let prefUrlKey    = "last_http_url"
    private let prefTokenKey  = "flare_auth_token"
    private let defaultDevUrl = "http://localhost:4000/"

    // Parsed from the chosen server URL by parseServerUrl().
    private var currentServerUrl: String = ""
    private var baseHttpUrl: String = ""      // scheme://host[:port] ONLY (auth requests)
    private var wsUrl: String = ""            // ws(s)://host[:port]/socket
    private var entryScreen: String = "home"  // path of the URL, or "home"
    private var entryParams: [String: Any]?   // query string, or nil

    private var isRegisterMode = false
    private var isUrlEditorOpen = false

    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private let lblSubtitle = UILabel()
    private let lblError = UILabel()
    private let tfFirstName = UITextField()
    private let tfLastName = UITextField()
    private let tfEmail = UITextField()
    private let tfPassword = UITextField()
    private let tfConfirmPassword = UITextField()
    private let btnLogin = UIButton(type: .system)
    private let btnToggleMode = UIButton(type: .system)
    private let btnGuest = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    // Dev-only inline Server URL section
    private let devServerCard = UIView()
    private let lblServerUrl = UILabel()
    private let btnToggleUrl = UIButton(type: .system)
    private let urlEditorStack = UIStackView()
    private let tfServerUrl = UITextField()
    private let btnApplyUrl = UIButton(type: .system)
    private let btnResetUrl = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 248/255, green: 249/255, blue: 250/255, alpha: 1)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)

        stackView.axis = .vertical
        stackView.spacing = 12
        stackView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stackView)

        let titleLabel = UILabel()
        titleLabel.text = "🔥 Flare Demo"
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.textAlignment = .center

        lblSubtitle.text = "Sign in to continue"
        lblSubtitle.font = .systemFont(ofSize: 14)
        lblSubtitle.textColor = .gray
        lblSubtitle.textAlignment = .center

        lblError.backgroundColor = UIColor(red: 253/255, green: 236/255, blue: 234/255, alpha: 1)
        lblError.textColor = UIColor(red: 192/255, green: 57/255, blue: 43/255, alpha: 1)
        lblError.font = .systemFont(ofSize: 14)
        lblError.textAlignment = .center
        lblError.numberOfLines = 0
        lblError.layer.cornerRadius = 10
        lblError.clipsToBounds = true
        lblError.isHidden = true

        configureField(tfFirstName, placeholder: "First Name")
        configureField(tfLastName, placeholder: "Last Name")
        tfFirstName.autocapitalizationType = .words
        tfLastName.autocapitalizationType = .words
        configureField(tfEmail, placeholder: "Email", keyboard: .emailAddress)
        configureField(tfPassword, placeholder: "Password", secure: true)
        configureField(tfConfirmPassword, placeholder: "Confirm Password", secure: true)

        tfFirstName.isHidden = true
        tfLastName.isHidden = true
        tfConfirmPassword.isHidden = true

        btnLogin.setTitle("Sign In", for: .normal)
        btnLogin.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        btnLogin.backgroundColor = UIColor(red: 142/255, green: 68/255, blue: 173/255, alpha: 1)
        btnLogin.setTitleColor(.white, for: .normal)
        btnLogin.layer.cornerRadius = 12
        btnLogin.heightAnchor.constraint(equalToConstant: 54).isActive = true
        btnLogin.addTarget(self, action: #selector(handleSubmit), for: .touchUpInside)

        btnToggleMode.setTitle("Need an account? Sign Up", for: .normal)
        btnToggleMode.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        btnToggleMode.setTitleColor(UIColor(red: 142/255, green: 68/255, blue: 173/255, alpha: 1), for: .normal)
        btnToggleMode.addTarget(self, action: #selector(toggleMode), for: .touchUpInside)

        btnGuest.setTitle("Continue as Guest →", for: .normal)
        btnGuest.setTitleColor(.gray, for: .normal)
        btnGuest.addTarget(self, action: #selector(handleGuest), for: .touchUpInside)

        setupDevServerCard()

        [titleLabel, lblSubtitle, lblError, tfFirstName, tfLastName, tfEmail, tfPassword,
         tfConfirmPassword, btnLogin, btnToggleMode, btnGuest, devServerCard].forEach {
            stackView.addArrangedSubview($0)
        }
        stackView.setCustomSpacing(4, after: titleLabel)
        stackView.setCustomSpacing(24, after: lblSubtitle)
        stackView.setCustomSpacing(20, after: tfConfirmPassword)
        stackView.setCustomSpacing(16, after: btnToggleMode)
        stackView.setCustomSpacing(20, after: btnGuest)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        btnLogin.addSubview(spinner)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 48),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -32),
            stackView.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 24),
            stackView.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -24),

            spinner.centerXAnchor.constraint(equalTo: btnLogin.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: btnLogin.centerYAnchor)
        ])

        loadInitialServerConfig()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Runs again when Flare is dismissed (Flare is .fullScreen), so the
        // spinner / buttons are never left stuck from an earlier request.
        resetUiState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        // Same as web app.js: a saved token means "go straight into Flare".
        //
        // This also runs when Flare is dismissed. Two cases:
        //   - Sign Out / rejected token: Flare removed the token first -> nothing happens,
        //     the Login UI stays visible.
        //   - User swiped back on Flare's ROOT screen (token still saved): iOS has no
        //     "exit app", so Flare simply re-opens instead of leaving the user on a
        //     Login screen while logged in (where "Guest" would silently replace
        //     their identity).
        //
        // `presentedViewController == nil` prevents presenting twice.
        guard presentedViewController == nil,
              let storedToken = UserDefaults.standard.string(forKey: prefTokenKey),
              !storedToken.isEmpty else { return }

        FlareClientViewController.launch(
            from: self,
            wsUrl: wsUrl,
            entryScreen: entryScreen,
            token: storedToken,
            entryParams: entryParams
        )
    }

    // MARK: - Dev server URL bar

    private func setupDevServerCard() {
        devServerCard.backgroundColor = UIColor(red: 238/255, green: 241/255, blue: 244/255, alpha: 1)
        devServerCard.layer.cornerRadius = 10
        // Production: hide the whole section.
        devServerCard.isHidden = (fixedServerUrl != nil)

        lblServerUrl.font = .systemFont(ofSize: 12)
        lblServerUrl.textColor = UIColor(red: 93/255, green: 109/255, blue: 126/255, alpha: 1)
        lblServerUrl.lineBreakMode = .byTruncatingMiddle

        btnToggleUrl.setTitle("Change", for: .normal)
        btnToggleUrl.titleLabel?.font = .systemFont(ofSize: 12, weight: .bold)
        btnToggleUrl.setTitleColor(UIColor(red: 52/255, green: 152/255, blue: 219/255, alpha: 1), for: .normal)
        btnToggleUrl.setContentHuggingPriority(.required, for: .horizontal)
        btnToggleUrl.addTarget(self, action: #selector(toggleUrlEditor), for: .touchUpInside)

        let headerRow = UIStackView(arrangedSubviews: [lblServerUrl, btnToggleUrl])
        headerRow.axis = .horizontal
        headerRow.spacing = 8
        headerRow.alignment = .center

        configureField(tfServerUrl, placeholder: defaultDevUrl, keyboard: .URL)
        tfServerUrl.font = .systemFont(ofSize: 13)
        tfServerUrl.clearButtonMode = .whileEditing

        let hint = UILabel()
        hint.text = "Supports path/params, e.g. http://localhost:4000/counter"
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .gray
        hint.numberOfLines = 0

        btnResetUrl.setTitle("Reset", for: .normal)
        btnResetUrl.titleLabel?.font = .systemFont(ofSize: 12)
        btnResetUrl.setTitleColor(.gray, for: .normal)
        btnResetUrl.addTarget(self, action: #selector(resetUrlTapped), for: .touchUpInside)

        btnApplyUrl.setTitle("Apply", for: .normal)
        btnApplyUrl.titleLabel?.font = .systemFont(ofSize: 12, weight: .bold)
        btnApplyUrl.backgroundColor = UIColor(red: 52/255, green: 152/255, blue: 219/255, alpha: 1)
        btnApplyUrl.setTitleColor(.white, for: .normal)
        btnApplyUrl.layer.cornerRadius = 8
        btnApplyUrl.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        btnApplyUrl.addTarget(self, action: #selector(applyUrlTapped), for: .touchUpInside)

        let spacer = UIView()
        let btnRow = UIStackView(arrangedSubviews: [spacer, btnResetUrl, btnApplyUrl])
        btnRow.axis = .horizontal
        btnRow.spacing = 8

        urlEditorStack.axis = .vertical
        urlEditorStack.spacing = 8
        urlEditorStack.isHidden = true
        [tfServerUrl, hint, btnRow].forEach { urlEditorStack.addArrangedSubview($0) }

        let outer = UIStackView(arrangedSubviews: [headerRow, urlEditorStack])
        outer.axis = .vertical
        outer.spacing = 10
        outer.translatesAutoresizingMaskIntoConstraints = false
        devServerCard.addSubview(outer)

        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: devServerCard.topAnchor, constant: 12),
            outer.bottomAnchor.constraint(equalTo: devServerCard.bottomAnchor, constant: -12),
            outer.leadingAnchor.constraint(equalTo: devServerCard.leadingAnchor, constant: 12),
            outer.trailingAnchor.constraint(equalTo: devServerCard.trailingAnchor, constant: -12)
        ])
    }

    /// Loads the fixed URL (prod) or the last saved dev URL, and parses it.
    private func loadInitialServerConfig() {
        let raw = fixedServerUrl
            ?? UserDefaults.standard.string(forKey: prefUrlKey)
            ?? defaultDevUrl
        let resolved = raw.isEmpty ? defaultDevUrl : raw
        parseServerUrl(resolved)
        tfServerUrl.text = currentServerUrl
        lblServerUrl.text = "Server: \(currentServerUrl)"
    }

    private func setUrlEditorOpen(_ open: Bool) {
        isUrlEditorOpen = open
        urlEditorStack.isHidden = !open
        btnToggleUrl.setTitle(open ? "Hide" : "Change", for: .normal)
        if open {
            tfServerUrl.text = currentServerUrl
            tfServerUrl.becomeFirstResponder()
        } else {
            tfServerUrl.resignFirstResponder()
        }
    }

    @objc private func toggleUrlEditor() {
        setUrlEditorOpen(!isUrlEditorOpen)
    }

    @objc private func applyUrlTapped() {
        if applyUrlFromInput() {
            setUrlEditorOpen(false)
            lblError.isHidden = true
        }
    }

    @objc private func resetUrlTapped() {
        tfServerUrl.text = defaultDevUrl
        if applyUrlFromInput() {
            setUrlEditorOpen(false)
            lblError.isHidden = true
        }
    }

    /// Validates + saves the URL typed in the editor. Returns false (and shows an error) if invalid.
    private func applyUrlFromInput() -> Bool {
        if fixedServerUrl != nil { return true } // locked in production
        let raw = (tfServerUrl.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              raw.hasPrefix("http://") || raw.hasPrefix("https://"),
              let url = URL(string: raw),
              let host = url.host, !host.isEmpty else {
            showError("Enter a valid http:// or https:// server URL")
            return false
        }
        UserDefaults.standard.set(raw, forKey: prefUrlKey)
        parseServerUrl(raw)
        lblServerUrl.text = "Server: \(currentServerUrl)"
        return true
    }

    /// Splits a URL into the pieces Flare needs.
    /// baseHttpUrl is scheme+host+port ONLY (the path must never leak into auth URLs);
    /// the path becomes the entry screen, the query string becomes the join params.
    private func parseServerUrl(_ raw: String) {
        currentServerUrl = raw
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty else {
            baseHttpUrl = "http://localhost:4000"
            wsUrl = "ws://localhost:4000/socket"
            entryScreen = "home"
            entryParams = nil
            return
        }

        let scheme = url.scheme == "https" ? "https" : "http"
        let wsScheme = url.scheme == "https" ? "wss" : "ws"
        let portStr = url.port != nil ? ":\(url.port!)" : ""

        baseHttpUrl = "\(scheme)://\(host)\(portStr)"
        wsUrl = "\(wsScheme)://\(host)\(portStr)/socket"

        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        entryScreen = path.isEmpty ? "home" : path

        var parsedParams: [String: Any]?
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = components.queryItems, !items.isEmpty {
            var p = [String: Any]()
            for item in items { p[item.name] = item.value ?? "" }
            parsedParams = p
        }
        entryParams = parsedParams
    }

    // MARK: - UI helpers

    private func resetUiState() {
        spinner.stopAnimating()
        btnLogin.setTitle(isRegisterMode ? "Create Account" : "Sign In", for: .normal)
        btnLogin.isEnabled = true
        btnGuest.isEnabled = true
        btnToggleUrl.isEnabled = true
        btnApplyUrl.isEnabled = true
        btnResetUrl.isEnabled = true
        lblError.isHidden = true
    }

    private func configureField(_ field: UITextField, placeholder: String, keyboard: UIKeyboardType = .default, secure: Bool = false) {
        field.placeholder = placeholder
        field.borderStyle = .roundedRect
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.keyboardType = keyboard
        field.isSecureTextEntry = secure
        field.heightAnchor.constraint(equalToConstant: 48).isActive = true
    }

    // MARK: - Login / Register / Guest

    @objc private func toggleMode() {
        isRegisterMode.toggle()
        lblError.isHidden = true
        tfFirstName.isHidden = !isRegisterMode
        tfLastName.isHidden = !isRegisterMode
        tfConfirmPassword.isHidden = !isRegisterMode

        lblSubtitle.text = isRegisterMode ? "Create a new account" : "Sign in to continue"
        btnLogin.setTitle(isRegisterMode ? "Create Account" : "Sign In", for: .normal)
        btnToggleMode.setTitle(isRegisterMode ? "Already have an account? Sign In" : "Need an account? Sign Up", for: .normal)
    }

    @objc private func handleSubmit() {
        // If the user typed a URL but didn't press Apply, apply it now.
        if isUrlEditorOpen && !applyUrlFromInput() { return }

        let email = (tfEmail.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = tfPassword.text ?? ""

        guard !email.isEmpty, !password.isEmpty else {
            showError("Email and password are required")
            return
        }

        if isRegisterMode {
            let firstName = (tfFirstName.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lastName = (tfLastName.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let confirm = tfConfirmPassword.text ?? ""

            guard !firstName.isEmpty else {
                showError("First name is required")
                return
            }
            guard password == confirm else {
                showError("Passwords do not match")
                return
            }

            makeAuthRequest(path: "/auth/register", payload: [
                "email": email,
                "password": password,
                "first_name": firstName,
                "last_name": lastName
            ])
        } else {
            makeAuthRequest(path: "/auth/login", payload: ["email": email, "password": password])
        }
    }

    @objc private func handleGuest() {
        if isUrlEditorOpen && !applyUrlFromInput() { return }
        makeAuthRequest(path: "/auth/guest", payload: [:])
    }

    private func showError(_ message: String) {
        lblError.text = "  \(message)  "
        lblError.isHidden = false
    }

    private func makeAuthRequest(path: String, payload: [String: Any]) {
        guard let url = URL(string: "\(baseHttpUrl)\(path)") else {
            showError("Invalid server URL")
            return
        }
        lblError.isHidden = true
        spinner.startAnimating()
        btnLogin.setTitle("", for: .normal)
        btnLogin.isEnabled = false
        btnGuest.isEnabled = false
        btnToggleUrl.isEnabled = false
        btnApplyUrl.isEnabled = false
        btnResetUrl.isEnabled = false

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.spinner.stopAnimating()
                self.btnLogin.setTitle(self.isRegisterMode ? "Create Account" : "Sign In", for: .normal)
                self.btnLogin.isEnabled = true
                self.btnGuest.isEnabled = true
                self.btnToggleUrl.isEnabled = true
                self.btnApplyUrl.isEnabled = true
                self.btnResetUrl.isEnabled = true

                if let error = error {
                    self.showError("Network error: \(error.localizedDescription)")
                    return
                }

                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

                guard (200...299).contains(status) else {
                    self.showError(json["error"] as? String ?? "Authentication failed")
                    return
                }

                guard let token = json["token"] as? String, !token.isEmpty else {
                    self.showError("Server returned empty token")
                    return
                }

                if self.isUrlEditorOpen { self.setUrlEditorOpen(false) }

                // IMPORTANT: present Flare FROM self and do NOT dismiss this controller.
                // When Flare later calls clearStorage() -> dismiss(animated: true),
                // control returns straight here.
                FlareClientViewController.launch(
                    from: self,
                    wsUrl: self.wsUrl,
                    entryScreen: self.entryScreen,
                    token: token,
                    entryParams: self.entryParams
                )
            }
        }.resume()
    }
}