#!/usr/bin/env python3
"""KasSigner notification backend. Python standard library only; no wallet keys."""
import argparse
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import socket
import sqlite3
import threading
import tempfile
import time
from decimal import Decimal, ROUND_HALF_UP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import Request, urlopen, HTTPRedirectHandler, ProxyHandler, build_opener

API = {'mainnet': 'https://api.kaspa.org', 'testnet-10': 'https://api-tn10.kaspa.org'}
DEFAULT = dict(enabled=False, ntfyServer='https://ntfy.sh', topic='', intervalSeconds=180,
               incoming=True, outgoing=True, selfTransfers=False, addresses=[], accounts=[],
               messageFormat=dict(title='KasSigner',decimalPlaces=1,showTotalBalance=True))


class DeliveryConflict(ValueError):
    pass


def delivery_destination(config):
    return dict(server=config['ntfyServer'].rstrip('/'), topic=config['topic'])


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def request(url, data=None, headers=None):
    req = Request(url, data=data, headers={'User-Agent': 'KasSigner-Notifications/1', **(headers or {})})
    with build_opener(NoRedirect).open(req, timeout=15) as response:
        return response.read(), response.headers


def valid_address(address, network):
    """Kaspa cashaddr checksum, version, and payload length (P2PK/ECDSA/P2SH)."""
    if not isinstance(address, str) or address != address.lower() or len(address) > 120:
        return False
    prefix, separator, payload = address.partition(':')
    if not separator or prefix != ('kaspa' if network == 'mainnet' else 'kaspatest'):
        return False
    alphabet = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l'
    try:
        values = [alphabet.index(char) for char in payload]
    except ValueError:
        return False
    if len(values) < 9:
        return False
    checksum = 1
    for value in [ord(c) & 31 for c in prefix] + [0] + values:
        top = checksum >> 35
        checksum = ((checksum & 0x07ffffffff) << 5) ^ value
        for bit, generator in enumerate([0x98f2bc8e61, 0x79b76d99e2, 0xf33e5fb3c4, 0xae2eabe2a8, 0x1e4f43e470]):
            if top & (1 << bit):
                checksum ^= generator
    if checksum != 1:
        return False
    acc = bits = 0
    decoded = []
    for value in values[:-8]:
        acc = ((acc << 5) | value) & 0xffff
        bits += 5
        if bits >= 8:
            bits -= 8
            decoded.append((acc >> bits) & 255)
    if bits >= 5 or ((acc << (8 - bits)) & 255):
        return False
    return bool(decoded) and len(decoded) == {0: 33, 1: 34, 8: 33}.get(decoded[0], -1)


def validated_format(value):
    if not isinstance(value, dict):
        raise ValueError('Invalid message format.')
    title = value.get('title', 'KasSigner')
    places = value.get('decimalPlaces', 1)
    balance = value.get('showTotalBalance', True)
    if not isinstance(title, str) or not title.strip() or len(title) > 80 or not title.isprintable():
        raise ValueError('Use a notification title of 1–80 characters on one line.')
    if type(places) is not int or places not in (0, 1) or type(balance) is not bool:
        raise ValueError('Invalid message display preferences.')
    return dict(title=title.strip(),decimalPlaces=places,showTotalBalance=balance)


def display_amount(sompi, places=1):
    amount = Decimal(abs(sompi)) / Decimal(100000000)
    threshold = Decimal(1).scaleb(-places)
    if 0 < amount < threshold:
        return '<1' if places == 0 else '<0.1'
    rounded = amount.quantize(threshold, rounding=ROUND_HALF_UP)
    text = format(rounded, f',.{places}f')
    return text.rstrip('0').rstrip('.') if places else text


def address_key(network, address):
    return hashlib.sha256((network + ':' + address).encode()).hexdigest()


def notification_name(entry, config=None):
    override = ' '.join((entry.get('notificationName') or '').split())
    if override:
        return override[:60]
    if entry.get('accountID') and config:
        account = next((a for a in config['accounts'] if a['id'] == entry['accountID']),None)
        shared = ' '.join((account.get('notificationName') or '').split()) if account else ''
        if shared:
            return shared[:60]
    return ' '.join((entry.get('label') or 'Address').split())[:60] or 'Address'


def message_body(name, change, balance, formatting, network):
    symbol = 'KAS' if network == 'mainnet' else 'TKAS'
    sign = '+' if change >= 0 else '-'
    lines = [f"{' '.join(name.split())[:60]} {sign}{display_amount(change,formatting['decimalPlaces'])} {symbol}"]
    if formatting['showTotalBalance']:
        lines.append(f"Total Balance: {display_amount(balance,formatting['decimalPlaces'])} {symbol}")
    return '\n'.join(lines)


def validate_config(value):
    if not isinstance(value, dict):
        raise ValueError('Invalid configuration.')
    result = {key: value.get(key, default) for key, default in DEFAULT.items()}
    result['messageFormat'] = validated_format(result['messageFormat'])
    for key in ('enabled', 'incoming', 'outgoing', 'selfTransfers'):
        if type(result[key]) is not bool:
            raise ValueError('Invalid monitoring preference.')
    interval = result['intervalSeconds']
    if type(interval) is not int or not 60 <= interval <= 86400:
        raise ValueError('Check interval must be between 60 seconds and one day.')
    server = urlsplit(result['ntfyServer'])
    if server.scheme != 'https' or not server.hostname or server.username or server.password or server.query or server.fragment:
        raise ValueError('Use an HTTPS ntfy server URL.')
    result['ntfyServer'] = result['ntfyServer'].rstrip('/')
    if not isinstance(result['topic'], str) or (result['topic'] and not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', result['topic'])):
        raise ValueError('Topic must contain 1–64 letters, numbers, underscores, or hyphens.')
    if result['enabled'] and not result['topic']:
        raise ValueError('Set a delivery topic before starting monitoring.')
    if not isinstance(result['accounts'], list) or not isinstance(result['addresses'], list) or len(result['addresses']) > 10000:
        raise ValueError('Invalid address list.')
    accounts = {}
    for account in result['accounts']:
        if (not isinstance(account, dict) or not re.fullmatch(r'[a-f0-9]{64}', str(account.get('id', '')))
                or account.get('network') not in API or not isinstance(account.get('name'), str)
                or len(account['name']) > 120):
            raise ValueError('Invalid account.')
        if account['id'] in accounts:
            raise ValueError('Duplicate account.')
        shared = account.get('notificationName')
        if shared is not None and (not isinstance(shared,str) or len(shared) > 60 or (shared and not shared.isprintable())):
            raise ValueError('Use a wallet notification name of up to 60 characters on one line.')
        accounts[account['id']] = account
    ids = set()
    selected_addresses = set()
    for address in result['addresses']:
        if (not isinstance(address, dict) or address.get('network') not in API
                or not valid_address(address.get('address'), address['network'])
                or not isinstance(address.get('label'), str) or len(address['label']) > 120
                or type(address.get('enabled')) is not bool
                or not isinstance(address.get('id'), str) or address['id'] in ids):
            raise ValueError('Invalid or duplicate address.')
        name = address.get('notificationName')
        if name is not None and (not isinstance(name,str) or len(name) > 60 or (name and not name.isprintable())):
            raise ValueError('Use a notification name of up to 60 characters on one line.')
        key = (address['network'],address['address'])
        if key in selected_addresses:
            raise ValueError('This address is already listed.')
        selected_addresses.add(key)
        ids.add(address['id'])
        owner = address.get('accountID')
        if owner is not None and (owner not in accounts or accounts[owner]['network'] != address['network']):
            raise ValueError('Address account or network does not match.')
    return result


def groups(config):
    accounts = {a['id']: a for a in config['accounts']}
    result = {}
    for address in config['addresses']:
        owner = address.get('accountID')
        group_id = owner or address_key(address['network'],address['address'])
        group = result.setdefault(group_id, dict(id=group_id, network=address['network'],
            name=accounts[owner]['name'] if owner else (address['label'] or 'Address'), owned=set(), watched=set()))
        group['owned'].add(address['address'])
        if address['enabled']:
            group['watched'].add(address['address'])
    return [group for group in result.values() if group['watched']]


def movement(tx, owned):
    inputs, outputs = tx.get('inputs'), tx.get('outputs')
    if inputs is None and tx.get('subnetwork_id') == '0100000000000000000000000000000000000000':
        inputs = []
    if not isinstance(inputs, list) or not isinstance(outputs, list):
        raise ValueError('Transaction inputs or outputs are unavailable.')
    if any(i.get('previous_outpoint_address') is None or i.get('previous_outpoint_amount') is None for i in inputs):
        raise ValueError('Transaction inputs could not be resolved.')
    spent = sum(int(i['previous_outpoint_amount']) for i in inputs if i['previous_outpoint_address'] in owned)
    received = sum(int(o['amount']) for o in outputs if o.get('script_public_key_address') in owned)
    external_output = any(o.get('script_public_key_address') not in owned for o in outputs)
    if spent and not external_output:
        return 'selfTransfers', spent - received
    if spent:
        # Wallet decrease includes the fee; do not describe it as the recipient amount.
        return 'outgoing', spent - received
    return 'incoming', received


def kas(sompi):
    return format(Decimal(sompi) / Decimal(100000000), ',.8f').rstrip('0').rstrip('.')


class Backend:
    def __init__(self, directory, transport=request):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.lock = threading.RLock()
        self.check_lock = threading.Lock()
        self.delivery_lock = threading.Lock()
        self.next_delivery = 0
        self.delivery_error = None
        self.transport = transport
        self.db = sqlite3.connect(self.directory / 'notifications.sqlite3', check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''PRAGMA journal_mode=WAL;
          CREATE TABLE IF NOT EXISTS settings(id INTEGER PRIMARY KEY CHECK(id=1), value TEXT NOT NULL, revision INTEGER NOT NULL);
          CREATE TABLE IF NOT EXISTS cursors(network TEXT, address TEXT, anchor TEXT, PRIMARY KEY(network,address));
          CREATE TABLE IF NOT EXISTS seen(group_id TEXT, txid TEXT, PRIMARY KEY(group_id,txid));
          CREATE TABLE IF NOT EXISTS outbox(id INTEGER PRIMARY KEY, group_id TEXT, txid TEXT, kind TEXT, body TEXT,
            server TEXT, topic TEXT, sent INTEGER DEFAULT 0, UNIQUE(group_id,txid));
          CREATE TABLE IF NOT EXISTS logs(id INTEGER PRIMARY KEY, time INTEGER, message TEXT);
          CREATE TABLE IF NOT EXISTS status(id INTEGER PRIMARY KEY CHECK(id=1), last_check INTEGER, error TEXT);
          INSERT OR IGNORE INTO status VALUES(1,0,NULL);''')
        with self.db:
            columns = {row['name'] for row in self.db.execute('PRAGMA table_info(outbox)')}
            if 'source_addresses' not in columns:
                self.db.execute("ALTER TABLE outbox ADD COLUMN source_addresses TEXT NOT NULL DEFAULT '[]'")
            for name, kind in [('address','TEXT'),('network','TEXT'),('change_sompi','INTEGER'),('balance_sompi','INTEGER')]:
                if name not in columns:
                    self.db.execute(f'ALTER TABLE outbox ADD COLUMN {name} {kind}')
            self.db.execute('INSERT OR IGNORE INTO settings VALUES(1,?,0)', (json.dumps(DEFAULT),))
        self.next_check = 0

    def config(self):
        with self.lock:
            row = self.db.execute('SELECT * FROM settings WHERE id=1').fetchone()
            return json.loads(row['value']), row['revision']

    def log(self, message):
        self.db.execute('INSERT INTO logs(time,message) VALUES(?,?)', (int(time.time()), message))
        self.db.execute('DELETE FROM logs WHERE id NOT IN (SELECT id FROM logs ORDER BY id DESC LIMIT 100)')

    def cancel_untracked_alerts(self, config):
        # Called inside the same transaction that saves tracking changes.
        active = {address_key(a['network'],a['address']) for a in config['addresses'] if a['enabled']}
        watched = {g['id']: g['watched'] for g in groups(config)}
        canceled = 0
        for row in self.db.execute('SELECT * FROM outbox WHERE sent=0').fetchall():
            if row['address'] is not None:
                keep = row['group_id'] in active
            else:
                sources = set(json.loads(row['source_addresses']))
                keep = row['group_id'] in watched and (not sources or sources.issubset(watched[row['group_id']]))
            if not keep:
                self.db.execute('UPDATE outbox SET sent=1 WHERE id=? AND sent=0', (row['id'],))
                canceled += 1
        if canceled:
            self.log(f'Canceled {canceled} queued alerts for paused or removed addresses.')
            if not self.db.execute('SELECT 1 FROM outbox WHERE sent=0 LIMIT 1').fetchone():
                self.delivery_error = None
                self.next_delivery = 0

    def save(self, value, protect_delivery=False):
        config = validate_config(value)
        with self.lock, self.db:
            current, _ = self.config()
            if protect_delivery:
                expected = value.get('expectedDelivery')
                destination = delivery_destination(current)
                if ((expected is not None and expected != destination)
                        or (current['topic'] and delivery_destination(config) != destination and expected is None)):
                    raise DeliveryConflict('Delivery settings changed on the backend. Open Backend and save the intended topic again.')
            if config != current:
                self.db.execute('UPDATE settings SET value=?, revision=revision+1 WHERE id=1', (json.dumps(config),))
                self.cancel_untracked_alerts(config)
                self.next_check = 0
                self.log('Configuration synchronized.')
        return self.status()

    def status(self):
        config, revision = self.config()
        with self.lock:
            state = dict(self.db.execute('SELECT last_check,error FROM status WHERE id=1').fetchone())
            ready_addresses = {(row['network'], row['address']) for row in self.db.execute('SELECT network,address FROM cursors')}
            return dict(service='kassigner-notifications', version=1, features=['message-format','compact-messages','wallet-names','address-readiness','independent-delivery','delivery-conflict-protection'], revision=revision, enabled=config['enabled'], delivery=delivery_destination(config),
                lastCheck=state['last_check'], nextCheck=self.next_check if config['enabled'] else 0,
                error=state['error'] or self.delivery_error, deliveryError=self.delivery_error,
                addresses=[dict(id=a['id'], ready=(a['network'], a['address']) in ready_addresses)
                    for a in config['addresses']],
                pending=self.db.execute('SELECT count(*) FROM outbox WHERE sent=0').fetchone()[0],
                logs=[dict(row) for row in self.db.execute('SELECT time,message FROM logs ORDER BY id DESC LIMIT 30')])

    def history(self, network, address, anchor):
        before = None
        collected = {}
        latest = None
        found = False
        for _ in range(200):
            url = API[network] + '/addresses/' + quote(address, safe=':') + '/full-transactions-page?limit=50&acceptance=accepted&resolve_previous_outpoints=light'
            if before is not None:
                url += '&before=' + str(before)
            raw, headers = self.transport(url)
            page = json.loads(raw)
            if not isinstance(page, list):
                raise ValueError('Unexpected transaction response.')
            if latest is None and page:
                latest = max(page, key=lambda tx: (int(tx['block_time']), tx['transaction_id']))['transaction_id']
            # First registration establishes a baseline, never alerts on old history.
            if anchor is None:
                collected.update({tx['transaction_id']: tx for tx in page})
                next_before = headers.get('X-Next-Page-Before')
                latest_time = max((int(tx['block_time']) for tx in collected.values()), default=0)
                if next_before and page and min(int(tx['block_time']) for tx in page) >= latest_time:
                    if next_before == before:
                        raise ValueError('Transaction history pagination did not advance.')
                    before = next_before
                    continue
                return latest or '', list(collected.values())
            for tx in page:
                collected[tx['transaction_id']] = tx
            anchor_tx = next((tx for tx in page if tx['transaction_id'] == anchor), None)
            found = found or anchor_tx is not None
            if anchor_tx:
                anchor_time = int(anchor_tx['block_time'])
            next_before = headers.get('X-Next-Page-Before')
            # Keep equal-time records across page boundaries; seen table deduplicates.
            if found and (not page or min(int(tx['block_time']) for tx in page) < anchor_time):
                collected = {k: tx for k, tx in collected.items() if int(tx['block_time']) >= anchor_time}
                break
            if not next_before:
                break
            if next_before == before:
                raise ValueError('Transaction history pagination did not advance.')
            before = next_before
        else:
            raise ValueError('Transaction history exceeds the catch-up limit.')
        if anchor and not found:
            raise ValueError('Saved transaction checkpoint is unavailable. Retry after the indexer recovers.')
        collected.pop(anchor, None)
        return latest or anchor, list(collected.values())

    def balance(self, network, address):
        raw, _ = self.transport(API[network] + '/addresses/' + quote(address,safe=':') + '/balance')
        balance = json.loads(raw)['balance']
        if isinstance(balance,str) and balance.isdecimal():
            balance = int(balance)
        if type(balance) is not int or balance < 0:
            raise ValueError('Address balance is unavailable.')
        return balance

    def scan(self, config, revision):
        account_groups = groups(config)
        watched = {(g['network'], a) for g in account_groups for a in g['watched']}
        snapshots = {}
        baselines = set()
        for network, address in sorted(watched):
            with self.lock:
                row = self.db.execute('SELECT anchor FROM cursors WHERE network=? AND address=?', (network,address)).fetchone()
            if row is None:
                baselines.add((network,address))
            snapshots[(network,address)] = self.history(network,address,row['anchor'] if row else None)
            time.sleep(0.05)

        plans = []
        balances = {}
        for group in account_groups:
            transactions = {}
            for address in group['watched']:
                transactions.update({tx['transaction_id']: tx for tx in snapshots[(group['network'],address)][1]})
            baseline_ids = {tx['transaction_id'] for address in group['watched']
                if (group['network'],address) in baselines for tx in snapshots[(group['network'],address)][1]}
            events = []
            for tx in sorted(transactions.values(), key=lambda t: (int(t['block_time']),t['transaction_id'])):
                if tx['transaction_id'] in baseline_ids:
                    continue
                with self.lock:
                    seen = self.db.execute('SELECT 1 FROM seen WHERE group_id=? AND txid=?', (group['id'],tx['transaction_id'])).fetchone()
                if seen:
                    continue
                context_kind, _ = movement(tx,group['owned'])
                alerts = []
                for address in sorted(group['watched']):
                    kind, amount = movement(tx,{address})
                    change = amount if kind == 'incoming' else -amount
                    if change == 0:
                        continue
                    kind = 'selfTransfers' if context_kind == 'selfTransfers' else ('incoming' if change > 0 else 'outgoing')
                    if not config[kind]:
                        continue
                    key = (group['network'],address)
                    if key not in balances:
                        # One balance lookup per address with new alertable activity, never on every poll.
                        balances[key] = self.balance(*key)
                    alerts.append((address,kind,change,balances[key]))
                events.append((tx['transaction_id'],alerts))
            plans.append((group,baseline_ids,events))

        with self.lock:
            if self.config()[1] != revision:
                return
            with self.db:
                for group,baseline_ids,events in plans:
                    for txid in baseline_ids:
                        self.db.execute('INSERT OR IGNORE INTO seen VALUES(?,?)', (group['id'],txid))
                    for txid,alerts in events:
                        if not self.db.execute('INSERT OR IGNORE INTO seen VALUES(?,?)', (group['id'],txid)).rowcount:
                            continue
                        for address,kind,change,balance in alerts:
                            self.db.execute('''INSERT OR IGNORE INTO outbox
                                (group_id,txid,kind,body,server,topic,source_addresses,address,network,change_sompi,balance_sompi)
                                VALUES(?,?,?,?,?,?,?,?,?,?,?)''', (address_key(group['network'],address),txid,kind,'',config['ntfyServer'],
                                    config['topic'],json.dumps([address]),address,group['network'],change,balance))
                for (network,address), (anchor, _) in snapshots.items():
                    self.db.execute('INSERT OR REPLACE INTO cursors VALUES(?,?,?)', (network,address,anchor))
                self.db.execute('UPDATE status SET last_check=?,error=NULL WHERE id=1', (int(time.time()),))
                self.log(f'Checked {len(watched)} addresses.')

    def publish(self, server, topic, body, title='KasSigner'):
        payload = json.dumps(dict(topic=topic,title=title,message=body),ensure_ascii=False).encode('utf-8')
        self.transport(server.rstrip('/') + '/', data=payload, headers={'Content-Type':'application/json'})

    def test(self, expected_delivery=None):
        config, _ = self.config()
        if expected_delivery is not None and expected_delivery != delivery_destination(config):
            raise DeliveryConflict('Delivery settings changed before the test. Open Backend and save the intended topic again.')
        if not config['topic']:
            raise ValueError('Set a delivery topic first.')
        formatting = validated_format(config.get('messageFormat',DEFAULT['messageFormat']))
        entry = next((a for a in config['addresses'] if a['enabled']),None)
        name = (notification_name(entry,config) if entry else 'Notification') + ' (Test)'
        network = entry['network'] if entry else 'mainnet'
        body = message_body(name,2550000000,100000000000,formatting,network)
        self.publish(config['ntfyServer'], config['topic'], body, formatting['title'])
        with self.lock, self.db:
            self.log('Test notification sent.')
        return self.status()

    def deliver(self, config):
        with self.lock:
            rows = self.db.execute('SELECT * FROM outbox WHERE sent=0 ORDER BY id LIMIT 50').fetchall()
        for row in rows:
            with self.lock:
                # A tracking change can cancel rows already fetched by this worker.
                if not self.db.execute('SELECT 1 FROM outbox WHERE id=? AND sent=0', (row['id'],)).fetchone():
                    continue
                current, _ = self.config()
            if not current['enabled']:
                return
            entries = {address_key(a['network'],a['address']): a for a in current['addresses'] if a['enabled']}
            formatting = validated_format(current.get('messageFormat',DEFAULT['messageFormat']))
            if row['address'] is not None:
                entry = entries.get(row['group_id'])
                allowed = entry is not None and current[row['kind']]
                body = message_body(notification_name(entry,current),row['change_sompi'],row['balance_sompi'],formatting,row['network']) if allowed else ''
            else:
                # Preserve already-queued messages from the earlier account-based format.
                watched = {g['id']: g['watched'] for g in groups(current)}
                sources = set(json.loads(row['source_addresses']))
                allowed = (row['group_id'] in watched and current[row['kind']]
                    and (not sources or bool(sources.intersection(watched[row['group_id']]))))
                body = row['body']
            if allowed:
                self.publish(row['server'],row['topic'],body,formatting['title'])
            with self.lock, self.db:
                self.db.execute('UPDATE outbox SET sent=1 WHERE id=?', (row['id'],))
                self.log('Notification delivered.' if allowed else 'Paused address alert suppressed.')

    @staticmethod
    def failure_message(error):
        if isinstance(error, HTTPError):
            return f'Service returned HTTP {error.code}. Check permissions, then retry.'
        if isinstance(error, (URLError, TimeoutError)):
            return 'Connection failed. Check the Pi internet connection and retry.'
        if isinstance(error, ValueError):
            return str(error)
        return 'Check backend connectivity and settings, then retry.'

    def delivery_tick(self):
        if not self.delivery_lock.acquire(blocking=False):
            return
        try:
            if time.time() < self.next_delivery:
                return
            config, _ = self.config()
            if not config['enabled']:
                return
            try:
                self.deliver(config)
                self.delivery_error = None
                # Drain a large outbox in bounded batches without waiting for a scan.
                self.next_delivery = 0
            except Exception as error:
                self.delivery_error = 'Delivery: ' + self.failure_message(error)
                self.next_delivery = time.time() + 60
                with self.lock, self.db:
                    self.log(self.delivery_error)
        finally:
            self.delivery_lock.release()

    def tick(self):
        if not self.check_lock.acquire(blocking=False):
            return
        try:
            config, revision = self.config()
            if not config['enabled']:
                return
            try:
                self.scan(config, revision)
                with self.lock:
                    # A settings update schedules an immediate pass. An older
                    # scan must not replace that request with its old interval.
                    if self.config()[1] == revision:
                        self.next_check = int(time.time()) + config['intervalSeconds']
            except Exception as error:
                message = 'Monitoring: ' + self.failure_message(error)
                with self.lock, self.db:
                    if self.config()[1] == revision:
                        self.db.execute('UPDATE status SET error=? WHERE id=1', (message,))
                        self.log(message)
                        self.next_check = int(time.time()) + 60
        finally:
            self.check_lock.release()
        # Also attempt queued delivery after failed scans. A separate worker
        # handles retries while this thread is blocked on a slow indexer.
        self.delivery_tick()



class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        return hmac.compare_digest(self.headers.get('Authorization', ''), 'Bearer ' + self.server.token)

    def handle_request(self):
        self.connection.settimeout(20)
        if not self.authorized():
            return self.reply(401, {'error': 'Pair this device with the backend again.'})
        try:
            if self.command == 'GET' and self.path == '/v1/status':
                return self.reply(200, self.server.backend.status())
            if self.command == 'PUT' and self.path == '/v1/configuration':
                length = int(self.headers.get('Content-Length', '0'))
                if not 0 < length <= 3000000:
                    return self.reply(413, {'error': 'Configuration is too large.'})
                value = json.loads(self.rfile.read(length))
                return self.reply(200, self.server.backend.save(value, protect_delivery=True))
            if self.command == 'POST' and self.path == '/v1/test':
                length = int(self.headers.get('Content-Length', '0'))
                if not 0 <= length <= 2048:
                    return self.reply(413, {'error': 'Test request is too large.'})
                value = json.loads(self.rfile.read(length)) if length else {}
                return self.reply(200, self.server.backend.test(value.get('expectedDelivery')))
            if self.command == 'POST' and self.path == '/v1/check':
                self.server.backend.next_check = 0
                return self.reply(200, self.server.backend.status())
            return self.reply(404, {'error': 'Unsupported backend endpoint.'})
        except DeliveryConflict as error:
            return self.reply(409, {'error': str(error)})
        except (ValueError, TypeError, KeyError):
            return self.reply(400, {'error': 'Check the configuration and try again.'})
        except Exception:
            return self.reply(502, {'error': 'Backend request failed. Check connectivity and delivery settings.'})

    do_GET = do_PUT = do_POST = handle_request


def configured_port(directory, explicit=None):
    if explicit is not None:
        port = explicit
    else:
        path = Path(directory) / 'backend-port'
        port = int(path.read_text().strip()) if path.exists() else 8765
    if not 1024 <= port <= 65535:
        raise ValueError('Backend port must be between 1024 and 65535.')
    return port


def available_port(preferred, attempts=100):
    for port in range(preferred, min(65536, preferred + attempts)):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                probe.bind(('0.0.0.0', port))
            except OSError:
                continue
            return port
    raise RuntimeError('No available notification backend port found.')


def validate_status(data):
    """Validate the same required/optional fields decoded by the iOS client."""
    def expect(value, kind, path):
        if type(value) is not kind:
            raise ValueError(f'Backend response field {path} must be {kind.__name__}.')
    def fields(value, required, path=''):
        expect(value, dict, path or 'root')
        for key, kind in required.items():
            name = path + key
            if key not in value:
                raise ValueError(f'Backend response is missing field {name}.')
            expect(value[key], kind, name)
    fields(data, dict(service=str, version=int, revision=int, enabled=bool,
                      lastCheck=int, nextCheck=int, pending=int, logs=list))
    if data['service'] != 'kassigner-notifications' or data['version'] != 1:
        raise ValueError('The selected port is not a supported KasSigner notification backend.')
    for key in ('error', 'deliveryError'):
        if data.get(key) is not None:
            expect(data[key], str, key)
    for index, row in enumerate(data['logs']):
        fields(row, dict(time=int, message=str), f'logs[{index}].')
    for key, required in [('addresses', dict(id=str, ready=bool)),
                          ('delivery', dict(server=str, topic=str))]:
        if data.get(key) is not None:
            if key == 'addresses':
                expect(data[key], list, key)
                for index, row in enumerate(data[key]):
                    fields(row, required, f'{key}[{index}].')
            else:
                fields(data[key], required, key + '.')
    if data.get('features') is not None:
        expect(data['features'], list, 'features')
        for value in data['features']:
            expect(value, str, 'features[]')


def wait_ready(port, token, timeout=15):
    deadline = time.monotonic() + timeout
    opener = build_opener(ProxyHandler({}), NoRedirect)
    last_error = 'No response received.'
    while time.monotonic() < deadline:
        try:
            req = Request(f'http://127.0.0.1:{port}/v1/status',
                          headers={'Authorization': 'Bearer ' + token})
            with opener.open(req, timeout=2) as response:
                raw = response.read(1_000_001)
                if len(raw) > 1_000_000:
                    raise RuntimeError('Backend response exceeds the supported size. No pairing code was printed.')
                try:
                    data = json.loads(raw)
                except (ValueError, UnicodeError):
                    raise RuntimeError('Backend returned invalid JSON. Check the service and selected port; no pairing code was printed.') from None
            try:
                validate_status(data)
            except ValueError as error:
                raise RuntimeError(str(error) + ' Rerun the current setup command; no pairing code was printed.') from None
            return
        except HTTPError as error:
            code = error.code
            error.close()
            if code == 401:
                raise RuntimeError('Backend rejected its saved pairing token (HTTP 401). Restart kassigner-notifications.service and rerun setup.') from None
            if code == 404 or 300 <= code < 400:
                raise RuntimeError(f'Unexpected service or endpoint on port {port} (HTTP {code}). Rerun setup to select an available port.') from None
            last_error = f'HTTP {code} from /v1/status.'
        except OSError as error:
            last_error = f'Connection failed ({type(error).__name__}).'
        time.sleep(0.2)
    raise RuntimeError(f'Backend is not responding on port {port}. {last_error} '
                       'Run: systemctl --user status kassigner-notifications.service --no-pager')


def rotate_token(directory):
    # Replace atomically with owner-only permissions; no database or port changes.
    with tempfile.NamedTemporaryFile(mode='w', dir=directory, prefix='backend-token-', delete=False) as file:
        temporary = Path(file.name)
        try:
            file.write(secrets.token_urlsafe(32))
            file.flush()
            os.fsync(file.fileno())
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise
    try:
        temporary.replace(directory / 'backend-token')
    finally:
        temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--data', default=str(Path.home() / '.local/share/kassigner-notifications'))
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int)
    parser.add_argument('--configure-port', action='store_true')
    parser.add_argument('--wait-ready', action='store_true')
    parser.add_argument('--pair', action='store_true')
    parser.add_argument('--rotate-token', action='store_true')
    parser.add_argument('--url')
    args = parser.parse_args()
    os.umask(0o077)
    directory = Path(args.data)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        port = configured_port(directory, args.port)
        if args.configure_port:
            port = available_port(port, attempts=1 if args.port is not None else 100)
            temporary = directory / 'backend-port.tmp'
            temporary.write_text(str(port))
            temporary.replace(directory / 'backend-port')
            print(port)
            return
    except (ValueError, OSError, RuntimeError) as error:
        raise SystemExit(str(error))
    if args.rotate_token:
        rotate_token(directory)
        print('Pairing token replaced. Restart the notification service before pairing.')
        return
    token_path = directory / 'backend-token'
    if not token_path.exists():
        with token_path.open('x') as file:
            file.write(secrets.token_urlsafe(32))
    token = token_path.read_text().strip()
    if args.wait_ready:
        try:
            wait_ready(port, token)
        except RuntimeError as error:
            raise SystemExit(str(error))
        print(f'KasSigner backend ready on port {port}.')
        return
    if args.pair:
        url = args.url or f'http://{socket.gethostname().split(".")[0]}.local:{port}'
        print(json.dumps({'service': 'kassigner-notifications', 'url': url, 'token': token}))
        return
    backend = Backend(directory)
    server = ThreadingHTTPServer((args.host,port), Handler)
    server.backend, server.token = backend, token
    def worker():
        while True:
            if time.time() >= backend.next_check:
                backend.tick()
            time.sleep(1)
    def delivery_worker():
        while True:
            backend.delivery_tick()
            time.sleep(1)
    threading.Thread(target=worker, daemon=True).start()
    threading.Thread(target=delivery_worker, daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
