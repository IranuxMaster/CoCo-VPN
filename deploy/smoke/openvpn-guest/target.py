"""The web page and the DNS server that only a program inside the tunnel reaches. Runs in the guest (guest.sh)."""
import hashlib
import http.server
import os
import socket
import socketserver
import struct
import sys
import threading

NAME = b'\x04only\x02in\x09the-guest\x04test\x00'
PAGE_IP = '203.0.113.10'
DATA = os.urandom(2 * 1024 * 1024)
log = open(sys.argv[1], 'w', buffering=1)


class Page(http.server.BaseHTTPRequestHandler):
    def note(self, size):
        """One line for each request: what, from whom, to which address, how many bytes."""
        log.write(f'{self.command} {self.client_address[0]} {self.connection.getsockname()[0]} {size}\n')

    def reply(self, body, digest):
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('X-Sha256', digest)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(DATA, hashlib.sha256(DATA).hexdigest())
        self.note(len(DATA))

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.reply(b'', hashlib.sha256(body).hexdigest())
        self.note(len(body))

    def log_message(self, *args):
        pass


def answer(question):
    """The page's address for NAME, "no such name" for every other one."""
    end = question.index(b'\0', 12) + 5
    known = question[12:end - 4].lower() == NAME
    is_ipv4 = question[end - 4:end - 2] == b'\0\1'
    record = b'\xc0\x0c\0\1\0\1' + struct.pack('>IH', 1, 4) + socket.inet_aton(PAGE_IP) if known and is_ipv4 else b''
    return question[:2] + (b'\x81\x80' if known else b'\x81\x83') + b'\0\1' + struct.pack('>H', bool(record)) + b'\0' * 4 + question[12:end] + record


class Names(socketserver.BaseRequestHandler):
    def handle(self):
        question, sock = self.request
        sock.sendto(answer(question), self.client_address)
        if NAME in question.lower():
            log.write(f'DNS {self.client_address[0]} {self.server.server_address[0]} {len(question)}\n')


for ip in ('1.1.1.1', '1.0.0.1'):
    threading.Thread(target=socketserver.ThreadingUDPServer((ip, 53), Names).serve_forever, daemon=True).start()
http.server.ThreadingHTTPServer(('0.0.0.0', 80), Page).serve_forever()
