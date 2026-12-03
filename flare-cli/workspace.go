package main

import (
	"bytes"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"unicode/utf8"

	"github.com/spf13/cobra"
)

// ------------------------------------------------------------ file helpers --

var skipDirs = map[string]bool{
	"_build": true, "deps": true, "node_modules": true, ".git": true, ".elixir_ls": true,
	"cover": true, ".idea": true, ".vscode": true, "build": true, ".gradle": true,
	"DerivedData": true, ".build": true, ".swiftpm": true, ".spm_packages": true,
	"dist": true, "xcuserdata": true,
}

func skipFile(name string) bool {
	if name == "local.properties" || name == "hello.txt" || name == "Thumbs.db" {
		return true
	}
	for _, s := range []string{".db", ".db-shm", ".db-wal", ".DS_Store"} {
		if strings.HasSuffix(name, s) {
			return true
		}
	}
	return false
}

func copyDir(src, dst string) error {
	return filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, path)
		if d.IsDir() {
			if path != src && skipDirs[d.Name()] {
				return filepath.SkipDir
			}
			return os.MkdirAll(filepath.Join(dst, rel), 0o755)
		}
		if skipFile(d.Name()) {
			return nil
		}
		return copyFile(path, filepath.Join(dst, rel))
	})
}

func copyFile(src, dst string) error {
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	mode := fs.FileMode(0o644)
	if st, err := in.Stat(); err == nil {
		mode = st.Mode().Perm() | 0o600 // keep exec bit (gradlew), always owner-writable
	}
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

func isText(b []byte) bool {
	if bytes.IndexByte(b, 0) != -1 {
		return false
	}
	s := b
	if len(s) > 4096 {
		s = s[:4096]
		for i := 0; i < 3 && len(s) > 0 && !utf8.Valid(s); i++ {
			s = s[:len(s)-1]
		}
	}
	return utf8.Valid(s)
}

func writeIfMissing(path, content string) error {
	if fileExists(path) {
		return nil
	}
	return os.WriteFile(path, []byte(content), 0o644)
}

// gitInit makes `dir` its own repo + first commit, unless it is already
// inside some git repo (e.g. you chose a monorepo).
func gitInit(dir, message string) {
	if !hasCmd("git") {
		return
	}
	if output(dir, "git", "rev-parse", "--is-inside-work-tree") == "true" {
		return
	}
	step("git init in %s ...", filepath.Base(dir))
	_ = output(dir, "git", "init")
	_ = output(dir, "git", "add", "-A")
	if out := output(dir, "git", "commit", "-m", message); !strings.Contains(out, message) {
		warn("first commit in %s skipped (set git user.name / user.email, then commit yourself)", filepath.Base(dir))
	}
}

// ------------------------------------------------------------------- names --

var (
	reSep     = regexp.MustCompile(`[\s\-]+`)
	reInvalid = regexp.MustCompile(`[^a-z0-9_]`)
	reUnders  = regexp.MustCompile(`_+`)
	reAndroid = regexp.MustCompile(`^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$`)
	reBundle  = regexp.MustCompile(`^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$`)
	reserved  = map[string]bool{"flare": true, "phoenix": true, "elixir": true, "mix": true, "ecto": true,
		"plug": true, "jason": true, "bandit": true, "joken": true, "test": true, "kernel": true, "logger": true}
)

func snakeCase(name string) (string, error) {
	s := strings.ToLower(strings.TrimSpace(name))
	s = reSep.ReplaceAllString(s, "_")
	s = reInvalid.ReplaceAllString(s, "")
	s = strings.Trim(reUnders.ReplaceAllString(s, "_"), "_")
	if s == "" {
		return "", fmt.Errorf("project name %q has no valid characters", name)
	}
	if s[0] >= '0' && s[0] <= '9' {
		s = "app_" + s
	}
	if reserved[s] {
		return "", fmt.Errorf("%q is reserved (clashes with an Elixir/Phoenix/Flare package) - pick another name", s)
	}
	return s, nil
}

func pascalCase(snake string) string {
	var b strings.Builder
	for _, p := range strings.Split(snake, "_") {
		if p != "" {
			b.WriteString(strings.ToUpper(p[:1]) + p[1:])
		}
	}
	return b.String()
}

// ------------------------------------------------------- mix.exs dependency --

var mixDepRe = regexp.MustCompile(`\{:flare,[^}]*\}`)

// mixDepLine builds the {:flare, ...} tuple: local path (dev mode) or GitHub tag.
// `sparse: "flare"` makes Mix fetch only the flare/ folder of the monorepo (git >= 2.25).
func mixDepLine(repo, tag, localPath string) string {
	if localPath != "" {
		return fmt.Sprintf(`{:flare, path: %q}`, filepath.ToSlash(localPath))
	}
	return fmt.Sprintf(`{:flare, github: %q, sparse: "flare", tag: %q}`, repo, tag)
}

func updateMixDep(serverDir, line string) error {
	p := filepath.Join(serverDir, "mix.exs")
	data, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	loc := mixDepRe.FindIndex(data)
	if loc == nil {
		return fmt.Errorf("no {:flare, ...} dependency found in %s", p)
	}
	out := append(append(append([]byte{}, data[:loc[0]]...), line...), data[loc[1]:]...)
	return os.WriteFile(p, out, 0o644)
}

// ------------------------------------------------------ Phoenix app generation --

// processPhoenixApp copies flare_app_template/ into dst while renaming
// FlareAppTemplate/flare_app_template (names + contents) and rewriting the
// {:flare, ...} dependency in mix.exs.
//
// No "../" rewriting is needed: <workspace>/<app>/lib/<app>/http/... sits at the
// same depth as flare_app_template/lib/flare_app_template/http/... in the
// monorepo, so "../../../../flare-web-client/dist" already points at
// <workspace>/flare-web-client/dist.
func processPhoenixApp(src, dst, snake, pascal, depLine string) error {
	return filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, path)
		newRel := strings.ReplaceAll(rel, "flare_app_template", snake)
		if d.IsDir() {
			if path != src && skipDirs[d.Name()] {
				return filepath.SkipDir
			}
			return os.MkdirAll(filepath.Join(dst, newRel), 0o755)
		}
		if skipFile(d.Name()) {
			return nil
		}
		target := filepath.Join(dst, newRel)
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if !isText(data) {
			return copyFile(path, target)
		}
		s := string(data)
		s = strings.ReplaceAll(s, "FlareAppTemplate", pascal)
		s = strings.ReplaceAll(s, "flare_app_template", snake)

		if filepath.ToSlash(newRel) == "mix.exs" {
			loc := mixDepRe.FindStringIndex(s)
			if loc == nil {
				return fmt.Errorf("template mix.exs has no {:flare, ...} dependency")
			}
			s = s[:loc[0]] + depLine + s[loc[1]:]
		}

		mode := fs.FileMode(0o644)
		if info, err := d.Info(); err == nil {
			mode = info.Mode().Perm() | 0o600
		}
		return os.WriteFile(target, []byte(s), mode)
	})
}

const serverGitignore = `/_build/
/deps/
/cover/
/doc/
/tmp/
erl_crash.dump
*.ez
*.tar
*.db
*.db-shm
*.db-wal
.DS_Store
`

const webGitignore = "node_modules/\ndist/\n.DS_Store\n"

const androidGitignore = ".gradle/\nlocal.properties\nbuild/\n.idea/\n*.iml\n.DS_Store\n"

// ------------------------------------------------------------------ create --

func prepareDest(dest string, force bool) error {
	entries, err := os.ReadDir(dest)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if len(entries) == 0 {
		return nil
	}
	if !force {
		return fmt.Errorf("%s already exists and is not empty (use --force to replace a Flare workspace)", dest)
	}
	if !fileExists(filepath.Join(dest, manifestFile)) {
		return fmt.Errorf("refusing --force: %s has no %s, it is not a Flare workspace", dest, manifestFile)
	}
	return os.RemoveAll(dest)
}

func createCmd() *cobra.Command {
	var from, version, repo string
	var noGit, force bool

	cmd := &cobra.Command{
		Use:   "create <project_name>",
		Short: "Create a new Flare workspace (Phoenix server only; add clients with `flare add`)",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			snake, err := snakeCase(args[0])
			if err != nil {
				return err
			}
			pascal := pascalCase(snake)
			if snake != args[0] {
				step("using %q as the app name (Elixir-safe)", snake)
			}
			cwd, err := os.Getwd()
			if err != nil {
				return err
			}
			workspace := filepath.Join(cwd, snake)
			server := filepath.Join(workspace, snake)
			if err := prepareDest(workspace, force); err != nil {
				return err
			}

			if repo == "" {
				repo = defaultRepo
			}
			if from == "" {
				from = os.Getenv("FLARE_REPO")
			}
			src, err := resolveSource(from, repo, version, frameworkNeed)
			if err != nil {
				return err
			}

			depLine := mixDepLine(repo, src.Version, "")
			if src.Local {
				depLine = mixDepLine("", "", filepath.Join(src.Root, "flare"))
			}

			fmt.Printf("Creating Flare workspace %q (modules %s.*, Flare %s)\n", snake, pascal, src.Version)
			if err := os.MkdirAll(server, 0o755); err != nil {
				return err
			}
			step("generating Phoenix app in %s/%s/ ...", snake, snake)
			if err := processPhoenixApp(filepath.Join(src.Root, "flare_app_template"), server, snake, pascal, depLine); err != nil {
				return fmt.Errorf("generating Phoenix app: %w", err)
			}
			if err := writeIfMissing(filepath.Join(server, ".gitignore"), serverGitignore); err != nil {
				return err
			}

			divkit := detectDivKit(src.Root)
			if divkit == "" {
				divkit = "unknown"
			}
			m := &Manifest{AppName: snake, ModulePrefix: pascal, FlareVersion: src.Version,
				DivKitVersion: divkit, SourceRepo: repo, DevMode: src.Local}
			if err := saveManifest(workspace, m); err != nil {
				return err
			}

			if !noGit {
				gitInit(server, "Initial Flare server")
			}

			fmt.Printf("\nDone. Next steps:\n  cd %s\n  cd %s\n  mix deps.get\n  mix ecto.create\n  mix ecto.migrate\n  cd ..\n  flare add web\n  flare add android --package com.example.%s\n  flare add ios --bundle-id com.example.%s\n  flare run web\n",
				snake, snake, snake, strings.ReplaceAll(snake, "_", "-"))
			return nil
		},
	}
	f := cmd.Flags()
	f.StringVar(&from, "from", "", "LOCAL Flare checkout (dev mode, path dependency). Also read from $FLARE_REPO")
	f.StringVar(&version, "version", "", "Flare server tag to use (default: latest), e.g. v0.5.0")
	f.StringVar(&repo, "repo", "", "GitHub owner/name (default "+defaultRepo+")")
	f.BoolVar(&noGit, "no-git", false, "do not git init")
	f.BoolVar(&force, "force", false, "replace an existing Flare workspace folder")
	return cmd
}

// ------------------------------------------------------------- client source --

// localFrom returns the local checkout to use ("" = download from GitHub).
func localFrom(m *Manifest, flagValue string) (string, error) {
	if flagValue == "" && m.DevMode {
		flagValue = os.Getenv("FLARE_REPO")
	}
	if m.DevMode && flagValue == "" {
		return "", fmt.Errorf("this workspace was created from a local checkout: pass --from <path> or set FLARE_REPO")
	}
	return flagValue, nil
}

// All clients come from the same tag as the framework.
func resolveClient(m *Manifest, target, from, want string) (*Source, string, error) {
	need := clientNeed(target)
	if from != "" {
		src, err := resolveSource(from, m.SourceRepo, "", need)
		if err != nil {
			return nil, "", err
		}
		return src, src.Version, nil
	}
	tag := want
	if tag == "" {
		tag = m.FlareVersion
	}
	src, err := resolveSource("", m.SourceRepo, tag, need)
	if err != nil {
		return nil, "", err
	}
	return src, src.Version, nil
}

func validTarget(t string) error {
	if t != "web" && t != "android" && t != "ios" {
		return fmt.Errorf("unknown client %q (web, android or ios)", t)
	}
	return nil
}

// --------------------------------------------------------------------- add --

func addCmd() *cobra.Command {
	var from, pkg, bundle, clientVersion string
	var skipSetup, noGit bool

	cmd := &cobra.Command{
		Use:       "add <web|android|ios>",
		Short:     "Add a client (full editable source) next to the server",
		Args:      cobra.ExactArgs(1),
		ValidArgs: []string{"web", "android", "ios"},
		RunE: func(cmd *cobra.Command, args []string) error {
			target := strings.ToLower(args[0])
			if err := validTarget(target); err != nil {
				return err
			}
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			if m.has(target) {
				return fmt.Errorf("the %s client is already added", target)
			}
			dst := clientDir(root, target)
			if dirExists(dst) {
				return fmt.Errorf("%s already exists", dst)
			}

			switch target {
			case "android":
				if pkg == "" {
					pkg = "com.example." + m.AppName
				}
				if !reAndroid.MatchString(pkg) {
					return fmt.Errorf("invalid Android package %q (e.g. com.myshop.app)", pkg)
				}
			case "ios":
				if bundle == "" {
					bundle = "com.example." + strings.ReplaceAll(m.AppName, "_", "-")
				}
				if !reBundle.MatchString(bundle) {
					return fmt.Errorf("invalid bundle id prefix %q (letters, digits, hyphens, e.g. com.myshop)", bundle)
				}
			}

			local, err := localFrom(m, from)
			if err != nil {
				return err
			}
			src, ver, err := resolveClient(m, target, local, clientVersion)
			if err != nil {
				return err
			}

			fmt.Printf("Adding %s client %s (flare-%s-client/)...\n", target, ver, target)
			if err := copyDir(filepath.Join(src.Root, "flare-"+target+"-client"), dst); err != nil {
				return fmt.Errorf("copying client: %w", err)
			}

			c := &Client{Version: ver}
			switch target {
			case "web":
				_ = writeIfMissing(filepath.Join(dst, ".gitignore"), webGitignore)
				if !skipSetup {
					step("npm install && npm run build ...")
					if err := run(dst, "npm", "install"); err != nil {
						warn("npm install failed: %v", err)
					} else if err := run(dst, "npm", "run", "build"); err != nil {
						warn("npm run build failed: %v", err)
					}
				}
			case "android":
				if err := configureAndroid(dst, pkg, m.AppName); err != nil {
					return err
				}
				_ = writeIfMissing(filepath.Join(dst, ".gitignore"), androidGitignore)
				c.Package = pkg
			case "ios":
				if err := configureIOS(dst, bundle); err != nil {
					return err
				}
				c.Bundle = bundle
				if !skipSetup && runtime.GOOS == "darwin" {
					if hasCmd("xcodegen") {
						step("xcodegen generate ...")
						if err := run(dst, "xcodegen", "generate"); err != nil {
							warn("xcodegen failed: %v", err)
						}
					} else {
						warn("install XcodeGen (brew install xcodegen), then run `xcodegen generate` in %s", dst)
					}
				}
			}

			if m.Clients == nil {
				m.Clients = map[string]*Client{}
			}
			m.Clients[target] = c
			if err := saveManifest(root, m); err != nil {
				return err
			}
			if !noGit {
				gitInit(dst, "Initial "+target+" client "+ver)
			}
			fmt.Printf("%s client added. Start it with: flare run %s\n", target, target)
			return nil
		},
	}
	f := cmd.Flags()
	f.StringVar(&from, "from", "", "local Flare checkout (dev-mode workspaces; also $FLARE_REPO)")
	f.StringVar(&clientVersion, "client-version", "", "tag to take the client from (default: your workspace's Flare version)")
	f.StringVar(&pkg, "package", "", "Android applicationId, e.g. com.myshop.app")
	f.StringVar(&bundle, "bundle-id", "", "iOS bundleIdPrefix, e.g. com.myshop")
	f.BoolVar(&skipSetup, "skip-setup", false, "skip npm install / xcodegen")
	f.BoolVar(&noGit, "no-git", false, "do not git init the client folder")
	return cmd
}

const oldAndroidPkg = "com.example.flare_android_client"

// configureAndroid renames the package ONLY inside app/ (the user-owned module).
// flareclient/ stays byte-identical to the release so client upgrades do not conflict.
func configureAndroid(androidDir, newPkg, appName string) error {
	appDir := filepath.Join(androidDir, "app")
	err := filepath.WalkDir(appDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil || !isText(data) {
			return err
		}
		s := strings.ReplaceAll(string(data), oldAndroidPkg, newPkg)
		if filepath.Base(path) == "strings.xml" {
			s = strings.ReplaceAll(s, ">flare-android-client<", ">"+appName+"<")
		}
		if s == string(data) {
			return nil
		}
		return os.WriteFile(path, []byte(s), 0o644)
	})
	if err != nil {
		return fmt.Errorf("configuring Android package: %w", err)
	}

	// Move the Java package folder so the directory matches the `package` line.
	javaRoot := filepath.Join(appDir, "src", "main", "java")
	oldDir := filepath.Join(javaRoot, filepath.FromSlash(strings.ReplaceAll(oldAndroidPkg, ".", "/")))
	newDir := filepath.Join(javaRoot, filepath.FromSlash(strings.ReplaceAll(newPkg, ".", "/")))
	if newDir == oldDir || !dirExists(oldDir) {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(newDir), 0o755); err != nil {
		return err
	}
	if err := os.Rename(oldDir, newDir); err != nil {
		return fmt.Errorf("moving %s -> %s: %w", oldDir, newDir, err)
	}
	for d := filepath.Dir(oldDir); d != javaRoot && strings.HasPrefix(d, javaRoot); d = filepath.Dir(d) {
		if os.Remove(d) != nil { // stops at the first non-empty folder
			break
		}
	}
	return nil
}

var bundlePrefixRe = regexp.MustCompile(`(?m)^(\s*bundleIdPrefix:\s*).*$`)

func configureIOS(iosDir, prefix string) error {
	p := filepath.Join(iosDir, "project.yml")
	data, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	if !bundlePrefixRe.Match(data) {
		return fmt.Errorf("no bundleIdPrefix found in %s", p)
	}
	return os.WriteFile(p, bundlePrefixRe.ReplaceAll(data, []byte("${1}"+prefix)), 0o644)
}