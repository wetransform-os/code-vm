package guest

import (
	"encoding/json"
	"sort"
	"strings"
	"testing"
)

func TestDataFilesMapsGuestPaths(t *testing.T) {
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	if len(files) == 0 {
		t.Fatal("DataFiles returned nothing")
	}
	byPath := map[string]DataFile{}
	paths := []string{}
	for _, f := range files {
		byPath[f.Path] = f
		paths = append(paths, f.Path)
	}
	if !sort.StringsAreSorted(paths) {
		t.Errorf("DataFiles must be sorted by Path, got %v", paths)
	}
	for _, want := range []struct {
		path  string
		perms string
	}{
		{"/usr/local/bin/sandbox-exec", "0755"},
		{"/usr/local/lib/sandbox/provision-system.sh", "0755"},
		{"/etc/systemd/system/sandbox-boot.service", "0644"},
		{"/etc/systemd/system/sandbox-egress-early.service", "0644"},
		{"/usr/local/lib/sandbox/early-egress.sh", "0755"},
		{"/usr/local/lib/sandbox/register-browser-mcp.sh", "0755"},
		{"/usr/local/lib/sandbox/agent-login-gate.sh", "0755"},
		{"/usr/local/lib/sandbox/install-browser-mcp.sh", "0755"},
		{"/usr/local/lib/sandbox/fetch-browser-mcp.sh", "0755"},
		{"/etc/systemd/system/sandbox-browser-install.service", "0644"},
		{BrowserMCPPackageDir + "/package.json", "0644"},
		{BrowserMCPPackageDir + "/package-lock.json", "0644"},
		{"/usr/local/share/sandbox-config/.claude/settings.json", "0444"},
	} {
		f, ok := byPath[want.path]
		if !ok {
			t.Errorf("missing guest path %s", want.path)
			continue
		}
		if f.Permissions != want.perms {
			t.Errorf("%s permissions = %s, want %s", want.path, f.Permissions, want.perms)
		}
		if f.Content == "" {
			t.Errorf("%s has empty content", want.path)
		}
	}
}

func TestLimaTemplateIsPresent(t *testing.T) {
	tpl, err := LimaTemplate()
	if err != nil {
		t.Fatalf("LimaTemplate: %v", err)
	}
	if tpl == "" {
		t.Fatal("LimaTemplate is empty")
	}
}

func TestApplyProfilesScriptIsDelivered(t *testing.T) {
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	for _, f := range files {
		if f.Path == "/usr/local/lib/sandbox/apply-profiles.sh" {
			if f.Permissions != "0755" {
				t.Errorf("apply-profiles.sh permissions = %s, want 0755", f.Permissions)
			}
			return
		}
	}
	t.Error("apply-profiles.sh is not delivered to the guest")
}

func TestInstallUserFileScriptIsDelivered(t *testing.T) {
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	for _, f := range files {
		if f.Path == "/usr/local/lib/sandbox/install-user-file.sh" {
			if f.Permissions != "0755" {
				t.Errorf("install-user-file.sh permissions = %s, want 0755", f.Permissions)
			}
			return
		}
	}
	t.Error("install-user-file.sh is not delivered to the guest")
}

// ConfigFiles feeds the live re-apply path (`code-vm config apply`), which
// must deliver exactly what lock-settings.sh consumes at boot: the canonical
// config tree, and nothing that only the boot path may touch (scripts, units).
func TestConfigFilesSelectsOnlyTheCanonicalConfigTree(t *testing.T) {
	files, err := ConfigFiles()
	if err != nil {
		t.Fatalf("ConfigFiles: %v", err)
	}
	if len(files) == 0 {
		t.Fatal("ConfigFiles returned nothing")
	}
	found := false
	for _, f := range files {
		if !strings.HasPrefix(f.Path, ConfigRoot+"/") {
			t.Errorf("%s is outside the config tree %s", f.Path, ConfigRoot)
		}
		if f.Path == ConfigRoot+"/.claude/settings.json" {
			found = true
			if f.Permissions != "0444" {
				t.Errorf("settings.json permissions = %s, want 0444", f.Permissions)
			}
		}
	}
	if !found {
		t.Errorf("settings.json missing from %v", files)
	}
	for _, f := range files {
		if f.Path == BrowserMCPLauncher || f.Path == "/etc/opencode/opencode.json" {
			t.Errorf("%s must not be part of the config tree", f.Path)
		}
	}
}

// Lima hands cloud-init a fresh instance-id on every boot, so with its
// default ssh_deletekeys the guest's SSH host key would change on every
// start and every ssh client (and Orca) would refuse the next connection.
func TestCloudInitKeepsHostKeysAcrossBoots(t *testing.T) {
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	for _, f := range files {
		if !strings.HasPrefix(f.Path, "/etc/cloud/cloud.cfg.d/") {
			continue
		}
		if f.Permissions != "0644" {
			t.Errorf("%s permissions = %s, want 0644", f.Path, f.Permissions)
		}
		if !strings.Contains(f.Content, "ssh_deletekeys: false") {
			t.Errorf("%s does not set ssh_deletekeys: false", f.Path)
		}
		return
	}
	t.Error("no cloud-init drop-in under /etc/cloud/cloud.cfg.d/ is delivered to the guest")
}

// virtiofsd on the host holds one file descriptor per inode the guest keeps
// cached, and the guest keeps them for as long as it has memory to spare. A
// few weeks of tree walks over node_modules exhausted virtiofsd's fd limit and
// the shared workspace stopped opening files. The trim timer is the bound.
func TestInodeCacheTrimIsDelivered(t *testing.T) {
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	byPath := map[string]DataFile{}
	for _, f := range files {
		byPath[f.Path] = f
	}
	for _, want := range []struct {
		path  string
		perms string
	}{
		{"/usr/local/lib/sandbox/trim-inode-cache.sh", "0755"},
		{"/etc/systemd/system/sandbox-inode-cache.service", "0644"},
		{"/etc/systemd/system/sandbox-inode-cache.timer", "0644"},
	} {
		f, ok := byPath[want.path]
		if !ok {
			t.Errorf("missing guest path %s", want.path)
			continue
		}
		if f.Permissions != want.perms {
			t.Errorf("%s permissions = %s, want %s", want.path, f.Permissions, want.perms)
		}
	}
	if svc, ok := byPath["/etc/systemd/system/sandbox-inode-cache.service"]; ok &&
		!strings.Contains(svc.Content, "/usr/local/lib/sandbox/trim-inode-cache.sh") {
		t.Error("sandbox-inode-cache.service does not run trim-inode-cache.sh")
	}
	if timer, ok := byPath["/etc/systemd/system/sandbox-inode-cache.timer"]; ok &&
		!strings.Contains(timer.Content, "OnUnitActiveSec=") {
		t.Error("sandbox-inode-cache.timer is not a recurring timer")
	}
}

func dataFileByPath(t *testing.T, p string) DataFile {
	t.Helper()
	files, err := DataFiles()
	if err != nil {
		t.Fatalf("DataFiles: %v", err)
	}
	for _, f := range files {
		if f.Path == p {
			return f
		}
	}
	t.Fatalf("missing guest path %s", p)
	return DataFile{}
}

// The launcher pins every flag, including the mandatory egress proxy, and the
// agent cannot edit it (root-owned, 0755).
func TestBrowserMCPLauncherIsDelivered(t *testing.T) {
	f := dataFileByPath(t, BrowserMCPLauncher)
	if f.Permissions != "0755" {
		t.Errorf("permissions = %s, want 0755", f.Permissions)
	}
	for _, want := range []string{
		// Resolved once, so a version swap mid-session cannot mix two installs.
		"ROOT=$(readlink -f /opt/playwright-mcp)",
		`PLAYWRIGHT_BROWSERS_PATH="$ROOT/browsers"`,
		`NODE="$ROOT/node/bin/node"`,
		`OUTPUT_DIR="${HOME:?}/.cache/sandbox-browser-mcp"`,
		"--isolated",
		"--headless",
		"--no-sandbox",
		`--output-dir "$OUTPUT_DIR"`,
		"--browser chromium",
		"--proxy-server 'http://localhost:3128'",
		"--proxy-bypass 'localhost,*.localhost,127.0.0.0/8,[::1]'",
		"journalctl -u sandbox-browser-install",
		// A failed install is told apart from one still running, and the
		// message names the commands the user runs on the host.
		"systemctl is-failed --quiet sandbox-browser-install",
		"code-vm admin -- sudo journalctl -u sandbox-browser-install",
		"code-vm admin -- sudo systemctl reset-failed sandbox-browser-install",
		"code-vm admin -- sudo systemctl restart sandbox-browser-install",
		// Old logs and snapshots are pruned on launch.
		"-mtime +7",
	} {
		if !strings.Contains(f.Content, want) {
			t.Errorf("launcher is missing %q", want)
		}
	}
	if strings.Contains(f.Content, `"$@"`) {
		t.Error(`launcher must not forward caller arguments ("$@")`)
	}
}

func TestOpenCodeSystemConfigRegistersBrowser(t *testing.T) {
	f := dataFileByPath(t, "/etc/opencode/opencode.json")
	if f.Permissions != "0644" {
		t.Errorf("permissions = %s, want 0644", f.Permissions)
	}
	var cfg struct {
		MCP map[string]struct {
			Type    string   `json:"type"`
			Command []string `json:"command"`
			Enabled bool     `json:"enabled"`
		} `json:"mcp"`
	}
	if err := json.Unmarshal([]byte(f.Content), &cfg); err != nil {
		t.Fatalf("opencode.json is not valid JSON: %v", err)
	}
	b, ok := cfg.MCP["browser"]
	if !ok {
		t.Fatal("mcp.browser is missing")
	}
	if len(b.Command) == 0 || b.Command[0] != BrowserMCPLauncher {
		t.Errorf("command = %v, want [%s]", b.Command, BrowserMCPLauncher)
	}
	if b.Type != "local" || !b.Enabled {
		t.Errorf("type = %q enabled = %v, want local/true", b.Type, b.Enabled)
	}
}

// The package and every transitive dependency are pinned by a lockfile that
// ships with code-vm, so nothing moves between releases.
func TestBrowserMCPLockfilePinsThePackage(t *testing.T) {
	var pkg struct {
		Dependencies map[string]string `json:"dependencies"`
	}
	if err := json.Unmarshal([]byte(dataFileByPath(t, BrowserMCPPackageDir+"/package.json").Content), &pkg); err != nil {
		t.Fatalf("package.json is not valid JSON: %v", err)
	}
	want := pkg.Dependencies["@playwright/mcp"]
	if want == "" || strings.ContainsAny(want, "^~<>=* ") {
		t.Fatalf("@playwright/mcp must be an exact version, got %q", want)
	}
	var lock struct {
		LockfileVersion int `json:"lockfileVersion"`
		Packages        map[string]struct {
			Version   string `json:"version"`
			Integrity string `json:"integrity"`
		} `json:"packages"`
	}
	if err := json.Unmarshal([]byte(dataFileByPath(t, BrowserMCPPackageDir+"/package-lock.json").Content), &lock); err != nil {
		t.Fatalf("package-lock.json is not valid JSON: %v", err)
	}
	if lock.LockfileVersion < 2 {
		t.Errorf("lockfileVersion = %d, want >= 2 (npm ci reads .packages)", lock.LockfileVersion)
	}
	if got := lock.Packages["node_modules/@playwright/mcp"].Version; got != want {
		t.Errorf("lockfile has @playwright/mcp %q, package.json pins %q", got, want)
	}
	for name, p := range lock.Packages {
		if name != "" && p.Integrity == "" {
			t.Errorf("lockfile entry %s has no integrity hash", name)
		}
	}
}

// The register and install scripts name the launcher and the package
// directory as literals; they must match the Go constants.
func TestBrowserScriptsUseTheGuestPaths(t *testing.T) {
	for _, c := range []struct{ script, want string }{
		{"/usr/local/lib/sandbox/register-browser-mcp.sh", `"command":"` + BrowserMCPLauncher + `"`},
		{"/usr/local/lib/sandbox/install-browser-mcp.sh", "PKG_DIR=" + BrowserMCPPackageDir + "\n"},
	} {
		if !strings.Contains(dataFileByPath(t, c.script).Content, c.want) {
			t.Errorf("%s does not contain %q", c.script, c.want)
		}
	}
}
