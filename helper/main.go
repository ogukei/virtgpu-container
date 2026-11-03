// virtgpu-helper: the few things the kit needs on a stock macOS that bash cannot do.
//
//	virtgpu-helper serve-ignition <unix-socket> <ignition.json>
//	    Serve the Ignition JSON over HTTP on a unix socket. krunkit exposes the socket to the
//	    guest as vsock port 1024; Fedora CoreOS (applehv) fetches its Ignition config from there
//	    on first boot. Every request path returns the file. Runs until SIGTERM/SIGINT.
//	virtgpu-helper port-forwarder <podman.sock> <gvproxy.sock> <vm-ip>
//	    Publish container ports on the Mac's loopback: watch the VM's Docker-compatible events
//	    stream and ask gvproxy (host-side API) to forward 127.0.0.1:HOST -> VM:HOST.
//	virtgpu-helper version
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

const version = "0.2.0"

func main() {
	log.SetFlags(0)
	log.SetPrefix("virtgpu-helper: ")
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "version":
		fmt.Println(version)
	case "port-forwarder":
		if len(os.Args) != 5 {
			usage()
		}
		if err := portForwarder(os.Args[2], os.Args[3], os.Args[4]); err != nil {
			log.Fatal(err)
		}
	case "serve-ignition":
		if len(os.Args) != 4 {
			usage()
		}
		if err := serveIgnition(os.Args[2], os.Args[3]); err != nil {
			log.Fatal(err)
		}
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: virtgpu-helper serve-ignition <unix-socket> <ignition.json> | port-forwarder <podman.sock> <gvproxy.sock> <vm-ip> | version")
	os.Exit(2)
}

func serveIgnition(sock, file string) error {
	body, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	if err := os.Remove(sock); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	ln, err := net.Listen("unix", sock)
	if err != nil {
		return err
	}
	defer os.Remove(sock)
	if err := os.Chmod(sock, 0o600); err != nil {
		return err
	}
	srv := &http.Server{
		ReadHeaderTimeout: 10 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			log.Printf("%s %s -> %d bytes", r.Method, r.URL.Path, len(body))
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Length", fmt.Sprint(len(body)))
			_, _ = w.Write(body)
		}),
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()
	log.Printf("serving %s (%d bytes) on %s", file, len(body), sock)
	if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
