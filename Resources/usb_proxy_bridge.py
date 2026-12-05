#!/usr/bin/env python3
"""Loopback TCP bridge. Each connection selects its saved upstream, without credentials."""
import argparse,os,re,socket,socketserver,threading,subprocess,time

PROTOCOL_VERSION=2

def read_destination(connection):
    header=bytearray()
    while len(header)<512:
        value=connection.recv(1)
        if not value:raise ValueError('Incomplete bridge destination')
        if value==b'\n':break
        header.extend(value)
    else:raise ValueError('Bridge destination too long')
    parts=header.decode('ascii').split(' ')
    if len(parts)!=3 or parts[0]!='ROMPROFILES-TCP/2':raise ValueError('Unsupported bridge protocol')
    host,port=parts[1],int(parts[2])
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]{0,252}',host) or not 1<=port<=65535:raise ValueError('Invalid bridge destination')
    return host,port

def forward(source,destination):
    try:
        while True:
            data=source.recv(16384)
            if not data:break
            destination.sendall(data)
    except OSError:pass
    finally:
        try:destination.shutdown(socket.SHUT_WR)
        except OSError:pass

class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            self.request.settimeout(15)
            destination=read_destination(self.request)
            with socket.create_connection(destination,timeout=12) as remote:
                self.request.sendall(b'OK\n')
                remote.settimeout(120);self.request.settimeout(120)
                download=threading.Thread(target=forward,args=(remote,self.request),daemon=True);download.start()
                forward(self.request,remote);download.join(120)
        except (OSError,ValueError,UnicodeError):
            try:self.request.sendall(b'ERROR\n')
            except OSError:pass

class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address=True;daemon_threads=True
    def __init__(self,*args,**kwargs):
        self.slots=threading.BoundedSemaphore(32)
        super().__init__(*args,**kwargs)
    def process_request(self,request,address):
        if not self.slots.acquire(blocking=False):request.close();return
        try:super().process_request(request,address)
        except BaseException:self.slots.release();raise
    def process_request_thread(self,request,address):
        try:super().process_request_thread(request,address)
        finally:self.slots.release()

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--serial',required=True);parser.add_argument('--port',type=int,default=19081,help='port on this computer; the phone always sees 19081');parser.add_argument('--detach',action='store_true',help='leave the launcher\'s session so closing it does not stop the bridge');args=parser.parse_args()
    if args.detach:
        try:os.setsid()
        except OSError:pass
    def ensure_reverse():
        while True:
            try:
                base=['adb','-s',args.serial]
                routes=subprocess.run(base+['reverse','--list'],capture_output=True,text=True,timeout=5)
                if 'tcp:19081 tcp:%d'%args.port not in routes.stdout:subprocess.run(base+['reverse','tcp:19081','tcp:%d'%args.port],capture_output=True,text=True,timeout=5)
            except subprocess.SubprocessError:pass
            time.sleep(3)
    with Server(('127.0.0.1',args.port),Handler) as server:
        threading.Thread(target=ensure_reverse,daemon=True).start();server.serve_forever()

if __name__=='__main__':main()
