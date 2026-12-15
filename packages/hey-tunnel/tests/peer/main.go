// Independent WireGuard peer for browser interoperability checks. Its HTTP
// listener exists only in a userspace network: the host cannot fetch it directly.
package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func main() {
	clientKey := flag.String("client-key", "", "Browser public key (base64)")
	flag.Parse()
	client, err := base64.StdEncoding.DecodeString(*clientKey)
	if err != nil || len(client) != 32 {
		log.Fatal("client-key must contain 32 bytes")
	}
	private := make([]byte, 32)
	if _, err := rand.Read(private); err != nil {
		log.Fatal(err)
	}
	public, err := curve25519.X25519(private, curve25519.Basepoint)
	if err != nil {
		log.Fatal(err)
	}
	tun, network, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.254.254.1"), netip.MustParseAddr("fd77::1")}, nil, 1280)
	if err != nil {
		log.Fatal(err)
	}
	peer := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelError, "interop: "))
	defer peer.Close()
	if err := peer.IpcSet(fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.254.254.2/32\nallowed_ip=fd77::2/128\n", hex.EncodeToString(private), hex.EncodeToString(client))); err != nil {
		log.Fatal(err)
	}
	if err := peer.Up(); err != nil {
		log.Fatal(err)
	}
	config, err := peer.IpcGet()
	if err != nil {
		log.Fatal(err)
	}
	var port int
	for _, line := range strings.Split(config, "\n") {
		if value, ok := strings.CutPrefix(line, "listen_port="); ok {
			port, _ = strconv.Atoi(value)
		}
	}
	if port == 0 {
		log.Fatal("WireGuard did not bind a UDP port")
	}
	listener, err := network.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.254.254.1"), Port: 8080})
	if err != nil {
		log.Fatal(err)
	}
	listener6, err := network.ListenTCP(&net.TCPAddr{IP: net.ParseIP("fd77::1"), Port: 8080})
	if err != nil {
		log.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/hello", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Private-Backend", "wireguard-go")
		fmt.Fprint(w, "hello through WireGuard")
	})
	mux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) { io.Copy(w, r.Body) })
	mux.HandleFunc("/large", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(2*1024*1024))
		io.CopyN(w, strings.NewReader(strings.Repeat("w", 2*1024*1024)), 2*1024*1024)
	})
	mux.HandleFunc("/stream", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		for i := range 3 {
			fmt.Fprintf(w, "data: %d\n\n", i)
			w.(http.Flusher).Flush()
			time.Sleep(100 * time.Millisecond)
		}
	})
	mux.HandleFunc("/slow", func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-time.After(30 * time.Second):
			fmt.Fprint(w, "late")
		}
	})
	if err := json.NewEncoder(os.Stdout).Encode(map[string]any{
		"router_public_key": base64.StdEncoding.EncodeToString(public),
		"router_endpoint":   fmt.Sprintf("127.0.0.1:%d", port),
		"tunnel_address":    "10.254.254.2",
		"backend_url":       "http://10.254.254.1:8080/",
	}); err != nil {
		log.Fatal(err)
	}
	go http.Serve(listener6, mux)
	log.Fatal(http.Serve(listener, mux))
}
