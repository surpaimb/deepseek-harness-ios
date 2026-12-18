from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread


class Canary(BaseHTTPRequestHandler):
    def do_GET(self):
        print(f"canary {self.path}", flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(b"Canary reached")

    def log_message(self, *_):
        pass


class Approved(BaseHTTPRequestHandler):
    def do_GET(self):
        print(f"approved {self.path}", flush=True)
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"{canary_origin}/cross-origin")
            self.end_headers()
            return
        page = {
            "/one": f"""<title>Browser first</title><h1>First fixture content</h1>
                <a href="/two">Continue</a><a href="{canary_origin}/external">External</a>
                <img src="{canary_origin}/unapproved-image" alt="">""",
            "/two": """<title>Browser second</title><h1>Second fixture content</h1>
                <label for="note">Fixture note</label><input id="note">
                <input id="secret" type="password">
                <button type="button" id="render">Render fixture note</button>
                <button type="submit" id="submit">Submit fixture note</button>
                <p id="fixture-output"></p>
                <script>
                    const output = document.getElementById("fixture-output");
                    const note = document.getElementById("note");
                    note.addEventListener("input", () => { output.textContent = "input:" + note.value; });
                    document.getElementById("render").addEventListener("click", () => {
                        output.textContent = "clicked:" + document.getElementById("note").value;
                    });
                </script>""",
        }.get(self.path)
        self.send_response(200 if page else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        if page:
            self.wfile.write(page.encode())

    def log_message(self, *_):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Canary) as canary, ThreadingHTTPServer(("127.0.0.1", 0), Approved) as approved:
    canary_origin = f"http://127.0.0.1:{canary.server_port}"
    print(f"{approved.server_port} {canary.server_port}", flush=True)
    Thread(target=canary.serve_forever, daemon=True).start()
    approved.serve_forever()
