#!/usr/bin/env python3
"""Serves the board and lets it save milestones and verdicts. Usage: ./serve.py [port]

There is no login: anyone who can reach the port can read the board and save to it, so keep it on a private network.

GET  / (the board), /data.json, /milestones.json, /verdicts.json. Nothing else is served.
PUT  /milestones.json  {"rev": n, "milestones": [...]}: saved only if n is the current rev (else 409, so two
     editors can't silently overwrite each other); the old file is appended to milestones.history.jsonl first.
POST /verdicts.json    one verdict {key, ref, sha, verdict, evidence, by}; appended, never edited (the last one on a key wins).
"""
import datetime, http.server, json, os, socket, sys, threading

from config import CFG, HERE, HOME

PATH, HIST = os.path.join(HOME, 'milestones.json'), os.path.join(HOME, 'milestones.history.jsonl')
FIELDS = {'id', 'goal', 'owner', 'due', 'repos', 'linear', 'keywords', 'measure', 'edited_by', 'edited_at', 'created'}
VPATH = os.path.join(HOME, 'verdicts.json')
lock = threading.Lock()


def load():
    try:
        with open(PATH) as f:
            return json.load(f)
    except FileNotFoundError:
        return {'rev': 0, 'milestones': []}


def check(body):
    """The saved file is read by everyone's board: only accept the shape the board writes."""
    ms = body.get('milestones')
    if not isinstance(body.get('rev'), int) or not isinstance(ms, list) or len(ms) > 200:
        raise ValueError('need {"rev": int, "milestones": [...]}')
    for m in ms:
        if not isinstance(m, dict) or not str(m.get('goal', '')).strip() or set(m) - FIELDS:
            raise ValueError('each milestone needs a goal and only known fields')
    return ms


def check_verdict(b):
    if not isinstance(b, dict) or set(b) - {'key', 'ref', 'sha', 'verdict', 'evidence', 'by'}:
        raise ValueError('unknown fields')
    out = {k: b.get(k) or '' for k in ('key', 'ref', 'sha', 'verdict', 'evidence', 'by')}
    if any(not isinstance(x, str) or len(x) > 2000 for x in out.values()):
        raise ValueError('fields must be text, at most 2000 characters')
    out = {k: x.strip() for k, x in out.items()}
    if out['verdict'] not in ('verified', 'broken', 'unknown'):
        raise ValueError('verdict must be verified, broken or unknown')
    if not all(out[k] for k in ('key', 'ref', 'by', 'evidence')):
        raise ValueError('a verdict needs a name and the evidence for it')
    return {**out, 'at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}


FILES = {'/': (HERE, 'board.html'), '/index.html': (HERE, 'board.html'), '/board.html': (HERE, 'board.html'),
         '/data.json': (HOME, 'data.json'), '/milestones.json': (HOME, 'milestones.json'), '/verdicts.json': (HOME, 'verdicts.json')}


class H(http.server.SimpleHTTPRequestHandler):
    def translate_path(self, path):  # an allow-list: the database, config and tokens can never be fetched
        return os.path.join(*FILES.get(path.split('?')[0], (HOME, 'nothing-here')))

    def list_directory(self, path):
        self.send_error(404)

    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_POST(self):
        # requiring JSON makes a browser preflight cross-site posts, which this server never allows
        if self.path != '/verdicts.json' or self.headers.get_content_type() != 'application/json':
            return self.reply(404, {'error': 'only JSON to /verdicts.json'})
        n = int(self.headers.get('Content-Length') or 0)
        if n > 64 * 1024:
            return self.reply(413, {'error': 'too large'})
        try:
            v = check_verdict(json.loads(self.rfile.read(n)))
        except ValueError as e:
            return self.reply(400, {'error': str(e)})
        with lock:
            try:
                with open(VPATH) as f:
                    cur = json.load(f)
            except FileNotFoundError:
                cur = {'verdicts': []}
            cur['verdicts'].append(v)
            with open(VPATH + '.tmp', 'w') as f:
                json.dump(cur, f, indent=1)
            os.replace(VPATH + '.tmp', VPATH)
        self.reply(200, cur)

    def do_PUT(self):
        if self.path != '/milestones.json':
            return self.reply(404, {'error': 'only /milestones.json can be saved'})
        n = int(self.headers.get('Content-Length') or 0)
        if n > 512 * 1024:
            return self.reply(413, {'error': 'too large'})
        try:
            body = json.loads(self.rfile.read(n))
            ms = check(body)
        except (ValueError, json.JSONDecodeError) as e:
            return self.reply(400, {'error': str(e)})
        with lock:
            cur = load()
            if body['rev'] != cur.get('rev', 0):
                return self.reply(409, {'error': 'someone else saved first', 'current': cur})
            with open(HIST, 'a') as f:
                f.write(json.dumps(cur) + '\n')
            new = {'rev': cur.get('rev', 0) + 1, 'milestones': ms}
            tmp = PATH + '.tmp'
            with open(tmp, 'w') as f:
                json.dump(new, f, indent=1)
            os.replace(tmp, PATH)
        self.reply(200, new)


class Server(http.server.ThreadingHTTPServer):
    request_queue_size = 64

    def __init__(self, host, port):
        self.address_family = socket.AF_INET6 if ':' in host else socket.AF_INET
        super().__init__((host, port), H)

    def server_bind(self):
        if self.address_family == socket.AF_INET6:  # "::" answers IPv4 too, whatever the system default
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


def main(port=None, host=None):
    host, port = host or CFG['server']['host'], port or CFG['server']['port']
    print(f'http://{"localhost" if host in ("::", "0.0.0.0", "127.0.0.1") else host}:{port}/', flush=True)
    Server(host, port).serve_forever()


if __name__ == '__main__':
    main(int(sys.argv[1]) if len(sys.argv) > 1 else None)
