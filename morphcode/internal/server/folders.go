package server

import (
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// homeFoldersAskingConsent are the home folders macOS guards with a consent prompt. Listing the home folder
// does not look inside them, so opening the folder picker on a phone raises no prompt on the Mac. The member
// opens one of them on purpose, and macOS may ask then.
var homeFoldersAskingConsent = map[string]bool{"Desktop": true, "Documents": true, "Downloads": true}

// isLocalMacBridge reports whether this daemon is the bridge the Morph app runs on a member's Mac.
func (s *Server) isLocalMacBridge() bool {
	return s.opts.HostRuntime == "local-mac-bridge"
}

// macFolder is one folder a phone can open, or pick as a project folder, on its Mac.
type macFolder struct {
	Name      string `json:"name"`
	Path      string `json:"path"`
	IsGitRepo bool   `json:"isGitRepo"`
}

// handleListFolders lists the folders inside one folder of this Mac, so a phone can pick a project folder on the
// Mac it reaches through Morph. Only the Mac bridge answers, and only inside the home folder. Hidden folders,
// Library, files and links stay out.
func (s *Server) handleListFolders(w http.ResponseWriter, r *http.Request) {
	if !s.isLocalMacBridge() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "folders_not_available"})
		return
	}
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "home_not_found"})
		return
	}
	home = filepath.Clean(home)
	requested := strings.TrimSpace(r.URL.Query().Get("path"))
	switch {
	case requested == "" || requested == "~":
		requested = home
	case strings.HasPrefix(requested, "~/"):
		requested = filepath.Join(home, requested[2:])
	}
	dir := filepath.Clean(requested)
	if !filepath.IsAbs(dir) || !pathWithinRoot(dir, home) {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "outside_home"})
		return
	}
	entries, err := os.ReadDir(dir)
	if errors.Is(err, fs.ErrPermission) {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "folder_not_permitted"})
		return
	}
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "folder_not_found"})
		return
	}
	atHome := dir == home
	folders := []macFolder{}
	for _, entry := range entries {
		name := entry.Name()
		if !entry.IsDir() || strings.HasPrefix(name, ".") || (atHome && name == "Library") {
			continue
		}
		path := filepath.Join(dir, name)
		isGitRepo := false
		if !(atHome && homeFoldersAskingConsent[name]) {
			_, statErr := os.Stat(filepath.Join(path, ".git"))
			isGitRepo = statErr == nil
		}
		folders = append(folders, macFolder{Name: name, Path: path, IsGitRepo: isGitRepo})
	}
	sort.Slice(folders, func(i, j int) bool {
		return strings.ToLower(folders[i].Name) < strings.ToLower(folders[j].Name)
	})
	parent := ""
	if !atHome {
		parent = filepath.Dir(dir)
	}
	writeJSON(w, http.StatusOK, map[string]any{"path": dir, "parent": parent, "home": home, "folders": folders})
}
