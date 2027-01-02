#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 PC 伪装成 B 端，直接和 XR 的 UDP 传输层对话（不需要 6P 新包）。
用法：python pcasb.py --peer 192.168.2.201 --secs 30
注意：本机必须和设备在同一网段（本机 192.168.0.x 与手机 192.168.2.x 不同段时用不了）。
"""
import argparse, socket, struct, time

RB_HDR = 8
RB_CHUNK = 1200
CHUNK_FRAMES = 960
BYTES = CHUNK_FRAMES * 2


def build_audio(seq):
    cur = bytes([(i + seq) & 0xFF for i in range(BYTES)])
    prev = bytes([(i + seq - 1) & 0xFF for i in range(BYTES)])
    return struct.pack("<BIBHH", 1, seq, 0, len(cur), len(prev)) + cur + prev


def send_payload(sock, peer, payload, pkt_id):
    total = (len(payload) + RB_CHUNK - 1) // RB_CHUNK
    for i in range(total):
        off = i * RB_CHUNK
        chunk = payload[off:off + RB_CHUNK]
        sock.sendto(b"RB" + struct.pack("<HBBH", pkt_id, i, total, len(chunk)) + chunk, peer)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--peer", required=True)
    ap.add_argument("--port", type=int, default=47820)
    ap.add_argument("--local-port", type=int, default=47821)
    ap.add_argument("--secs", type=float, default=30.0)
    ap.add_argument("--signal", default="")
    a = ap.parse_args()
    peer = (a.peer, a.port)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", a.local_port))
    s.settimeout(0.02)
    print(f"[pc] local={a.local_port} peer={peer} secs={a.secs}", flush=True)
    pkt_id, seq = 1, 0
    if a.signal:
        send_payload(s, peer, b"\x02" + a.signal.encode(), pkt_id); pkt_id += 1
    t_end = time.time() + a.secs
    next_send = time.time(); last_seq = None
    got = lost = hello = sig = rx_bytes = tx_bytes = 0
    peer_addr = None; last_stat = time.time()
    while time.time() < t_end:
        now = time.time()
        while now >= next_send:
            p = build_audio(seq); send_payload(s, peer, p, pkt_id)
            pkt_id = (pkt_id + 1) & 0xFFFF; seq += 1; tx_bytes += len(p); next_send += 0.02
        try:
            data, addr = s.recvfrom(2048)
        except socket.timeout:
            data, addr = None, None
        if data:
            peer_addr = addr; rx_bytes += len(data)
            if len(data) >= RB_HDR and data[:2] == b"RB":
                pid, idx, tot, ln = struct.unpack("<HBBH", data[2:10])
                body = data[10:10 + ln]
                if ln == 0:
                    hello += 1
                elif tot == 1 and body[:1] == b"\x01":
                    got += 1
                    bseq = struct.unpack("<I", body[1:5])[0]
                    if last_seq is not None:
                        gap = (bseq - last_seq) & 0xFFFFFFFF
                        if gap > 1: lost += gap - 1
                    last_seq = bseq
                elif body[:1] == b"\x02":
                    sig += 1
                    print(f"[pc] 收到信令: {body[1:].decode('utf-8','replace')}", flush=True)
        if now - last_stat >= 1.0:
            last_stat = now
            print(f"[pc] 收音频包={got} 丢={lost} hello={hello} 信令={sig} "
                  f"rx={rx_bytes} tx={tx_bytes} 对端={peer_addr}", flush=True)
    print(f"[pc] 结束 收音频包={got} 丢={lost} hello={hello} 信令={sig} 对端={peer_addr}", flush=True)


if __name__ == "__main__":
    main()
