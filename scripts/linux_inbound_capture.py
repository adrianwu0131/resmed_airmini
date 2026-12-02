#!/usr/bin/env python3
"""linux_inbound_capture.py — Zero-touch BlueZ SPP Server for ResMed AirMini.

Registers a Bluetooth Classic Serial Port Profile server (UUID
00001101-0000-1000-8000-00805f9b34fb) via BlueZ D-Bus ProfileManager1 so the
AirMini can dial in automatically (`INBOUND_CONNECTION`) when therapy starts
or stops — matching the official phone app's `listenUsingRfcommWithServiceRecord`
architecture.

Why this replaces outbound polling (`window_hunt.py` / `capture_hunt.py`):
  - In standby AirMini disables Page Scan after ~5 min idle, so outbound
    `connect()` polls return `Errno 112 Host is down` indefinitely.
  - When therapy starts/ends, AirMini acts as the RFCOMM client and dials out
    to the paired host's SPP server, sending `HeartBeat` every 60 s.
  - BlueZ hands the live RFCOMM socket FD straight to `NewConnection()` — no
    button press, no polling loop, and no BlueZ stale-ACL races.

Per-session workflow (all over one inbound connection, key-only, no PIN):
  1. `airmini_open_session(masterPairKey)` (never rotates the key)
  2. `GetVersion` / `GetDateTime` (with host UTC) / `MachineMetrics` / Settings
  3. `GetLoggedData` (4 core signals) -> `pull/logged_data.jsonl`
  4. If `FGState == "Therapy"` (or `--always-stream`), `StartStream` at true
     100 Hz (`sampleIntervalMs=10, reportIntervalMs=50`) -> `pull/stream_data.jsonl`
  5. Lightweight `Get(["FGState"])` keepalive every 45 s (verified on hardware:
     survives without `SubscribeEvent`, and detects Standby <-> Therapy transitions)
  6. 25 s stream growth check (resends `StartStream` up to 3x against 180 s TTL)

Requirements (Debian / Ubuntu / Raspberry Pi OS):
    sudo apt install python3-dbus python3-gi
    export AIRMINI_LIB=/path/to/libairmini.so
    export AIRMINI_KEYFILE=/path/to/master_pair_key.json   # raw 64-hex or JSON

Usage:
    python3 scripts/linux_inbound_capture.py
    python3 scripts/linux_inbound_capture.py --outdir pull --sample 10
    python3 scripts/linux_inbound_capture.py --systemd-unit
"""
import argparse
import ctypes
import json
import os
import socket
import sys
import threading
import time
from ctypes import (
    CFUNCTYPE,
    POINTER,
    Structure,
    byref,
    c_char_p,
    c_int,
    c_size_t,
    c_ubyte,
    c_void_p,
)
from datetime import datetime, timezone

SPP_UUID = '00001101-0000-1000-8000-00805f9b34fb'
PROFILE_PATH = '/org/resmed/airmini/spp_server'
EPOCH = '2008-01-01T00:00:00.000Z'

SIGNALS = [
    b'TherapyOneMinutePeriodic-Leak',
    b'TherapyOneMinutePeriodic-InspiratoryPressure',
    b'TherapyEvents-RespiratoryEvent',
    b'UsageEvents-TherapyStatusEvent',
]
STREAM_TYPES_LIST = [
    b'MaskPressure-100hz',
    b'InspiratoryPressure-50hz',
    b'Leak-TwoSecond',
]

RESP_CB = CFUNCTYPE(None, c_void_p, c_int, c_char_p, c_char_p)
NOTIFY_CB = CFUNCTYPE(None, c_void_p, c_char_p, c_char_p)
SEND_FN = CFUNCTYPE(c_int, c_void_p, POINTER(c_ubyte), c_size_t)


class AirMiniConfig(Structure):
    _fields_ = [
        ('send', SEND_FN),
        ('send_user', c_void_p),
        ('crypto', c_void_p),
        ('log', c_void_p),
        ('log_user', c_void_p),
    ]


def log(msg):
    print(f'[{time.strftime("%H:%M:%S")}] {msg}', flush=True)


def load_master_key(path):
    """Accept either a raw 64-hex text file or {"masterPairKey": "..."} JSON."""
    raw = open(path, 'r', encoding='utf-8').read().strip()
    if raw.startswith('{'):
        key = json.loads(raw).get('masterPairKey', '').strip()
    else:
        key = raw
    if len(key) != 64:
        raise ValueError(f'Invalid masterPairKey length ({len(key)}) in {path}')
    return key


def load_libairmini(lib_path):
    lib = ctypes.CDLL(lib_path)
    lib.airmini_crypto_openssl.restype = c_void_p
    lib.airmini_create.restype = c_void_p
    lib.airmini_create.argtypes = [POINTER(AirMiniConfig)]
    lib.airmini_destroy.argtypes = [c_void_p]
    lib.airmini_open_session.argtypes = [c_void_p, c_char_p, RESP_CB, c_void_p]
    lib.airmini_get_version.argtypes = [c_void_p, RESP_CB, c_void_p]
    lib.airmini_get_datetime.argtypes = [c_void_p, RESP_CB, c_void_p]
    lib.airmini_get_logged_data.argtypes = [
        c_void_p, POINTER(c_char_p), c_size_t, c_char_p, RESP_CB, c_void_p
    ]
    lib.airmini_start_stream.argtypes = [
        c_void_p, POINTER(c_char_p), c_size_t, c_int, c_int, RESP_CB, c_void_p
    ]
    lib.airmini_call.argtypes = [c_void_p, c_char_p, c_char_p, RESP_CB, c_void_p]
    lib.airmini_feed.argtypes = [c_void_p, POINTER(c_ubyte), c_size_t]
    lib.airmini_set_notify.argtypes = [c_void_p, NOTIFY_CB, c_void_p]
    return lib


def write_json_file(path, text):
    os.makedirs(os.path.dirname(path) or '.', exist_ok=True)
    with open(path, 'w', encoding='utf-8') as fp:
        fp.write(text.rstrip('\n') + '\n')


def handle_inbound_session(sock, dev_path, lib, args):
    """Run one complete key-only AirMini session on an accepted RFCOMM socket."""
    os.makedirs(args.outdir, exist_ok=True)
    log_path = os.path.join(args.outdir, 'logged_data.jsonl')
    str_path = os.path.join(args.outdir, 'stream_data.jsonl')

    try:
        mpk = load_master_key(args.keyfile)
    except Exception as exc:
        log(f'Failed to load keyfile {args.keyfile}: {exc}')
        sock.close()
        return

    sock.settimeout(0.5)
    state = {
        'session': False,
        'err': None,
        'fg': 'Unknown',
        'lg': 0,
        'st': 0,
        'ka': 0,
        'last_rx': time.time(),
        'dt_host_utc': None,
    }

    log_fp = open(log_path, 'a', encoding='utf-8')
    str_fp = open(str_path, 'a', encoding='utf-8')
    am = None

    def send_cb(_user, data, length):
        try:
            if length:
                sock.sendall(ctypes.string_at(data, length))
            return 0
        except OSError:
            return -1

    def on_session(_user, st, result, error):
        if st != 0:
            err = error.decode(errors='ignore') if error else f'status {st}'
            state['err'] = f'open_session: {err}'
            log(f'[err:session] {err} (if -11005 VerificationFailure, re-pair or sync key)')
            return
        state['session'] = True
        log('[ok:session] Encrypted session OPEN (via masterPairKey)')

    def on_version(_user, st, result, error):
        if st == 0 and result:
            write_json_file(os.path.join(args.outdir, 'version.json'),
                            result.decode(errors='ignore'))
            log('[ok] version.json')

    def on_datetime(_user, st, result, error):
        if st == 0 and result:
            txt = result.decode(errors='ignore')
            payload = {
                'hostUtc': state['dt_host_utc'] or datetime.now(timezone.utc).isoformat(),
                'deviceResult': json.loads(txt) if txt.startswith('{') else txt,
            }
            write_json_file(os.path.join(args.outdir, 'datetime.json'),
                            json.dumps(payload, ensure_ascii=False))
            log(f'[ok] datetime.json ({txt[:80]})')

    def on_metrics(_user, st, result, error):
        if st == 0 and result:
            write_json_file(os.path.join(args.outdir, 'metrics.json'),
                            result.decode(errors='ignore'))
            log('[ok] metrics.json')

    def on_settings(_user, st, result, error):
        if st == 0 and result:
            txt = result.decode(errors='ignore')
            write_json_file(os.path.join(args.outdir, 'settings.json'), txt)
            try:
                fg = json.loads(txt).get('FGState')
                if fg:
                    state['fg'] = fg
            except Exception:
                pass
            log(f'[ok] settings.json (FGState={state["fg"]})')

    def on_fg_keepalive(_user, st, result, error):
        if st != 0 or not result:
            return
        txt = result.decode(errors='ignore')
        try:
            new_fg = json.loads(txt).get('FGState')
        except Exception:
            new_fg = None
        if new_fg and new_fg != state['fg']:
            prev_fg = state['fg']
            state['fg'] = new_fg
            log(f'FGState changed: {prev_fg} -> {new_fg}')
            state['fg_changed'] = (prev_fg, new_fg)

    def on_generic(_user, st, result, error):
        if st != 0:
            err = error.decode(errors='ignore') if error else f'status {st}'
            log(f'[rpc-err] {err[:160]}')

    def on_notify(_user, method, js):
        m = (method or b'').decode(errors='ignore')
        j = (js or b'{}').decode(errors='ignore')
        if m == 'LoggedData':
            log_fp.write(j + '\n')
            state['lg'] += 1
            if state['lg'] % 100 == 0:
                log_fp.flush()
                log(f'  LoggedData {state["lg"]} records')
        elif 'Stream' in m:
            try:
                rec = {'recv': int(time.time() * 1000), 'method': m, 'data': json.loads(j)}
            except Exception:
                rec = {'recv': int(time.time() * 1000), 'method': m, 'data': j}
            str_fp.write(json.dumps(rec, ensure_ascii=False) + '\n')
            state['st'] += 1
            if state['st'] % 200 == 0:
                str_fp.flush()
                log(f'  StreamData {state["st"]} records (ka={state["ka"]})')

    # Keep ctypes callback references alive for the entire session lifetime
    send_ref = SEND_FN(send_cb)
    cb_session = RESP_CB(on_session)
    cb_version = RESP_CB(on_version)
    cb_datetime = RESP_CB(on_datetime)
    cb_metrics = RESP_CB(on_metrics)
    cb_settings = RESP_CB(on_settings)
    cb_fg = RESP_CB(on_fg_keepalive)
    cb_generic = RESP_CB(on_generic)
    notify_ref = NOTIFY_CB(on_notify)

    def pump_until(seconds, cond_fn=None):
        end = time.time() + seconds
        while time.time() < end:
            if cond_fn and cond_fn():
                return True
            if state['err']:
                return False
            try:
                chunk = sock.recv(8192)
                if not chunk:
                    state['err'] = 'EOF'
                    return False
                state['last_rx'] = time.time()
                buf = (c_ubyte * len(chunk)).from_buffer_copy(chunk)
                lib.airmini_feed(am, buf, len(chunk))
            except socket.timeout:
                continue
            except OSError as exc:
                state['err'] = str(exc)
                return False
        return bool(cond_fn and cond_fn())

    sigs_arr = (c_char_p * len(SIGNALS))(*SIGNALS)
    stream_arr = (c_char_p * len(STREAM_TYPES_LIST))(*STREAM_TYPES_LIST)
    report_ms = args.report if args.report > 0 else args.sample * 5

    try:
        log(f'=== INBOUND_CONNECTION accepted from {dev_path} ===')
        cfg = AirMiniConfig(
            send=send_ref,
            send_user=None,
            crypto=lib.airmini_crypto_openssl(),
            log=None,
            log_user=None,
        )
        am = lib.airmini_create(byref(cfg))
        if not am:
            log('airmini_create failed')
            return
        lib.airmini_set_notify(am, notify_ref, None)

        # 1. Key-only open_session
        rc = lib.airmini_open_session(am, mpk.encode('ascii'), cb_session, None)
        if rc != 0:
            log(f'airmini_open_session rc={rc}')
            return
        if not pump_until(12.0, lambda: state['session']):
            log(f'Session handshake failed: {state["err"] or "timeout"}')
            return

        # 2. Metadata RPCs
        lib.airmini_get_version(am, cb_version, None)
        state['dt_host_utc'] = datetime.now(timezone.utc).isoformat()
        lib.airmini_get_datetime(am, cb_datetime, None)
        lib.airmini_call(am, b'Get', b'["MachineMetrics"]', cb_metrics, None)
        lib.airmini_call(
            am,
            b'Get',
            b'["FGState","ActiveTherapyProfile","FeatureProfiles","TherapyProfiles"]',
            cb_settings,
            None,
        )
        pump_until(4.0, lambda: state['fg'] != 'Unknown')

        # 3. Full history GetLoggedData (4 core signals)
        lib.airmini_get_logged_data(
            am, sigs_arr, len(SIGNALS), args.from_time.encode('ascii'), cb_generic, None
        )
        log(f'TX GetLoggedData ({len(SIGNALS)} signals from {args.from_time})')

        # 4. Start 100 Hz stream if Therapy (or --always-stream)
        want_stream = (not args.no_stream) and (args.always_stream or state['fg'] == 'Therapy')
        stream_resends = 0
        last_checked_st = 0
        next_stream_check = time.time() + 25.0
        if want_stream:
            lib.airmini_start_stream(
                am, stream_arr, len(STREAM_TYPES_LIST), args.sample, report_ms, cb_generic, None
            )
            log(f'TX StartStream ({args.sample}ms/{report_ms}ms)')

        # 5. Main receive + lightweight keepalive loop
        next_ka = time.time() + args.keepalive
        while not state['err']:
            try:
                chunk = sock.recv(8192)
                if not chunk:
                    log('Device closed inbound connection cleanly')
                    break
                state['last_rx'] = time.time()
                buf = (c_ubyte * len(chunk)).from_buffer_copy(chunk)
                lib.airmini_feed(am, buf, len(chunk))
            except socket.timeout:
                pass
            except OSError as exc:
                log(f'Socket read ended: {exc}')
                break

            now = time.time()

            # React to Standby <-> Therapy transitions detected via keepalive
            fg_change = state.pop('fg_changed', None)
            if fg_change:
                prev_fg, new_fg = fg_change
                if new_fg == 'Therapy' and not args.no_stream and not want_stream:
                    want_stream = True
                    stream_resends = 0
                    last_checked_st = state['st']
                    next_stream_check = now + 25.0
                    lib.airmini_start_stream(
                        am, stream_arr, len(STREAM_TYPES_LIST), args.sample, report_ms, cb_generic, None
                    )
                    log(f'Therapy started -> TX StartStream ({args.sample}ms/{report_ms}ms)')
                elif prev_fg == 'Therapy' and new_fg == 'Standby':
                    want_stream = False
                    log('Therapy ended -> pulling incremental GetLoggedData')
                    lib.airmini_get_logged_data(
                        am, sigs_arr, len(SIGNALS), args.from_time.encode('ascii'), cb_generic, None
                    )

            # 25 s trickle / residual TTL guard
            if want_stream and now >= next_stream_check:
                if state['st'] == last_checked_st and stream_resends < 3:
                    stream_resends += 1
                    log(f'No StreamData growth in 25s -> resending StartStream ({stream_resends}/3)')
                    lib.airmini_start_stream(
                        am, stream_arr, len(STREAM_TYPES_LIST), args.sample, report_ms, cb_generic, None
                    )
                elif state['st'] > last_checked_st:
                    stream_resends = 0
                last_checked_st = state['st']
                next_stream_check = now + 25.0

            # Lightweight keepalive every --keepalive s (no SubscribeEvent needed)
            if now >= next_ka:
                next_ka = now + args.keepalive
                state['ka'] += 1
                lib.airmini_call(am, b'Get', b'["FGState"]', cb_fg, None)
                log_fp.flush()
                str_fp.flush()

            if now - state['last_rx'] >= args.idle_disconnect:
                log(f'Idle {args.idle_disconnect}s with no frames -> closing session')
                break
    finally:
        log_fp.flush()
        log_fp.close()
        str_fp.flush()
        str_fp.close()
        if am:
            lib.airmini_destroy(am)
        try:
            sock.close()
        except OSError:
            pass
        log(f'=== Session finished: LoggedData={state["lg"]}, StreamData={state["st"]}, KeepAlive={state["ka"]} ===')


def print_systemd_unit(args):
    unit = f"""[Unit]
Description=ResMed AirMini BlueZ Inbound SPP Capture Server
After=bluetooth.target
Requires=bluetooth.service

[Service]
Type=simple
WorkingDirectory={os.getcwd()}
Environment=AIRMINI_LIB={args.lib}
Environment=AIRMINI_KEYFILE={args.keyfile}
Environment=AIRMINI_OUTDIR={args.outdir}
ExecStart=/usr/bin/python3 {os.path.abspath(__file__)} --sample {args.sample} --keepalive {args.keepalive}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
"""
    print(unit)


def main():
    ap = argparse.ArgumentParser(description='BlueZ ProfileManager1 inbound SPP server for AirMini')
    ap.add_argument('--lib', default=os.environ.get('AIRMINI_LIB', '/path/to/libairmini.so'))
    ap.add_argument('--keyfile', default=os.environ.get('AIRMINI_KEYFILE', 'pull/master_pair_key.json'))
    ap.add_argument('--outdir', default=os.environ.get('AIRMINI_OUTDIR', 'pull'))
    ap.add_argument('--addr', default=os.environ.get('AIRMINI_ADDR', ''),
                    help='Optional Bluetooth MAC filter (accepts any paired AirMini if omitted)')
    ap.add_argument('--channel', type=int, default=0,
                    help='Optional fixed server RFCOMM channel (0 = auto-assign by BlueZ)')
    ap.add_argument('--from-time', default=EPOCH)
    ap.add_argument('--sample', type=int, default=10, help='StartStream sampleIntervalMs (10 = 100 Hz)')
    ap.add_argument('--report', type=int, default=0, help='StartStream reportIntervalMs (default sample*5)')
    ap.add_argument('--keepalive', type=float, default=float(os.environ.get('AIRMINI_KEEPALIVE', '45')))
    ap.add_argument('--idle-disconnect', type=float, default=150.0)
    ap.add_argument('--always-stream', action='store_true')
    ap.add_argument('--no-stream', action='store_true')
    ap.add_argument('--once', action='store_true', help='Exit after handling one inbound session')
    ap.add_argument('--systemd-unit', action='store_true', help='Print a ready-to-use systemd unit and exit')
    args = ap.parse_args()

    if args.systemd_unit:
        print_systemd_unit(args)
        return 0

    try:
        import dbus
        import dbus.mainloop.glib
        import dbus.service
        from gi.repository import GLib
    except ImportError as exc:
        print(f'Missing BlueZ D-Bus Python bindings ({exc}). Install with: sudo apt install python3-dbus python3-gi',
              file=sys.stderr)
        return 1

    lib = load_libairmini(args.lib)
    addr_token = args.addr.upper().replace(':', '_') if args.addr and '<' not in args.addr else ''
    active_lock = threading.Lock()
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    loop = GLib.MainLoop()

    class AirMiniSppProfile(dbus.service.Object):
        @dbus.service.method('org.bluez.Profile1', in_signature='', out_signature='')
        def Release(self):
            log('BlueZ released SPP profile')
            loop.quit()

        @dbus.service.method('org.bluez.Profile1', in_signature='oha{sv}', out_signature='')
        def NewConnection(self, path, fd, properties):
            dev_path = str(path)
            raw_fd = fd.take()
            if addr_token and addr_token not in dev_path.upper():
                log(f'Ignoring inbound SPP from non-target device {dev_path}')
                os.close(raw_fd)
                return
            if not active_lock.acquire(blocking=False):
                log(f'Session already active; rejecting duplicate inbound from {dev_path}')
                os.close(raw_fd)
                return

            sock = socket.fromfd(raw_fd, socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
            os.close(raw_fd)

            def runner():
                try:
                    handle_inbound_session(sock, dev_path, lib, args)
                finally:
                    active_lock.release()
                    if args.once:
                        GLib.idle_add(loop.quit)

            threading.Thread(target=runner, daemon=True).start()

        @dbus.service.method('org.bluez.Profile1', in_signature='o', out_signature='')
        def RequestDisconnection(self, path):
            log(f'BlueZ RequestDisconnection for {path}')

    profile = AirMiniSppProfile(bus, PROFILE_PATH)
    mgr = dbus.Interface(bus.get_object('org.bluez', '/org/bluez'), 'org.bluez.ProfileManager1')
    opts = {
        'Name': dbus.String('AirMini SPP Server'),
        'Role': dbus.String('server'),
        'AutoConnect': dbus.Boolean(True),
    }
    if args.channel > 0:
        opts['Channel'] = dbus.UInt16(args.channel)

    mgr.RegisterProfile(PROFILE_PATH, SPP_UUID, opts)
    log(f'BlueZ SPP Server registered (UUID={SPP_UUID}, Role=server, AutoConnect=True)')
    log(f'Waiting for AirMini INBOUND_CONNECTION (keyfile={args.keyfile}, outdir={args.outdir})...')

    try:
        loop.run()
    except KeyboardInterrupt:
        log('Shutting down BlueZ SPP Server...')
    finally:
        try:
            mgr.UnregisterProfile(PROFILE_PATH)
        except Exception:
            pass
    return 0


if __name__ == '__main__':
    sys.exit(main())
