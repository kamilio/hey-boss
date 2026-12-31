// Independent WireGuard peer, or native backend for the kernel router checks.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func main() {
	control := flag.Bool("control", false, "Expose a loopback-only test peer enrollment endpoint")
	clientKey := flag.String("client-key", "", "Browser public key (base64)")
	native := flag.Bool("backend", false, "Serve the test backend on native interfaces without a WireGuard implementation")
	agentBackend := flag.String("agent-backend", "", "Forward agent API requests to a local test fixture")
	flag.Parse()
	var network *netstack.Net
	config := map[string]any{"backend_url": "http://10.254.254.1:8080/"}
	marker := "kernel-wireguard"
	if !*native {
		client, err := base64.StdEncoding.DecodeString(*clientKey)
		if !*control && (err != nil || len(client) != 32) {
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
		tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.254.254.1"), netip.MustParseAddr("fd77::1")}, nil, 1280)
		if err != nil {
			log.Fatal(err)
		}
		network = stack
		peer := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelError, "interop: "))
		defer peer.Close()
		initial := fmt.Sprintf("private_key=%s\nlisten_port=0\n", hex.EncodeToString(private))
		if !*control {
			initial += fmt.Sprintf("public_key=%s\nallowed_ip=10.254.254.2/32\nallowed_ip=fd77::2/128\n", hex.EncodeToString(client))
		}
		if err := peer.IpcSet(initial); err != nil {
			log.Fatal(err)
		}
		if err := peer.Up(); err != nil {
			log.Fatal(err)
		}
		wireguardConfig, err := peer.IpcGet()
		if err != nil {
			log.Fatal(err)
		}
		var port int
		for _, line := range strings.Split(wireguardConfig, "\n") {
			if value, ok := strings.CutPrefix(line, "listen_port="); ok {
				port, _ = strconv.Atoi(value)
			}
		}
		if port == 0 {
			log.Fatal("WireGuard did not bind a UDP port")
		}
		config["router_public_key"] = base64.StdEncoding.EncodeToString(public)
		config["router_endpoint"] = fmt.Sprintf("127.0.0.1:%d", port)
		config["tunnel_address"] = "10.254.254.2"
		if *control {
			listener, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				log.Fatal(err)
			}
			config["control_url"] = "http://" + listener.Addr().String()
			go http.Serve(listener, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var input struct {
					PublicKey string `json:"public_key"`
					Address   string `json:"address"`
					Remove    bool   `json:"remove"`
				}
				if r.Method != "POST" || json.NewDecoder(io.LimitReader(r.Body, 1024)).Decode(&input) != nil {
					http.Error(w, "bad input", 400)
					return
				}
				key, err := base64.StdEncoding.DecodeString(input.PublicKey)
				address, addrErr := netip.ParseAddr(input.Address)
				if err != nil || len(key) != 32 || addrErr != nil || !address.Is4() {
					http.Error(w, "bad peer", 400)
					return
				}
				command := fmt.Sprintf("public_key=%s\nreplace_allowed_ips=true\nallowed_ip=%s/32\n", hex.EncodeToString(key), address)
				if input.Remove {
					command = fmt.Sprintf("public_key=%s\nremove=true\n", hex.EncodeToString(key))
				}
				if err := peer.IpcSet(command); err != nil {
					http.Error(w, err.Error(), 500)
				}
			}))
		}
		marker = "wireguard-go"
	}
	listenTCP := func(address *net.TCPAddr) (net.Listener, error) {
		if network != nil {
			return network.ListenTCP(address)
		}
		return net.ListenTCP("tcp", address)
	}
	listenUDP := func(address *net.UDPAddr) (net.PacketConn, error) {
		if network != nil {
			return network.ListenUDP(address)
		}
		return net.ListenUDP("udp", address)
	}
	listener, err := listenTCP(&net.TCPAddr{IP: net.ParseIP("10.254.254.1"), Port: 8080})
	if err != nil {
		log.Fatal(err)
	}
	listener6, err := listenTCP(&net.TCPAddr{IP: net.ParseIP("fd77::1"), Port: 8080})
	if err != nil {
		log.Fatal(err)
	}
	ca, certificate, expired := certificates()
	mux := http.NewServeMux()
	if *agentBackend != "" {
		target, err := url.Parse(*agentBackend)
		if err != nil {
			log.Fatal(err)
		}
		proxy := httputil.NewSingleHostReverseProxy(target)
		mux.Handle("/api", proxy)
		mux.Handle("/pair", proxy)
	}
	mux.HandleFunc("/hello", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Private-Backend", marker)
		fmt.Fprint(w, "hello through WireGuard")
	})
	mux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) {
		// HTTP/1 otherwise discards unread request bytes when the first response chunk flushes.
		if err := http.NewResponseController(w).EnableFullDuplex(); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		io.Copy(w, r.Body)
	})
	var commits atomic.Uint64
	mux.HandleFunc("/commits", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			if _, err := io.Copy(io.Discard, r.Body); err != nil {
				return
			}
			commits.Add(1)
			// Apply the side effect, then withhold the response until disconnected.
			<-r.Context().Done()
			return
		}
		fmt.Fprint(w, commits.Load())
	})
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
	for _, address := range []string{"10.254.254.1", "fd77::1"} {
		for port, cert := range map[int]tls.Certificate{8443: certificate, 8444: expired} {
			listener, err := listenTCP(&net.TCPAddr{IP: net.ParseIP(address), Port: port})
			if err != nil {
				log.Fatal(err)
			}
			go http.Serve(tls.NewListener(listener, &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}), mux)
		}
		dns, err := listenUDP(&net.UDPAddr{IP: net.ParseIP(address), Port: 53})
		if err != nil {
			log.Fatal(err)
		}
		go serveDNS(dns)
	}
	config["ca_certificate"] = ca
	config["marker"] = marker
	if err := json.NewEncoder(os.Stdout).Encode(config); err != nil {
		log.Fatal(err)
	}
	go http.Serve(listener6, mux)
	log.Fatal(http.Serve(listener, mux))
}

func certificates() (string, tls.Certificate, tls.Certificate) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		log.Fatal(err)
	}
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Tunnel test CA"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der, err := x509.CreateCertificate(rand.Reader, ca, ca, &key.PublicKey, key)
	if err != nil {
		log.Fatal(err)
	}
	root, err := x509.ParseCertificate(der)
	if err != nil {
		log.Fatal(err)
	}
	makeLeaf := func(expired bool) tls.Certificate {
		leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			log.Fatal(err)
		}
		leaf := &x509.Certificate{SerialNumber: big.NewInt(2), DNSNames: []string{"backend.internal", "expired.internal"}, IPAddresses: []net.IP{net.ParseIP("10.254.254.1"), net.ParseIP("fd77::1")}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour), ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, KeyUsage: x509.KeyUsageDigitalSignature}
		if expired {
			leaf.NotBefore = time.Now().Add(-2 * time.Hour)
			leaf.NotAfter = time.Now().Add(-time.Hour)
		}
		der, err := x509.CreateCertificate(rand.Reader, leaf, root, &leafKey.PublicKey, key)
		if err != nil {
			log.Fatal(err)
		}
		return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: leafKey}
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})), makeLeaf(false), makeLeaf(true)
}

func serveDNS(socket net.PacketConn) {
	buffer := make([]byte, 4096)
	for {
		count, address, err := socket.ReadFrom(buffer)
		if err != nil {
			return
		}
		var query dnsmessage.Message
		if query.Unpack(buffer[:count]) != nil || len(query.Questions) != 1 {
			continue
		}
		question := query.Questions[0]
		answer := dnsmessage.Message{Header: dnsmessage.Header{ID: query.ID, Response: true, RecursionAvailable: true}, Questions: query.Questions}
		name := question.Name.String()
		if name != "backend.internal." && name != "wrong.internal." && name != "expired.internal." {
			answer.RCode = dnsmessage.RCodeNameError
		} else {
			header := dnsmessage.ResourceHeader{Name: question.Name, Type: question.Type, Class: dnsmessage.ClassINET, TTL: 30}
			if question.Type == dnsmessage.TypeA {
				answer.Answers = []dnsmessage.Resource{{Header: header, Body: &dnsmessage.AResource{A: [4]byte{10, 254, 254, 1}}}}
			}
			if question.Type == dnsmessage.TypeAAAA {
				answer.Answers = []dnsmessage.Resource{{Header: header, Body: &dnsmessage.AAAAResource{AAAA: netip.MustParseAddr("fd77::1").As16()}}}
			}
		}
		packet, err := answer.Pack()
		if err == nil {
			socket.WriteTo(packet, address)
		}
	}
}
