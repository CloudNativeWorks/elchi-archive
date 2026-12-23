// edge-stub stands in for everything behind the front Envoy in
// tools/edge-test.sh. Standard library only, so it builds without a module.
//
//	edge-stub serve 1870,1960,...   answers on every port with its own address;
//	                                on the registry port also health checks and
//	                                the ext_proc call: the instance named in
//	                                "x-stub-target" becomes x-target-cluster
//	edge-stub ask [-grpc] [-H k:v]... <url>
//	                                prints "<status> <who answered> <grpc-status>"
package main

import (
	"crypto/tls"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

func main() {
	if len(os.Args) < 3 {
		fail("usage: edge-stub serve <ports> | ask [-grpc] [-H k:v] <url>")
	}
	switch os.Args[1] {
	case "serve":
		serve(strings.Split(os.Args[2], ","))
	case "ask":
		ask(os.Args[2:])
	default:
		fail("unknown command")
	}
}

func fail(a ...any) {
	fmt.Fprintln(os.Stderr, a...)
	os.Exit(1)
}

func serve(ports []string) {
	var p http.Protocols
	p.SetHTTP1(true)
	p.SetUnencryptedHTTP2(true)
	errs := make(chan error)
	for _, port := range ports {
		s := &http.Server{Addr: ":" + port, Handler: http.HandlerFunc(answer), Protocols: &p}
		go func() { errs <- s.ListenAndServe() }()
	}
	fail(<-errs)
}

func answer(w http.ResponseWriter, r *http.Request) {
	who := r.Context().Value(http.LocalAddrContextKey).(net.Addr).String()
	if r.Header.Get("x-stub-show-id") != "" {
		who += " id=" + r.Header.Get("x-request-id")
	}
	w.Header().Set("x-stub", who)
	if !strings.HasPrefix(r.Header.Get("content-type"), "application/grpc") {
		return
	}
	w.Header().Set("content-type", "application/grpc")
	w.Header().Set("trailer", "grpc-status")
	switch r.URL.Path {
	case "/grpc.health.v1.Health/Check":
		_, _ = w.Write(frame([]byte{0x08, 1})) // SERVING
	case "/envoy.service.ext_proc.v3.ExternalProcessor/Process":
		if req, err := readFrame(r.Body); err == nil {
			_, _ = w.Write(frame(process(req)))
		}
	default:
		_, _ = w.Write(frame(nil))
	}
	w.(http.Flusher).Flush() // the status belongs in the trailers
	w.Header().Set("grpc-status", "0")
}

// process answers a ProcessingRequest{request_headers} the way the registry
// does: set x-target-cluster and clear the route cache, or change nothing.
func process(req []byte) []byte {
	target := ""
	for _, headers := range fields(req, 2) {
		for _, m := range fields(headers, 1) {
			for _, h := range fields(m, 1) {
				if k := fields(h, 1); len(k) == 1 && string(k[0]) == "x-stub-target" {
					for _, v := range append(fields(h, 2), fields(h, 3)...) {
						target += string(v)
					}
				}
			}
		}
	}
	var common []byte
	if target != "" {
		header := append(field(1, []byte("x-target-cluster")), field(3, []byte(target))...)
		common = append(field(2, field(1, field(1, header))), 5<<3, 1)
	}
	return field(1, field(1, common))
}

func field(n byte, b []byte) []byte {
	return append(binary.AppendUvarint([]byte{n<<3 | 2}, uint64(len(b))), b...)
}

func fields(b []byte, want uint64) (out [][]byte) {
	for len(b) > 0 {
		tag, n := binary.Uvarint(b)
		if n <= 0 {
			return
		}
		b = b[n:]
		v, n := binary.Uvarint(b)
		if n <= 0 {
			return
		}
		b = b[n:]
		if tag&7 == 0 {
			continue
		}
		if tag&7 != 2 || v > uint64(len(b)) {
			return
		}
		if tag>>3 == want {
			out = append(out, b[:v])
		}
		b = b[v:]
	}
	return
}

func frame(m []byte) []byte {
	return append(binary.BigEndian.AppendUint32([]byte{0}, uint32(len(m))), m...)
}

func readFrame(r io.Reader) ([]byte, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	b := make([]byte, binary.BigEndian.Uint32(h[1:]))
	_, err := io.ReadFull(r, b)
	return b, err
}

func ask(args []string) {
	req, err := http.NewRequest(http.MethodGet, args[len(args)-1], nil)
	if err != nil {
		fail(err)
	}
	t := &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, ForceAttemptHTTP2: true} // the test's own self-signed Envoy
	for i := 0; i < len(args)-1; i++ {
		switch args[i] {
		case "-grpc":
			req.Method = http.MethodPost
			req.Body = io.NopCloser(strings.NewReader("\x00\x00\x00\x00\x00"))
			req.Header.Set("content-type", "application/grpc")
			req.Header.Set("te", "trailers")
			if req.URL.Scheme == "http" {
				t.Protocols = new(http.Protocols)
				t.Protocols.SetUnencryptedHTTP2(true)
			}
		case "-H":
			i++
			k, v, _ := strings.Cut(args[i], ":")
			req.Header.Add(k, v)
		}
	}
	resp, err := (&http.Client{Transport: t, Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		fail(err)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	grpc := resp.Header.Get("grpc-status") + resp.Trailer.Get("grpc-status")
	who := resp.Header.Get("x-stub")
	if who == "" {
		who = "envoy"
	}
	fmt.Println(resp.StatusCode, who, "grpc="+grpc)
}
