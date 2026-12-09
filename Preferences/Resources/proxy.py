#!/usr/bin/env python3
# Magpie iOS 面板修复代理：127.0.0.1:3430 -> 127.0.0.1:3431
# 只做一件事：往 HTML 里注入一段 CSS/JS，修掉「更多」菜单文字竖排
import http.client
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UP_HOST = '127.0.0.1'
UP_PORT = 3431
LISTEN_PORT = 3430

INJECT = (
    '<style id="magpie-ios-fix">'
    '.pm-words{grid-template-columns:max-content !important;width:auto !important}'
    '.pm-name{white-space:nowrap !important}'
    '</style>'
    '<script id="magpie-ios-fix-js">'
    '(function(){'
    'var f=function(){try{window.dispatchEvent(new Event("resize"))}catch(e){}};'
    'setTimeout(f,200);setTimeout(f,800);'
    'document.addEventListener("visibilitychange",function(){if(!document.hidden){setTimeout(f,50)}});'
    '})();'
    '</script>'
)

SKIP_REQ = {'host', 'accept-encoding', 'connection', 'keep-alive', 'proxy-connection', 'te', 'trailer', 'upgrade'}
SKIP_RES = {'content-length', 'transfer-encoding', 'content-encoding', 'connection', 'keep-alive'}


class Proxy(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'magpie-fixproxy'

    def log_message(self, *a):
        pass

    def _body(self):
        n = self.headers.get('Content-Length')
        if not n:
            return None
        try:
            return self.rfile.read(int(n))
        except Exception:
            return None

    def _forward(self):
        body = self._body()
        headers = {k: v for k, v in self.headers.items() if k.lower() not in SKIP_REQ}
        # 关键：保留浏览器原始 Host（否则 magpie 判定 Origin≠Host，拒掉所有写操作）
        if self.headers.get('Host'):
            headers['Host'] = self.headers['Host']
        conn = http.client.HTTPConnection(UP_HOST, UP_PORT, timeout=180)
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except Exception as e:
            try:
                self.send_response(502)
                self.send_header('Content-Type', 'text/plain; charset=utf-8')
                b = ('上游不可达: %s' % e).encode()
                self.send_header('Content-Length', str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            except Exception:
                pass
            conn.close()
            return

        ctype = (resp.getheader('Content-Type') or '').lower()
        is_html = 'text/html' in ctype
        is_stream = 'text/event-stream' in ctype

        if is_stream:
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() in SKIP_RES:
                    continue
                self.send_header(k, v)
            self.send_header('Cache-Control', 'no-cache')
            self.end_headers()
            try:
                while True:
                    chunk = resp.read(4096)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except Exception:
                pass
            conn.close()
            return

        data = resp.read()
        if is_html:
            try:
                txt = data.decode('utf-8')
                low = txt.lower()
                i = low.rfind('</head>')
                if i >= 0:
                    txt = txt[:i] + INJECT + txt[i:]
                else:
                    txt = txt + INJECT
                data = txt.encode('utf-8')
            except Exception:
                pass

        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() in SKIP_RES:
                continue
            self.send_header(k, v)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except Exception:
            pass
        conn.close()

    do_GET = _forward
    do_POST = _forward
    do_PUT = _forward
    do_DELETE = _forward
    do_PATCH = _forward
    do_HEAD = _forward
    do_OPTIONS = _forward


class Server(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == '__main__':
    try:
        Server(('127.0.0.1', LISTEN_PORT), Proxy).serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)
