package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"github.com/satori/go.uuid"
	"gitlab.com/noop.nu/srv"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

type payload struct {
	IDS   []string `json:"ids"`
	OS    string   `json:"os"`
	Depth int      `json:"depth"`
}

type arrayFlag []string

type H map[string]srv.Handler

func (i *arrayFlag) String() string {
	return strings.Join(*i, ",")
}

func (i *arrayFlag) Set(value string) error {
	*i = append(*i, value)
	return nil
}

// Set at build time (-ldflags -X main.COMMIT_SHA=…); reported by /commit so CI
// (and anyone else) can verify which revision a box is actually running.
var COMMIT_SHA string

// Recent builds, so /status/<id> can report running/done/error without the CMS
// scraping the log. Entries for finished builds are kept for a day (the builds
// themselves live that long) and swept on new builds.
type build_rec struct {
	state    string
	zip      string
	detail   string
	finished time.Time
}

var (
	builds_mu sync.Mutex
	builds    = map[string]*build_rec{}
)

var (
	roles      arrayFlag
	pubkeyfile string
	jwksfile   string
	socket     string
	tmpdir     string
	script     string
)

func _check(w http.ResponseWriter, r *http.Request) {
	c, err := auth_check(r, roles)
	if err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}

	granted := ""
	if roles := c.roles(); len(roles) > 0 {
		granted = roles[0]
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{
		"role":  granted,
		"user":  c.user(),
		"email": c.Email,
	})
}

func _commit(w http.ResponseWriter, r *http.Request) {
	fmt.Fprintf(w, COMMIT_SHA)
}

func _build(w http.ResponseWriter, r *http.Request) {
	if _, err := auth_check(r, roles); err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}

	var p = payload{}

	err := json.NewDecoder(r.Body).Decode(&p)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	id := uuid.NewV4().String()

	// Register synchronously so /status/<id> answers from the moment the
	// caller learns the id (the goroutine only updates the record at the end).
	builds_mu.Lock()
	builds[id] = &build_rec{state: "running"}
	builds_mu.Unlock()

	// The export is built with the requester's own permissions, so hand their
	// token down to the build instead of relying on a shared token in the
	// offroad workspace. It travels in the child's environment, not in argv:
	// /proc/<pid>/cmdline (what ps shows) is world-readable, /proc/<pid>/environ
	// is only readable by the same user. Note the offroad makefile includes its
	// .env after the environment, so a token there would still win.
	token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")

	go build(p, id, token)

	io.WriteString(w, fmt.Sprintf(`{ "id": "%s" }`, id))
}

func build(p payload, id string, token string) {
	defer func() {
		builds_mu.Lock()
		defer builds_mu.Unlock()

		// The build script's last log line is the artifact's path — the same
		// line the CMS shows as the download link.
		if line := last_log_line(tmpdir + "/" + id + ".log"); strings.HasSuffix(line, ".zip") {
			builds[id].state = "done"
			builds[id].zip = line
		} else {
			builds[id].state = "error"
			builds[id].detail = line
		}
		builds[id].finished = time.Now()

		// Sweep finished records older than a day (or if the map balloons).
		if len(builds) > 100 {
			for k, v := range builds {
				if v.state != "running" && time.Since(v.finished) > 24*time.Hour {
					delete(builds, k)
				}
			}
		}
	}()

	file, _ := os.Create(tmpdir + "/" + id)
	defer file.Close()

	outfile, _ := os.Create(tmpdir + "/" + id + ".log")
	defer outfile.Close()

	io.WriteString(file, strings.Join(p.IDS, "\n")+"\n")

	cmd := exec.Command(script, tmpdir, id, p.OS)
	if token != "" {
		cmd.Env = append(os.Environ(), "OFFROAD_TOKEN="+token)
	}
	cmd.Stdout = outfile
	cmd.Stderr = outfile

	err := cmd.Run()
	if err != nil {
		fmt.Println(err)
	}

	if werr, ok := err.(*exec.ExitError); ok {
		if s := werr.Error(); s != "0" {
			fmt.Println("Got:", s)
		}
	}
}

// Last non-empty line of the build log (its tail, in practice).
func last_log_line(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil || st.Size() == 0 {
		return ""
	}

	off := int64(0)
	if st.Size() > 4096 {
		off = st.Size() - 4096
	}

	buf := make([]byte, st.Size()-off)
	if _, err := f.ReadAt(buf, off); err != nil && err != io.EOF {
		return ""
	}

	lines := strings.Split(strings.ReplaceAll(string(buf), "\r", ""), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if s := strings.TrimSpace(lines[i]); s != "" {
			return s
		}
	}

	return ""
}

// GET /status/<id> — how the CMS follows a build without scraping the log:
// { "id", "state": running|done|error, "zip" (done), "detail" (last log line) }.
// Memory first; after a restart the same answer is reconstructed from the log
// the build left behind.
func _status(w http.ResponseWriter, r *http.Request) {
	if _, err := auth_check(r, roles); err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}

	w.Header().Set("Content-Type", "application/json")

	id := strings.Trim(strings.TrimPrefix(r.URL.Path, "/status/"), "/")
	if id == "" || strings.Contains(id, "/") {
		http.Error(w, `{"error":"bad build id"}`, http.StatusBadRequest)
		return
	}

	builds_mu.Lock()
	rec, ok := builds[id]
	builds_mu.Unlock()

	if !ok {
		logline := last_log_line(tmpdir + "/" + id + ".log")
		if _, err := os.Stat(tmpdir + "/" + id + ".log"); os.IsNotExist(err) {
			http.Error(w, `{"error":"unknown build"}`, http.StatusNotFound)
			return
		}
		if strings.HasSuffix(logline, ".zip") {
			rec = &build_rec{state: "done", zip: logline, detail: logline}
		} else {
			rec = &build_rec{state: "running", detail: logline}
		}
	}

	out := map[string]string{"id": id, "state": rec.state}
	if rec.zip != "" {
		out["zip"] = rec.zip
	}
	if rec.detail != "" {
		out["detail"] = rec.detail
	}
	json.NewEncoder(w).Encode(out)
}

func system_check() {
	fmt.Printf("Allowed role claims: %s\n", roles)

	if pubkeyfile == "" && jwksfile == "" {
		panic("-pubkey or -jwks is required")
	}

	if err := auth_setup(pubkeyfile, jwksfile); err != nil {
		panic(err)
	}

	fmt.Printf("Public key: %s, JWKS: %s\n", pubkeyfile, jwksfile)

	_, err := os.Stat(script)
	if os.IsNotExist(err) {
		panic("THE script does not exist")
	}

	fmt.Printf("Departer script: %s\n", script)

	_, err = os.Stat(tmpdir)
	if os.IsNotExist(err) {
		log.Println(errors.New("Specified temporary directory does not exist. Creating..."))
		os.Mkdir(tmpdir, 0755)
	}

	t, err := os.Open(tmpdir)
	if err != nil {
		log.Fatal(errors.New("Specified temporary directory (still) does not exist!"))
	}
	t.Close()

	fmt.Printf("Temporary directory: %s\n", tmpdir)
}

func parse_flags() {
	flag.Var(&roles, "role", "Roles permitted in the JWT claims")
	flag.StringVar(&pubkeyfile, "pubkey", "", "Public key file to check JWTs")
	flag.StringVar(&jwksfile, "jwks", "", "JWKS document (path or address) to check JWTs against; covers RS256 (legacy) and ES256 (Supabase)")
	flag.StringVar(&socket, "socket", "/tmp/departer-server.sock", "UNIX Socket file")
	flag.StringVar(&tmpdir, "tmpdir", "/tmp/departer", "Temporary directory")
	flag.StringVar(&script, "script", "./departer.sh", "THE script")

	flag.Parse()
}

func main() {
	parse_flags()

	system_check()

	// srv verifies RS256 only, which rejects Supabase Auth's ES256 before a
	// handler runs: the handlers check tokens with auth_check instead.
	routes := []srv.Route{
		{Path: "/build", Roles: nil, Methods: H{"POST": _build}},
		{Path: "/check", Roles: nil, Methods: H{"GET": _check}},
		{Path: "/commit", Roles: nil, Methods: H{"GET": _commit}},
		{Path: "/status/", Roles: nil, Methods: H{"GET": _status}},
	}

	srv.Run(socket, routes, "")
}
