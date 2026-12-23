import subprocess as sp,time,os,threading,re,sys
def sh(c,ok=False):
    r=sp.run(c,shell=True,capture_output=True,text=True)
    if r.returncode and not ok: print("FAIL",c,r.stderr.strip()); sys.exit(1)
    return r.stdout
BIN=""+os.path.abspath(os.path.dirname(__file__))+"/.build/debug/jamnode"; KEY="00112233445566778899aabbccddeeff"
NS=["inet","rh","h","rg","g","rc","m","rf","f","rn","n"]
def clean():
    for n in NS: sh(f"ip netns pids {n} | xargs -r kill -9; ip netns del {n}",True)
clean()
for n in NS: sh(f"ip netns add {n}; ip -n {n} link set lo up"); sh(f"ip netns exec {n} sysctl -qw net.ipv6.conf.all.forwarding={int(n[0] in 'ri')} net.ipv4.ip_forward={int(n[0] in 'ri')} net.ipv6.conf.default.accept_dad=0 net.ipv6.conf.all.accept_dad=0")
def link(a,ia,b,ib): sh(f"ip -n {a} link add {ia} type veth peer name {ib} netns {b}; ip -n {a} link set {ia} up; ip -n {b} link set {ib} up")
def addr(n,i,*x):
    for y in x: sh(f"ip -n {n} addr add {y} dev {i} "+("nodad" if ":" in y else ""))
FW="""table inet fw { chain f { type filter hook forward priority 0; policy drop;
 ct state established,related accept
 iifname "lan" accept
 }
}"""
def site(r,c,k,v6=True,nat=True,fw=True,ci="wlan0"):
    link("inet",f"to{r}",r,"wan"); link(r,"lan",c,ci)
    addr("inet",f"to{r}",f"198.51.{k}.1/24",f"2001:db8:{k}::1/64"); addr(r,"wan",f"198.51.{k}.2/24",f"2001:db8:{k}::2/64")
    addr(r,"lan",f"192.168.{k}.1/24",f"2001:db8:{k}:1::1/64"); addr(c,ci,f"192.168.{k}.10/24")
    sh(f"ip -n {r} route add default via 198.51.{k}.1; ip -n {r} -6 route add default via 2001:db8:{k}::1; ip -n inet -6 route add 2001:db8:{k}:1::/64 via 2001:db8:{k}::2")
    sh(f"ip -n {c} route add default via 192.168.{k}.1 dev {ci}")
    if v6: addr(c,ci,f"2001:db8:{k}:1::10/64"); sh(f"ip -n {c} -6 route add default via 2001:db8:{k}:1::1 dev {ci}")
    rules=FW if fw else ""
    if nat: rules+=f'\ntable ip nat {{ chain p {{ type nat hook postrouting priority 100; oifname "wan" masquerade; }}\n}}'
    sp.run(["ip","netns","exec",r,"nft","-f","-"],input=rules,text=True,check=True)
site("rh","h",1); site("rg","g",2); site("rf","f",4,v6=False); site("rn","n",5)
# m: a second, mobile-data style connection for phone g is added later as interface cell0
link("inet","torc","rc","wan"); link("rc","lan","g","cell0"); addr("inet","torc","2001:db8:3::1/64"); addr("rc","wan","2001:db8:3::2/64"); addr("rc","lan","2001:db8:3:1::1/64"); addr("g","cell0","2001:db8:3:1::10/64")
sh("ip -n rc -6 route add default via 2001:db8:3::1; ip -n inet -6 route add 2001:db8:3:1::/64 via 2001:db8:3::2; ip -n g -6 route add default via 2001:db8:3:1::1 dev cell0 metric 4096")
sp.run(["ip","netns","exec","rc","nft","-f","-"],input=FW,text=True,check=True)
class Node:
    def __init__(s,ns,name,role="guest",router="-",mob="-"):
        s.p=sp.Popen(["ip","netns","exec",ns,BIN,name,role,KEY,router,mob],stdin=sp.PIPE,stdout=sp.PIPE,text=True,bufsize=1); s.name=name; s.out=[]
        threading.Thread(target=lambda:[s.out.append((time.time(),l.strip())) for l in s.p.stdout],daemon=True).start()
    def do(s,c): s.p.stdin.write(c+"\n"); s.p.stdin.flush()
    def wait(s,pat,t=10,since=0):
        e=time.time()+t
        while time.time()<e:
            for ts,l in list(s.out):
                if ts>=since and re.search(pat,l): return l,ts
            time.sleep(.02)
        return None,None
    def invite(s):
        n=time.time(); s.do("invite"); l,_=s.wait("^INVITE",since=n); return l.split()[1],l.split(" ",2)[2].split(" ")[-1]
def check(n,ok,extra=""): print(("PASS " if ok else "FAIL ")+n,extra)
def linked(a,b,t,since): 
    l,ts=a.wait(f"{b.name}=direct",t,since); return ts
H=Node("h","Host","host"); G=Node("g","Guest",mob="cell0"); time.sleep(1)
hi,he=H.invite(); gi,ge=G.invite(); print("invite chars",len(hi),he); print("guest",ge)
G.do("add "+hi); time.sleep(4)
check("strict firewalls: one link alone is not enough",not H.wait("Guest=direct",.1)[0])
t=time.time(); H.do("add "+gi); ts=linked(H,G,10,t); check("two strict IPv6 firewalls link after the reply",ts is not None,f"{ts and ts-t:.2f}s")
t=time.time(); G.do("pub hello"); l,ts=H.wait("MSG hello",3); check("message",l is not None,f"{ts and (ts-t)*1000:.0f} ms")
time.sleep(12)
t=time.time(); sh("ip -n g link set wlan0 down"); G.do("net - -") if False else None
H.do("pub after-wifi-off"); l,ts=G.wait("after-wifi-off",25); check("Wi-Fi off: carries on over mobile data",l is not None,f"{ts and ts-t:.1f}s")
# IPv4-only friend behind a NAT router that allows opening a port
conf="ext_ifname=wan\nlistening_ip=lan\nenable_natpmp=yes\nenable_upnp=no\nenable_pcp_pmp=yes\nsecure_mode=yes\nsystem_uptime=yes\nuuid=00000000-0000-0000-0000-000000000001\nallow 1024-65535 0.0.0.0/0 1024-65535\n"
open("/tmp/mu.conf","w").write(conf)
F=None
if sp.run("which miniupnpd",shell=True,capture_output=True).returncode==0:
    init='''table inet filter {
 chain miniupnpd { }
 chain prerouting_miniupnpd { }
 chain postrouting_miniupnpd { }
 chain forward { type filter hook forward priority -1; policy accept; jump miniupnpd; }
 chain prerouting { type nat hook prerouting priority -100; policy accept; jump prerouting_miniupnpd; }
 chain postrouting { type nat hook postrouting priority 99; policy accept; jump postrouting_miniupnpd; }
}
'''
    sp.run(["ip","netns","exec","rf","nft","-f","-"],input=init,text=True)
    # let packets for opened ports through the router's own firewall
    sh('ip netns exec rf nft insert rule inet fw f ct status dnat accept')
    mu=sp.Popen("ip netns exec rf miniupnpd -d -f /tmp/mu.conf",shell=True,stdout=open("/tmp/mu.log","w"),stderr=sp.STDOUT); time.sleep(1)
    F=Node("f","Four","guest",router="192.168.4.1"); time.sleep(3)
    fi,fe=F.invite(); print("IPv4 phone",fe)
    check("router opened a port",("198.51.4.2" in fe))
    t=time.time(); H.do("add "+fi); ts=linked(H,F,8,t); check("IPv4-only phone at home: ONE link is enough",ts is not None,f"{ts and ts-t:.2f}s")
    ts=linked(G,F,1,0); check("mobile-only IPv6 phone and IPv4-only phone can't link",ts is None)
    F.do("pub via-friend"); l,_=G.wait("via-friend",5); check("...but hear each other through the host",l is not None)
# A guest behind a strict firewall, with a link from a host behind one too. Only the friend's router is open.
if F:
    H.do("invite"); time.sleep(.3); l=[l for _,l in H.out if l.startswith("INVITE")][-1].split()[1]
    N=Node("n","New"); time.sleep(1); t=time.time(); N.do("add "+l); ts=linked(N,F,10,t)
    check("one link gets a newcomer in through a friend",ts is not None,f"{ts and ts-t:.2f}s")
    H.do("pub hi-new"); l,_=N.wait("hi-new",5); check("...and they hear the host",l is not None)
    N.do("quit"); F.do("quit"); time.sleep(1.5); mu.kill(); sh("pkill miniupnpd",True)
    # The same router, now only speaking UPnP
    open("/tmp/mu.conf","w").write(conf.replace("enable_natpmp=yes","enable_natpmp=no").replace("enable_pcp_pmp=yes","enable_pcp_pmp=no").replace("enable_upnp=no","enable_upnp=yes"))
    mu=sp.Popen("ip netns exec rf miniupnpd -d -f /tmp/mu.conf",shell=True,stdout=open("/tmp/mu2.log","w"),stderr=sp.STDOUT); time.sleep(1)
    F=Node("f","Five","guest",router="192.168.4.1"); time.sleep(4); fi,fe=F.invite(); print("UPnP only",fe)
    check("UPnP router opened a port",("198.51.4.2" in fe))
    t=time.time(); H.do("add "+fi); ts=linked(H,F,8,t); check("UPnP home: ONE link is enough",ts is not None,f"{ts and ts-t:.2f}s")
F and F.do("off"); G.do("off"); time.sleep(.5); print([l for _,l in G.out if "OFFSET" in l],F and [l for _,l in F.out if "OFFSET" in l])
for n in (H,G,F): n and n.do("quit")
time.sleep(1); clean()
