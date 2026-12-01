#!/usr/bin/env python3
"""games-first-ai router: one Ollama address in front of several GPUs.

Every request goes to the strongest node that is up and has the model. Gaming PCs run a GPU guard that stops Ollama
while a game uses the card, so a busy PC simply stops answering and drops out of the rotation until the guard starts
Ollama again. If a node fails before answering, the next one is tried.

  * Ollama API on PORT (default 11440): /, /api/version, /api/tags, /api/ps, /v1/models, and every POST endpoint
    that carries a "model" (or "name") field: /api/generate, /api/chat, /api/embed, /api/show, /v1/chat/completions...
  * Virtual model names (config [virtual]) map one name to a list of real models, best first. Each node uses the first
    one it has, so apps can say "local-text" and get the biggest model the free card can run.
  * Optional background lane: a second port (or header "X-Router-Lane: batch") uses batch_priority instead of priority,
    so overnight jobs can prefer a box nobody games on.
  * Nodes that fail a real request sit out sick_minutes; a node holding a request unanswered for stuck_seconds gets no
    new ones (it answers /api/tags but its card is wedged).
  * Optional Wake-on-LAN: when no node that is up has the model, nodes with wake_on_demand = true are sent a magic
    packet and the request waits up to wake.wait_seconds for one of them.
  * GET /router/status shows every node, its models, the current order and counters.

Plain Python 3.11+, standard library only. Usage: python3 router.py [path/to/config.toml]
"""
import http.client
import json
import os
import socket
import sys
import threading
import time
import tomllib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

VERSION = '1.0.0'


# ---------------------------------------------------------------- config

def load_config(path):
    with open(path, 'rb') as f:
        cfg = tomllib.load(f)
    nodes = []
    for i, n in enumerate(cfg.get('nodes', [])):
        u = urlparse(n['url'] if '://' in n['url'] else 'http://' + n['url'])
        if not u.hostname:
            raise SystemExit('node %d: url %r has no host' % (i, n['url']))
        prio = float(n.get('priority', 0))
        port = u.port or 11434
        nodes.append({
            'name': n.get('name') or u.hostname,
            'host': u.hostname,
            'port': port,
            'vram_gb': float(n.get('vram_gb', 0)),
            'priority': prio,
            'batch_priority': float(n.get('batch_priority', prio)),
            'group': n.get('group') or '%s:%d' % (u.hostname, port),   # two URLs for one machine (cable + Wi-Fi): same group, one is used
            'enabled': bool(n.get('enabled', True)),
            'wol_mac': (n.get('wol_mac') or '').strip(),
            'wol_broadcast': n.get('wol_broadcast') or cfg.get('wake', {}).get('broadcast', '255.255.255.255'),
            'wake_on_demand': bool(n.get('wake_on_demand', False)),
        })
    nodes = [n for n in nodes if n['enabled']]
    if not nodes:
        raise SystemExit('no enabled [[nodes]] in %s' % path)
    names = [n['name'] for n in nodes]
    if len(set(names)) != len(names):
        raise SystemExit('node names must be unique: %s' % names)
    return {
        'listen': cfg.get('listen', '0.0.0.0'),
        'port': int(cfg.get('port', 11440)),
        'batch_port': int(cfg.get('batch_port', 0)),
        'check_every': float(cfg.get('check_every', 15)),
        'sick_minutes': float(cfg.get('sick_minutes', 15)),
        'stuck_seconds': float(cfg.get('stuck_seconds', 300)),
        'request_timeout': float(cfg.get('request_timeout', 600)),
        'wake_wait': float(cfg.get('wake', {}).get('wait_seconds', 120)),
        'wake_every': float(cfg.get('wake', {}).get('min_interval_seconds', 600)),
        'virtual': {k: list(v) for k, v in cfg.get('virtual', {}).items()},
        # strongest first: priority, then VRAM, then config order
        'live': sorted(nodes, key=lambda n: (-n['priority'], -n['vram_gb'])),
        'batch': sorted(nodes, key=lambda n: (-n['batch_priority'], -n['vram_gb'])),
        'nodes': nodes,
    }


CFG = None
_state = {}                                    # name -> {up, models, checked, error, last_models}
_stats = {'requests': 0, 'by_node': {}, 'by_lane': {}, 'failovers': 0, 'wakes': 0, 'last': []}
_sick = {}                                     # name -> benched until (epoch)
_inflight = {}                                 # name -> {request id: start}
_woken = {}                                    # name -> last magic packet (epoch)
_lock = threading.Lock()


def log(msg):
    print(time.strftime('%Y-%m-%d %H:%M:%S'), msg, flush=True)


def norm(m):
    return m if ':' in m else m + ':latest'


# ---------------------------------------------------------------- health checks

def check(node):
    name = node['name']
    try:
        c = http.client.HTTPConnection(node['host'], node['port'], timeout=3)
        c.request('GET', '/api/tags')
        r = c.getresponse()
        data = json.loads(r.read())
        c.close()
        models = {m['name']: m for m in data.get('models', [])}
        was = _state[name]['up']
        _state[name].update(up=True, models=models, last_models=sorted(models), checked=time.time(), error='')
        if not was:
            log('%s is up (%d models)' % (name, len(models)))
    except Exception as e:
        if _state[name]['up']:
            log('%s went away: %s' % (name, str(e)[:80]))
        _state[name].update(up=False, models={}, checked=time.time(), error=str(e)[:120])


def check_all():
    ts = [threading.Thread(target=check, args=(n,), daemon=True) for n in CFG['nodes']]
    for t in ts:
        t.start()
    for t in ts:
        t.join(5)


def checker():
    while True:
        check_all()
        time.sleep(CFG['check_every'])


# ---------------------------------------------------------------- routing

def unwell(name):
    now = time.time()
    if _sick.get(name, 0) > now:
        return True
    return any(now - t > CFG['stuck_seconds'] for t in list(_inflight.get(name, {}).values()))


def wanted(model):
    base = model.split(':')[0] if model.endswith(':latest') else model
    return CFG['virtual'].get(base) or [norm(model)]


def plan(model, order=None):
    """Ordered (node, real_model) choices. Sick/stuck nodes go last (still tried if nothing else is left)."""
    out, seen_group = [], set()
    want = wanted(model)
    for node in order or CFG['live']:
        st = _state[node['name']]
        if not st['up'] or node['group'] in seen_group:
            continue
        for m in want:
            if norm(m) in st['models']:
                out.append((node, norm(m)))
                seen_group.add(node['group'])
                break
    return [c for c in out if not unwell(c[0]['name'])] + [c for c in out if unwell(c[0]['name'])]


def magic_packet(mac, broadcast):
    hexmac = mac.replace(':', '').replace('-', '').replace('.', '')
    if len(hexmac) != 12:
        raise ValueError('bad MAC %r' % mac)
    payload = b'\xff' * 6 + bytes.fromhex(hexmac) * 16
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(payload, (broadcast, 9))


def wake_for(model, order):
    """Wake sleeping nodes that (last time we saw them) had the model, then wait for one to answer. A PC that is on
    but gaming ignores the packet, so this only ever brings back machines that were asleep or off."""
    want = set(norm(m) for m in wanted(model))
    now = time.time()
    sent = []
    for node in order:
        st = _state[node['name']]
        if st['up'] or not node['wake_on_demand'] or not node['wol_mac']:
            continue
        if st.get('last_models') and not want & set(st['last_models']):
            continue
        if now - _woken.get(node['name'], 0) < CFG['wake_every']:
            sent.append(node)          # woken recently, still worth waiting for
            continue
        try:
            magic_packet(node['wol_mac'], node['wol_broadcast'])
            _woken[node['name']] = now
            _stats['wakes'] += 1
            sent.append(node)
            log('sent Wake-on-LAN to %s for %s' % (node['name'], model))
        except Exception as e:
            log('Wake-on-LAN to %s failed: %s' % (node['name'], e))
    if not sent:
        return []
    deadline = time.time() + CFG['wake_wait']     # cold boots can take 90 s or more: don't give up early
    while time.time() < deadline:
        time.sleep(5)
        for node in sent:
            check(node)
        choices = plan(model, order)
        if choices:
            return choices
    return []


# ---------------------------------------------------------------- HTTP

class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    LANE = 'live'

    def lane(self):
        if self.LANE == 'batch' or (self.headers.get('X-Router-Lane') or '').lower() == 'batch':
            return CFG['batch'], 'batch'
        return CFG['live'], 'live'

    def log_message(self, *a):
        pass

    def send_json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def all_models(self):
        seen = {}
        for v in CFG['virtual']:
            if plan(v):
                seen[v + ':latest'] = {'name': v + ':latest', 'model': v + ':latest', 'size': 0, 'digest': v,
                                       'modified_at': '1970-01-01T00:00:00Z',
                                       'details': {'family': 'router-virtual', 'parameter_size': 'auto'}}
        for node in CFG['live']:
            st = _state[node['name']]
            if st['up']:
                for m, info in st['models'].items():
                    seen.setdefault(m, info)
        return list(seen.values())

    def do_GET(self):
        p = urlparse(self.path).path
        if p == '/':
            b = b'Ollama is running'
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)
            return
        if p == '/api/version':
            return self.send_json(200, {'version': '0.0.0-games-first-ai-%s' % VERSION})
        if p == '/api/tags':
            return self.send_json(200, {'models': self.all_models()})
        if p == '/v1/models':
            data = []
            for m in self.all_models():
                mid = m['name']
                if mid.split(':')[0] in CFG['virtual']:
                    mid = mid.removesuffix(':latest')
                data.append({'id': mid, 'object': 'model', 'owned_by': 'games-first-ai'})
            return self.send_json(200, {'object': 'list', 'data': data})
        if p == '/api/ps':
            out = []
            for node in CFG['live']:
                if not _state[node['name']]['up']:
                    continue
                try:
                    c = http.client.HTTPConnection(node['host'], node['port'], timeout=3)
                    c.request('GET', '/api/ps')
                    for m in json.loads(c.getresponse().read()).get('models', []):
                        m['name'] = '%s/%s' % (node['name'], m.get('name'))
                        out.append(m)
                    c.close()
                except Exception:
                    pass
            return self.send_json(200, {'models': out})
        if p == '/router/status':
            now = time.time()
            return self.send_json(200, {
                'version': VERSION,
                'order': [n['name'] for n in CFG['live']],
                'batch_order': [n['name'] for n in CFG['batch']],
                'batch_port': CFG['batch_port'] or None,
                'nodes': {n['name']: {
                    'up': _state[n['name']]['up'],
                    'vram_gb': n['vram_gb'],
                    'models': sorted(_state[n['name']]['models']),
                    'error': _state[n['name']]['error'],
                    'checked_s_ago': round(now - _state[n['name']]['checked']),
                    'benched_min': round(max(0, _sick.get(n['name'], 0) - now) / 60, 1),
                    'oldest_unanswered_s': round(max([now - t for t in _inflight.get(n['name'], {}).values()] or [0])),
                    'wake_on_demand': n['wake_on_demand'] and bool(n['wol_mac']),
                } for n in CFG['live']},
                'virtual': {v: [(c[0]['name'], c[1]) for c in plan(v)][:1] for v in CFG['virtual']},
                'stats': _stats})
        self.send_json(404, {'error': 'not found'})

    def do_POST(self):
        n = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(n) if n else b''
        try:
            body = json.loads(raw or b'{}')
        except ValueError:
            return self.send_json(400, {'error': 'body is not JSON'})
        if not isinstance(body, dict):
            return self.send_json(400, {'error': 'body must be a JSON object'})
        model = body.get('model') or body.get('name') or ''
        order, lane = self.lane()
        choices = plan(model, order) if model else []
        if not choices and model:
            choices = wake_for(model, order)
        if not choices:
            return self.send_json(404, {'error': 'model "%s" is not on any node that is up right now' % model})
        t0 = time.time()
        for i, (node, real) in enumerate(choices):
            name = node['name']
            if 'model' in body:
                body['model'] = real
            elif 'name' in body:
                body['name'] = real
            data = json.dumps(body).encode()
            rid = object()
            with _lock:
                _inflight.setdefault(name, {})[rid] = time.time()
            try:
                c = http.client.HTTPConnection(node['host'], node['port'], timeout=CFG['request_timeout'])
                c.request('POST', self.path, body=data, headers={'Content-Type': 'application/json'})
                r = c.getresponse()
            except Exception as e:
                with _lock:
                    _inflight.get(name, {}).pop(rid, None)
                    _sick[name] = time.time() + CFG['sick_minutes'] * 60
                    _stats['failovers'] += 1
                _state[name].update(up=False, error='request failed: %s' % str(e)[:80])
                log('%s failed for %s (%s): benched %g min, trying the next node' % (name, model, str(e)[:60],
                                                                                     CFG['sick_minutes']))
                continue
            with _lock:
                _inflight.get(name, {}).pop(rid, None)
                if _sick.pop(name, None):
                    log('%s answered again: back in rotation' % name)
            if r.status >= 500 and i + 1 < len(choices):
                r.read()
                c.close()
                with _lock:
                    _stats['failovers'] += 1
                log('%s answered %s for %s, trying the next node' % (name, r.status, model))
                continue
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() not in ('transfer-encoding', 'content-length', 'connection', 'date'):
                    self.send_header(k, v)
            self.send_header('X-Router-Node', '%s %s' % (name, real))
            self.send_header('Transfer-Encoding', 'chunked')
            self.end_headers()
            try:
                while True:
                    chunk = r.read1(65536)
                    if not chunk:
                        break
                    self.wfile.write(b'%x\r\n%s\r\n' % (len(chunk), chunk))
                    self.wfile.flush()
                self.wfile.write(b'0\r\n\r\n')
            except (BrokenPipeError, ConnectionResetError):
                pass
            c.close()
            with _lock:
                _stats['requests'] += 1
                _stats['by_node'][name] = _stats['by_node'].get(name, 0) + 1
                _stats['by_lane'][lane] = _stats['by_lane'].get(lane, 0) + 1
                _stats['last'] = (_stats['last'] + ['%s %s -> %s %s %ss' % (
                    time.strftime('%H:%M:%S'), model, name, real, round(time.time() - t0, 1))])[-15:]
            log('%s %s [%s] -> %s %s (%s, %.1fs)' % (self.path, model, lane, name, real, r.status, time.time() - t0))
            return
        self.send_json(503, {'error': 'every node failed for "%s"' % model})


class BatchHandler(Handler):
    LANE = 'batch'


def main():
    global CFG
    path = sys.argv[1] if len(sys.argv) > 1 else os.environ.get('ROUTER_CONFIG', 'config.toml')
    CFG = load_config(path)
    for n in CFG['nodes']:
        _state[n['name']] = {'up': False, 'models': {}, 'last_models': [], 'checked': 0, 'error': ''}
    check_all()
    threading.Thread(target=checker, daemon=True).start()
    log('games-first-ai router %s on :%d, order %s' % (VERSION, CFG['port'], ' > '.join(n['name'] for n in CFG['live'])))
    if CFG['batch_port']:
        srv = ThreadingHTTPServer((CFG['listen'], CFG['batch_port']), BatchHandler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        log('background lane on :%d, order %s' % (CFG['batch_port'], ' > '.join(n['name'] for n in CFG['batch'])))
    ThreadingHTTPServer((CFG['listen'], CFG['port']), Handler).serve_forever()


if __name__ == '__main__':
    main()
