package main

import (
	"archive/tar"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"gopkg.in/yaml.v3"
)

// Overwritten by GoReleaser: -X main.defaultRepo=owner/name
var defaultRepo = "a-s-l-a-h/flare"

const manifestFile = "flare.yaml"

// ---------------------------------------------------------------- manifest --

// Client records one added client (web / android / ios).
type Client struct {
	Version string `yaml:"version"`
	Dir     string `yaml:"dir,omitempty"`              // relative to the workspace root, or absolute
	Package string `yaml:"package,omitempty"`          // android applicationId
	Bundle  string `yaml:"bundle_id_prefix,omitempty"` // ios bundleIdPrefix
}

type Manifest struct {
	AppName       string             `yaml:"app_name"`
	ModulePrefix  string             `yaml:"module_prefix"`
	FlareVersion  string             `yaml:"flare_version"` // server library tag, e.g. v0.5.0
	DivKitVersion string             `yaml:"divkit_version"`
	SourceRepo    string             `yaml:"source_repo"`
	DevMode       bool               `yaml:"dev_mode,omitempty"` // created from a local checkout
	Clients       map[string]*Client `yaml:"clients,omitempty"`
}

func (m *Manifest) has(target string) bool { return m.Clients[target] != nil }

// Workspace layout: <root>/flare.yaml, <root>/<app>/ (Phoenix), <root>/flare-<t>-client/
func (m *Manifest) serverDir(root string) string { return filepath.Join(root, m.AppName) }

// clientDir resolves the folder recorded in flare.yaml (older workspaces fall back to flare-<t>-client).
func (m *Manifest) clientDir(root, target string) string {
	if c := m.Clients[target]; c != nil && c.Dir != "" {
		if filepath.IsAbs(c.Dir) {
			return c.Dir
		}
		return filepath.Join(root, filepath.FromSlash(c.Dir))
	}
	return filepath.Join(root, "flare-"+target+"-client")
}

var reFolder = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// <app>-flare-<target>-client-<version>
func clientFolderName(appName, target, version string) string {
	v := reFolder.ReplaceAllString(strings.TrimSpace(version), "-")
	if v == "" {
		v = "local"
	}
	return fmt.Sprintf("%s-flare-%s-client-%s", appName, target, v)
}

func saveManifest(root string, m *Manifest) error {
	b, err := yaml.Marshal(m)
	if err != nil {
		return err
	}
	header := "# Flare project manifest - managed by the `flare` CLI. Commit this file.\n"
	return os.WriteFile(filepath.Join(root, manifestFile), append([]byte(header), b...), 0o644)
}

// loadManifest walks up from the current folder until it finds flare.yaml.
// Returns the WORKSPACE root (the folder that contains flare.yaml).
func loadManifest() (string, *Manifest, error) {
	dir, err := os.Getwd()
	if workspaceFlag != "" {
		dir, err = expandPath(workspaceFlag)
	}
	if err != nil {
		return "", nil, err
	}
	for {
		p := filepath.Join(dir, manifestFile)
		if fileExists(p) {
			b, err := os.ReadFile(p)
			if err != nil {
				return "", nil, err
			}
			var m Manifest
			if err := yaml.Unmarshal(b, &m); err != nil {
				return "", nil, fmt.Errorf("parsing %s: %w", manifestFile, err)
			}
			if m.AppName == "" || m.FlareVersion == "" {
				return "", nil, fmt.Errorf("%s is missing app_name or flare_version", manifestFile)
			}
			return dir, &m, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", nil, fmt.Errorf("no %s found here or in a parent folder - run inside a Flare workspace", manifestFile)
		}
		dir = parent
	}
}

// ------------------------------------------------------------ versions.json --

type Versions struct {
	FlareVersion  string              `json:"flare_version"`
	DivKitVersion string              `json:"divkit_version"`
	SDKCore       map[string][]string `json:"sdk_core"`
}

func readVersions(root string) Versions {
	var v Versions
	if data, err := os.ReadFile(filepath.Join(root, "versions.json")); err == nil {
		_ = json.Unmarshal(data, &v)
	}
	return v
}

var gradleDivKitRe = regexp.MustCompile(`divkit_version\s*=\s*"([^"]+)"`)

func detectDivKit(root string) string {
	if v := readVersions(root).DivKitVersion; v != "" {
		return v
	}
	data, err := os.ReadFile(filepath.Join(root, "flare-android-client", "flareclient", "build.gradle"))
	if err != nil {
		return ""
	}
	if m := gradleDivKitRe.FindSubmatch(data); m != nil {
		return string(m[1])
	}
	return ""
}

// ------------------------------------------------------------------ source --

// Source is a tree on disk: a local checkout or a cached GitHub tag.
type Source struct {
	Root    string
	Version string // the git tag, or "local"
	Local   bool
}

var frameworkNeed = []string{"flare/mix.exs", "flare_app_template/mix.exs"}

func clientNeed(target string) []string { return []string{"flare-" + target + "-client"} }

func hasAll(dir string, need []string) bool {
	for _, p := range need {
		if _, err := os.Stat(filepath.Join(dir, filepath.FromSlash(p))); err != nil {
			return false
		}
	}
	return true
}

func normalizeTag(v string) string {
	v = strings.TrimSpace(v)
	if v != "" && v[0] >= '0' && v[0] <= '9' {
		return "v" + v
	}
	return v
}

var repoRe = regexp.MustCompile(`^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$`)

func resolveSource(local, repo, tag string, need []string) (*Source, error) {
	if local != "" {
		abs, err := filepath.Abs(local)
		if err != nil {
			return nil, err
		}
		if !hasAll(abs, need) {
			return nil, fmt.Errorf("%s is not a valid Flare checkout (needs: %s)", abs, strings.Join(need, ", "))
		}
		v := "local"
		if fv := readVersions(abs).FlareVersion; fv != "" {
			v = normalizeTag(fv)
		}
		return &Source{Root: abs, Version: v, Local: true}, nil
	}

	if repo == "" {
		repo = defaultRepo
	}
	if !repoRe.MatchString(repo) {
		return nil, fmt.Errorf("invalid repo %q (expected owner/name)", repo)
	}
	tag = normalizeTag(tag)
	if tag == "" {
		latest, err := latestTag(repo)
		if err != nil {
			return nil, fmt.Errorf("cannot find the latest release of github.com/%s: %w", repo, err)
		}
		tag = latest
	}

	dir := cacheDir(repo, tag)
	if hasAll(dir, need) {
		return &Source{Root: dir, Version: tag}, nil
	}

	step("downloading %s from github.com/%s ...", tag, repo)
	tmp := dir + ".partial" // extract here first so an interrupted download never looks valid
	_ = os.RemoveAll(tmp)
	if err := downloadTarball(repo, tag, tmp); err != nil {
		_ = os.RemoveAll(tmp)
		return nil, err
	}
	if !hasAll(tmp, need) {
		_ = os.RemoveAll(tmp)
		return nil, fmt.Errorf("github.com/%s@%s does not contain: %s", repo, tag, strings.Join(need, ", "))
	}
	_ = os.RemoveAll(dir)
	if err := os.Rename(tmp, dir); err != nil {
		return nil, err
	}
	return &Source{Root: dir, Version: tag}, nil
}

func cacheDir(repo, tag string) string {
	home := os.Getenv("FLARE_HOME")
	if home == "" {
		if h, err := os.UserHomeDir(); err == nil {
			home = filepath.Join(h, ".flare")
		} else {
			home = filepath.Join(os.TempDir(), ".flare")
		}
	}
	return filepath.Join(home, "cache", strings.ReplaceAll(repo, "/", "__"), strings.ReplaceAll(tag, "/", "_"))
}

// ------------------------------------------------------------------ GitHub --

func ghGet(url string, timeout time.Duration) (*http.Response, error) {
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "flare-cli")
	if t := os.Getenv("GITHUB_TOKEN"); t != "" {
		req.Header.Set("Authorization", "Bearer "+t)
	}
	resp, err := (&http.Client{Timeout: timeout}).Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("GET %s: HTTP %d (wrong tag? private repo or rate limit? set GITHUB_TOKEN)", url, resp.StatusCode)
	}
	return resp, nil
}

func newer(a, b [3]int) bool {
	for i := 0; i < 3; i++ {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return false
}

var verRe = regexp.MustCompile(`^v?(\d+)\.(\d+)(?:\.(\d+))?`)

func parseVer(name string) ([3]int, bool) {
	m := verRe.FindStringSubmatch(name)
	if m == nil {
		return [3]int{}, false
	}
	var v [3]int
	for i := 0; i < 3; i++ {
		v[i], _ = strconv.Atoi(m[i+1]) // missing patch -> 0
	}
	return v, true
}

// listTags returns tags newest-version-first (version-like ones first, then the rest A-Z).
// Looks at the 100 most recent tags GitHub returns.
func listTags(repo string) ([]string, error) {
	resp, err := ghGet("https://api.github.com/repos/"+repo+"/tags?per_page=100", 20*time.Second)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var raw []struct {
		Name string `json:"name"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&raw); err != nil {
		return nil, err
	}
	names := make([]string, 0, len(raw))
	for _, t := range raw {
		names = append(names, t.Name)
	}
	sort.SliceStable(names, func(i, j int) bool {
		vi, oki := parseVer(names[i])
		vj, okj := parseVer(names[j])
		if oki != okj {
			return oki
		}
		if !oki {
			return names[i] < names[j]
		}
		return newer(vi, vj)
	})
	return names, nil
}

func latestTag(repo string) (string, error) {
	names, err := listTags(repo)
	if err != nil {
		return "", err
	}
	for _, n := range names {
		if _, ok := parseVer(n); ok {
			return n, nil
		}
	}
	return "", fmt.Errorf("no version-like tag (v1.2.3) found - pass --version <tag> (see `flare releases`)")
}

// downloadTarball extracts repo@tag into dest, stripping GitHub's top-level folder.
func downloadTarball(repo, tag, dest string) error {
	resp, err := ghGet("https://api.github.com/repos/"+repo+"/tarball/"+tag, 5*time.Minute)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	gz, err := gzip.NewReader(resp.Body)
	if err != nil {
		return err
	}
	defer gz.Close()

	clean := filepath.Clean(dest)
	if err := os.MkdirAll(clean, 0o755); err != nil {
		return err
	}
	tr := tar.NewReader(gz)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		parts := strings.SplitN(filepath.ToSlash(hdr.Name), "/", 2)
		if len(parts) < 2 || parts[1] == "" {
			continue
		}
		target := filepath.Join(clean, filepath.FromSlash(parts[1]))
		if target != clean && !strings.HasPrefix(target, clean+string(os.PathSeparator)) {
			return fmt.Errorf("unsafe path in archive: %s", hdr.Name)
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			f, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, os.FileMode(hdr.Mode).Perm()|0o600)
			if err != nil {
				return err
			}
			if _, err := io.Copy(f, tr); err != nil {
				f.Close()
				return err
			}
			if err := f.Close(); err != nil {
				return err
			}
		}
	}
}