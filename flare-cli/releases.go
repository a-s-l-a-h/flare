package main

import (
	"fmt"

	"github.com/spf13/cobra"
)

func releasesCmd() *cobra.Command {
	var limit, page int
	var repo string
	cmd := &cobra.Command{
		Use:     "releases",
		Aliases: []string{"tags"},
		Short:   "List available Flare versions (git tags on GitHub)",
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			cur := ""
			if _, m, err := loadManifest(); err == nil {
				cur = m.FlareVersion
				if repo == "" {
					repo = m.SourceRepo
				}
			}
			if repo == "" {
				repo = defaultRepo
			}
			if limit < 1 {
				limit = 10
			}
			if page < 1 {
				page = 1
			}
			tags, err := listTags(repo)
			if err != nil {
				return err
			}
			if len(tags) == 0 {
				fmt.Println("No tags found on github.com/" + repo)
				return nil
			}
			start := (page - 1) * limit
			if start >= len(tags) {
				return fmt.Errorf("page %d is empty (%d tags total)", page, len(tags))
			}
			end := min(start+limit, len(tags))
			fmt.Printf("Versions of github.com/%s (newest first):\n\n", repo)
			for i, t := range tags[start:end] {
				note := ""
				if start+i == 0 {
					note += " (latest)"
				}
				if t == cur {
					note += " <- your workspace"
				}
				fmt.Printf("  %s%s\n", t, note)
			}
			fmt.Printf("\nShowing %d-%d of %d.", start+1, end, len(tags))
			if end < len(tags) {
				fmt.Printf(" Next: flare releases --page %d", page+1)
			}
			fmt.Println("\nUse one with:  flare create <name> --version <tag>")
			return nil
		},
	}
	f := cmd.Flags()
	f.IntVar(&limit, "limit", 10, "tags per page")
	f.IntVar(&page, "page", 1, "page number")
	f.StringVar(&repo, "repo", "", "GitHub owner/name (default: workspace repo or "+defaultRepo+")")
	return cmd
}