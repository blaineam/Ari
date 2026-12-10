# Throwaway test server for run_pinned.sh: prints its port, records the Host header of every request in argv[1].
import sys, http.server, socketserver
log = open(sys.argv[1], "a", buffering=1)
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        log.write("HOST " + (self.headers.get("Host") or "") + " " + self.path + "\n")
        if self.path.startswith("/redir"):
            self.send_response(302); self.send_header("Location", "http://other.example.com:%d/hello" % self.server.server_address[1]); self.send_header("Content-Length", "0"); self.end_headers(); return
        if self.path.startswith("/chunked"):
            self.send_response(200); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
            for part in (b"hello ", b"chunked ", b"world"):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
            self.wfile.write(b"0\r\n\r\n"); return
        body = b"hello"
        if self.path.startswith("/big"): body = b"x" * 200000
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
s = S(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
