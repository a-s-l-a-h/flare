package main

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"

	"github.com/spf13/cobra"
)

// Used only when versions.json has no "sdk_core" section.
var defaultCore = map[string][]string{
	"web": {"flare-web-client/src/flareclient", "flare-web-client/src/flareclient-extensions-builtin",
		"flare-web-client/scripts", "flare-web-client/package.json"},
	"android": {"flare-android-client/flareclient", "flare-android-client/flareclient-extensions-builtin"},
	"ios":     {"flare-ios-client/FlareClient", "flare-ios-client/FlareClientExtensionsBuiltin", "flare-ios-client/Package.swift"},
}

func sdkPaths(target string, v Versions) []string {
	if p := v.SDKCore[target]; len(p) > 0 {
		return p
	}
	return defaultCore[target]
}

func cleanTree(dir string) error {
	if !hasCmd("git") {
		return nil
	}
	if output(dir, "git", "rev-parse", "--is-inside-work-tree") != "true" {
		warn("%s is not a git repo: no easy undo for this upgrade", filepath.Base(dir))
		return nil
	}
	if output(dir, "git", "status", "--porcelain", "--untracked-files=no", "--", ".") != "" {
		return fmt.Errorf("uncommitted changes in %s: commit or stash them first (so the upgrade can be reviewed/undone), or pass --allow-dirty", filepath.Base(dir))
	}
	return nil
}

// ===================================================== flare upgrade (server) ==

func upgradeCmd() *cobra.Command {
	var to, from string
	var allowDirty bool

	cmd := &cobra.Command{
		Use:   "upgrade",
		Short: "Upgrade the Flare Elixir library only (clients are never touched)",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			server := m.serverDir(root)
			if !allowDirty {
				if err := cleanTree(server); err != nil {
					return err
				}
			}
			local, err := localFrom(m, from)
			if err != nil {
				return err
			}
			next, err := resolveSource(local, m.SourceRepo, to, frameworkNeed)
			if err != nil {
				return err
			}
			if !next.Local && next.Version == m.FlareVersion {
				fmt.Printf("Already on Flare %s.\n", next.Version)
				return nil
			}
			fmt.Printf("Upgrading Flare server library %s -> %s\n", m.FlareVersion, next.Version)

			depLine := mixDepLine(m.SourceRepo, next.Version, "")
			if next.Local {
				depLine = mixDepLine("", "", filepath.Join(next.Root, "flare"))
			}
			if err := updateMixDep(server, depLine); err != nil {
				return err
			}
			step("mix.exs now points at Flare %s", next.Version)
			step("mix deps.update flare ...")
			if err := run(server, "mix", "deps.update", "flare"); err != nil {
				if err2 := run(server, "mix", "deps.get"); err2 != nil {
					warn("mix failed - run `mix deps.get` manually in %s/", m.AppName)
				}
			}

			m.FlareVersion = next.Version
			if err := saveManifest(root, m); err != nil {
				return err
			}

			// Hint only: never changes any client.
			first := true
			for t, c := range m.Clients {
				if c.Version != next.Version {
					if first {
						fmt.Println("\nYour client folders were NOT changed:")
						first = false
					}
					fmt.Printf("  %-8s is on %s  ->  flare client upgrade %s\n", t, c.Version, t)
				}
			}
			fmt.Println("\nServer upgrade complete. Review with `git diff` in the server folder.")
			return nil
		},
	}
	f := cmd.Flags()
	f.StringVar(&to, "to", "", "target Flare tag (default: latest release)")
	f.StringVar(&from, "from", "", "NEW local checkout (dev-mode workspaces; also $FLARE_REPO)")
	f.BoolVar(&allowDirty, "allow-dirty", false, "do not require a clean git tree")
	return cmd
}

// ================================================= flare client upgrade|divkit ==

func clientCmd() *cobra.Command {
	c := &cobra.Command{Use: "client", Short: "Manage client folders (explicit, never automatic)"}
	c.AddCommand(clientUpgradeCmd(), clientDivkitCmd())
	return c
}

func refreshClient(root, target string, conflicts bool) {
	if conflicts {
		warn("skipping rebuild until conflicts are resolved")
		return
	}
	dir := clientDir(root, target)
	switch target {
	case "web":
		step("rebuilding web client ...")
		if err := run(dir, "npm", "install"); err != nil {
			warn("npm install failed: %v", err)
		} else if err := run(dir, "npm", "run", "build"); err != nil {
			warn("npm run build failed: %v", err)
		}
	case "ios":
		if runtime.GOOS == "darwin" && hasCmd("xcodegen") {
			step("regenerating Xcode project ...")
			if err := run(dir, "xcodegen", "generate"); err != nil {
				warn("xcodegen failed: %v", err)
			}
		}
	}
}

func clientUpgradeCmd() *cobra.Command {
	var to, from, baseFrom string
	var allowDirty bool

	cmd := &cobra.Command{
		Use:       "upgrade <web|android|ios>",
		Short:     "Upgrade one client's SDK files with a 3-way merge (your edits are kept)",
		Args:      cobra.ExactArgs(1),
		ValidArgs: []string{"web", "android", "ios"},
		RunE: func(cmd *cobra.Command, args []string) error {
			target := args[0]
			if err := validTarget(target); err != nil {
				return err
			}
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			cur := m.Clients[target]
			if cur == nil {
				return fmt.Errorf("the %s client is not added (flare add %s)", target, target)
			}
			dir := clientDir(root, target)
			if !allowDirty {
				if err := cleanTree(dir); err != nil {
					return err
				}
			}

			local, err := localFrom(m, from)
			if err != nil {
				return err
			}
			if m.DevMode && baseFrom == "" {
				return fmt.Errorf("dev-mode workspace: also pass --base-from <OLD checkout>")
			}
			next, nextVer, err := resolveClient(m, target, local, to)
			if err != nil {
				return err
			}
			if !m.DevMode && nextVer == cur.Version {
				fmt.Printf("%s client is already on %s.\n", target, cur.Version)
				return nil
			}

			var base *Source
			if m.DevMode {
				base, err = resolveSource(baseFrom, "", "", clientNeed(target))
			} else {
				base, err = resolveSource("", m.SourceRepo, cur.Version, clientNeed(target))
			}
			if err != nil {
				return fmt.Errorf("resolving base client %s: %w", cur.Version, err)
			}

			fmt.Printf("Upgrading %s client %s -> %s (3-way merge)\n", target, cur.Version, nextVer)
			sum := threeWay(root, base.Root, next.Root, sdkPaths(target, readVersions(next.Root)), cur.Version, nextVer)

			cur.Version = nextVer
			if err := saveManifest(root, m); err != nil {
				return err
			}
			printSummary(sum)
			refreshClient(root, target, len(sum.conflicts) > 0)
			if len(sum.conflicts) > 0 {
				return fmt.Errorf("finished with %d conflict(s): resolve the markers, then commit", len(sum.conflicts))
			}
			fmt.Println("\nClient upgrade complete. Review with `git diff` in the client folder, then commit.")
			return nil
		},
	}
	f := cmd.Flags()
	f.StringVar(&to, "to", "", "target client version, e.g. 1.3.0 (default: recommended for your Flare version)")
	f.StringVar(&from, "from", "", "NEW local checkout (dev-mode workspaces)")
	f.StringVar(&baseFrom, "base-from", "", "OLD local checkout used as merge base (dev-mode workspaces)")
	f.BoolVar(&allowDirty, "allow-dirty", false, "do not require a clean git tree")
	return cmd
}

var divkitVerRe = regexp.MustCompile(`^\d+\.\d+\.\d+$`)

func clientDivkitCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "divkit <version>",
		Short: "Pin DivKit to one version in every added client, e.g. 33.0.0",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ver := args[0]
			if !divkitVerRe.MatchString(ver) {
				return fmt.Errorf("%q is not a valid version (e.g. 33.0.0)", ver)
			}
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			targets := []struct{ name, file, pattern string }{
				{"android", "flare-android-client/flareclient/build.gradle", `(divkit_version\s*=\s*")[^"]+(")`},
				{"ios", "flare-ios-client/Package.swift", `(divkit-ios\.git",\s*exact:\s*")[^"]+(")`},
				{"web", "flare-web-client/package.json", `("@divkitframework/divkit"\s*:\s*")[^"]+(")`},
			}
			done := 0
			for _, t := range targets {
				if !m.has(t.name) {
					continue
				}
				p := filepath.Join(root, filepath.FromSlash(t.file))
				data, err := os.ReadFile(p)
				if err != nil {
					return err
				}
				re := regexp.MustCompile(t.pattern)
				if !re.Match(data) {
					return fmt.Errorf("could not find the DivKit version in %s - has the file format changed?", t.file)
				}
				if err := os.WriteFile(p, re.ReplaceAll(data, []byte("${1}"+ver+"${2}")), 0o644); err != nil {
					return err
				}
				step("DivKit %s set in %s", ver, t.file)
				done++
			}
			if done == 0 {
				return fmt.Errorf("no clients added yet")
			}
			m.DivKitVersion = ver
			if err := saveManifest(root, m); err != nil {
				return err
			}
			if m.has("ios") {
				warn("iOS: vgsl in Package.swift must stay compatible with DivKit %s - check the build", ver)
			}
			for _, t := range []string{"web", "ios"} {
				if m.has(t) {
					refreshClient(root, t, false)
				}
			}
			return nil
		},
	}
}

// ============================================================ 3-way merging ==

type summary struct{ added, updated, merged, conflicts, removed, kept, errs []string }

func listFiles(root, rel string) []string {
	abs := filepath.Join(root, filepath.FromSlash(rel))
	st, err := os.Stat(abs)
	if err != nil {
		return nil
	}
	if !st.IsDir() {
		return []string{filepath.FromSlash(rel)}
	}
	var out []string
	_ = filepath.WalkDir(abs, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if path != abs && skipDirs[d.Name()] {
				return filepath.SkipDir
			}
			return nil
		}
		if skipFile(d.Name()) {
			return nil
		}
		if r, err := filepath.Rel(root, path); err == nil {
			out = append(out, r)
		}
		return nil
	})
	return out
}

// base = the version you upgrade FROM, project = your files (possibly edited),
// next = the version you upgrade TO. All paths are relative to each root.
func threeWay(project, base, next string, paths []string, baseLabel, nextLabel string) *summary {
	s := &summary{}
	nextSet := map[string]bool{}
	var nextList []string
	for _, p := range paths {
		for _, f := range listFiles(next, p) {
			if !nextSet[f] {
				nextSet[f] = true
				nextList = append(nextList, f)
			}
		}
	}
	sort.Strings(nextList)
	for _, rel := range nextList {
		mergeOne(project, base, next, rel, baseLabel, nextLabel, s)
	}

	// Files that existed in the old version but were deleted upstream.
	seen := map[string]bool{}
	for _, p := range paths {
		for _, rel := range listFiles(base, p) {
			if nextSet[rel] || seen[rel] {
				continue
			}
			seen[rel] = true
			cur, _ := os.ReadFile(filepath.Join(project, rel))
			old, _ := os.ReadFile(filepath.Join(base, rel))
			if cur == nil {
				continue
			}
			if bytes.Equal(cur, old) {
				if os.Remove(filepath.Join(project, rel)) == nil {
					s.removed = append(s.removed, rel)
				}
			} else {
				s.kept = append(s.kept, rel+"  (removed upstream, but you edited it - kept)")
			}
		}
	}
	return s
}

func mergeOne(project, base, next, rel, bl, nl string, s *summary) {
	cur, bas, nxt := filepath.Join(project, rel), filepath.Join(base, rel), filepath.Join(next, rel)
	nextB, err := os.ReadFile(nxt)
	if err != nil {
		s.errs = append(s.errs, rel+": "+err.Error())
		return
	}
	curB, curErr := os.ReadFile(cur)
	baseB, baseErr := os.ReadFile(bas)

	if curErr != nil { // you do not have this file
		if baseErr == nil { // you deleted it on purpose - do not resurrect
			if !bytes.Equal(baseB, nextB) {
				s.kept = append(s.kept, rel+"  (deleted by you, changed upstream - not restored)")
			}
			return
		}
		if err := copyFile(nxt, cur); err != nil {
			s.errs = append(s.errs, rel+": "+err.Error())
			return
		}
		s.added = append(s.added, rel)
		return
	}
	if bytes.Equal(curB, nextB) {
		return
	}
	if baseErr != nil { // new upstream file that you also created: merge against an empty base
		empty, err := os.CreateTemp("", "flare-empty-*")
		if err != nil {
			s.errs = append(s.errs, rel+": "+err.Error())
			return
		}
		name := empty.Name()
		empty.Close()
		defer os.Remove(name)
		gitMerge(cur, name, nxt, rel, bl, nl, s)
		return
	}
	if bytes.Equal(baseB, nextB) { // Flare did not change it
		return
	}
	if bytes.Equal(curB, baseB) { // you never edited it: fast-forward
		if err := copyFile(nxt, cur); err != nil {
			s.errs = append(s.errs, rel+": "+err.Error())
			return
		}
		s.updated = append(s.updated, rel)
		return
	}
	gitMerge(cur, bas, nxt, rel, bl, nl, s) // both sides changed it
}

// git merge-file edits `cur` in place. Exit 0 = clean, 1..127 = number of conflicts.
func gitMerge(cur, base, next, rel, bl, nl string, s *summary) {
	cmd := exec.Command("git", "merge-file",
		"-L", "YOUR CODE", "-L", "BASE ("+bl+")", "-L", "FLARE ("+nl+")", cur, base, next)
	out, err := cmd.CombinedOutput()
	if err == nil {
		s.merged = append(s.merged, rel)
		return
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) && ee.ExitCode() > 0 && ee.ExitCode() < 128 {
		s.conflicts = append(s.conflicts, rel)
		return
	}
	s.errs = append(s.errs, fmt.Sprintf("%s: %v %s", rel, err, string(out)))
}

func printSummary(s *summary) {
	fmt.Println("\nMerge summary")
	fmt.Println("-------------")
	fmt.Printf("  Added (new upstream files)    : %d\n", len(s.added))
	fmt.Printf("  Updated (you had no edits)    : %d\n", len(s.updated))
	fmt.Printf("  Auto-merged (your edits kept) : %d\n", len(s.merged))
	fmt.Printf("  Removed upstream              : %d\n", len(s.removed))
	fmt.Printf("  CONFLICTS                     : %d\n", len(s.conflicts))
	list := func(title, mark string, items []string) {
		if len(items) == 0 {
			return
		}
		fmt.Println("\n" + title)
		for _, f := range items {
			fmt.Printf("  %s %s\n", mark, f)
		}
	}
	list("Auto-merged (skim the diff):", "M", s.merged)
	list("Kept (needs your attention):", "?", s.kept)
	list("Errors (file left untouched):", "x", s.errs)
	list("CONFLICTS - resolve the <<<<<<< / ======= / >>>>>>> markers:", "!", s.conflicts)
}