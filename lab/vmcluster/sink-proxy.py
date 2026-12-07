#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Coffey Labs LLC
# SPDX-License-Identifier: Apache-2.0
#
# The soak cluster's internet, on the sink machine (cluster.sh), as root:
#
#   mail in   QEMU forwards the host's 127.0.0.1:12525/12465/12993 to this
#             machine's ports 25, 465 and 993 on its user network address
#             (IN_ADDR). Each connection goes on to the same port of the mail
#             Service (MAIL_LB) with a PROXY v2 header first, as a cloud load
#             balancer sends it, naming the client.
#   mail out  SMTP on SINK_ADDR:25 is taken only from EGRESS_IP, where the
#             egress gateway sends the server's mail, and passed on to the
#             lab's sink (SINK_LB:25), which logs each message. Any other
#             address is cut off at once: that mail never reaches the sink.
#
# Counts go to /run/sink-proxy.json (cluster.sh status), one line per refusal
# to the journal.
import asyncio, json, os, socket, struct, time

IN_ADDR = os.environ.get("IN_ADDR", "10.0.2.15")
MAIL_LB = os.environ["MAIL_LB"]
SINK_ADDR = os.environ["SINK_ADDR"]
SINK_LB = os.environ["SINK_LB"]
EGRESS_IP = os.environ["EGRESS_IP"]
IN_PORTS = (25, 465, 993)
COUNTS = {"in": 0, "in_failed": 0, "out_from": {}, "refused_from": {}, "since": int(time.time())}


def save():
    tmp = "/run/sink-proxy.json.tmp"
    with open(tmp, "w") as f:
        json.dump(COUNTS, f)
    os.replace(tmp, "/run/sink-proxy.json")


def proxy_v2(src, dst):
    """The PROXY v2 header for a TCP over IPv4 connection from src to dst."""
    body = socket.inet_aton(src[0]) + socket.inet_aton(dst[0]) + struct.pack("!HH", src[1], dst[1])
    return b"\r\n\r\n\x00\r\nQUIT\n" + bytes([0x21, 0x11]) + struct.pack("!H", len(body)) + body


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def join(cr, cw, ur, uw):
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw))


def inbound(port):
    async def handle(cr, cw):
        peer, local = cw.get_extra_info("peername"), cw.get_extra_info("sockname")
        try:
            ur, uw = await asyncio.wait_for(asyncio.open_connection(MAIL_LB, port), 15)
        except (OSError, asyncio.TimeoutError):
            COUNTS["in_failed"] += 1
            cw.close()
            return
        COUNTS["in"] += 1
        uw.write(proxy_v2(peer, (MAIL_LB, port)))
        await join(cr, cw, ur, uw)
    return handle


async def outbound(cr, cw):
    peer = cw.get_extra_info("peername")[0]
    if peer != EGRESS_IP:
        COUNTS["refused_from"][peer] = COUNTS["refused_from"].get(peer, 0) + 1
        print(f"refused mail out from {peer}: not the egress address {EGRESS_IP}", flush=True)
        cw.close()
        return
    try:
        ur, uw = await asyncio.wait_for(asyncio.open_connection(SINK_LB, 25), 15)
    except (OSError, asyncio.TimeoutError):
        cw.close()
        return
    COUNTS["out_from"][peer] = COUNTS["out_from"].get(peer, 0) + 1
    await join(cr, cw, ur, uw)


async def main():
    servers = [await asyncio.start_server(inbound(p), IN_ADDR, p) for p in IN_PORTS]
    servers.append(await asyncio.start_server(outbound, SINK_ADDR, 25))
    print(f"mail in on {IN_ADDR} {IN_PORTS} to {MAIL_LB}; mail out on {SINK_ADDR}:25 from {EGRESS_IP} to {SINK_LB}", flush=True)
    while True:
        save()
        await asyncio.sleep(10)


asyncio.run(main())
