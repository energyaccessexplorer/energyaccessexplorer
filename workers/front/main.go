// eae-workers runs paver on one Machine and fronts it on a TCP port:
// /paver/... reaches its unix socket with the prefix stripped.
//
// It exits, taking paver with it, once nothing has happened for -idle: no
// request or WebSocket open, no paver job running. The platform starts the
// Machine again on the next request.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type service struct {
	name   string
	socket string
	cmd    *exec.Cmd
	proxy  *httputil.ReverseProxy
}

var (
	listen      string
	idle        time.Duration
	paverCmd    string
	paverSocket string

	active     atomic.Int64
	lastActive atomic.Int64
)

func touch() { lastActive.Store(time.Now().UnixNano()) }

func idleFor() time.Duration {
	return time.Since(time.Unix(0, lastActive.Load()))
}

func unixTransport(socket string) *http.Transport {
	return &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", socket)
		},
	}
}

func newService(name, socket string) *service {
	s := &service{name: name, socket: socket}
	s.proxy = &httputil.ReverseProxy{
		Transport: unixTransport(socket),
		Rewrite: func(r *httputil.ProxyRequest) {
			r.Out.URL.Scheme = "http"
			r.Out.URL.Host = name
			r.SetXForwarded()
		},
	}
	return s
}

func start(name, command, socket string) (*service, error) {
	os.Remove(socket)

	cmd := exec.Command(command)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}

	s := newService(name, socket)
	s.cmd = cmd
	return s, nil
}

func (s *service) waitReady(timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if c, err := net.Dial("unix", s.socket); err == nil {
			c.Close()
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	return fmt.Errorf("%s: no socket at %s after %s", s.name, s.socket, timeout)
}

func isWebSocket(r *http.Request) bool {
	return strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade") &&
		strings.EqualFold(r.Header.Get("Upgrade"), "websocket")
}

// httputil.ReverseProxy cannot carry a WebSocket over a unix socket, so the
// connection is hijacked and piped as raw bytes for as long as it lives.
func pipeWebSocket(w http.ResponseWriter, r *http.Request, socket string) {
	upstream, err := net.Dial("unix", socket)
	if err != nil {
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	defer upstream.Close()

	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "cannot hijack", http.StatusInternalServerError)
		return
	}
	client, buf, err := hj.Hijack()
	if err != nil {
		return
	}
	defer client.Close()

	if err := r.Write(upstream); err != nil {
		return
	}

	done := make(chan struct{}, 2)
	go func() { io.Copy(upstream, buf); done <- struct{}{} }()
	go func() { io.Copy(client, upstream); done <- struct{}{} }()
	<-done
}

func handler(s *service) http.HandlerFunc {
	prefix := "/" + s.name
	return func(w http.ResponseWriter, r *http.Request) {
		active.Add(1)
		touch()
		defer func() { active.Add(-1); touch() }()

		r.URL.Path = strings.TrimPrefix(r.URL.Path, prefix)
		if r.URL.Path == "" {
			r.URL.Path = "/"
		}
		r.URL.RawPath = ""

		if isWebSocket(r) {
			pipeWebSocket(w, r, s.socket)
			return
		}
		s.proxy.ServeHTTP(w, r)
	}
}

func paverBusy(c *http.Client) bool {
	resp, err := c.Get("http://paver/status")
	if err != nil {
		return true
	}
	defer resp.Body.Close()

	var s struct {
		InFlight int `json:"in_flight"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&s); err != nil {
		return true
	}
	return s.InFlight > 0
}

func stop(services []*service) {
	for _, s := range services {
		if s.cmd.Process != nil {
			s.cmd.Process.Signal(syscall.SIGTERM)
		}
	}
	done := make(chan struct{})
	go func() {
		for _, s := range services {
			s.cmd.Wait()
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		for _, s := range services {
			s.cmd.Process.Kill()
		}
	}
}

// routes serves paver under /paver/ and liveness on /healthz. Liveness is
// deliberately not activity.
func routes(paver *service) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/paver/", handler(paver))
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "ok\n")
	})
	return mux
}

func main() {
	flag.StringVar(&listen, "listen", ":8080", "address to serve on")
	flag.DurationVar(&idle, "idle", 10*time.Minute, "exit after this long with nothing to do")
	flag.StringVar(&paverCmd, "paver", "", "command that runs paver on -paver-socket")
	flag.StringVar(&paverSocket, "paver-socket", "/tmp/paver.sock", "")
	flag.Parse()

	if paverCmd == "" {
		log.Fatal("eae-workers: -paver is required")
	}

	touch()

	paver, err := start("paver", paverCmd, paverSocket)
	if err != nil {
		log.Fatal(err)
	}
	services := []*service{paver}

	for _, s := range services {
		if err := s.waitReady(2 * time.Minute); err != nil {
			stop(services)
			log.Fatal(err)
		}
	}

	exited := make(chan error, len(services))
	for _, s := range services {
		go func(s *service) {
			err := s.cmd.Wait()
			exited <- fmt.Errorf("%s exited: %v", s.name, err)
		}(s)
	}

	srv := &http.Server{Addr: listen, Handler: routes(paver)}
	go func() {
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			exited <- err
		}
	}()
	log.Printf("eae-workers: serving on %s, exiting after %s idle", listen, idle)

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT)

	status := &http.Client{Transport: unixTransport(paverSocket), Timeout: 10 * time.Second}
	tick := time.NewTicker(min(30*time.Second, idle/4))
	defer tick.Stop()

	code := 0
loop:
	for {
		select {
		case err := <-exited:
			log.Print(err)
			code = 1
			break loop
		case sig := <-signals:
			log.Printf("eae-workers: %s", sig)
			break loop
		case <-tick.C:
			if active.Load() > 0 || paverBusy(status) {
				touch()
				continue
			}
			if idleFor() >= idle {
				log.Printf("eae-workers: idle for %s, exiting", idleFor().Round(time.Second))
				break loop
			}
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	srv.Shutdown(ctx)
	cancel()

	var wg sync.WaitGroup
	wg.Add(1)
	go func() { defer wg.Done(); stop(services) }()
	wg.Wait()

	os.Exit(code)
}
