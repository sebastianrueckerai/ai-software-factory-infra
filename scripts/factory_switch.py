# The Hetzner API, kubectl and OpenBao calls that scripts/factory-off and
# scripts/factory-on share. The Hetzner token comes from terraform.tfvars,
# the OpenBao key from ~/repos/ai-software-factory/.env.seed; neither is
# ever printed.
import ipaddress, json, re, subprocess, sys, time, urllib.error, urllib.request
from pathlib import Path

API = 'https://api.hetzner.cloud/v1'
ROOT = Path(__file__).resolve().parent.parent
SEED = Path.home() / 'repos/ai-software-factory'
SUSPENDED = 'factory.aisoftwarefactory.world/suspended-by-factory-off'  # a CronJob factory-off held

NODES = {'sf-0': '10.0.1.10', 'sf-1': '10.0.1.11', 'sf-2': '10.0.1.12'}
PREFIX = 'factory-off-'  # factory-on takes the newest snapshot per node

tok = re.search(r'hcloud_token\s*=\s*"([^"]+)"',
                (ROOT / 'terraform.tfvars').read_text()).group(1)


def run(args, **kw):
    r = subprocess.run(args, capture_output=True, text=True, **kw)
    if r.returncode:
        sys.exit(f"{' '.join(args[:4])}... failed: {(r.stderr or r.stdout).strip()[:300]}")
    return r.stdout.strip()


def api(method, path, body=None):
    headers = {'Authorization': 'Bearer ' + tok}
    data = None
    if body is not None:
        headers['Content-Type'] = 'application/json'  # without it Hetzner reads form data
        data = json.dumps(body).encode()
    req = urllib.request.Request(API + path, method=method, headers=headers, data=data)
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        sys.exit(f'{method} {path}: HTTP {e.code} {e.read().decode()[:300]}')


def wait_action(action, timeout):
    t0 = time.time()
    while time.time() - t0 < timeout:
        a = api('GET', f"/actions/{action['id']}")['action']
        if a['status'] == 'success':
            return
        if a['status'] == 'error':
            sys.exit(f"action {a['command']} failed: {a['error']}")
        time.sleep(10)
    sys.exit(f"action {action['command']} timed out")


def env_file_vars(path):
    out = {}
    for line in path.read_text().splitlines():
        m = re.match(r'^([A-Z0-9_]+)=(.*)$', line)
        if m:
            out[m.group(1)] = m.group(2).strip()
    return out


def unseal_openbao(timeout):
    status = ['kubectl', '-n', 'platform', 'exec', 'openbao-0', '--', 'bao', 'status', '-format=json']
    t0 = time.time()
    while (r := subprocess.run(status, capture_output=True, text=True)).returncode not in (0, 2):
        if time.time() - t0 > timeout:  # bao status exits 0 unsealed, 2 sealed, 1 on error
            sys.exit(f'OpenBao does not answer: {(r.stderr or r.stdout).strip()[:300]}')
        time.sleep(10)
    if not json.loads(r.stdout)['sealed']:
        return
    key = env_file_vars(SEED / '.env.seed')['OPENBAO_UNSEAL_KEY']
    key += '=' * (-len(key) % 4)  # the seed file keeps it unpadded
    out = run(['kubectl', 'exec', '-i', '-n', 'platform', 'openbao-0', '--', 'sh', '-c',
               'k="$(cat)"; bao operator unseal -format=json "$k"'], input=key)
    if json.loads(out)['sealed']:
        sys.exit('OpenBao is still sealed after the unseal')
    print('OpenBao unsealed', flush=True)

BASE_MARKER = 's3://aisoftwarefactory-backups/active-base'


def s3_env():
    tools = env_file_vars(SEED / '.env.tools')
    return {'AWS_ACCESS_KEY_ID': tools['HETZNER_S3_ACCESS_KEY_ID'],
            'AWS_SECRET_ACCESS_KEY': tools['HETZNER_S3_SECRET_ACCESS_KEY']}


def s3(*args, **kw):
    import os
    return subprocess.run(['aws', '--endpoint-url', 'https://fsn1.your-objectstorage.com',
                           '--region', 'fsn1', 's3', *args], env={**os.environ, **s3_env()},
                          text=True, capture_output=True, **kw)


def claim_base(base, resume):
    """Marks base as the one the factory runs on, or exits when it may not.
    The marker reads "<base> on" or "<base> off". Two bases at once would write
    the same backups and answer the same bots. A resume restarts a base from
    its own snapshots, which are stale once another base has run: that base
    comes back by a reseed from the backups instead."""
    r = s3('cp', BASE_MARKER, '-')
    held, state = (r.stdout.split() + ['', ''])[:2] if r.returncode == 0 else ('', '')
    if state == 'on' and held != base:
        sys.exit(f'the factory runs on base {held!r}: stop it there first')
    if resume and held and held != base:
        sys.exit(f'the factory last ran on base {held!r}: this base\'s snapshots are older '
                 'than the backups it wrote, so reseed from the backups instead of resuming')
    r = s3('cp', '-', BASE_MARKER, input=f'{base} on\n')
    if r.returncode != 0:
        sys.exit(f'cannot write {BASE_MARKER}: {r.stderr.strip()}')


def release_base(base):
    r = s3('cp', BASE_MARKER, '-')
    if r.returncode == 0 and r.stdout.split()[:1] == [base]:
        s3('cp', '-', BASE_MARKER, input=f'{base} off\n')


def write_cluster_facts(base):
    # ConfigMap factory/cluster-facts, key node_public_ips: the sources the
    # firewalls of the CI build servers and the agent servers admit, and the
    # addresses the cloud collectors refuse to touch. They are the cluster
    # project's reserved node addresses (on the local base they guard the
    # switched-off Hetzner base), and on the local base also the address the
    # home connection leaves through, as Cloudflare sees it over IPv4.
    # Key build_machines: where pull requests' images build, hetzner or
    # none; the local base's store is unreachable from the internet, so a
    # rented machine could fetch nothing from it.
    # factoryd and the gateway read it at start: a change restarts both.
    ips = sorted(p['ip'] for p in api('GET', '/primary_ips')['primary_ips']
                 if p['type'] == 'ipv4' and p['name'] in NODES)
    if base == 'local':
        with urllib.request.urlopen('https://1.1.1.1/cdn-cgi/trace', timeout=15) as r:
            trace = dict(l.split('=', 1) for l in r.read().decode().splitlines() if '=' in l)
        home = ipaddress.ip_address(trace.get('ip', ''))
        if home.version != 4 or not home.is_global:
            sys.exit('cluster-facts: the measured address is no public IPv4')
        ips.append(str(home))
    if not ips:
        sys.exit('cluster-facts: no address to write')
    data = {'node_public_ips': ','.join(ips),
            'build_machines': 'none' if base == 'local' else 'hetzner'}
    old = subprocess.run(['kubectl', '-n', 'factory', 'get', 'configmap', 'cluster-facts',
                          '-o', 'jsonpath={.data}'], capture_output=True, text=True)
    if old.returncode != 0 and 'NotFound' not in old.stderr:
        sys.exit(f'cluster-facts: cannot read the ConfigMap: {old.stderr.strip()[:300]}')
    if old.returncode == 0 and json.loads(old.stdout or '{}') == data:
        print('cluster-facts: unchanged', flush=True)
        return
    run(['kubectl', 'apply', '--server-side', '--force-conflicts', '--field-manager=cluster-facts', '-f', '-'],
        input=json.dumps({'apiVersion': 'v1', 'kind': 'ConfigMap',
                          'metadata': {'name': 'cluster-facts', 'namespace': 'factory'},
                          'data': data}))
    print(f'cluster-facts: {len(ips)} addresses and build_machines {data["build_machines"]} written', flush=True)
    if old.returncode == 0:
        # new pods, not a rollout restart: Flux reverts the restart's
        # template annotation and rolls the deployment a second time
        for app in ('factoryd', 'factory-gateway'):
            run(['kubectl', '-n', 'factory', 'delete', 'pod', '-l', f'app={app}', '--wait=true'])
            run(['kubectl', '-n', 'factory', 'wait', '--for=condition=Ready', 'pod', '-l', f'app={app}',
                 '--timeout=10m'])
        print('cluster-facts: factoryd and the gateway restarted', flush=True)
