package main

// port-forwarder: make `docker run -p HOST:GUEST` reach the Mac. The guest's podman knows nothing
// about the host, so this watches the Docker-compatible events stream on the VM's API socket and
// asks gvproxy (host-side unix API, no token needed) to expose / unexpose 127.0.0.1:HOST ->
// VM_IP:HOST. Published ports are only ever bound on the loopback address.

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

func unixClient(sock string) *http.Client {
	return &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", sock)
		},
	}}
}

type forwarder struct {
	podman, gvproxy *http.Client
	vmIP            string
	exposed         map[string]string // "proto:port" -> container id
}

type portBinding struct {
	HostIP   string `json:"HostIp"`
	HostPort string `json:"HostPort"`
}

func (f *forwarder) containerPorts(id string) (map[string][]portBinding, error) {
	resp, err := f.podman.Get("http://d/containers/" + id + "/json")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("inspect %s: %s", short(id), resp.Status)
	}
	var v struct {
		NetworkSettings struct {
			Ports map[string][]portBinding `json:"Ports"`
		} `json:"NetworkSettings"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&v); err != nil {
		return nil, err
	}
	return v.NetworkSettings.Ports, nil
}

func (f *forwarder) gvproxyPost(path string, body any) error {
	b, _ := json.Marshal(body)
	resp, err := f.gvproxy.Post("http://gvproxy/services/forwarder/"+path, "application/json", bytes.NewReader(b))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		msg, _ := readAll(resp)
		return fmt.Errorf("%s: %s %s", path, resp.Status, strings.TrimSpace(msg))
	}
	return nil
}

func readAll(resp *http.Response) (string, error) {
	var sb strings.Builder
	_, err := bufio.NewReader(resp.Body).WriteTo(&sb)
	return sb.String(), err
}

func short(id string) string {
	if len(id) > 12 {
		return short(id)
	}
	return id
}

// ports the guest may not take on the Mac's loopback: privileged ports and the kit's own
func portAllowed(p string) bool {
	n := 0
	for _, c := range p {
		if c < '0' || c > '9' {
			return false
		}
		n = n*10 + int(c-'0')
	}
	return n >= 1024 && n <= 65535 && n != 2222
}

func (f *forwarder) expose(id string, ports map[string][]portBinding) {
	for spec, bindings := range ports {
		proto := "tcp"
		if strings.HasSuffix(spec, "/udp") {
			proto = "udp"
		}
		for _, b := range bindings {
			if b.HostPort == "" {
				continue
			}
			if !portAllowed(b.HostPort) {
				log.Printf("refusing to publish host port %s for container %s (ports below 1024 and 2222 are not forwarded)", b.HostPort, short(id))
				continue
			}
			key := proto + ":" + b.HostPort
			if _, ok := f.exposed[key]; ok {
				continue
			}
			req := map[string]string{"local": "127.0.0.1:" + b.HostPort, "remote": f.vmIP + ":" + b.HostPort, "protocol": proto}
			if err := f.gvproxyPost("expose", req); err != nil {
				log.Printf("expose %s for %s: %v", key, short(id), err)
				continue
			}
			f.exposed[key] = id
			log.Printf("published 127.0.0.1:%s/%s -> %s (container %s)", b.HostPort, proto, f.vmIP, short(id))
		}
	}
}

func (f *forwarder) unexposeContainer(id string) {
	for key, owner := range f.exposed {
		if owner != id {
			continue
		}
		proto, port, _ := strings.Cut(key, ":")
		if err := f.gvproxyPost("unexpose", map[string]string{"local": "127.0.0.1:" + port, "protocol": proto}); err != nil {
			log.Printf("unexpose %s: %v", key, err)
		}
		delete(f.exposed, key)
		log.Printf("unpublished 127.0.0.1:%s/%s (container %s)", port, proto, short(id))
	}
}

// reconcile: expose ports of every running container (startup / after a reconnect)
func (f *forwarder) reconcile() error {
	resp, err := f.podman.Get("http://d/containers/json")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	var list []struct {
		ID string `json:"Id"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&list); err != nil {
		return err
	}
	running := map[string]bool{}
	for _, c := range list {
		running[c.ID] = true
		if ports, err := f.containerPorts(c.ID); err == nil {
			f.expose(c.ID, ports)
		}
	}
	for key, owner := range f.exposed {
		if !running[owner] {
			f.unexposeContainer(owner)
			_ = key
		}
	}
	return nil
}

func (f *forwarder) watch(ctx context.Context) error {
	filters := url.QueryEscape(`{"type":["container"],"event":["start","die","stop","kill","remove"]}`)
	req, _ := http.NewRequestWithContext(ctx, "GET", "http://d/events?filters="+filters, nil)
	resp, err := f.podman.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	dec := json.NewDecoder(resp.Body)
	for {
		var ev struct {
			Status string `json:"status"`
			ID     string `json:"id"`
			Action string `json:"Action"`
		}
		if err := dec.Decode(&ev); err != nil {
			return err
		}
		action := ev.Action
		if action == "" {
			action = ev.Status
		}
		switch action {
		case "start":
			if ports, err := f.containerPorts(ev.ID); err == nil {
				f.expose(ev.ID, ports)
			}
		case "die", "stop", "kill", "remove":
			f.unexposeContainer(ev.ID)
		}
	}
}

func portForwarder(podmanSock, gvproxySock, vmIP string) error {
	f := &forwarder{podman: unixClient(podmanSock), gvproxy: unixClient(gvproxySock), vmIP: vmIP, exposed: map[string]string{}}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	log.Printf("port forwarder: %s -> gvproxy %s (published ports bind on 127.0.0.1)", podmanSock, gvproxySock)
	for ctx.Err() == nil {
		if err := f.reconcile(); err != nil {
			log.Printf("reconcile: %v (retrying)", err)
		} else if err := f.watch(ctx); err != nil && ctx.Err() == nil {
			log.Printf("events stream ended: %v (reconnecting)", err)
		}
		select {
		case <-ctx.Done():
		case <-time.After(2 * time.Second):
		}
	}
	for id := range map[string]bool{} {
		_ = id
	}
	// leave gvproxy's forwards in place on shutdown: `virtgpu down` stops gvproxy anyway
	fmt.Fprintln(os.Stderr, "virtgpu-helper: port forwarder stopped")
	return nil
}
