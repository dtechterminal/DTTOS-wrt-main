#!/usr/bin/env python3
"""The real mdns-repeater between networks made here (in a namespace of its own,
started by test.sh): a question from network A reaches B and not C, the answer
comes back, nothing is sent twice, and one of C goes nowhere."""
import os, socket, subprocess, sys, time

GROUP, PORT = "224.0.0.251", 5353
NETS = {"a": "192.0.2", "b": "198.51.100", "c": "203.0.113"}
holders, bad = {}, 0


def ip(*a):
    subprocess.run(["ip", *a], check=True)


def device(n):
    """a socket of the device in network n"""
    home = os.open("/proc/self/ns/net", os.O_RDONLY)
    there = os.open(f"/proc/{holders[n].pid}/ns/net", os.O_RDONLY)
    os.setns(there, 0)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", PORT))
    me = socket.inet_aton(f"{NETS[n]}.10")
    s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton(GROUP) + me)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, me)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 0)
    os.setns(home, 0)
    s.setblocking(False)
    return s


def heard(n):
    got = []
    while True:
        try:
            data, who = dev[n].recvfrom(9000)
            got.append((data.decode(), who[0]))
        except BlockingIOError:
            return got


def say(n, text):
    dev[n].sendto(text, (GROUP, PORT))
    time.sleep(0.3)


def check(name, got, want):
    global bad
    bad |= got != want
    print("ok  " if got == want else "FAIL", name, "" if got == want else f"got {got} want {want}")


ip("link", "set", "lo", "up")
for n, net in NETS.items():
    # one end of a cable in a namespace that a sleep holds open
    holders[n] = subprocess.Popen(["unshare", "-n", "sleep", "60"])
    while os.readlink(f"/proc/{holders[n].pid}/ns/net") == os.readlink("/proc/self/ns/net"):
        time.sleep(0.01)
    ip("link", "add", f"r-{n}", "type", "veth", "peer", "name", f"d-{n}")
    ip("link", "set", f"d-{n}", "netns", str(holders[n].pid))
    ip("addr", "add", f"{net}.1/24", "dev", f"r-{n}")
    ip("link", "set", f"r-{n}", "up")
    inside = ["nsenter", "-t", str(holders[n].pid), "-n", "ip"]
    subprocess.run([*inside, "addr", "add", f"{net}.10/24", "dev", f"d-{n}"], check=True)
    subprocess.run([*inside, "link", "set", f"d-{n}", "up"], check=True)
dev = {n: device(n) for n in NETS}
# two picked; the third network is there and not named
daemon = subprocess.Popen([sys.argv[1], "-f", "r-a", "r-b"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.5)

say("a", b"who prints?")
check("a question reaches the other network, once, from the router", heard("b"), [("who prints?", "198.51.100.1")])
check("not a network that was not picked", heard("c"), [])
check("and not the sender again", heard("a"), [])
say("b", b"I do")
check("the answer comes back", heard("a"), [("I do", "192.0.2.1")])
say("c", b"let me in")
check("one that was not picked reaches nobody", heard("a") + heard("b"), [])
check("it still runs", daemon.poll(), None)
with open(f"/proc/{daemon.pid}/status") as f:
    print("     on this PC:", *[" ".join(l.split()) for l in f if l.startswith(("VmRSS", "RssAnon"))])
daemon.kill()
for h in holders.values():
    h.kill()
sys.exit(bad)
