import os
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'p2p-port-forward-script.sh'

# Stub only the external boundaries: Docker, NAT-PMP, RPC and the host firewall.
STUB = r'''#!/usr/bin/env python3
import os, sys
from pathlib import Path
command = Path(sys.argv[0]).name
args = sys.argv[1:]
trace = Path(os.environ['TRACE'])
with trace.open('a') as f:
    print(command, *args, file=f)
if command == 'iptables':
    if '-S' in args:
        chain = args[-1]
        for line in trace.read_text().splitlines():
            _, _, _, *rule = line.split()
            if rule[:1] == ['-t']:
                rule = rule[2:]
            if rule[:2] == ['-I', chain]:
                print('-A', chain, *rule[2:])
    sys.exit(1 if '-C' in args else 0)
if args[0] == 'inspect':
    if 'State.Running' in args[2]:
        print('true')
    elif os.environ.get('NO_IP') != '1':
        print('172.31.200.2' if args[-1] == 'qbittorrent' else '172.31.200.3')
    sys.exit(0)
_, container, program, *flags = args
if program in ('which', 'test'):
    sys.exit(0)
if program == 'natpmpc':
    _, _, local, proto, *_ = flags
    public = {'6881': 53001, '51413': 53002}[local]
    public += os.environ.get('MISMATCH') == '1' and proto == 'udp'
    public = os.environ.get('PUBLIC_PORT', public)
    local = '42' if os.environ.get('WRONG_LOCAL') == '1' else local
    print(f'Mapped public port {public} protocol {proto.upper()} to local port {local} lifetime 60')
    sys.exit(0)
state = trace.with_suffix('.port')
port = state.read_text() if state.exists() else os.environ.get('CURRENT_PORT', '60000')
if program == 'curl':
    if 'setPreferences' in flags[-1]:
        state.write_text(flags[-2].split(':')[-1].strip('}'))
        print('200')
    else:
        print('{"listen_port":' + port + '}')
elif program == 'transmission-remote':
    if '--port' in flags:
        if os.environ.get('RPC_NOOP') != '1':
            state.write_text(flags[-1])
        print('success')
    else:
        print('  Listen port: ' + port)
else:
    sys.exit('Unexpected Docker command: ' + repr(args))
'''


class TestForwarding(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.stub = self.root / 'stub'
        self.stub.write_text(STUB)
        self.stub.chmod(0o755)
        for name in ('docker', 'iptables'):
            (self.root / name).symlink_to(self.stub)

    def run_client(self, client='qbittorrent', port='6881', **overrides):
        trace = self.root / f'{client}.trace'
        env = dict(os.environ, PATH=f'{self.root}:{os.environ["PATH"]}',
                   CLIENT_TYPE=client, CONTAINER=client, LISTENING_PORT=port,
                   WEBUI_PORT='9091' if client == 'transmission' else '8080',
                   TRACE=str(trace), LOGFILE=str(trace.with_suffix('.log')),
                   LOCK_DIR=str(self.root), WGINTERFACE='wg2', WGTUNNEL='10.2.0.1',
                   INTERVAL='35', **overrides)
        result = subprocess.run(['bash', str(SCRIPT), '--once'], env=env,
                                capture_output=True, text=True, timeout=10)
        return result, trace.read_text() if trace.exists() else ''

    def test_clients_on_one_tunnel_get_distinct_leases_and_listen_on_public_ports(self):
        with ThreadPoolExecutor() as pool:
            qbit = pool.submit(self.run_client)
            trans = pool.submit(self.run_client, 'transmission', '51413',
                                TRANSMISSION_NETRC='/config/rpc.netrc')
        for result, trace, local, public, target in (
            (*qbit.result(), '6881', '53001', '172.31.200.2'),
            (*trans.result(), '51413', '53002', '172.31.200.3'),
        ):
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for proto in ('tcp', 'udp'):
                self.assertIn(f'natpmpc -a 0 {local} {proto} 60 -g 10.2.0.1', trace)
                self.assertIn(f'-i wg2 -p {proto} --dport {local}', trace)
            self.assertIn(f'--to-destination {target}:{public}', trace)
        self.assertIn('listen_port":53001', qbit.result()[1])
        self.assertIn('transmission-remote 127.0.0.1:9091 --netrc /config/rpc.netrc --port 53002', trans.result()[1])

    def test_mismatched_tcp_and_udp_do_not_update_client_or_open_firewall(self):
        result, trace = self.run_client(MISMATCH='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('differ', result.stdout)
        self.assertNotIn('setPreferences', trace)
        self.assertNotIn(' -I ', trace)

    def test_management_port_is_never_forwarded(self):
        for client, internal, webui in [('qbittorrent', '6881', '8080'), ('transmission', '51413', '9091')]:
            with self.subTest(client=client):
                result, trace = self.run_client(client, internal, PUBLIC_PORT=webui)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn(' -I ', trace)
                self.assertNotIn('setPreferences', trace)
                self.assertNotIn(' --port ', trace)

    def test_qbittorrent_can_replace_random_peer_port(self):
        result, trace = self.run_client(CURRENT_PORT='0')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('listen_port":53001', trace)

    def test_one_shot_deletes_exact_rules_before_returning(self):
        result, trace = self.run_client()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        inserts = [line for line in trace.splitlines() if ' -I ' in line]
        self.assertEqual(len(inserts), 4)
        for line in inserts:
            self.assertIn(line.replace(' -I ', ' -D '), trace)

    def test_wrong_internal_port_does_not_update_client(self):
        result, trace = self.run_client(WRONG_LOCAL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('setPreferences', trace)
        self.assertNotIn(' -I ', trace)

    def test_wrong_docker_network_does_not_request_a_lease(self):
        result, trace = self.run_client(NO_IP='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('wg2', result.stdout)
        self.assertNotIn('natpmpc -a', trace)

    def test_transmission_readback_failure_does_not_open_firewall(self):
        result, trace = self.run_client('transmission', '51413', RPC_NOOP='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('--port 53002', trace)
        self.assertNotIn(' -I ', trace)


if __name__ == '__main__':
    unittest.main()
