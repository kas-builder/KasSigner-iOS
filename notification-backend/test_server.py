import copy
import json
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import server

A = 'kaspatest:qypjwc3zk7lk9l7wgjpv83q24gj7y8hsd5nueywzz76xfxpdqskn8ls6g7hdghr'
B = 'kaspatest:qyp6pavgrmrt403nnc2rj9rt7vhumvpnqezqxwncvwcx3d0pqsuuy0qvc6ex25f'
GROUP = 'a' * 64


def tx(txid, inputs=None, outputs=None, at=100):
    return dict(transaction_id=txid, block_time=at, inputs=inputs or [], outputs=outputs or [])


def output(address, amount):
    return dict(script_public_key_address=address, amount=amount)


def input_(address, amount):
    return dict(previous_outpoint_address=address, previous_outpoint_amount=amount)


def config():
    c = copy.deepcopy(server.DEFAULT)
    c.update(enabled=True, topic='test-fixture', accounts=[dict(id=GROUP,name='Test',network='testnet-10')],
        addresses=[dict(id='a',address=A,label='Receive 0',network='testnet-10',enabled=True,accountID=GROUP),
                   dict(id='b',address=B,label='Change 0',network='testnet-10',enabled=True,accountID=GROUP)])
    return c


class BackendTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.pages = {A: [], B: []}
        self.posts = []
        self.balances = {A: 100000000000, B: 200000000000}
        self.balance_requests = []
        def transport(url, data=None, headers=None):
            if data is not None:
                self.posts.append((url,data))
                return b'{}', {}
            address = A if A in url else B
            if url.endswith('/balance'):
                self.balance_requests.append(address)
                return json.dumps({'balance':self.balances[address]}).encode(), {}
            return json.dumps(self.pages[address]).encode(), {}
        self.backend = server.Backend(self.temp.name, transport)

    def tearDown(self):
        self.backend.db.close()
        self.temp.cleanup()

    def test_identical_configuration_preserves_schedule_revision_and_logs(self):
        c = config()
        self.backend.save(c)
        previous = self.backend.config()
        self.backend.next_check = 123456
        logs = self.backend.status()['logs']
        # JSON field order and app-only keys do not change watcher configuration.
        identical = dict(reversed(list(c.items())))
        identical['backendURL'] = 'http://fixture.local:8766'
        status = self.backend.save(identical)
        self.assertEqual(self.backend.config(), previous)
        self.assertEqual(status['nextCheck'], 123456)
        self.assertEqual(status['logs'], logs)
        c['intervalSeconds'] = 300
        self.backend.save(c)
        self.assertEqual(self.backend.config()[1], previous[1] + 1)
        self.assertEqual(self.backend.next_check, 0)

    def test_identical_configuration_during_scan_does_not_discard_new_activity(self):
        c = config()
        self.backend.save(c)
        self.backend.tick()
        self.pages[A] = [tx('new-payment', outputs=[output(A, 100000000)])]
        transport = self.backend.transport
        def resync_during_request(url, data=None, headers=None):
            if data is None:
                self.backend.save(c)
            return transport(url, data, headers)
        self.backend.transport = resync_during_request
        revision = self.backend.config()[1]
        self.backend.tick()
        self.assertEqual(self.backend.config()[1], revision)
        self.assertEqual(len(self.posts), 1)
        self.backend.tick()
        self.assertEqual(len(self.posts), 1)

    def assert_updated_settings_keep_immediate_scan(self, fail_old_scan):
        c = config(); c['intervalSeconds'] = 180
        self.backend.save(c)
        updated = copy.deepcopy(c); updated['intervalSeconds'] = 60
        transport = self.backend.transport
        def change_during_request(url, data=None, headers=None):
            if data is None:
                self.backend.save(updated)
                if fail_old_scan: raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = change_during_request
        self.backend.tick()
        self.assertEqual(self.backend.config()[0]['intervalSeconds'], 60)
        self.assertEqual(self.backend.next_check, 0)
        self.assertIsNone(self.backend.status()['error'])
        self.assertTrue(all(not a['ready'] for a in self.backend.status()['addresses']))
        self.backend.transport = transport
        with patch('server.time.time', return_value=1000):
            self.backend.tick()
        self.assertEqual(self.backend.next_check, 1060)
        self.assertTrue(all(a['ready'] for a in self.backend.status()['addresses']))

    def test_settings_change_during_successful_scan_keeps_immediate_check(self):
        self.assert_updated_settings_keep_immediate_scan(False)

    def test_settings_change_during_failed_scan_does_not_install_old_retry_or_error(self):
        self.assert_updated_settings_keep_immediate_scan(True)

    def test_real_ecdsa_fixture_checksum_and_wrong_network(self):
        self.assertTrue(server.valid_address(A,'testnet-10'))
        self.assertFalse(server.valid_address(A,'mainnet'))
        self.assertFalse(server.valid_address(A[:-1]+'q','testnet-10'))

    def test_change_is_one_outgoing_event(self):
        self.assertEqual(server.movement(tx('send', [input_(A,1000)], [output('external',400),output(B,590)]), {A,B}), ('outgoing',410))

    def test_self_transfer_distinct_from_receiving(self):
        self.assertEqual(server.movement(tx('self',[input_(A,1000)],[output(B,990)]),{A,B}), ('selfTransfers',10))

    def test_precise_small_amount(self):
        self.assertEqual(server.kas(1), '0.00000001')
        self.assertEqual(server.kas(100000000), '1')

    def test_registration_does_not_alert_history_same_timestamp(self):
        self.pages[A] = [tx('old2',outputs=[output(A,1)]),tx('old1',outputs=[output(A,2)])]
        self.backend.save(config())
        self.backend.tick()
        self.backend.tick()
        self.assertEqual(self.posts, [])

    def test_one_alert_per_affected_address_without_replays(self):
        self.backend.save(config())
        self.backend.tick()
        payment = tx('payment',[input_(A,1000)],[output('external',400),output(B,590)])
        self.pages[A] = self.pages[B] = [payment]
        self.backend.tick()
        self.backend.tick()
        self.assertEqual(len(self.posts),2)
        bodies = [json.loads(post[1])['message'] for post in self.posts]
        self.assertTrue(any(body.startswith('Receive 0 -') for body in bodies))
        self.assertTrue(any(body.startswith('Change 0 +') for body in bodies))

    def test_state_survives_restart(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('new',outputs=[output(A,100000000)])]
        self.backend.tick()
        self.backend.db.close()
        self.backend = server.Backend(self.temp.name, self.backend.transport)
        self.backend.tick()
        self.assertEqual(len(self.posts),1)

    def test_delivery_failure_keeps_outbox(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('new',outputs=[output(A,100000000)])]
        transport = self.backend.transport
        def failing(url, data=None, headers=None):
            if data is not None: raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = failing
        self.backend.tick()
        self.assertEqual(self.backend.status()['pending'],1)
        self.backend.transport = transport
        with patch('server.time.time', return_value=self.backend.next_delivery + 1):
            self.backend.delivery_tick()
        self.assertEqual(self.backend.status()['pending'],0)
        self.assertEqual(len(self.posts),1)

    def test_readiness_requires_a_committed_first_scan_and_survives_restart(self):
        c = config(); c['addresses'] = c['addresses'][:1]
        self.backend.save(c)
        self.assertTrue(all(not a['ready'] for a in self.backend.status()['addresses']))
        self.backend.tick()
        self.assertTrue(all(a['ready'] for a in self.backend.status()['addresses']))
        self.backend.db.close()
        self.backend = server.Backend(self.temp.name, self.backend.transport)
        self.assertTrue(all(a['ready'] for a in self.backend.status()['addresses']))
        c = config()
        self.backend.save(c)
        self.assertEqual({a['id']: a['ready'] for a in self.backend.status()['addresses']}, {'a': True, 'b': False})
        self.backend.tick()
        self.assertTrue(all(a['ready'] for a in self.backend.status()['addresses']))
        c['addresses'].append(dict(id='new',address=A.replace('kaspatest:', 'kaspa:'),
            label='Invalid',network='mainnet',enabled=True))
        # Invalid updates cannot fabricate a ready address.
        with self.assertRaises(ValueError): self.backend.save(c)
        self.assertEqual(len(self.backend.status()['addresses']), 2)

    def test_failed_first_scan_does_not_mark_addresses_ready(self):
        self.backend.save(config())
        def fail(*args, **kwargs): raise TimeoutError()
        self.backend.transport = fail
        self.backend.tick()
        self.assertTrue(all(not a['ready'] for a in self.backend.status()['addresses']))

    def queue_payment_without_delivery(self):
        self.backend.save(config())
        self.backend.tick()
        self.pages[A] = [tx('queued', outputs=[output(A,100000000)])]
        self.backend.scan(*self.backend.config())
        self.assertEqual(self.backend.status()['pending'], 1)

    def test_failed_indexer_scan_still_delivers_pending_alerts(self):
        self.queue_payment_without_delivery()
        transport = self.backend.transport
        def fail_reads(url, data=None, headers=None):
            if data is None: raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = fail_reads
        self.backend.tick()
        self.assertEqual(len(self.posts), 1)
        status = self.backend.status()
        self.assertEqual(status['pending'], 0)
        self.assertIn('Monitoring:', status['error'])
        self.assertIsNone(status['deliveryError'])

    def test_delivery_can_run_while_indexer_scan_is_blocked(self):
        self.queue_payment_without_delivery()
        transport = self.backend.transport
        started, release = threading.Event(), threading.Event()
        def slow_reads(url, data=None, headers=None):
            if data is None:
                started.set()
                if not release.wait(3): raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = slow_reads
        thread = threading.Thread(target=self.backend.tick)
        thread.start()
        try:
            self.assertTrue(started.wait(2))
            self.backend.delivery_tick()
            self.assertTrue(thread.is_alive())
            self.assertEqual(len(self.posts), 1)
            self.assertEqual(self.backend.status()['pending'], 0)
        finally:
            release.set()
            thread.join(4)
        self.assertFalse(thread.is_alive())

    def test_delivery_failure_has_its_own_backoff_and_preserves_scan_status(self):
        self.queue_payment_without_delivery()
        transport = self.backend.transport
        def fail_posts(url, data=None, headers=None):
            if data is not None: raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = fail_posts
        self.backend.delivery_tick()
        retry = self.backend.next_delivery
        status = self.backend.status()
        self.assertIn('Delivery:', status['deliveryError'])
        self.assertIsNone(self.backend.db.execute('SELECT error FROM status').fetchone()['error'])
        self.backend.transport = transport
        self.backend.delivery_tick()
        self.assertEqual(self.backend.status()['pending'], 1)
        with patch('server.time.time', return_value=retry + 1):
            self.backend.delivery_tick()
        self.assertEqual(self.backend.status()['pending'], 0)
        self.assertIsNone(self.backend.status()['deliveryError'])
        self.assertEqual(len(self.posts), 1)

    def test_concurrent_delivery_workers_do_not_send_a_queued_alert_twice(self):
        self.queue_payment_without_delivery()
        transport = self.backend.transport
        started, release = threading.Event(), threading.Event()
        def slow_post(url, data=None, headers=None):
            if data is not None:
                started.set()
                if not release.wait(3): raise TimeoutError()
            return transport(url, data, headers)
        self.backend.transport = slow_post
        thread = threading.Thread(target=self.backend.delivery_tick)
        thread.start()
        try:
            self.assertTrue(started.wait(2))
            self.backend.delivery_tick()
        finally:
            release.set()
            thread.join(4)
        self.assertFalse(thread.is_alive())
        self.assertEqual(len(self.posts), 1)
        self.assertEqual(self.backend.status()['pending'], 0)

    def test_queued_alert_survives_restart_and_delivers_without_an_indexer_scan(self):
        self.queue_payment_without_delivery()
        transport = self.backend.transport
        self.backend.db.close()
        self.backend = server.Backend(self.temp.name, transport)
        def posts_only(url, data=None, headers=None):
            if data is None: raise AssertionError('Delivery must not query the blockchain')
            return transport(url, data, headers)
        self.backend.transport = posts_only
        self.backend.delivery_tick()
        self.assertEqual(len(self.posts), 1)
        self.assertEqual(self.backend.status()['pending'], 0)

    def test_paused_monitoring_blocks_independent_delivery(self):
        self.queue_payment_without_delivery()
        c = config(); c['enabled'] = False
        self.backend.save(c)
        self.backend.delivery_tick()
        self.assertEqual(self.posts, [])
        self.assertEqual(self.backend.status()['pending'], 1)

    def test_disabled_monitoring_does_not_poll(self):
        c = config(); c['enabled'] = False
        self.backend.save(c)
        def forbidden(*a,**k): raise AssertionError('Network must not be used')
        self.backend.transport = forbidden
        self.backend.tick()
        self.assertEqual(self.backend.status()['lastCheck'],0)

    def test_invalid_update_preserves_previous_config(self):
        self.backend.save(config())
        before = self.backend.config()
        c = config(); c['addresses'][0]['address'] = 'invalid'
        with self.assertRaises(ValueError): self.backend.save(c)
        self.assertEqual(before,self.backend.config())

    def test_newly_added_address_does_not_replay_old_history(self):
        c = config(); c['addresses'] = c['addresses'][:1]
        self.backend.save(c); self.backend.tick()
        self.pages[B] = [tx('historical',outputs=[output(B,5)])]
        self.backend.save(config()); self.backend.tick()
        self.assertEqual(self.posts,[])

    def test_address_alerts_use_individual_movements_not_wallet_net(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[B] = [tx('change-only-query', [input_(A,1000)], [output('external',400),output(B,590)])]
        self.backend.tick()
        self.assertEqual(len(self.posts),2)
        bodies = [json.loads(post[1])['message'] for post in self.posts]
        self.assertTrue(any('Total Balance: 1,000 TKAS' in body for body in bodies))
        self.assertTrue(any('Total Balance: 2,000 TKAS' in body for body in bodies))

    def test_removed_account_does_not_deliver_queued_alert(self):
        self.backend.save(config()); self.backend.tick()
        with self.backend.db:
            self.backend.db.execute('INSERT INTO outbox(group_id,txid,kind,body,server,topic) VALUES(?,?,?,?,?,?)',
                (GROUP,'pending','incoming','old','https://ntfy.sh','test-fixture'))
        c = config(); c['addresses'] = []; c['accounts'] = []
        self.backend.save(c); self.backend.tick()
        self.assertEqual(self.posts,[])
        self.assertEqual(self.backend.status()['pending'],0)

    def test_failed_scan_keeps_previous_checkpoint(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('first',outputs=[output(A,10)])]; self.backend.tick()
        self.pages[A] = [tx('different',outputs=[output(A,1)],at=200)]
        self.backend.tick()
        row = self.backend.db.execute('SELECT anchor FROM cursors WHERE address=?',(A,)).fetchone()
        self.assertEqual(row['anchor'],'first')
        self.assertIn('checkpoint',self.backend.status()['error'])

    def test_paused_address_is_not_polled(self):
        c = config(); c['addresses'][1]['enabled'] = False
        self.backend.save(c)
        transport = self.backend.transport
        requested = []
        def record(url, data=None, headers=None):
            requested.append(url)
            return transport(url,data,headers)
        self.backend.transport = record
        self.backend.tick()
        self.assertTrue(any(A in url for url in requested))
        self.assertFalse(any(B in url for url in requested))

    def test_paused_address_drops_its_queued_alert_but_keeps_other_address_active(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('a-received',outputs=[output(A,100000000)])]
        transport = self.backend.transport
        def fail_delivery(url, data=None, headers=None):
            if data is not None: raise TimeoutError()
            return transport(url,data,headers)
        self.backend.transport = fail_delivery
        self.backend.tick()
        self.assertEqual(self.backend.status()['pending'],1)
        c = config(); c['addresses'][0]['enabled'] = False
        self.backend.save(c)
        self.backend.transport = transport
        self.backend.tick()
        self.assertEqual(self.posts,[])
        self.assertEqual(self.backend.status()['pending'],0)
        self.assertEqual(server.groups(c)[0]['watched'],{B})

    def test_pause_all_then_track_all_does_not_replay_accepted_but_unacknowledged_alert(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('already-received',outputs=[output(A,100000000)])]
        transport = self.backend.transport
        def lost_ack(url,data=None,headers=None):
            result = transport(url,data,headers)
            if data is not None: raise TimeoutError('Accepted upstream, response lost')
            return result
        self.backend.transport = lost_ack
        self.backend.tick()
        self.assertEqual(len(self.posts),1)
        self.assertEqual(self.backend.status()['pending'],1)
        paused = config()
        for address in paused['addresses']: address['enabled'] = False
        self.backend.save(paused)
        self.assertEqual(self.backend.status()['pending'],0)
        self.backend.save(config())
        self.backend.transport = transport
        self.backend.tick()
        self.assertEqual(len(self.posts),1)
        self.pages[A].insert(0,tx('new-after-resume',outputs=[output(A,200000000)],at=200))
        self.backend.tick()
        self.assertEqual(len(self.posts),2)

    def test_pause_one_preserves_unrelated_retry_deadline_and_never_revives_canceled_alert(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('payment-a',outputs=[output(A,100000000)])]
        self.pages[B] = [tx('payment-b',outputs=[output(B,200000000)])]
        self.backend.scan(*self.backend.config())
        transport = self.backend.transport
        def failed(url,data=None,headers=None):
            if data is not None: raise TimeoutError()
            return transport(url,data,headers)
        self.backend.transport = failed
        self.backend.delivery_tick()
        retry = self.backend.next_delivery
        paused = config(); paused['addresses'][0]['enabled'] = False
        self.backend.save(paused)
        self.assertEqual(self.backend.status()['pending'],1)
        self.assertEqual(self.backend.next_delivery,retry)
        resumed = config(); resumed['messageFormat']['title']='Edited title'
        self.backend.save(resumed)
        self.assertEqual(self.backend.next_delivery,retry)
        self.backend.transport = transport
        self.backend.delivery_tick()
        self.assertEqual(self.posts,[])
        with patch('server.time.time',return_value=retry+1): self.backend.delivery_tick()
        self.assertEqual(len(self.posts),1)
        self.assertIn('Change 0',json.loads(self.posts[0][1])['message'])
        self.backend.tick()
        self.assertEqual(len(self.posts),1)

    def test_pause_cancels_remaining_rows_already_fetched_by_delivery_worker(self):
        self.backend.save(config()); self.backend.tick()
        self.pages[A] = [tx('payment-a',outputs=[output(A,100000000)])]
        self.pages[B] = [tx('payment-b',outputs=[output(B,200000000)])]
        self.backend.scan(*self.backend.config())
        transport = self.backend.transport
        started,release = threading.Event(),threading.Event()
        def in_flight(url,data=None,headers=None):
            if data is not None:
                started.set()
                if not release.wait(3): raise TimeoutError()
            return transport(url,data,headers)
        self.backend.transport = in_flight
        worker=threading.Thread(target=self.backend.delivery_tick); worker.start()
        try:
            self.assertTrue(started.wait(2))
            paused=config()
            for address in paused['addresses']: address['enabled']=False
            self.backend.save(paused)
            self.backend.save(config())
        finally:
            release.set(); worker.join(4)
        self.assertFalse(worker.is_alive())
        self.assertEqual(len(self.posts),1) # The first request was already in flight.
        self.assertEqual(self.backend.status()['pending'],0)
        self.backend.delivery_tick()
        self.assertEqual(len(self.posts),1)

    def test_canceled_legacy_and_address_alerts_stay_canceled_after_restart(self):
        self.queue_payment_without_delivery()
        with self.backend.db:
            self.backend.db.execute('INSERT INTO outbox(group_id,txid,kind,body,server,topic,source_addresses) VALUES(?,?,?,?,?,?,?)',
                (GROUP,'legacy-paused','incoming','Legacy','https://ntfy.sh','test-fixture',json.dumps([A])))
        paused=config()
        for address in paused['addresses']: address['enabled']=False
        self.backend.save(paused)
        self.assertEqual(self.backend.status()['pending'],0)
        transport=self.backend.transport
        self.backend.db.close()
        self.backend=server.Backend(self.temp.name,transport)
        self.backend.save(config()); self.backend.delivery_tick()
        self.assertEqual(self.posts,[])
        self.assertEqual(self.backend.status()['pending'],0)

    def test_remove_all_selected_addresses_stops_address_queries(self):
        c = config(); c['addresses'] = []; c['accounts'] = []
        self.backend.save(c)
        def forbidden(*a,**k): raise AssertionError('No address request expected')
        self.backend.transport = forbidden
        self.backend.tick()
        self.assertIsNone(self.backend.status()['error'])

    def test_generated_pairing_code_authenticates_backend_and_watchlist_update(self):
        fixture_token = 'fixture-token-' + 'x' * 40
        (Path(self.temp.name)/'backend-token').write_text(fixture_token)
        result = subprocess.run([sys.executable,str(Path(__file__).with_name('server.py')),
            '--pair','--data',self.temp.name,'--url','http://fixture.local:8765'],
            check=True,capture_output=True,text=True)
        pairing = json.loads(result.stdout)
        self.assertEqual(pairing['service'],'kassigner-notifications')
        self.assertEqual(pairing['url'],'http://fixture.local:8765')
        http = ThreadingHTTPServer(('127.0.0.1',0),server.Handler)
        http.backend, http.token = self.backend, fixture_token
        thread = threading.Thread(target=http.serve_forever,daemon=True); thread.start()
        try:
            base = f'http://127.0.0.1:{http.server_port}/v1/'
            headers = {'Authorization':'Bearer '+pairing['token'],'Content-Type':'application/json'}
            with urlopen(Request(base+'status',headers=headers)) as response:
                self.assertEqual(json.load(response)['service'],pairing['service'])
            selected = config(); selected['addresses'][1]['enabled'] = False
            with urlopen(Request(base+'configuration',method='PUT',headers=headers,
                    data=json.dumps(selected).encode())) as response:
                self.assertEqual(json.load(response)['revision'],1)
            self.assertEqual(server.groups(self.backend.config()[0])[0]['watched'],{A})
        finally:
            http.shutdown(); http.server_close(); thread.join()

    def test_failed_atomic_rotation_keeps_existing_token_and_cleans_temporary_file(self):
        directory = Path(self.temp.name)
        token = directory / 'backend-token'
        token.write_text('fixture-original-token')
        with patch('server.os.fsync', side_effect=OSError('fixture write failure')):
            with self.assertRaises(OSError): server.rotate_token(directory)
        self.assertEqual(token.read_text(), 'fixture-original-token')
        self.assertEqual(list(directory.glob('backend-token-*')), [])

    def test_manual_rotation_preserves_database_and_port_and_revokes_old_code(self):
        self.queue_payment_without_delivery()
        directory = Path(self.temp.name)
        (directory / 'backend-port').write_text('8766')
        script = str(Path(server.__file__).resolve())
        def pair():
            return json.loads(subprocess.check_output([sys.executable, script, '--data', str(directory),
                '--pair', '--url', 'http://fixture.local:8766'], text=True))
        old = pair()
        self.assertEqual(pair(), old)  # Ordinary pairing never rotates.
        before = list(self.backend.db.iterdump())
        result = subprocess.run([sys.executable, script, '--data', str(directory), '--rotate-token'],
            capture_output=True, text=True, check=True)
        new = pair()
        self.assertNotEqual(old['token'], new['token'])
        self.assertNotIn(new['token'], result.stdout)
        self.assertEqual(new['url'], old['url'])
        self.assertEqual((directory / 'backend-port').read_text(), '8766')
        self.assertEqual((directory / 'backend-token').stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(self.backend.db.iterdump()), before)
        self.assertEqual(pair(), new)
        self.assertEqual(list(directory.glob('backend-token-*')), [])
        http = ThreadingHTTPServer(('127.0.0.1',0),server.Handler)
        http.backend, http.token = self.backend, new['token']
        thread = threading.Thread(target=http.serve_forever,daemon=True); thread.start()
        try:
            endpoint = f'http://127.0.0.1:{http.server_port}/v1/status'
            with self.assertRaises(HTTPError) as rejected:
                urlopen(Request(endpoint, headers={'Authorization':'Bearer '+old['token']}))
            self.assertEqual(rejected.exception.code, 401)
            rejected.exception.close()
            with urlopen(Request(endpoint, headers={'Authorization':'Bearer '+new['token']})) as response:
                self.assertEqual(json.load(response)['pending'], 1)
        finally:
            http.shutdown(); http.server_close(); thread.join()
        subprocess.run([sys.executable, script, '--data', str(directory), '--rotate-token'],
            capture_output=True, check=True)
        self.assertNotEqual(pair()['token'], new['token'])
        self.assertEqual(list(self.backend.db.iterdump()), before)

    def test_port_selection_leaves_occupied_listener_alone(self):
        with socket.socket(socket.AF_INET,socket.SOCK_STREAM) as occupied:
            occupied.bind(('0.0.0.0',0)); occupied.listen()
            original = occupied.getsockname()[1]
            chosen = server.available_port(original)
            self.assertNotEqual(chosen,original)
            self.assertEqual(occupied.getsockname()[1],original)
            with socket.create_connection(('127.0.0.1',original),timeout=1):
                pass

    def test_saved_port_is_used_in_pairing_code(self):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1',0)); port = probe.getsockname()[1]
        script = str(Path(__file__).with_name('server.py'))
        subprocess.run([sys.executable,script,'--data',self.temp.name,'--configure-port',
            '--port',str(port)],check=True,capture_output=True,text=True)
        self.assertEqual(server.configured_port(self.temp.name),port)
        result = subprocess.run([sys.executable,script,'--data',self.temp.name,'--pair'],
            check=True,capture_output=True,text=True)
        self.assertTrue(json.loads(result.stdout)['url'].endswith(':'+str(port)))

    def test_backend_starts_on_saved_port_and_readiness_authenticates(self):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1',0)); port = probe.getsockname()[1]
        (Path(self.temp.name)/'backend-port').write_text(str(port))
        token = 'fixture-ready-token-'+'x'*40
        (Path(self.temp.name)/'backend-token').write_text(token)
        process = subprocess.Popen([sys.executable,str(Path(__file__).with_name('server.py')),
            '--data',self.temp.name,'--host','127.0.0.1'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            server.wait_ready(port,token,timeout=5)
            self.assertIsNone(process.poll())
        finally:
            process.terminate(); process.communicate(timeout=5)

    def test_readiness_rejects_a_different_service(self):
        class OtherService(BaseHTTPRequestHandler):
            def do_GET(self):
                body = b'{"service":"other-service","version":1}'
                self.send_response(200); self.end_headers(); self.wfile.write(body)
            def log_message(self,*_): pass
        http = ThreadingHTTPServer(('127.0.0.1',0),OtherService)
        thread = threading.Thread(target=http.serve_forever,daemon=True); thread.start()
        try:
            with self.assertRaises(RuntimeError):
                server.wait_ready(http.server_port,'fixture-token',timeout=0.1)
        finally:
            http.shutdown(); http.server_close(); thread.join()

    def test_status_validation_matches_required_and_nested_ios_fields(self):
        valid = self.backend.status()
        server.validate_status(valid)
        cases = [('lastCheck', None), ('nextCheck', 'later'), ('enabled', 1),
                 ('logs', [{'time': 1, 'message': None}]),
                 ('addresses', [{'id': 'fixture', 'ready': 'yes'}]),
                 ('delivery', {'server': 'https://fixture.invalid'}), ('features', [1])]
        for key, value in cases:
            with self.subTest(key=key):
                invalid = dict(valid, **{key: value})
                with self.assertRaisesRegex(ValueError, key):
                    server.validate_status(invalid)
        del valid['revision']
        with self.assertRaisesRegex(ValueError, 'revision'):
            server.validate_status(valid)

    def test_readiness_identifies_http_json_and_schema_errors_without_payloads(self):
        import io
        for code in (401, 404, 302, 503):
            with self.subTest(code=code), patch('server.build_opener') as make:
                make.return_value.open.side_effect = HTTPError('http://fixture/', code, 'fixture', {}, io.BytesIO(b'private-payload'))
                with self.assertRaisesRegex(RuntimeError, f'HTTP {code}') as failure:
                    server.wait_ready(8766, 'fixture-token', timeout=0.01)
                self.assertNotIn('private-payload', str(failure.exception))
                self.assertNotIn('fixture-token', str(failure.exception))
        for raw, expected in [(b'<html>private-payload</html>', 'invalid JSON'),
                              (b'{"service":"kassigner-notifications","version":1}', 'revision'),
                              (b'null', 'root'), (b'x' * 1_000_001, 'size')]:
            with self.subTest(expected=expected), patch('server.build_opener') as make:
                make.return_value.open.return_value = io.BytesIO(raw)
                with self.assertRaisesRegex(RuntimeError, expected) as failure:
                    server.wait_ready(8766, 'fixture-token', timeout=0.1)
                self.assertNotIn('private-payload', str(failure.exception))

    def test_shared_message_format_cases(self):
        cases = json.loads(Path(__file__).with_name('test_message_formats.json').read_text())
        for case in cases:
            with self.subTest(name=case['name']):
                self.assertEqual(server.message_body('Entity X',case['changeSompi'],case['balanceSompi'],
                    case['format'],case['network']),case['expected'])

    def test_custom_title_name_and_address_balance_are_three_lines(self):
        c = config(); c['addresses'][0]['notificationName']='Entity X'
        c['messageFormat']['title']='Entity Alerts'
        self.backend.save(c); self.backend.tick()
        self.assertEqual(self.balance_requests,[])
        self.pages[A]=[tx('formatted',outputs=[output(A,2550000000)])]
        self.backend.tick(); self.backend.tick()
        self.assertEqual(len(self.posts),1)
        payload=json.loads(self.posts[0][1])
        self.assertEqual(payload['title'],'Entity Alerts')
        self.assertEqual(payload['message'],'Entity X +25.5 TKAS\nTotal Balance: 1,000 TKAS')
        self.assertEqual(self.balance_requests,[A])
        self.assertIn('message-format',self.backend.status()['features'])

    def test_queued_message_uses_latest_format_and_name(self):
        c=config(); self.backend.save(c); self.backend.tick()
        transport=self.backend.transport
        def failed(url,data=None,headers=None):
            if data is not None: raise TimeoutError()
            return transport(url,data,headers)
        self.backend.transport=failed
        self.pages[A]=[tx('queued',outputs=[output(A,2550000000)])]
        self.backend.tick(); self.assertEqual(self.backend.status()['pending'],1)
        c['messageFormat']=dict(title='Updated',decimalPlaces=0,showTotalBalance=False)
        c['addresses'][0]['notificationName']='Entity Y'
        retry = self.backend.next_delivery
        self.backend.save(c); self.backend.transport=transport; self.backend.tick()
        self.assertEqual(self.posts,[])
        self.assertEqual(self.backend.next_delivery,retry)
        with patch('server.time.time',return_value=retry+1): self.backend.delivery_tick()
        payload=json.loads(self.posts[0][1])
        self.assertEqual(payload['title'],'Updated')
        self.assertEqual(payload['message'],'Entity Y +26 TKAS')
        self.assertEqual(self.balance_requests,[A])

    def test_outgoing_balance_is_only_the_selected_address(self):
        c=config(); c['addresses'][0]['notificationName']='Entity X'; c['addresses'][1]['enabled']=False
        self.backend.save(c); self.backend.tick()
        self.balances[A]=0
        self.pages[A]=[tx('send',[input_(A,5000000000)],[output('external',2000000000),output(B,2990000000)])]
        self.backend.tick()
        payload=json.loads(self.posts[0][1])
        self.assertEqual(payload['message'],'Entity X -50 TKAS\nTotal Balance: 0 TKAS')
        self.assertEqual(self.balance_requests,[A])

    def test_balance_failure_does_not_advance_checkpoint(self):
        self.backend.save(config()); self.backend.tick()
        transport=self.backend.transport
        def failed(url,data=None,headers=None):
            if url.endswith('/balance'): raise TimeoutError()
            return transport(url,data,headers)
        self.backend.transport=failed
        self.pages[A]=[tx('balance-failed',outputs=[output(A,100000000)])]
        self.backend.tick()
        self.assertEqual(self.backend.db.execute('SELECT anchor FROM cursors WHERE address=?',(A,)).fetchone()['anchor'],'')
        self.assertEqual(self.backend.status()['pending'],0)
        self.backend.transport=transport; self.backend.tick()
        self.assertEqual(len(self.posts),1)

    def test_unicode_title_and_test_message_follow_format(self):
        c=config(); c['messageFormat']['title']='Entité X 🔔'
        self.backend.save(c); self.backend.test()
        payload=json.loads(self.posts[0][1])
        self.assertEqual(payload['title'],'Entité X 🔔')
        self.assertIn('(Test)',payload['message'])
        self.assertEqual(len(payload['message'].splitlines()),2)
        self.assertTrue(self.posts[0][0].endswith('/'))

    def test_invalid_format_or_multiline_name_preserves_configuration(self):
        self.backend.save(config()); previous=self.backend.config()
        for field,value in [('title','bad\ntitle'),('decimalPlaces',2),('showTotalBalance','yes')]:
            c=config(); c['messageFormat'][field]=value
            with self.assertRaises(ValueError): self.backend.save(c)
            self.assertEqual(self.backend.config(),previous)
        c=config(); c['addresses'][0]['notificationName']='bad\nname'
        with self.assertRaises(ValueError): self.backend.save(c)

    def test_wallet_name_inheritance_and_individual_external_overrides(self):
        c=config(); c['accounts'][0]['notificationName']='My Wallet'
        self.assertEqual(server.notification_name(c['addresses'][0],c),'My Wallet')
        c['addresses'][0]['notificationName']='Individual'
        self.assertEqual(server.notification_name(c['addresses'][0],c),'Individual')
        external=dict(c['addresses'][1],accountID=None,label='Entity X')
        self.assertEqual(server.notification_name(external,c),'Entity X')

    def test_shared_wallet_names_are_used_in_delivered_messages(self):
        c=config(); c['accounts'][0]['notificationName']='My Wallet'
        self.backend.save(c); self.backend.tick()
        self.pages[A]=[tx('shared-a',outputs=[output(A,2550000000)])]
        self.pages[B]=[tx('shared-b',outputs=[output(B,100000000)])]
        self.backend.tick()
        messages=[json.loads(post[1])['message'] for post in self.posts]
        self.assertEqual(len(messages),2)
        self.assertTrue(all(message.startswith('My Wallet +') for message in messages))
        c['addresses'][0]['notificationName']='Individual'
        self.backend.save(c)
        self.pages[A].insert(0,tx('override',outputs=[output(A,100000000)],at=200))
        self.backend.tick()
        self.assertTrue(json.loads(self.posts[-1][1])['message'].startswith('Individual +1 TKAS'))

    def test_external_address_alert_has_custom_title_and_two_body_lines(self):
        c=config(); c['accounts']=[]; c['addresses']=c['addresses'][:1]
        c['addresses'][0].pop('accountID'); c['addresses'][0]['label']='Entity X'
        c['messageFormat']['title']='Your Chosen Title'
        self.backend.save(c); self.backend.tick()
        self.pages[A]=[tx('external-address',outputs=[output(A,2550000000)])]
        self.backend.tick()
        payload=json.loads(self.posts[0][1])
        self.assertEqual(payload['title'],'Your Chosen Title')
        self.assertEqual(payload['message'],'Entity X +25.5 TKAS\nTotal Balance: 1,000 TKAS')
        self.assertEqual(len(payload['message'].splitlines()),2)

    def test_naming_wallet_alone_does_not_watch_its_addresses(self):
        c=config(); c['addresses']=[]; c['accounts'][0]['notificationName']='My Wallet'
        self.backend.save(c)
        def forbidden(*a,**k): raise AssertionError('Naming must not enroll addresses')
        self.backend.transport=forbidden; self.backend.tick()
        self.assertIsNone(self.backend.status()['error'])
        self.assertEqual(self.backend.status()['pending'],0)

    def test_invalid_wallet_name_and_duplicate_external_address_are_rejected(self):
        c=config(); c['accounts'][0]['notificationName']='bad\nname'
        with self.assertRaises(ValueError): self.backend.save(c)
        c=config(); c['addresses'].append(dict(c['addresses'][0],id='duplicate',accountID=None))
        with self.assertRaises(ValueError): self.backend.save(c)

    def test_http_delivery_conflicts_editability_and_restart(self):
        http = ThreadingHTTPServer(('127.0.0.1',0),server.Handler)
        http.backend, http.token = self.backend, 'fixture-only-token'
        thread = threading.Thread(target=http.serve_forever,daemon=True); thread.start()
        base = f'http://127.0.0.1:{http.server_port}/v1/'
        def call(path, value=None, method='GET'):
            request = Request(base+path, method=method,
                data=json.dumps(value).encode() if value is not None else None,
                headers={'Authorization':'Bearer fixture-only-token','Content-Type':'application/json'})
            with urlopen(request) as response:
                return json.load(response)
        try:
            first = config()
            call('configuration',first,'PUT')
            self.backend.tick()
            old = copy.deepcopy(first)
            remote = call('status')
            self.assertIn('delivery-conflict-protection', remote['features'])
            updated = copy.deepcopy(first)
            updated['topic'] = 'new-editable-topic'
            updated['expectedDelivery'] = remote['delivery']
            call('configuration',updated,'PUT')
            preserved = self.backend.config()
            checkpoints = list(self.backend.db.execute('SELECT * FROM cursors'))
            for stale in (old, dict(old, expectedDelivery=remote['delivery'])):
                with self.assertRaises(HTTPError) as error:
                    call('configuration',stale,'PUT')
                self.assertEqual(error.exception.code,409)
                error.exception.close()
                self.assertEqual(self.backend.config(),preserved)
            self.assertEqual(list(self.backend.db.execute('SELECT * FROM cursors')),checkpoints)
            # A legacy device can update other settings only while its route matches.
            unchanged = copy.deepcopy(updated); unchanged.pop('expectedDelivery')
            unchanged['intervalSeconds'] = 120
            call('configuration',unchanged,'PUT')
            self.assertEqual(self.backend.config()[0]['topic'],'new-editable-topic')
            # Restart does not remove protection or require a hardcoded topic.
            reopened = server.Backend(self.temp.name,self.backend.transport)
            try:
                with self.assertRaises(server.DeliveryConflict):
                    reopened.save(old,protect_delivery=True)
            finally:
                reopened.db.close()
            # Deliberately editing again requires a fresh server acknowledgment.
            final = copy.deepcopy(unchanged)
            final['topic'] = 'another-editable-topic'
            final['expectedDelivery'] = call('status')['delivery']
            call('configuration',final,'PUT')
            before = len(self.posts)
            with self.assertRaises(HTTPError) as error:
                call('test',{'expectedDelivery':remote['delivery']},'POST')
            self.assertEqual(error.exception.code,409); error.exception.close()
            self.assertEqual(len(self.posts),before)
            call('test',{'expectedDelivery':call('status')['delivery']},'POST')
            self.assertEqual(json.loads(self.posts[-1][1])['topic'],'another-editable-topic')
            # New real activity follows the current route; baseline/checkpoints survive.
            self.pages[A] = [tx('after-topic-edit',outputs=[output(A,100000000)])]
            self.backend.tick()
            self.assertEqual(json.loads(self.posts[-1][1])['topic'],'another-editable-topic')
            self.assertEqual(self.backend.status()['pending'],0)
        finally:
            http.shutdown(); http.server_close(); thread.join()

    def test_api_requires_authentication(self):
        http = ThreadingHTTPServer(('127.0.0.1',0),server.Handler)
        http.backend, http.token = self.backend, 'fixture-only-token'
        thread = threading.Thread(target=http.serve_forever,daemon=True); thread.start()
        try:
            url = f'http://127.0.0.1:{http.server_port}/v1/status'
            with self.assertRaises(HTTPError) as error: urlopen(url)
            self.assertEqual(error.exception.code,401)
            error.exception.close()
            with urlopen(Request(url,headers={'Authorization':'Bearer fixture-only-token'})) as reply:
                self.assertEqual(json.load(reply)['service'],'kassigner-notifications')
            selected = config(); selected['addresses'][1]['enabled'] = False
            update_url = url.removesuffix('status') + 'configuration'
            update = Request(update_url, method='PUT', data=json.dumps(selected).encode(),
                headers={'Authorization':'Bearer fixture-only-token','Content-Type':'application/json'})
            with urlopen(update) as reply:
                self.assertEqual(json.load(reply)['revision'],1)
            self.assertEqual(server.groups(self.backend.config()[0])[0]['watched'],{A})
        finally:
            http.shutdown(); http.server_close(); thread.join()


if __name__ == '__main__':
    unittest.main()
