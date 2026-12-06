import UIKit
import FlareClient

class LoginViewController: UIViewController {
    var baseHttpUrl: String = ""
    var wsUrl: String = ""
    var entryScreen: String = "home"
    var entryParams: [String: Any]?

    private var isRegisterMode = false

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

        [titleLabel, lblSubtitle, lblError, tfFirstName, tfLastName, tfEmail, tfPassword, tfConfirmPassword, btnLogin, btnToggleMode, btnGuest].forEach {
            stackView.addArrangedSubview($0)
        }
        stackView.setCustomSpacing(4, after: titleLabel)
        stackView.setCustomSpacing(24, after: lblSubtitle)
        stackView.setCustomSpacing(20, after: tfConfirmPassword)
        stackView.setCustomSpacing(16, after: btnToggleMode)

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

                let presenting = self.presentingViewController
                self.dismiss(animated: true) {
                    if let presenter = presenting {
                        FlareClientViewController.launch(from: presenter, wsUrl: self.wsUrl, entryScreen: self.entryScreen, token: token, entryParams: self.entryParams)
                    }
                }
            }
        }.resume()
    }
}