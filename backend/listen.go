package main

import (
	"net"
	"net/http"
	"os"
	"time"
)

// listen: systemd socket activation when LISTEN_FDS is set (laziness:
// socket resident, process idle-exits), else plain bind.
func listen(cfg Config) (net.Listener, error) {
	if os.Getenv("LISTEN_FDS") != "" {
		f := os.NewFile(3, "systemd-socket")
		return net.FileListener(f)
	}
	return net.Listen("tcp", cfg.Addr)
}

// idleWatch exits the process after idle with no active jobs, so the
// socket unit can reactivate on next connection. a running download
// holds the process resident.
func idleWatch(s *Server, srv *http.Server, idle time.Duration) {
	lastActive := time.Now()
	for {
		time.Sleep(10 * time.Second)
		if s.activeJobs() > 0 {
			lastActive = time.Now()
			continue
		}
		if time.Since(lastActive) > idle {
			_ = srv.Close()
			os.Exit(0)
		}
	}
}
